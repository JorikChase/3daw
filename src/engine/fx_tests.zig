//! M5 FX through the engine: sidechain ducking aligned by PDC, realtime == offline with FX
//! automation and modulation, tempo-synced delay, the goodizer (transparent at 0 %, louder and
//! under the ceiling at 100 %), and CPU per instance (informative).
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");
const graph = @import("graph.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;
const F = core.fx;
const Io = std.Io;

const Song = struct {
    p: core.Project,
    store: io.MediaStore,
    fn deinit(s: *Song) void {
        s.p.deinit(gpa);
        s.store.deinit();
    }
};

/// Add mono media `x` (taken) as id `mid` and a track playing it from 0. Returns the track.
fn addTrack(s: *Song, mid: core.MediaId, x: []f32, name: []const u8) !core.Id {
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try s.store.put(mid, 48_000, ch);
    _ = try s.p.addMedia(gpa, "media/x.wav", 48_000, 1, x.len);
    const t = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from(name) } })).created;
    _ = try s.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = mid, .start = 0, .length = core.time.sampleToTick(@floatFromInt(x.len), 120, 48_000) } });
    return t;
}

fn newSong() Song {
    return .{ .p = .{ .tempo_bpm = 120, .sample_rate = 48_000 }, .store = .init(gpa, testing.io) };
}

fn set(p: *core.Project, dev: core.Id, param: u32, v: f32) !void {
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = dev, .param = param, .value = v } });
}

/// Realtime (engine, odd blocks) == offline shifted by the graph latency, bit-exact.
fn expectRealtimeEqualsOffline(s: *Song, off: [2][]f32) !void {
    const n = off[0].len;
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    const lat = e.latency();
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n + lat);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n + lat);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n + lat) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n + lat - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl[lat..]);
    try testing.expectEqualSlices(f32, off[1], rr[lat..]);
}

test "M5 sidechain: a kick keys the bass compressor; key latency (limiter) is compensated; realtime == offline" {
    var s = newSong();
    defer s.deinit();
    const n = 48_000;
    const bass = try gpa.alloc(f32, n);
    @memset(bass, 0.1); // DC: output / input = the compressor's gain
    const kick = try gpa.alloc(f32, n);
    @memset(kick, 0);
    @memset(kick[24_000..26_400], 0.5); // well under the limiter (a DC step's inter-sample overshoot)
    // project order: the consumer before its key (compile must reorder)
    const tb = try addTrack(&s, 1, bass, "Bass");
    const tk = try addTrack(&s, 2, kick, "Kick");
    // the key track has 72 + tp_delay samples of latency (limiter: 1.5 ms lookahead + 4× TP)
    const kl: u32 = 72 + dsp.dyn.tp_delay;
    const lim = (try s.p.apply(gpa, .{ .add_device = .{ .track = tk, .kind = .limiter } })).created;
    try set(&s.p, lim, F.lim.ceiling, 0);
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = tk, .db = -150 } }); // key only, not heard
    const c = (try s.p.apply(gpa, .{ .add_device = .{ .track = tb, .kind = .compressor } })).created;
    try set(&s.p, c, F.comp.threshold, -30);
    try set(&s.p, c, F.comp.ratio, 100);
    try set(&s.p, c, F.comp.knee, 0);
    try set(&s.p, c, F.comp.attack, 0.01);
    try set(&s.p, c, F.comp.release, 20);
    _ = try s.p.apply(gpa, .{ .set_sidechain = .{ .device = c, .track = tk } });

    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g.destroy(gpa);
    try testing.expectEqual(@as(u32, 0), g.sc_dropped);
    try testing.expectEqual(@as(u16, 1), g.order[0]); // Kick first
    try testing.expectEqual(kl, g.tracks[0].pre); // Bass chain input waits for the key
    try testing.expectEqual(kl, g.latency);

    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (off) |ch| gpa.free(ch);
    const pc = dsp.panGain(0)[0];
    var first: usize = 0;
    for (off[0], 0..) |v, i| if (v / (0.1 * pc) < 0.5) {
        first = i;
        break;
    };
    const ducked = off[0][25_000] / (0.1 * pc);
    const after = off[0][47_000] / (0.1 * pc);
    std.debug.print("\n[m5] sidechain: duck starts at sample {d} (key at 24000), depth {d:.1} dB, recovered {d:.3}\n", .{ first, 20 * std.math.log10(ducked), after });
    try testing.expect(first >= 24_000 and first <= 24_004);
    try testing.expectApproxEqAbs(@as(f64, 30 + 20 * std.math.log10(0.5)), -20 * std.math.log10(ducked), 0.01); // T − key level, ∞:1
    try testing.expectApproxEqAbs(@as(f32, 1), after, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1), off[0][23_990] / (0.1 * pc), 1e-5);
    try expectRealtimeEqualsOffline(&s, off);

    // a cycle (the kick keyed from the bass, the bass from the kick) drops one key, not the song
    const c2 = (try s.p.apply(gpa, .{ .add_device = .{ .track = tk, .kind = .compressor } })).created;
    _ = try s.p.apply(gpa, .{ .set_sidechain = .{ .device = c2, .track = tb } });
    const g2 = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g2.destroy(gpa);
    try testing.expectEqual(@as(u32, 1), g2.sc_dropped);
}

test "M5: all five devices with automation + LFO modulation; realtime == offline (bit-exact); synced delay lands on the beat" {
    var s = newSong();
    defer s.deinit();
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    var seed: u32 = 9;
    for (x, 0..) |*v, i| {
        seed = seed *% 1664525 +% 1013904223;
        const nz = @as(f32, @floatFromInt(seed)) / 4294967296.0 * 2 - 1;
        v.* = @floatCast(0.4 * @sin(2 * std.math.pi * 110 * @as(f64, @floatFromInt(i)) / 48_000) + 0.1 * nz);
    }
    const t = try addTrack(&s, 1, x, "T");
    var ids: [5]core.Id = undefined;
    for ([_]core.project.DeviceKind{ .multiband, .compressor, .saturator, .delay, .limiter }, &ids) |k, *id| id.* = (try s.p.apply(gpa, .{ .add_device = .{ .track = t, .kind = k } })).created;
    try set(&s.p, ids[1], F.comp.lookahead, 2);
    // automation: compressor threshold ramps 0 → −40 dB; LFO on delay feedback; macro on drive
    const lane = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = ids[1], .param = F.comp.threshold } } })).created;
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 1 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = core.time.quarters(3), .value = 0.33 } });
    const lfo = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .lfo } })).created;
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = ids[3], .param = F.delay.feedback }, .depth = 0.3 } });
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = ids[3], .param = F.delay.division }, .depth = 0.2 } });
    const mac = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .macro } })).created;
    _ = try s.p.apply(gpa, .{ .set_macro_value = .{ .modulator = mac, .value = 0.6 } });
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = mac, .addr = .{ .owner = ids[2], .param = F.sat.drive }, .depth = 0.5, .bipolar = false } });
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (off) |ch| gpa.free(ch);
    try expectRealtimeEqualsOffline(&s, off);
    // latency = compressor 96 + saturator 32 + limiter 72 + tp_delay
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g.destroy(gpa);
    try testing.expectEqual(@as(u32, 96 + 32 + 72 + dsp.dyn.tp_delay), g.latency);
    std.debug.print("\n[m5] 5 devices + automation + LFO: realtime == offline bit-exact (latency {d})\n", .{g.latency});

    // tempo-synced delay: 1/4 at 120 BPM = 24000 samples
    var d = newSong();
    defer d.deinit();
    const imp = try gpa.alloc(f32, 48_000);
    @memset(imp, 0);
    imp[100] = 1;
    const td = try addTrack(&d, 1, imp, "D");
    const dl = (try d.p.apply(gpa, .{ .add_device = .{ .track = td, .kind = .delay } })).created;
    try set(&d.p, dl, F.delay.division, 8);
    try set(&d.p, dl, F.delay.feedback, 0);
    try set(&d.p, dl, F.delay.mix, 0.5);
    try set(&d.p, dl, F.delay.hp, 20);
    try set(&d.p, dl, F.delay.lp, 20_000);
    const o = try engine.renderToBuffers(gpa, &d.p, &d.store, .{});
    defer for (o) |ch| gpa.free(ch);
    var bi: usize = 1000;
    for (o[0][1000..], 1000..) |v, i| if (@abs(v) > @abs(o[0][bi])) {
        bi = i;
    };
    try testing.expectEqual(@as(usize, 100 + 24_000), bi);
}

fn rms(x: []const f32) f64 {
    var s: f64 = 0;
    for (x) |v| s += @as(f64, v) * v;
    return @sqrt(s / @as(f64, @floatFromInt(x.len)));
}

test "M5 goodizer: Amount 0 is magnitude-flat (all-pass), louder with Amount, never above the ceiling" {
    dsp.fft.ensure();
    // 0 %: impulse response magnitude
    {
        var s = newSong();
        defer s.deinit();
        const imp = try gpa.alloc(f32, 16_384);
        @memset(imp, 0);
        imp[0] = 0.5;
        const t = try addTrack(&s, 1, imp, "G");
        _ = try s.p.apply(gpa, .{ .add_goodizer = .{ .track = t } });
        const o = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (o) |ch| gpa.free(ch);
        var buf: [8192]f32 = undefined;
        @memcpy(&buf, o[0][0..8192]);
        var xr: [4097]f32 = undefined;
        var xi: [4097]f32 = undefined;
        var zr: [4096]f32 = undefined;
        var zi: [4096]f32 = undefined;
        dsp.fft.forward(&buf, &xr, &xi, &zr, &zi);
        const ref = 0.5 * dsp.panGain(0)[0];
        var worst: f64 = 0;
        for (4..4097) |k| { // from ≈ 23 Hz
            const m = @sqrt(@as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k]) / ref;
            worst = @max(worst, @abs(20 * std.math.log10(m)));
        }
        std.debug.print("\n[m5] goodizer 0 %: max |magnitude deviation| {d:.4} dB (23 Hz – 24 kHz)\n", .{worst});
        try testing.expect(worst < 0.01);
    }
    // a sweep of Amount: louder each step, sample peak ≤ ceiling (−1 dBFS before the fader)
    var s = newSong();
    defer s.deinit();
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    var seed: u32 = 3;
    for (x, 0..) |*v, i| {
        seed = seed *% 1664525 +% 1013904223;
        const nz = @as(f32, @floatFromInt(seed)) / 4294967296.0 * 2 - 1;
        const tt = @as(f64, @floatFromInt(i)) / 48_000;
        const env = @exp(-@mod(tt, 0.5) * 12);
        v.* = @floatCast(0.25 * @sin(2 * std.math.pi * 60 * tt) * env + 0.1 * @sin(2 * std.math.pi * 880 * tt) + 0.05 * nz * env);
    }
    const t = try addTrack(&s, 1, x, "G");
    const mac = (try s.p.apply(gpa, .{ .add_goodizer = .{ .track = t } })).created;
    const pc = dsp.panGain(0)[0];
    const ceil: f32 = @floatCast(std.math.pow(f64, 10, -1.0 / 20.0) * pc);
    var last: f64 = 0;
    for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |amt| {
        _ = try s.p.apply(gpa, .{ .set_macro_value = .{ .modulator = mac, .value = amt } });
        const o = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (o) |ch| gpa.free(ch);
        const r = rms(o[0][4800..]);
        var pk: f32 = 0;
        for (o[0], o[1]) |a, b| pk = @max(pk, @max(@abs(a), @abs(b)));
        std.debug.print("[m5] goodizer {d:.0} %: rms {d:.2} dBFS, peak {d:.2} dBFS\n", .{ amt * 100, 20 * std.math.log10(r), 20 * std.math.log10(pk) });
        try testing.expect(r > last);
        try testing.expect(pk <= ceil * 1.0001);
        last = r;
    }
}

test "M5 CPU per instance (informative)" {
    const fs = 48_000.0;
    const secs = 4;
    const n = 512;
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    const Bench = struct {
        fn report(name: []const u8, ns: u64) void {
            const per_s = @as(f64, @floatFromInt(ns)) / 1e9 / secs;
            std.debug.print("[m5 cpu] {s}: {d:.2} % of one core per instance (stereo, 48 kHz)\n", .{ name, per_s * 100 });
        }
    };
    var c = try dsp.dyn.Comp.init(gpa, fs, true);
    defer c.deinit(gpa);
    var d = try dsp.delay.Delay.init(gpa, fs);
    defer d.deinit(gpa);
    var sat = dsp.sat.Saturator.init(fs);
    var lim = try dsp.dyn.Limiter.init(gpa, fs);
    defer lim.deinit(gpa);
    var mb = dsp.xover.Multiband.init(fs);
    const names = [_][]const u8{ "Compressor (rms, 5 ms lookahead)", "Delay (ping-pong)", "Saturator (4x)", "Limiter", "Multiband (3 bands)" };
    for (names, 0..) |name, which| {
        const t0 = Io.Clock.awake.now(testing.io);
        var blk: usize = 0;
        while (blk < secs * 48_000 / n) : (blk += 1) {
            for (&l, &r, 0..) |*a, *b, i| {
                a.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(blk * n + i)) * 0.05));
                b.* = a.*;
            }
            switch (which) {
                0 => c.process(&.{ .detector = .rms, .lookahead_ms = 5 }, &l, &r, null),
                1 => d.process(&.{ .pingpong = true }, &l, &r),
                2 => sat.process(&.{}, &l, &r),
                3 => lim.process(&.{ .input_db = 6 }, &l, &r),
                else => mb.process(&.{}, &l, &r),
            }
        }
        const ns: u64 = @intCast(t0.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds);
        Bench.report(name, ns);
    }
}
