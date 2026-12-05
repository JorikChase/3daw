//! Toy engine core for R3: immutable compiled graph + persistent node state + timestamped
//! parameter events applied at exact sample offsets. The same `process` runs from the CoreAudio
//! IOProc and from the offline renderer, so realtime and offline output can be compared bit-for-bit.
const std = @import("std");
const rt = @import("rt.zig");

pub const max_block = 4096;
pub const max_tracks = 16;
pub const ring_len = 1 << 15; // per-track delay ring (PDC + simulated plugin latency), power of two
pub const safety_peak: f32 = 0.031622776; // -30 dBFS hard ceiling (experiment safety rule)
pub const master_param: u16 = 0xFFFF;

pub const Source = union(enum) {
    sine: struct { freq: f64, amp: f32 },
    clip: struct { samples: []const f32, start: u64 = 0, loop: bool = false },
    input: struct { gain: f32 },
};

pub const TrackCfg = struct {
    source: Source,
    /// Latency the "plugin" on this track reports (simulated as a pure delay).
    latency: u32 = 0,
};

/// Immutable compiled graph. Built on the control thread, never mutated after publish.
pub const Graph = struct {
    tracks: [max_tracks]TrackCfg = undefined,
    n: u32 = 0,
    /// Plugin delay compensation per track: total_latency - track latency.
    comp: [max_tracks]u32 = @splat(0),
    total_latency: u32 = 0,
    sample_rate: f64,
    /// Version stamp so tests can see which graph rendered.
    version: u64 = 0,

    pub fn compile(cfgs: []const TrackCfg, sample_rate: f64, version: u64) Graph {
        var g: Graph = .{ .sample_rate = sample_rate, .version = version };
        g.n = @intCast(cfgs.len);
        for (cfgs, 0..) |c, i| {
            g.tracks[i] = c;
            g.total_latency = @max(g.total_latency, c.latency);
        }
        for (cfgs, 0..) |c, i| g.comp[i] = g.total_latency - c.latency;
        return g;
    }
};

pub const Event = struct {
    /// Absolute engine sample time.
    time: u64,
    /// Track index or `master_param`.
    param: u16,
    value: f32,
    /// Linear ramp length in samples (0 = step).
    ramp: u32 = 0,
};

const Param = struct {
    value: f32 = 1,
    target: f32 = 1,
    step: f32 = 0,
    remaining: u32 = 0,

    fn set(p: *Param, v: f32, ramp: u32) void {
        if (ramp == 0) {
            p.value = v;
            p.target = v;
            p.remaining = 0;
        } else {
            p.target = v;
            p.step = (v - p.value) / @as(f32, @floatFromInt(ramp));
            p.remaining = ramp;
        }
    }

    inline fn next(p: *Param) f32 {
        const v = p.value;
        if (p.remaining > 0) {
            p.remaining -= 1;
            p.value = if (p.remaining == 0) p.target else p.value + p.step;
        }
        return v;
    }
};

/// Node state that survives graph swaps (keyed by track slot here; by stable node id in the
/// real engine). The graph is config only, so swapping it never drops a delay line or a ramp.
const TrackState = struct {
    gain: Param = .{},
    ring: [ring_len]f32 = @splat(0),
    wpos: u32 = 0,
};

pub const Engine = struct {
    state: [max_tracks]TrackState,
    master: Param,
    events: rt.Spsc(Event, 1024),
    acc: [max_block]f32,
    late_events: u64,
    clamped: u64,

    pub fn create(gpa: std.mem.Allocator) !*Engine {
        const e = try gpa.create(Engine);
        e.master = .{};
        e.events = .{};
        e.late_events = 0;
        e.clamped = 0;
        for (&e.state) |*s| {
            s.gain = .{};
            s.wpos = 0;
            @memset(&s.ring, 0);
        }
        return e;
    }

    fn apply(self: *Engine, ev: Event) void {
        if (ev.param == master_param) self.master.set(ev.value, ev.ramp) else if (ev.param < max_tracks) self.state[ev.param].gain.set(ev.value, ev.ramp);
    }

    /// RT-safe. Renders `n` frames starting at absolute time `t0`. Events that fall inside the
    /// block split it so each one lands on its exact sample.
    pub fn process(self: *Engine, g: *const Graph, t0: u64, n: u32, input: ?[]const f32, out_l: []f32, out_r: []f32) void {
        std.debug.assert(n <= max_block);
        var off: u32 = 0;
        while (off < n) {
            var end: u32 = n;
            while (self.events.peek()) |ev| {
                if (ev.time >= t0 + n) break;
                if (ev.time > t0 + off) {
                    end = @intCast(ev.time - t0);
                    break;
                }
                if (ev.time < t0) self.late_events += 1;
                self.apply(ev.*);
                _ = self.events.pop();
            }
            self.segment(g, t0 + off, off, end - off, input, out_l, out_r);
            off = end;
        }
    }

    fn segment(self: *Engine, g: *const Graph, t: u64, off: u32, len: u32, input: ?[]const f32, out_l: []f32, out_r: []f32) void {
        const acc = self.acc[0..len];
        @memset(acc, 0);
        const two_pi_over_sr = 2.0 * std.math.pi / g.sample_rate;
        for (g.tracks[0..g.n], 0..) |tr, ti| {
            const st = &self.state[ti];
            const delay = tr.latency + g.comp[ti];
            for (acc, 0..) |*a, i| {
                const ts = t + i;
                const s: f32 = switch (tr.source) {
                    // Phase from absolute time: block-size independent, so realtime == offline.
                    .sine => |p| p.amp * @as(f32, @floatCast(@sin(two_pi_over_sr * p.freq * @as(f64, @floatFromInt(ts))))),
                    .clip => |p| blk: {
                        if (ts < p.start or p.samples.len == 0) break :blk 0;
                        var idx = ts - p.start;
                        if (p.loop) idx %= p.samples.len;
                        break :blk if (idx < p.samples.len) p.samples[idx] else 0;
                    },
                    .input => |p| if (input) |in| p.gain * in[off + i] else 0,
                };
                st.ring[st.wpos] = s * st.gain.next();
                a.* += st.ring[(st.wpos -% delay) & (ring_len - 1)];
                st.wpos = (st.wpos + 1) & (ring_len - 1);
            }
        }
        for (acc, 0..) |a, i| {
            var v = a * self.master.next();
            if (@abs(v) > safety_peak) {
                v = std.math.clamp(v, -safety_peak, safety_peak);
                self.clamped += 1;
            }
            out_l[off + i] = v;
            out_r[off + i] = v;
        }
    }
};

/// Offline render: same `process`, driven by a loop instead of the device. Interleaved stereo out.
pub fn renderOffline(e: *Engine, g: *const Graph, frames: u64, block: u32, out: []f32) void {
    var l: [max_block]f32 = undefined;
    var r: [max_block]f32 = undefined;
    var t: u64 = 0;
    while (t < frames) {
        const n: u32 = @intCast(@min(block, frames - t));
        e.process(g, t, n, null, l[0..n], r[0..n]);
        for (0..n) |i| {
            out[(t + i) * 2] = l[i];
            out[(t + i) * 2 + 1] = r[i];
        }
        t += n;
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn renderMono(e: *Engine, g: *const Graph, frames: u64, block: u32) ![]f32 {
    const out = try testing.allocator.alloc(f32, frames * 2);
    defer testing.allocator.free(out);
    renderOffline(e, g, frames, block, out);
    const mono = try testing.allocator.alloc(f32, frames);
    for (mono, 0..) |*m, i| m.* = out[i * 2];
    return mono;
}

test "event lands on its exact sample (sample-accurate automation)" {
    const e = try Engine.create(testing.allocator);
    defer testing.allocator.destroy(e);
    const dc = [_]f32{0.01} ** 4096;
    const g = Graph.compile(&.{.{ .source = .{ .clip = .{ .samples = &dc } } }}, 48000, 1);
    _ = e.events.push(.{ .time = 1000, .param = master_param, .value = 0 });
    _ = e.events.push(.{ .time = 2000, .param = master_param, .value = 1, .ramp = 100 });
    const y = try renderMono(e, &g, 3000, 256);
    defer testing.allocator.free(y);
    try testing.expectEqual(@as(f32, 0.01), y[999]);
    try testing.expectEqual(@as(f32, 0), y[1000]);
    try testing.expectEqual(@as(f32, 0), y[2000]); // ramp starts at the old value
    try testing.expect(y[2050] > 0.004 and y[2050] < 0.006);
    try testing.expectEqual(@as(f32, 0.01), y[2100]);
}

test "plugin delay compensation aligns parallel paths" {
    const e = try Engine.create(testing.allocator);
    defer testing.allocator.destroy(e);
    var imp = [_]f32{0} ** 200;
    imp[100] = 0.01;
    const g = Graph.compile(&.{
        .{ .source = .{ .clip = .{ .samples = &imp } }, .latency = 0 },
        .{ .source = .{ .clip = .{ .samples = &imp } }, .latency = 300 },
    }, 48000, 1);
    try testing.expectEqual(@as(u32, 300), g.total_latency);
    try testing.expectEqual(@as(u32, 300), g.comp[0]);
    try testing.expectEqual(@as(u32, 0), g.comp[1]);
    const y = try renderMono(e, &g, 1024, 64);
    defer testing.allocator.free(y);
    for (y, 0..) |v, i| {
        if (i == 400) try testing.expectApproxEqAbs(@as(f32, 0.02), v, 1e-7) else try testing.expectEqual(@as(f32, 0), v);
    }
}

test "render is block-size independent (offline == realtime at any buffer size)" {
    const a = try Engine.create(testing.allocator);
    defer testing.allocator.destroy(a);
    const b = try Engine.create(testing.allocator);
    defer testing.allocator.destroy(b);
    const cfg = [_]TrackCfg{
        .{ .source = .{ .sine = .{ .freq = 440, .amp = 0.01 } } },
        .{ .source = .{ .sine = .{ .freq = 1234.5, .amp = 0.01 } }, .latency = 77 },
    };
    const g = Graph.compile(&cfg, 48000, 1);
    for ([_]*Engine{ a, b }) |e| {
        _ = e.events.push(.{ .time = 333, .param = 0, .value = 0.5, .ramp = 1000 });
        _ = e.events.push(.{ .time = 5001, .param = master_param, .value = 0.25 });
    }
    const y1 = try renderMono(a, &g, 10000, 64);
    defer testing.allocator.free(y1);
    const y2 = try renderMono(b, &g, 10000, 4096);
    defer testing.allocator.free(y2);
    try testing.expectEqualSlices(f32, y1, y2);
}

test "output never exceeds -30 dBFS" {
    const e = try Engine.create(testing.allocator);
    defer testing.allocator.destroy(e);
    const g = Graph.compile(&.{.{ .source = .{ .sine = .{ .freq = 100, .amp = 1.0 } } }}, 48000, 1);
    const y = try renderMono(e, &g, 4800, 128);
    defer testing.allocator.free(y);
    for (y) |v| try testing.expect(@abs(v) <= safety_peak);
}
