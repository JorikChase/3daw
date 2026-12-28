//! M3 automation + modulation (D51, D52) for the engine.
//!
//!   value(x) = clamp( automation(x) + Σ route.depth · modulator(x) , 0, 1 )      (normalised)
//!
//! - automation(x): the lane's points (ticks → engine samples), segment shape = `dsp.shaper.bendCurve`
//!   with the bend of the point that ends the segment (same maths as shapes). Before the first /
//!   after the last point: that point's value. No lane (or lane off/empty): the parameter's current
//!   project value. Gain/pan evaluate it per sample (exact at every point, so steps are
//!   sample-accurate); EQ bands and shaper fields take the value at each 32-sample grid start.
//! - modulators are sampled on a 32-sample grid of absolute song samples (block-size independent)
//!   and linearly interpolated between grid points:
//!     LFO       `dsp.shaper.evalShape(shape, x / cycle)` (tempo-synced or free; phase applied),
//!     random    S&H: one value per cycle from a hash of (modulator id, cycle index), smoothed by
//!               a one-pole over `smooth_ms` stepped on the grid (same on every render),
//!     envelope  the source track's post-fader RMS of the previous processed segment, smoothed
//!               (one block of latency: realtime and offline differ by block size, documented),
//!     macro     the knob value.
//!   route: bipolar → (2m − 1)·depth, unipolar → m·depth.
//! Normalised ↔ real mapping per built-in parameter is `toReal` (`fromReal` inverts it); the UI
//! and MCP use the same functions.
const std = @import("std");
const fastm = @import("dsp").fastm;
const core = @import("core");
const dsp = @import("dsp");

const P = core.project;

pub const grid = 32;

// ---------------------------------------------------------------- normalised ↔ real

pub const Field = enum { gain_db, pan, width, eq_on, eq_freq, eq_gain, eq_q, shaper_depth, shaper_phase, plugin, shaper_param };

/// Track gain: v = 0 → silence (−150 dB), else −60 + 66·v dB (0 dB at v = 10/11, +6 dB at 1).
pub fn toReal(f: Field, v_in: f32) f32 {
    const v = std.math.clamp(v_in, 0, 1);
    return switch (f) {
        .gain_db => if (v <= 0) -150 else -60 + 66 * v,
        .pan => -1 + 2 * v,
        .width => 2 * v, // D155: 0 (mono) .. 1 (100 %) .. 2 (200 %)
        .eq_on => if (v >= 0.5) 1 else 0,
        .eq_freq => 10 * fastm.pow(f32, 3000, v),
        .eq_gain => -30 + 60 * v,
        .eq_q => 0.1 * fastm.pow(f32, 400, v),
        .shaper_depth => v,
        .shaper_phase => @min(v, 0.9999),
        .plugin => v,
        .shaper_param => v, // D62: real value via the module's spec (`Kind.shaper.spec`)
    };
}

pub fn fromReal(f: Field, x: f32) f32 {
    const v: f32 = switch (f) {
        .gain_db => if (x <= -60) 0 else (x + 60) / 66,
        .pan => (x + 1) / 2,
        .width => x / 2,
        .eq_on => if (x >= 0.5) 1 else 0,
        .eq_freq => @log(@max(x, 10) / 10) / @log(@as(f32, 3000)),
        .eq_gain => (x + 30) / 60,
        .eq_q => @log(@max(x, 0.1) / 0.1) / @log(@as(f32, 400)),
        .shaper_depth, .shaper_phase, .plugin, .shaper_param => x,
    };
    return std.math.clamp(v, 0, 1);
}

pub fn eqField(param: u32) Field {
    return switch (param % 8) {
        P.params.eq_on => .eq_on,
        P.params.eq_freq => .eq_freq,
        P.params.eq_gain => .eq_gain,
        else => .eq_q,
    };
}

// ---------------------------------------------------------------- compiled data

pub const Point = struct {
    x: i64,
    v: f32,
    bend: f32,
    shape: core.project.auto_takes.AutoShape = .curve,
    /// Perf pass: e^(6·bend) − 1 of the segment ending here, set by `compilePoints` (0 = compute).
    den: f64 = 0,
};

pub const RouteC = struct { mod: u16, depth: f32, bipolar: bool };

pub const Kind = union(enum) {
    track_gain,
    track_pan,
    /// D155: the track's stereo width (at the fader, with pan).
    track_width,
    /// `eq` index into Track.eqs, band 0..7, field.
    eq: struct { eq: u8, band: u8, field: Field },
    /// `idx` into Track.shapers (device first modules and D62 hosted modules); `p`/`spec` for
    /// `field == .shaper_param` (module param p, normalised ↔ real through `spec`).
    shaper: struct { idx: u16, field: Field, p: u8 = 0, spec: core.fx.Spec = .{ .name = "", .min = 0, .max = 1, .def = 0 } },
    plugin: struct { idx: u16, id: u32 },
    /// D130: plug-in `idx` (into Track.plugins) switched on/off (`params.device_on`, ≥ 0.5 = on).
    plugin_on: u16,
    /// M5 FX: index into Track.fxs, param index, its spec (normalised → real).
    fx: struct { idx: u16, param: u16, spec: core.fx.Spec },
    /// MIDI depth: MIDI CC n of the track, sent to its instrument (piano-roll CC lanes).
    midi_cc: u7,
    /// Native drum rack: index into Track.fxs, pad index into its compiled pads, pad param.
    pad: struct { idx: u16, pad: u16, param: u8, spec: core.fx.Spec },
};

pub const Target = struct {
    addr: P.ParamAddr,
    kind: Kind,
    /// Value without automation (the project's current value), normalised.
    base: f32,
    /// Lane points (sorted, engine samples); empty = no automation.
    points: []const Point = &.{},
    routes: []const RouteC = &.{},
    /// D192: placed blocks on top of the points (null: none).
    placed: ?*const dsp.shaper.placed.Lane = null,
    /// Fade at a block's edges, samples.
    edge: i64 = 1,

    /// The lane says something at `x` (a plug-in without breakpoints is left alone between blocks).
    pub fn says(t: *const Target, x: i64) bool {
        if (t.points.len > 0) return true;
        return if (t.placed) |l| l.covers(x) else false;
    }

    /// automation(x) or base, blocks included.
    pub fn auto(t: *const Target, x: i64) f32 {
        const u = t.line(x);
        return if (t.placed) |l| dsp.shaper.placed.over(l, x, u, t.edge) else u;
    }

    pub fn autoHint(t: *const Target, x: i64, hint: *u32) f32 {
        const u = t.lineHint(x, hint);
        return if (t.placed) |l| dsp.shaper.placed.over(l, x, u, t.edge) else u;
    }

    /// The breakpoints at x, or base.
    fn line(t: *const Target, x: i64) f32 {
        const pts = t.points;
        if (pts.len == 0) return t.base;
        if (x <= pts[0].x) return pts[0].v;
        if (x >= pts[pts.len - 1].x) return pts[pts.len - 1].v;
        const lo = search(pts, x);
        return segValue(pts[lo], pts[lo + 1], x);
    }

    /// `line` with a cursor (perf pass): `hint` is the segment found last time for this target;
    /// playback moves forward, so the segment is usually the same or a few points on. Finds the
    /// same (unique) segment as the binary search, so the value is bit-identical.
    fn lineHint(t: *const Target, x: i64, hint: *u32) f32 {
        const pts = t.points;
        if (pts.len == 0) return t.base;
        if (x <= pts[0].x) return pts[0].v;
        if (x >= pts[pts.len - 1].x) return pts[pts.len - 1].v;
        var lo: usize = hint.*;
        if (lo + 1 >= pts.len or pts[lo].x > x) {
            lo = search(pts, x);
        } else {
            var k: u32 = 0;
            while (pts[lo + 1].x <= x) : (k += 1) {
                if (k == 8) {
                    lo = search(pts, x);
                    break;
                }
                lo += 1;
            }
        }
        hint.* = @intCast(lo);
        return segValue(pts[lo], pts[lo + 1], x);
    }
};

/// The segment [i, i+1] with pts[i].x ≤ x < pts[i+1].x (pts[0].x < x < pts[last].x).
fn search(pts: []const Point, x: i64) usize {
    var lo: usize = 0;
    var hi: usize = pts.len - 1;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (pts[mid].x <= x) lo = mid else hi = mid;
    }
    return lo;
}

test "autoHint == auto for any access pattern" {
    var pts: [64]Point = undefined;
    var x: i64 = 0;
    var seed: u32 = 7;
    for (&pts, 0..) |*p, i| {
        seed = seed *% 1664525 +% 1013904223;
        x += @intCast(seed % 50); // includes equal x (steps)
        p.* = .{ .x = x, .v = @floatFromInt(i % 7), .bend = 0.3 };
    }
    const t: Target = .{ .addr = .{ .owner = 1, .param = 0 }, .kind = .track_gain, .base = 0, .points = &pts };
    var hint: u32 = 0;
    var q: i64 = -10;
    while (q < x + 10) : (q += 1) try std.testing.expectEqual(t.auto(q), t.autoHint(q, &hint));
    // jumps backwards and far forwards (locate, loop wrap)
    for ([_]i64{ 500, 3, 1200, 0, 1199, 40, x - 1 }) |j| try std.testing.expectEqual(t.auto(j), t.autoHint(j, &hint));
}

pub inline fn segValue(a: Point, b: Point, x: i64) f32 {
    const w = b.x - a.x;
    if (w <= 0) return b.v;
    const u: f64 = @as(f64, @floatFromInt(x - a.x)) / @as(f64, @floatFromInt(w));
    if (b.shape == .curve) {
        // = dsp.shaper.bendCurve(u, b.bend), with its per-segment denominator precomputed
        const bend: f64 = b.bend;
        const c = if (@abs(bend) < 1e-6) u else if (b.den != 0) (@exp(bend * 6.0 * u) - 1.0) / b.den else dsp.shaper.bendCurve(u, bend);
        return @floatCast(@as(f64, a.v) + (@as(f64, b.v) - a.v) * c);
    }
    return core.project.auto_takes.segment(a.v, b.v, @floatCast(u), b.bend, b.shape); // D31 S / step / hold
}

pub const ModC = struct {
    id: core.Id,
    kind: P.ModulatorKind,
    shape: P.Shape,
    value: f32,
    smooth_ms: f32,
    /// Renderer slot of the envelope follower's source track.
    src_slot: ?u16,
};

/// Sort points by tick (stable: equal ticks keep insertion order → a step) and convert.
pub fn compilePoints(a: std.mem.Allocator, pts: []const P.AutoPoint, lane: core.Id, bpm: f64, sr: f64) ![]Point {
    var out: std.ArrayList(P.AutoPoint) = .empty;
    for (pts) |p| if (p.lane == lane) try out.append(a, p);
    std.mem.sort(P.AutoPoint, out.items, {}, struct {
        fn lt(_: void, x: P.AutoPoint, y: P.AutoPoint) bool {
            return x.tick < y.tick;
        }
    }.lt);
    const res = try a.alloc(Point, out.items.len);
    for (out.items, res) |p, *r| {
        const bend = std.math.clamp(p.bend, -1, 1);
        r.* = .{ .x = @intFromFloat(@round(core.time.tickToSample(p.tick, bpm, sr))), .v = std.math.clamp(p.value, 0, 1), .bend = bend, .shape = p.shape, .den = @exp(@as(f64, bend) * 6.0) - 1.0 };
    }
    return res;
}

// ---------------------------------------------------------------- modulator state (audio thread)

pub const ModState = struct {
    id: core.Id = 0,
    /// Grid index of `val` (minInt = none yet).
    g: i64 = std.math.minInt(i64),
    val: f32 = 0,
    smooth: f32 = 0,
    /// The grid point before `g` (asked again when a block ends mid-cell).
    prev_val: f32 = 0,
};

pub const max_mods = 128;

/// SplitMix64 → [0, 1).
pub fn hash01(id: core.Id, k: i64) f32 {
    var z: u64 = id *% 0x9E3779B97F4A7C15 +% @as(u64, @bitCast(k));
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    z ^= z >> 31;
    return @as(f32, @floatFromInt(z >> 40)) / @as(f32, 1 << 24);
}

pub const Mods = struct {
    states: [max_mods]ModState = @splat(.{}),

    fn state(m: *Mods, id: core.Id) *ModState {
        for (&m.states) |*s| if (s.id == id) return s;
        for (&m.states) |*s| if (s.id == 0) {
            s.* = .{ .id = id };
            return s;
        };
        return &m.states[0]; // more than max_mods modulators: share (graceful)
    }

    /// Forget modulators not in `mods` (RT-safe).
    pub fn retain(m: *Mods, mods: []const ModC) void {
        for (&m.states) |*s| {
            if (s.id == 0) continue;
            var keep = false;
            for (mods) |c| keep = keep or c.id == s.id;
            if (!keep) s.* = .{};
        }
    }

    /// Modulator value (0..1) at grid point `g` (sample g·32). Stateful kinds advance one grid
    /// step at a time; a jump (seek, loop) restarts them from the new position.
    pub fn at(m: *Mods, c: *const ModC, g: i64, bpm: f64, sr: f64, bpb: u8, env: []const f32) f32 {
        const x: f64 = @floatFromInt(g * grid);
        switch (c.kind) {
            .macro => return std.math.clamp(c.value, 0, 1),
            .lfo => {
                const cyc = dsp.shaper.cycleLengthSig(&c.shape, bpm, sr, bpb);
                return dsp.shaper.evalShape(&c.shape, if (cyc > 0) x / cyc else 0);
            },
            .random, .envelope_follower => {
                const s = m.state(c.id);
                if (s.g == g) return s.val;
                if (s.g != std.math.minInt(i64) and g == s.g - 1) return s.prev_val;
                const a: f32 = if (c.smooth_ms <= 0) 1 else @floatCast(1 - @exp(-@as(f64, grid) / (c.smooth_ms * sr / 1000)));
                const target: f32 = switch (c.kind) {
                    .random => blk: {
                        const cyc = dsp.shaper.cycleLengthSig(&c.shape, bpm, sr, bpb);
                        const k: i64 = if (cyc > 0) @intFromFloat(@floor(x / cyc)) else 0;
                        break :blk hash01(c.id, k);
                    },
                    else => if (c.src_slot) |ss| std.math.clamp(env[ss], 0, 1) else 0,
                };
                if (s.g == std.math.minInt(i64) or g != s.g + 1) {
                    s.smooth = target; // start/jump: no glide from an unrelated position
                } else {
                    s.smooth += (target - s.smooth) * a;
                }
                s.prev_val = s.val;
                s.g = g;
                s.val = s.smooth;
                return s.val;
            },
        }
    }
};

/// Sum of a target's routes at grid point g.
pub fn modSum(m: *Mods, t: *const Target, mods: []const ModC, g: i64, bpm: f64, sr: f64, bpb: u8, env: []const f32) f32 {
    var sum: f32 = 0;
    for (t.routes) |r| {
        const v = m.at(&mods[r.mod], g, bpm, sr, bpb, env);
        sum += if (r.bipolar) (2 * v - 1) * r.depth else v * r.depth;
    }
    return sum;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "normalised mapping round trips and anchors" {
    try testing.expectEqual(@as(f32, -150), toReal(.gain_db, 0));
    try testing.expectApproxEqAbs(@as(f32, 0), toReal(.gain_db, 10.0 / 11.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 6), toReal(.gain_db, 1), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 30_000), toReal(.eq_freq, 1), 0.5);
    try testing.expectApproxEqAbs(@as(f32, 40), toReal(.eq_q, 1), 1e-3);
    for ([_]Field{ .gain_db, .pan, .width, .eq_freq, .eq_gain, .eq_q, .shaper_depth }) |f| {
        var v: f32 = 0.05;
        while (v < 1) : (v += 0.1) try testing.expectApproxEqAbs(v, fromReal(f, toReal(f, v)), 1e-4);
    }
}

test "automation segments: bend curve, steps, ends" {
    const pts = [_]Point{ .{ .x = 0, .v = 0, .bend = 0 }, .{ .x = 100, .v = 1, .bend = 0 }, .{ .x = 100, .v = 0.2, .bend = 0 }, .{ .x = 200, .v = 0.6, .bend = 0.5 } };
    const t: Target = .{ .addr = .{ .owner = 1, .param = 0 }, .kind = .track_gain, .base = 0.5, .points = &pts };
    try testing.expectEqual(@as(f32, 0.5), t.auto(50));
    try testing.expectEqual(@as(f32, 0.2), t.auto(100)); // step lands exactly on the point sample
    try testing.expectApproxEqAbs(@as(f32, 0.2 + 0.4 * @as(f32, @floatCast(dsp.shaper.bendCurve(0.5, 0.5)))), t.auto(150), 1e-6);
    try testing.expectEqual(@as(f32, 0.6), t.auto(10_000));
    try testing.expectEqual(@as(f32, 0), t.auto(-5));
}

test "random modulator: seeded per id, same values whatever the call pattern" {
    var m1: Mods = .{};
    var m2: Mods = .{};
    const c: ModC = .{ .id = 42, .kind = .random, .shape = .{ .rate = .sixteenth }, .value = 0, .smooth_ms = 3, .src_slot = null };
    var a: [400]f32 = undefined;
    for (&a, 0..) |*v, g| v.* = m1.at(&c, @intCast(g), 120, 48_000, 4, &.{});
    // second pattern: each grid point asked twice (start/end of chunks)
    for (0..400) |g| {
        _ = m2.at(&c, @intCast(g), 120, 48_000, 4, &.{});
        try testing.expectEqual(a[g], m2.at(&c, @intCast(g), 120, 48_000, 4, &.{}));
    }
    try testing.expect(a[0] != a[399]);
}

// ---------------------------------------------------------------- UI-thread evaluation (display)

/// Modulator value at song sample `x` for display (no smoothing; envelope followers read 0 here,
/// the audio thread has the real signal). Same LFO / S&H / macro maths as the engine.
pub fn modulatorAt(m: *const P.Modulator, x: i64, bpm: f64, sr: f64, bpb: u8) f32 {
    if (!m.on) return 0;
    const xf: f64 = @floatFromInt(x);
    return switch (m.kind) {
        .macro => std.math.clamp(m.value, 0, 1),
        .lfo => blk: {
            const cyc = dsp.shaper.cycleLengthSig(&m.shape, bpm, sr, bpb);
            break :blk dsp.shaper.evalShape(&m.shape, if (cyc > 0) xf / cyc else 0);
        },
        .random => blk: {
            const cyc = dsp.shaper.cycleLengthSig(&m.shape, bpm, sr, bpb);
            break :blk hash01(m.id, if (cyc > 0) @intFromFloat(@floor(xf / cyc)) else 0);
        },
        .envelope_follower => 0,
    };
}

pub const Live = struct { base: f32, value: f32 };

/// Base (automation or project value) and modulated value of `addr` at song sample `x`, from the
/// project (UI thread). `base_now` = the param's current normalised project value.
pub fn liveValue(p: *const P.Project, addr: P.ParamAddr, base_now: f32, x: i64, sr: f64) Live {
    var base = base_now;
    for (p.tracks.items) |t| for (t.auto_lanes.items) |l| {
        if (!l.on or !l.addr.eql(addr)) continue;
        // sorted copy-free evaluation: find the segment around x
        var prev: ?P.AutoPoint = null;
        var next: ?P.AutoPoint = null;
        const xt = core.time.sampleToTick(@floatFromInt(x), p.tempo_bpm, sr);
        for (t.auto_points.items) |pt| {
            if (pt.lane != l.id) continue;
            if (pt.tick <= xt and (prev == null or pt.tick >= prev.?.tick)) prev = pt;
            if (pt.tick > xt and (next == null or pt.tick < next.?.tick)) next = pt;
        }
        if (prev) |a| {
            base = if (next) |b| segValue(.{ .x = a.tick, .v = a.value, .bend = a.bend }, .{ .x = b.tick, .v = b.value, .bend = b.bend, .shape = b.shape }, xt) else a.value;
        } else if (next) |b| base = b.value;
    };
    var sum: f32 = 0;
    for (p.tracks.items) |t| for (t.routes.items) |r| {
        if (!r.addr.eql(addr)) continue;
        const loc = p.findModulator(r.modulator) orelse continue;
        const m = &p.tracks.items[loc.track].modulators.items[loc.index];
        const v = modulatorAt(m, x, p.tempo_bpm, sr, p.beats_per_bar);
        sum += if (r.bipolar) (2 * v - 1) * r.depth else v * r.depth;
    };
    return .{ .base = base, .value = std.math.clamp(base + sum, 0, 1) };
}
