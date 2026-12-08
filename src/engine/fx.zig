//! M5 FX in the engine (D16): persistent device state, per-chunk processing, sidechain order and
//! latency. Hooked into `graph.compile` and `Renderer.runChain` with a few lines each.
//!
//! - `FxBox` (one per device id, pooled like `ShaperBox`): DSP state and buffers, allocated on
//!   the control thread; the audio thread only processes. `ovr` holds the params of the current
//!   32-sample chunk when the device is automated / modulated (written by `refreshOverrides`).
//! - Sidechain: a compressor keyed by track K reads K's post-chain (pre-fader) signal from a
//!   per-renderer tap buffer. Compile orders K before the consumer (stable topological sort over
//!   the mixer's own constraints) and drops a key that would close a cycle (`Graph.sc_dropped`).
//! - Latency: lookahead / oversampling latency counts like plugin latency in PDC. A key that
//!   arrives earlier than the compressor's position is delayed (`FxRef.key_pdc`); one that
//!   arrives later delays the consumer's chain input instead (`Track.pre`), so alignment holds.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const graph = @import("graph.zig");

const P = core.project;
const F = core.fx;
const max_block = graph.max_block;

/// Key tap buffers per renderer (distinct key tracks per graph).
pub const max_taps = 16;

pub const State = union(enum) {
    comp: dsp.dyn.Comp,
    delay: dsp.delay.Delay,
    sat: dsp.sat.Saturator,
    lim: dsp.dyn.Limiter,
    mb: dsp.xover.Multiband,
    /// M5 pitch: large (rings + detector), so it lives on the heap.
    tune: *dsp.tune.Tune,
    // ---- Reverb: large (16 lines + scope), heap
    reverb: *dsp.reverb.Reverb,
    // ---- D79 analysis devices: a pass-through tap (stereo ring + loudness meter), heap
    tap: *dsp.analysis.Tap,
};

pub const FxBox = struct {
    id: core.Id,
    kind: P.DeviceKind,
    fs: f64,
    st: State,
    /// This chunk's params (real units) when automated or modulated.
    ovr: [F.max_params]f32 = @splat(0),
    /// Gain-reduction meter (dB as f32 bits; up to 3 bands), written by the audio thread.
    /// A tune device writes its readout here instead: detected Hz, corrected Hz, target MIDI
    /// note (0 Hz = unvoiced, note −1 = none); see `tuneReadout`.
    gr: [3]std.atomic.Value(u32) = @splat(.init(0)),
    refs: u32 = 0,
    in_pool: bool = true,
    used: u64 = 0,

    fn create(gpa: std.mem.Allocator, id: core.Id, kind: P.DeviceKind, fs: f64) !*FxBox {
        const b = try gpa.create(FxBox);
        errdefer gpa.destroy(b);
        b.* = .{ .id = id, .kind = kind, .fs = fs, .st = switch (kind) {
            .compressor => .{ .comp = try dsp.dyn.Comp.init(gpa, fs, true) },
            .delay => .{ .delay = try dsp.delay.Delay.init(gpa, fs) },
            .saturator => .{ .sat = dsp.sat.Saturator.init(fs) },
            .limiter => .{ .lim = try dsp.dyn.Limiter.init(gpa, fs) },
            .multiband => .{ .mb = dsp.xover.Multiband.init(fs) },
            .tune => blk: {
                dsp.swiftf0.ensure();
                const z = try gpa.create(dsp.tune.Tune);
                z.* = .{};
                z.init(fs);
                break :blk .{ .tune = z };
            },
            .reverb => blk: {
                const z = try gpa.create(dsp.reverb.Reverb);
                errdefer gpa.destroy(z);
                z.* = try dsp.reverb.Reverb.init(gpa, fs);
                break :blk .{ .reverb = z };
            },
            .scope, .correlation, .spectrum, .loudness, .width => blk: {
                const z = try gpa.create(dsp.analysis.Tap);
                z.init(fs, kind == .loudness);
                break :blk .{ .tap = z };
            },
            else => unreachable,
        } };
        return b;
    }

    fn free(b: *FxBox, gpa: std.mem.Allocator) void {
        switch (b.st) {
            .comp => |*c| c.deinit(gpa),
            .delay => |*d| d.deinit(gpa),
            .lim => |*m| m.deinit(gpa),
            .sat, .mb => {},
            .tune => |z| gpa.destroy(z),
            .tap => |z| gpa.destroy(z),
            .reverb => |z| {
                z.deinit(gpa);
                gpa.destroy(z);
            },
        }
        gpa.destroy(b);
    }

    pub fn unref(b: *FxBox, gpa: std.mem.Allocator) void {
        b.refs -= 1;
        if (b.refs == 0 and !b.in_pool) b.free(gpa);
    }

    pub const TuneReadout = struct { detected_hz: f32, corrected_hz: f32, note: i32 };

    /// M5 pitch: the tune device's last analysed frame (any thread).
    pub fn tuneReadout(b: *const FxBox) TuneReadout {
        const g = b.grDb();
        return .{ .detected_hz = g[0], .corrected_hz = g[1], .note = @intFromFloat(g[2]) };
    }

    /// Gain reduction (dB) per band for the UI meter (any thread).
    pub fn grDb(b: *const FxBox) [3]f32 {
        var o: [3]f32 = undefined;
        for (&o, &b.gr) |*x, *a| x.* = @bitCast(a.load(.monotonic));
        return o;
    }
};

pub const FxPool = struct {
    boxes: std.ArrayList(*FxBox) = .empty,

    pub fn get(pool: *FxPool, gpa: std.mem.Allocator, compiles: u64, id: core.Id, kind: P.DeviceKind, fs: f64) !*FxBox {
        for (pool.boxes.items, 0..) |b, i| if (b.id == id) {
            if (b.kind == kind and b.fs == fs) {
                b.used = compiles;
                return b;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
            break;
        };
        try pool.boxes.ensureUnusedCapacity(gpa, 1);
        const b = try FxBox.create(gpa, id, kind, fs);
        b.used = compiles;
        pool.boxes.appendAssumeCapacity(b);
        return b;
    }

    pub fn find(pool: *const FxPool, id: core.Id) ?*FxBox {
        for (pool.boxes.items) |b| if (b.id == id) return b;
        return null;
    }

    pub fn sweep(pool: *FxPool, gpa: std.mem.Allocator, compiles: u64) void {
        var i: usize = 0;
        while (i < pool.boxes.items.len) {
            const b = pool.boxes.items[i];
            if (b.used == compiles) {
                i += 1;
                continue;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
        }
    }

    pub fn deinit(pool: *FxPool, gpa: std.mem.Allocator) void {
        for (pool.boxes.items) |b| {
            std.debug.assert(b.refs == 0);
            b.free(gpa);
        }
        pool.boxes.deinit(gpa);
    }
};

/// An FX device in a graph.
pub const FxRef = struct {
    box: *FxBox,
    kind: F.Kind,
    bypass: bool,
    params: [F.max_params]f32,
    /// Project track id of the key (none = own input), resolved to a tap at compile.
    key_track: core.Id = P.none,
    key: ?u16 = null,
    key_pdc: u32 = 0,
    key_delay: ?*graph.DelayBox = null,
    latency: u32 = 0,
    /// Tune (D84): the track is armed, so Mode = Auto resolves to Live.
    armed: bool = false,
    /// Tune graph edits (D82 graph path) on this device, song samples, sorted (compile-owned).
    edits: []const dsp.tune.NoteEdit = &.{},
};

/// Latency of a device with these params (0 when bypassed), on an unarmed track.
pub fn latencyOf(kind: F.Kind, p: *const [F.max_params]f32, fs: f64) u32 {
    return latencyOfArmed(kind, p, fs, false);
}

/// Latency of a device on a track that is (not) armed: Tune's Auto mode is Live when armed.
pub fn latencyOfArmed(kind: F.Kind, p: *const [F.max_params]f32, fs: f64, armed: bool) u32 {
    return switch (kind) {
        .compressor => @intFromFloat(@round(std.math.clamp(p[F.comp.lookahead], 0, dsp.dyn.max_lookahead_ms) * 0.001 * fs)),
        .saturator => dsp.sat.latency,
        .limiter => @intCast(dsp.dyn.Limiter.latency(fs, &limParams(p))),
        .delay, .multiband => 0,
        .tune => @intCast(dsp.tune.Tune.latencyFor(fs, dsp.tune.modeOf(p, armed))),
        .reverb => dsp.reverb.Reverb.latency,
        .scope, .correlation, .spectrum, .loudness, .width => 0,
    };
}

fn dbOf(g: f64) f32 {
    return @floatCast(if (g > 1e-6) 20 * std.math.log10(g) else -120);
}

/// ---- D79: the analysis tap of an analysis device (any thread).
pub fn analysisTap(b: *const FxBox) ?*const dsp.analysis.Tap {
    return switch (b.st) {
        .tap => |z| z,
        else => null,
    };
}

/// ---- Reverb: the live scope (input / wet) of a reverb box, for the UI spectrum (any thread).
pub fn reverbScope(b: *const FxBox) ?*const dsp.reverb.Scope {
    return switch (b.st) {
        .reverb => |z| &z.scope,
        else => null,
    };
}

pub fn compParams(p: *const [F.max_params]f32) dsp.dyn.CompParams {
    const C = F.comp;
    return .{
        .threshold_db = p[C.threshold],
        .ratio = p[C.ratio],
        .knee_db = p[C.knee],
        .attack_ms = p[C.attack],
        .release_ms = p[C.release],
        .detector = if (p[C.detector] >= 0.5) .rms else .peak,
        .lookahead_ms = p[C.lookahead],
        .makeup_db = p[C.makeup],
        .mix = p[C.mix],
    };
}

pub fn limParams(p: *const [F.max_params]f32) dsp.dyn.LimParams {
    const L = F.lim;
    return .{ .input_db = p[L.input], .ceiling_db = p[L.ceiling], .release_ms = p[L.release], .lookahead_ms = p[L.lookahead] };
}

pub fn satParams(p: *const [F.max_params]f32) dsp.sat.Params {
    const S = F.sat;
    return .{ .drive_db = p[S.drive], .curve = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(p[S.curve], 0, 3)))), .output_db = p[S.output], .mix = p[S.mix] };
}

pub fn delayParams(p: *const [F.max_params]f32, bpm: f64, bpb: u8, fs: f64) dsp.delay.Params {
    const D = F.delay;
    const secs: f64 = if (p[D.sync] >= 0.5)
        F.divisionQuarters(@intFromFloat(@max(0, p[D.division])), bpb) * 60.0 / bpm
    else
        p[D.time] * 0.001;
    return .{ .time = secs * fs, .feedback = p[D.feedback], .pingpong = p[D.pingpong] >= 0.5, .hp_hz = p[D.hp], .lp_hz = p[D.lp], .mix = p[D.mix] };
}

pub fn mbParams(p: *const [F.max_params]f32) dsp.xover.Params {
    const M = F.mb;
    var o: dsp.xover.Params = .{ .xlo = p[M.xlo], .xhi = p[M.xhi], .output_db = p[M.output], .mix = p[M.mix] };
    for (0..3) |b| {
        const bi: u32 = @intCast(b);
        o.bands[b] = .{
            .threshold_db = p[M.band(bi, M.threshold)],
            .ratio = p[M.band(bi, M.ratio)],
            .knee_db = 6,
            .attack_ms = p[M.band(bi, M.attack)],
            .release_ms = p[M.band(bi, M.release)],
            .makeup_db = p[M.band(bi, M.makeup)],
        };
    }
    return o;
}

/// Process one chunk. `key` = the key signal for this chunk (already aligned), or null.
pub fn process(ref: *const FxRef, params: *const [F.max_params]f32, bpm: f64, bpb: u8, l: []f32, r: []f32, key: ?[2][]const f32) void {
    processAt(ref, params, bpm, bpb, l, r, key, null);
}

/// `song0` = song sample of l[0] at the device's input (Tune graph edits), or null.
pub fn processAt(ref: *const FxRef, params: *const [F.max_params]f32, bpm: f64, bpb: u8, l: []f32, r: []f32, key: ?[2][]const f32, song0: ?i64) void {
    const b = ref.box;
    var gr: [3]f32 = .{ 0, 0, 0 };
    switch (b.st) {
        .comp => |*c| {
            const cp = compParams(params);
            c.process(&cp, l, r, key);
            gr[0] = c.gr_db;
        },
        .delay => |*d| {
            const dp = delayParams(params, bpm, bpb, b.fs);
            d.process(&dp, l, r);
        },
        .sat => |*s| {
            const sp = satParams(params);
            s.process(&sp, l, r);
        },
        .lim => |*m| {
            const lp = limParams(params);
            m.process(&lp, l, r);
            gr[0] = m.gr_db;
        },
        .mb => |*m| {
            const mp = mbParams(params);
            m.process(&mp, l, r);
            gr = m.gr_db;
        },
        .tune => |z| {
            var tp = dsp.tune.paramsOfArmed(params, ref.armed);
            tp.edits = ref.edits;
            tp.song0 = song0;
            z.process(tp, l, r);
            gr = .{ z.detected_hz, z.corrected_hz, @floatFromInt(z.target_note) };
        },
        // ---- Reverb: meters = wet level (dB), ducking and gate gain (dB)
        .reverb => |z| {
            z.process(&dsp.reverb.paramsOf(params, bpm, bpb, b.fs), l, r);
            gr = .{ z.wet_level, dbOf(z.duck_gain), dbOf(z.gate_gain) };
        },
        // ---- D79 analysis: audio untouched, samples to the tap (loudness meters there)
        .tap => |z| z.put(l, r, if (b.kind == .loudness) params[F.loud.reset] else 0),
    }
    for (&b.gr, gr) |*a, v| a.store(@bitCast(v), .monotonic);
}

// ---------------------------------------------------------------- compile helpers

/// Stable topological re-sort of `g.order` with key → consumer edges added (each only if it
/// keeps the graph acyclic), then tap indices for the accepted keys.
pub fn orderSidechains(a: std.mem.Allocator, g: *graph.Graph, p: *const core.Project, tracks: []graph.Track) !void {
    const n = tracks.len;
    if (n == 0) return;
    var any = false;
    for (tracks) |*t| {
        for (t.fxs) |f| any = any or f.key_track != P.none;
        for (t.eqs) |e| any = any or e.key_track != P.none;
    }
    if (!any) return;
    // adjacency: bit matrix of "i must come before j"
    const W = std.DynamicBitSetUnmanaged;
    const before = try a.alloc(W, n);
    for (before) |*b| b.* = try W.initEmpty(a, n);
    var owner: [graph.max_buses]?usize = @splat(null);
    for (tracks, 0..) |*t, i| if (t.bus) |bi| {
        owner[bi] = i;
    };
    for (tracks, 0..) |*t, i| {
        if (t.dest) |d| if (owner[d]) |j| before[i].set(j);
        for (t.sends) |sd| if (owner[sd.bus]) |j| before[i].set(j);
    }
    const reach = struct {
        // does `from` reach `to` through `before` edges?
        fn f(al: std.mem.Allocator, bf: []const W, from: usize, to: usize) !bool {
            var seen = try W.initEmpty(al, bf.len);
            var stack: std.ArrayList(usize) = .empty;
            try stack.append(al, from);
            seen.set(from);
            while (stack.pop()) |x| {
                if (x == to) return true;
                var it = bf[x].iterator(.{});
                while (it.next()) |y| if (!seen.isSet(y)) {
                    seen.set(y);
                    try stack.append(al, y);
                };
            }
            return false;
        }
    }.f;
    var tap_of = try a.alloc(?u16, n);
    @memset(tap_of, null);
    var n_taps: u16 = 0;
    for (tracks, 0..) |*t, ci| for (@constCast(t.fxs)) |*f| {
        if (f.key_track == P.none) continue;
        const ki = p.trackIndex(f.key_track) orelse {
            f.key_track = P.none;
            continue;
        };
        if (ki == ci or try reach(a, before, ci, ki)) {
            g.sc_dropped += 1;
            f.key_track = P.none;
            continue;
        }
        if (tap_of[ki] == null) {
            if (n_taps == max_taps) {
                g.sc_dropped += 1;
                f.key_track = P.none;
                continue;
            }
            tap_of[ki] = n_taps;
            n_taps += 1;
        }
        before[ki].set(ci);
        f.key = tap_of[ki];
    };
    // EQ v2: dynamic bands keyed by another track, same rules
    for (tracks, 0..) |*t, ci| for (@constCast(t.eqs)) |*f| {
        if (f.key_track == P.none) continue;
        const ki = p.trackIndex(f.key_track) orelse {
            f.key_track = P.none;
            continue;
        };
        if (ki == ci or try reach(a, before, ci, ki)) {
            g.sc_dropped += 1;
            f.key_track = P.none;
            continue;
        }
        if (tap_of[ki] == null) {
            if (n_taps == max_taps) {
                g.sc_dropped += 1;
                f.key_track = P.none;
                continue;
            }
            tap_of[ki] = n_taps;
            n_taps += 1;
        }
        before[ki].set(ci);
        f.key = tap_of[ki];
    };
    for (tracks, 0..) |*t, i| t.sc_tap = tap_of[i];
    g.n_taps = n_taps;
    // Kahn, picking the earliest track in the old order among the ready ones
    var indeg = try a.alloc(u32, n);
    @memset(indeg, 0);
    for (before) |b| {
        var it = b.iterator(.{});
        while (it.next()) |j| indeg[j] += 1;
    }
    var pos = try a.alloc(usize, n);
    for (g.order, 0..) |oi, k| pos[oi] = k;
    const out = try a.alloc(u16, g.order.len);
    var done = try W.initEmpty(a, n);
    for (out) |*o| {
        var best: ?usize = null;
        for (g.order) |oi| if (!done.isSet(oi) and indeg[oi] == 0) {
            if (best == null or pos[oi] < pos[best.?]) best = oi;
        };
        const b = best orelse return; // cannot happen (edges were kept acyclic); keep the old order
        o.* = @intCast(b);
        done.set(b);
        var it = before[b].iterator(.{});
        while (it.next()) |j| indeg[j] -= 1;
    }
    g.order = out;
}

/// Per-track chain latency with sidechain alignment. `in_lat` = the track's bus input latency,
/// `out_lat` = every earlier track's output latency (keys are earlier by construction).
/// Sets `t.pre` and each keyed device's `key_pdc`; returns the track's output latency.
pub fn chainLatency(t: *graph.Track, in_lat: u32, out_lat: []const u32, p: *const core.Project) u32 {
    // pass 1: how much the chain input must be delayed so no key arrives late
    var l = in_lat;
    var pre: u32 = 0;
    for (t.chain) |link| switch (link) {
        .plugin => |i| if (!t.plugins[i].bypass) {
            l += t.plugins[i].box.inst.latency();
        },
        .fx => |i| {
            const f = &t.fxs[i];
            if (f.key != null) if (p.trackIndex(f.key_track)) |ki| {
                pre = @max(pre, out_lat[ki] -| l);
            };
            l += f.latency;
        },
        .eq => |i| {
            // EQ v2: in linear phase the dynamic bands sit after the FIR, so the key is needed
            // `latency` later than the device's input
            const e = &t.eqs[i];
            if (e.key != null) if (p.trackIndex(e.key_track)) |ki| {
                pre = @max(pre, out_lat[ki] -| (l + eqKeyLag(e)));
            };
            l += e.latency;
        },
        else => {},
    };
    // pass 2: key delays
    t.pre = pre;
    l = in_lat + pre;
    for (t.chain) |link| switch (link) {
        .plugin => |i| if (!t.plugins[i].bypass) {
            l += t.plugins[i].box.inst.latency();
        },
        .fx => |i| {
            const f = &@constCast(t.fxs)[i];
            if (f.key != null) if (p.trackIndex(f.key_track)) |ki| {
                f.key_pdc = l - out_lat[ki];
            };
            l += f.latency;
        },
        .eq => |i| {
            const e = &@constCast(t.eqs)[i];
            if (e.key != null) if (p.trackIndex(e.key_track)) |ki| {
                e.key_pdc = l + eqKeyLag(e) - out_lat[ki];
            };
            l += e.latency;
        },
        else => {},
    };
    return l;
}

fn eqKeyLag(e: *const graph.Eq) u32 {
    return if (e.set.cfg.phase == .linear) e.latency else 0;
}
