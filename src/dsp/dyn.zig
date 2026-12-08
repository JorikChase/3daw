//! M5 dynamics (D16, R7 §7.3): a feed-forward compressor / upward expander and a brickwall
//! lookahead limiter. Buffers are allocated in `init`; `process` never allocates.
//!
//! Compressor (Giannoulis, Massberg & Reiss, "Digital Dynamic Range Compressor Design", JAES 2012):
//!   level   peak  x_dB = 20·log10(max |key_c|)            (stereo-linked)
//!           rms   x_dB = 10·log10(ms), ms = one-pole (10 ms) of mean(key_c²)
//!   static  gc = gainComputer(x_dB, T, R, W)              (soft knee, quadratic in the knee)
//!   smooth  gs ← α·gs + (1−α)·gc, α = attack while |gc| > |gs| (moving away from 0 dB), else
//!           release; α = exp(−1 / (τ·fs)), so a step reaches 63.2 % of its final gain at τ.
//!   output  y = x(n − L) · (1 + mix·(10^((gs + makeup)/20) − 1))
//! Ratios below 1 make the curve steeper above the threshold: upward expansion (A7), capped at
//! +`max_up_db`. A ratio ≥ `ratio_inf` is ∞:1. L = lookahead (reported as latency).
//!
//! Limiter: input gain → a 4×-interpolated ("true-peak-ish") peak detector → required gain
//! g = min(1, ceiling / peak) → sliding minimum over L + 1 samples → release one-pole (instant
//! attack) → moving average over L + 1 samples. The audio is delayed by L + `tp_delay`, so at any
//! output sample every gain in the averaging window is ≤ the gain the peak being output needs:
//! the sample peak can never pass the ceiling and the gain has no step.
const std = @import("std");
const fastm = @import("fastm.zig");

pub const ratio_inf: f32 = 100;
pub const max_up_db: f32 = 24;
pub const max_lookahead_ms: f32 = 20;
const rms_ms: f64 = 10;
const smooth_ms: f64 = 5;

inline fn toDb(x: f64) f64 {
    return 20 * std.math.log10(@max(x, 1e-10));
}
inline fn fromDb(db: f64) f64 {
    return fastm.pow(f64, 10, db / 20);
}
fn coef(ms: f64, fs: f64) f64 {
    if (ms <= 0) return 0;
    return @exp(-1.0 / (ms * 0.001 * fs));
}

/// Gain (dB) the static curve applies at input level `x` (dB): threshold `t`, ratio `r`, knee `w`.
pub fn gainComputer(x: f64, t: f64, r: f64, w: f64) f64 {
    const slope: f64 = if (r >= ratio_inf) 0 else 1 / @max(r, 0.01);
    const d = x - t;
    const y = if (2 * d < -w)
        x
    else if (w > 0 and 2 * @abs(d) <= w)
        x + (slope - 1) * (d + w / 2) * (d + w / 2) / (2 * w)
    else
        t + d * slope;
    return @min(y - x, max_up_db);
}

pub const Detector = enum(u8) { peak, rms };

pub const CompParams = struct {
    threshold_db: f32 = -18,
    ratio: f32 = 4,
    knee_db: f32 = 6,
    attack_ms: f32 = 10,
    release_ms: f32 = 120,
    detector: Detector = .peak,
    lookahead_ms: f32 = 0,
    makeup_db: f32 = 0,
    mix: f32 = 1,
};

/// Stereo-linked compressor state (one per device or per multiband band).
pub const Comp = struct {
    fs: f64,
    ms: f64 = 0,
    gs: f64 = 0,
    a_att: f64 = 0,
    a_rel: f64 = 0,
    a_rms: f64 = 0,
    a_sm: f64 = 0,
    last_att: f32 = -1,
    last_rel: f32 = -1,
    /// smoothed makeup (dB) and mix
    mk: f64 = 0,
    mx: f64 = 1,
    primed: bool = false,
    /// lookahead line (power of two), shared by both channels
    ring: [2][]f32 = .{ &.{}, &.{} },
    wp: usize = 0,
    /// Deepest gain of the last `process` call (dB, ≤ 0 compressing, > 0 expanding).
    gr_db: f32 = 0,

    pub fn init(gpa: std.mem.Allocator, fs: f64, with_lookahead: bool) !Comp {
        var c: Comp = .{ .fs = fs };
        c.a_rms = coef(rms_ms, fs);
        c.a_sm = coef(smooth_ms, fs);
        if (with_lookahead) {
            const n = std.math.ceilPowerOfTwoAssert(usize, @as(usize, @intFromFloat(@ceil(max_lookahead_ms * 0.001 * fs))) + 2);
            c.ring[0] = try gpa.alloc(f32, n);
            errdefer gpa.free(c.ring[0]);
            c.ring[1] = try gpa.alloc(f32, n);
            @memset(c.ring[0], 0);
            @memset(c.ring[1], 0);
        }
        return c;
    }

    /// No lookahead line: nothing to allocate or free.
    pub fn initNoLookahead(fs: f64) Comp {
        return .{ .fs = fs, .a_rms = coef(rms_ms, fs), .a_sm = coef(smooth_ms, fs) };
    }

    pub fn deinit(c: *Comp, gpa: std.mem.Allocator) void {
        if (c.ring[0].len > 0) {
            gpa.free(c.ring[0]);
            gpa.free(c.ring[1]);
        }
        c.* = undefined;
    }

    pub fn lookaheadSamples(c: *const Comp, p: *const CompParams) usize {
        if (c.ring[0].len == 0) return 0;
        const l: usize = @intFromFloat(@round(std.math.clamp(p.lookahead_ms, 0, max_lookahead_ms) * 0.001 * c.fs));
        return @min(l, c.ring[0].len - 1);
    }

    pub fn update(c: *Comp, p: *const CompParams) void {
        if (p.attack_ms != c.last_att) {
            c.a_att = coef(p.attack_ms, c.fs);
            c.last_att = p.attack_ms;
        }
        if (p.release_ms != c.last_rel) {
            c.a_rel = coef(p.release_ms, c.fs);
            c.last_rel = p.release_ms;
        }
        if (!c.primed) {
            c.mk = p.makeup_db;
            c.mx = p.mix;
            c.primed = true;
        }
    }

    /// Gain (dB, smoothed, without makeup) for one key frame. Advances the detector.
    pub inline fn detect(c: *Comp, p: *const CompParams, kl: f32, kr: f32) f64 {
        const lvl = switch (p.detector) {
            .peak => toDb(@max(@abs(kl), @abs(kr))),
            .rms => blk: {
                const e: f64 = 0.5 * (@as(f64, kl) * kl + @as(f64, kr) * kr);
                c.ms = c.a_rms * c.ms + (1 - c.a_rms) * e;
                break :blk 10 * std.math.log10(@max(c.ms, 1e-20));
            },
        };
        const gc = gainComputer(lvl, p.threshold_db, p.ratio, p.knee_db);
        const a = if (@abs(gc) > @abs(c.gs)) c.a_att else c.a_rel;
        c.gs = a * c.gs + (1 - a) * gc;
        return c.gs;
    }

    /// Process in place. `key` = external sidechain (same length) or null (own input).
    pub fn process(c: *Comp, p: *const CompParams, l: []f32, r: []f32, key: ?[2][]const f32) void {
        c.update(p);
        const la = c.lookaheadSamples(p);
        const mask = if (c.ring[0].len > 0) c.ring[0].len - 1 else 0;
        var deepest: f64 = 0;
        for (l, r, 0..) |*x, *y, i| {
            const kl = if (key) |k| k[0][i] else x.*;
            const kr = if (key) |k| k[1][i] else y.*;
            const g = c.detect(p, kl, kr);
            if (@abs(g) > @abs(deepest)) deepest = g;
            c.mk = c.a_sm * c.mk + (1 - c.a_sm) * p.makeup_db;
            c.mx = c.a_sm * c.mx + (1 - c.a_sm) * p.mix;
            var dl = x.*;
            var dr = y.*;
            if (mask != 0) {
                c.ring[0][c.wp] = dl;
                c.ring[1][c.wp] = dr;
                const rp = (c.wp + c.ring[0].len - la) & mask;
                dl = c.ring[0][rp];
                dr = c.ring[1][rp];
                c.wp = (c.wp + 1) & mask;
            }
            const f = 1 + c.mx * (fromDb(g + c.mk) - 1);
            x.* = @floatCast(dl * f);
            y.* = @floatCast(dr * f);
        }
        c.gr_db = @floatCast(deepest);
    }
};

// ---------------------------------------------------------------- 4× interpolation (true peak)

/// Half-length of the 4× interpolator in base samples (its delay).
/// 6 → a 48-tap 4× interpolator, the length of the BS.1770-4 true-peak meter.
pub const tp_delay = 6;
/// Polyphase coefficients h[p][j]: output at base time (n − tp_delay) + p/4 = Σ_j h[p][j]·x[n − j],
/// h = Hann-windowed sinc over ±tp_delay base samples (phase 0 is the sample itself).
const tp_coef: [4][2 * tp_delay]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var h: [4][2 * tp_delay]f32 = undefined;
    for (0..4) |p| for (0..2 * tp_delay) |j| {
        const t = @as(f64, @floatFromInt(j)) - tp_delay + @as(f64, @floatFromInt(p)) / 4.0;
        const sinc = if (t == 0) 1.0 else @sin(std.math.pi * t) / (std.math.pi * t);
        h[p][j] = @floatCast(sinc * (0.5 + 0.5 * @cos(std.math.pi * t / tp_delay)));
    };
    break :blk h;
};

/// Streaming 4× true-peak-ish detector for one channel (8-sample history).
pub const TruePeak = struct {
    hist: [2 * tp_delay]f32 = @splat(0),
    pos: usize = 0,

    /// Push one sample; returns the peak over base time n − tp_delay (+0, ¼, ½, ¾).
    pub inline fn push(t: *TruePeak, x: f32) f32 {
        t.pos = (t.pos + 2 * tp_delay - 1) % (2 * tp_delay);
        t.hist[t.pos] = x;
        var m = @abs(t.at(tp_delay));
        inline for (1..4) |p| {
            var s: f32 = 0;
            inline for (0..2 * tp_delay) |j| s += tp_coef[p][j] * t.at(j);
            m = @max(m, @abs(s));
        }
        return m;
    }
    inline fn at(t: *const TruePeak, j: usize) f32 {
        return t.hist[(t.pos + j) % (2 * tp_delay)];
    }
};

// ---------------------------------------------------------------- limiter

pub const LimParams = struct {
    input_db: f32 = 0,
    ceiling_db: f32 = -1,
    release_ms: f32 = 80,
    lookahead_ms: f32 = 1.5,
};

pub const max_limiter_lookahead_ms: f32 = 10;

pub const Limiter = struct {
    fs: f64,
    len: usize = 0, // L + 1, the window
    /// audio delay line (L + tp_delay), required-gain window (monotonic deque), boxcar ring
    dl: [2][]f32,
    dpos: usize = 0,
    dq_v: []f32,
    dq_i: []u64,
    dq_h: usize = 0,
    dq_n: usize = 0,
    box: []f64,
    bpos: usize = 0,
    sum: f64 = 0,
    env: f64 = 1,
    n: u64 = 0,
    tp: [2]TruePeak = .{ .{}, .{} },
    a_rel: f64 = 0,
    last_rel: f32 = -1,
    in_g: f64 = 1,
    a_sm: f64,
    primed: bool = false,
    gr_db: f32 = 0,

    pub fn init(gpa: std.mem.Allocator, fs: f64) !Limiter {
        const maxl: usize = @as(usize, @intFromFloat(@ceil(max_limiter_lookahead_ms * 0.001 * fs))) + 1;
        const dn = std.math.ceilPowerOfTwoAssert(usize, maxl + tp_delay + 2);
        const l0 = try gpa.alloc(f32, dn);
        errdefer gpa.free(l0);
        const l1 = try gpa.alloc(f32, dn);
        errdefer gpa.free(l1);
        const v = try gpa.alloc(f32, maxl + 1);
        errdefer gpa.free(v);
        const ix = try gpa.alloc(u64, maxl + 1);
        errdefer gpa.free(ix);
        const b = try gpa.alloc(f64, maxl + 1);
        @memset(l0, 0);
        @memset(l1, 0);
        @memset(v, 0);
        @memset(ix, 0);
        @memset(b, 1);
        return .{ .fs = fs, .dl = .{ l0, l1 }, .dq_v = v, .dq_i = ix, .box = b, .a_sm = coef(smooth_ms, fs) };
    }

    pub fn deinit(m: *Limiter, gpa: std.mem.Allocator) void {
        gpa.free(m.dl[0]);
        gpa.free(m.dl[1]);
        gpa.free(m.dq_v);
        gpa.free(m.dq_i);
        gpa.free(m.box);
        m.* = undefined;
    }

    pub fn lookaheadSamples(fs: f64, p: *const LimParams) usize {
        const l: usize = @intFromFloat(@round(std.math.clamp(p.lookahead_ms, 0, max_limiter_lookahead_ms) * 0.001 * fs));
        return l;
    }

    pub fn latency(fs: f64, p: *const LimParams) usize {
        return lookaheadSamples(fs, p) + tp_delay;
    }

    fn reset(m: *Limiter, len: usize) void {
        m.len = len;
        m.dq_h = 0;
        m.dq_n = 0;
        @memset(m.box, 1);
        m.bpos = 0;
        m.sum = @floatFromInt(len);
        m.env = 1;
    }

    pub fn process(m: *Limiter, p: *const LimParams, l: []f32, r: []f32) void {
        const len = @min(lookaheadSamples(m.fs, p), m.box.len - 1) + 1;
        if (len != m.len) m.reset(len);
        if (p.release_ms != m.last_rel) {
            m.a_rel = coef(p.release_ms, m.fs);
            m.last_rel = p.release_ms;
        }
        if (!m.primed) {
            m.in_g = fromDb(p.input_db);
            m.primed = true;
        }
        const ceil: f64 = fromDb(p.ceiling_db) * (1 - 1e-6);
        const in_t = fromDb(p.input_db);
        const dmask = m.dl[0].len - 1;
        const delay = len - 1 + tp_delay;
        const cap = m.dq_v.len;
        var deepest: f64 = 1;
        for (l, r) |*x, *y| {
            m.in_g = m.a_sm * m.in_g + (1 - m.a_sm) * in_t;
            const xl: f32 = @floatCast(x.* * m.in_g);
            const xr: f32 = @floatCast(y.* * m.in_g);
            const pk = @max(m.tp[0].push(xl), m.tp[1].push(xr));
            const need: f32 = if (pk > ceil) @floatCast(ceil / pk) else 1;
            // sliding minimum over the last `len` required gains
            while (m.dq_n > 0 and m.dq_v[(m.dq_h + m.dq_n - 1) % cap] >= need) m.dq_n -= 1;
            m.dq_v[(m.dq_h + m.dq_n) % cap] = need;
            m.dq_i[(m.dq_h + m.dq_n) % cap] = m.n;
            m.dq_n += 1;
            while (m.dq_i[m.dq_h] + len <= m.n) {
                m.dq_h = (m.dq_h + 1) % cap;
                m.dq_n -= 1;
            }
            const held: f64 = m.dq_v[m.dq_h];
            m.env = if (held < m.env) held else held + (m.env - held) * m.a_rel;
            m.sum += m.env - m.box[m.bpos];
            m.box[m.bpos] = m.env;
            m.bpos = if (m.bpos + 1 == len) 0 else m.bpos + 1;
            const g = m.sum / @as(f64, @floatFromInt(len));
            deepest = @min(deepest, g);
            m.dl[0][m.dpos] = xl;
            m.dl[1][m.dpos] = xr;
            const rp = (m.dpos + m.dl[0].len - delay) & dmask;
            x.* = @floatCast(m.dl[0][rp] * g);
            y.* = @floatCast(m.dl[1][rp] * g);
            m.dpos = (m.dpos + 1) & dmask;
            m.n += 1;
        }
        m.gr_db = @floatCast(toDb(deepest));
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "gain computer: static curve, knee, infinity and upward expansion" {
    // hard knee 4:1, T = −20: 10 dB over → 2.5 dB over → −7.5 dB of gain
    try testing.expectApproxEqAbs(@as(f64, -7.5), gainComputer(-10, -20, 4, 0), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), gainComputer(-30, -20, 4, 0), 1e-9);
    // ∞:1 clamps to the threshold
    try testing.expectApproxEqAbs(@as(f64, -10), gainComputer(-10, -20, ratio_inf, 0), 1e-9);
    // soft knee: at the threshold the gain is (1/R − 1)·(W/2)²/(2W) = −0.75·W/8
    try testing.expectApproxEqAbs(@as(f64, -0.75 * 12.0 / 8.0), gainComputer(-20, -20, 4, 12), 1e-9);
    // knee is continuous at both edges
    try testing.expectApproxEqAbs(gainComputer(-26, -20, 4, 12), gainComputer(-26.000001, -20, 4, 12), 1e-5);
    try testing.expectApproxEqAbs(gainComputer(-14, -20, 4, 12), gainComputer(-13.999999, -20, 4, 12), 1e-5);
    // ratio 0.5 above threshold: 10 dB over → 20 dB over → +10 dB gain (A7)
    try testing.expectApproxEqAbs(@as(f64, 10), gainComputer(-10, -20, 0.5, 0), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, max_up_db), gainComputer(0, -40, 0.25, 0), 1e-9);
}

test "compressor: static gain matches the curve, attack time constant is exact" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    var c = try Comp.init(gpa, fs, false);
    defer c.deinit(gpa);
    const p: CompParams = .{ .threshold_db = -20, .ratio = ratio_inf, .knee_db = 0, .attack_ms = 10, .release_ms = 100 };
    // step from silence to a 0 dBFS constant: gc = −20 dB; gs(n) = −20·(1 − αⁿ)
    var l: [960]f32 = @splat(1);
    var r: [960]f32 = @splat(1);
    c.process(&p, l[0..479], r[0..479], null);
    var one: [1]f32 = .{1};
    var one_r: [1]f32 = .{1};
    c.process(&p, &one, &one_r, null); // sample 480 = 10 ms
    const g = toDb(one[0]);
    try testing.expectApproxEqAbs(-20 * (1 - @exp(-480.0 / 480.0)), g, 0.01);
    // settle; static output level = threshold (∞:1)
    for (0..20) |_| {
        l = @splat(1);
        r = @splat(1);
        c.process(&p, &l, &r, null);
    }
    try testing.expectApproxEqAbs(@as(f64, -20), toDb(l[959]), 1e-3);
    // 4:1 with soft knee: settled gain equals the curve
    var c2 = try Comp.init(gpa, fs, false);
    defer c2.deinit(gpa);
    const p2: CompParams = .{ .threshold_db = -30, .ratio = 4, .knee_db = 6, .attack_ms = 1, .release_ms = 10 };
    for ([_]f64{ -40, -32, -30, -27, -10, 0 }) |lvl| {
        const a: f32 = @floatCast(fromDb(lvl));
        for (0..30) |_| {
            l = @splat(a);
            r = @splat(a);
            c2.process(&p2, &l, &r, null);
        }
        try testing.expectApproxEqAbs(gainComputer(lvl, -30, 4, 6), toDb(l[959]) - lvl, 1e-3);
    }
}

test "compressor: release, lookahead delays the audio, rms detector, expansion" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    var c = try Comp.init(gpa, fs, true);
    defer c.deinit(gpa);
    const p: CompParams = .{ .threshold_db = -20, .ratio = 2, .knee_db = 0, .attack_ms = 1, .release_ms = 50, .lookahead_ms = 2 };
    try testing.expectEqual(@as(usize, 96), c.lookaheadSamples(&p));
    var l: [256]f32 = @splat(0);
    var r: [256]f32 = @splat(0);
    l[10] = 0.001;
    r[10] = 0.001;
    c.process(&p, &l, &r, null);
    try testing.expectApproxEqAbs(@as(f32, 0.001), l[106], 1e-7);
    try testing.expectEqual(@as(f32, 0), l[105]);
    // rms of a full-scale sine is −3.01 dB
    var c2 = try Comp.init(gpa, fs, false);
    defer c2.deinit(gpa);
    const p2: CompParams = .{ .threshold_db = -10, .ratio = ratio_inf, .knee_db = 0, .attack_ms = 0.01, .release_ms = 10000, .detector = .rms };
    var s: [4800]f32 = undefined;
    for (0..10) |blk| {
        for (&s, 0..) |*x, i| x.* = @floatCast(@sin(2 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(blk * 4800 + i)) / fs));
        var s2 = s;
        c2.process(&p2, &s, &s2, null);
    }
    try testing.expectApproxEqAbs(@as(f64, -10 + 3.0103), c2.gs, 0.2);
    // upward expansion: 0.5:1, T = −30, a −20 dB signal comes out at −10
    var c3 = try Comp.init(gpa, fs, false);
    defer c3.deinit(gpa);
    const p3: CompParams = .{ .threshold_db = -30, .ratio = 0.5, .knee_db = 0, .attack_ms = 1, .release_ms = 1 };
    var e: [4800]f32 = @splat(0.1);
    var e2: [4800]f32 = @splat(0.1);
    c3.process(&p3, &e, &e2, null);
    try testing.expectApproxEqAbs(@as(f64, -10), toDb(e[4799]), 0.01);
    try testing.expect(c3.gr_db > 9.9);
}

test "compressor: external key ducks, mix 0 is a bypass" {
    const gpa = testing.allocator;
    var c = try Comp.init(gpa, 48000, false);
    defer c.deinit(gpa);
    const p: CompParams = .{ .threshold_db = -30, .ratio = ratio_inf, .knee_db = 0, .attack_ms = 0.1, .release_ms = 50 };
    var l: [4800]f32 = @splat(0.01); // −40 dB: below threshold on its own
    var r: [4800]f32 = @splat(0.01);
    const k: [4800]f32 = @splat(1); // key at 0 dB → −30 dB of gain
    c.process(&p, &l, &r, .{ &k, &k });
    try testing.expectApproxEqAbs(@as(f64, -70), toDb(l[4799]), 0.05);
    var c2 = try Comp.init(gpa, 48000, false);
    defer c2.deinit(gpa);
    const p2: CompParams = .{ .threshold_db = -60, .ratio = ratio_inf, .mix = 0 };
    var a: [64]f32 = @splat(0.5);
    var b: [64]f32 = @splat(0.5);
    c2.process(&p2, &a, &b, null);
    for (a) |x| try testing.expectEqual(@as(f32, 0.5), x);
}

fn truePeak(x: []const f32) f32 {
    // reference: 4× with a long windowed sinc (127 base-sample span)
    var m: f32 = 0;
    const half = 64;
    for (half..x.len - half) |n| for (0..4) |p| {
        var s: f64 = 0;
        for (0..2 * half) |j| {
            const k: f64 = @as(f64, @floatFromInt(j)) - half + 1 - @as(f64, @floatFromInt(p)) / 4.0;
            const sinc = if (k == 0) 1.0 else @sin(std.math.pi * k) / (std.math.pi * k);
            const w = 0.5 + 0.5 * @cos(std.math.pi * k / half);
            s += x[n + j + 1 - half] * sinc * w;
        }
        m = @max(m, @abs(@as(f32, @floatCast(s))));
    };
    return m;
}

test "limiter: sample peak never above the ceiling, true peak close, latency exact" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    var m = try Limiter.init(gpa, fs);
    defer m.deinit(gpa);
    const p: LimParams = .{ .input_db = 12, .ceiling_db = -1, .release_ms = 50, .lookahead_ms = 1.5 };
    try testing.expectEqual(@as(usize, 72 + tp_delay), Limiter.latency(fs, &p));
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var l: [48000]f32 = undefined;
    var r: [48000]f32 = undefined;
    // drum-ish: decaying noise bursts (2-pole low-passed ≈ 12 kHz, like program material) + a
    // 9 kHz tone (inter-sample peaks)
    var lp: [4]f64 = @splat(0);
    const a_lp = @exp(-2 * std.math.pi * 12000.0 / fs);
    for (&l, &r, 0..) |*x, *y, i| {
        const t = @as(f64, @floatFromInt(i % 6000)) / fs;
        const env = @exp(-t * 30);
        const tone = 0.5 * @sin(2 * std.math.pi * 9000.0 * @as(f64, @floatFromInt(i)) / fs + 0.7);
        lp[0] = a_lp * lp[0] + (1 - a_lp) * (rnd.float(f64) * 2 - 1);
        lp[1] = a_lp * lp[1] + (1 - a_lp) * lp[0];
        lp[2] = a_lp * lp[2] + (1 - a_lp) * (rnd.float(f64) * 2 - 1);
        lp[3] = a_lp * lp[3] + (1 - a_lp) * lp[2];
        x.* = @floatCast(env * lp[1] * 2.5 + tone);
        y.* = @floatCast(env * lp[3] * 2.5 - tone);
    }
    var off: usize = 0;
    while (off < l.len) : (off += 333) {
        const e = @min(l.len, off + 333);
        m.process(&p, l[off..e], r[off..e]);
    }
    const ceil: f32 = @floatCast(fromDb(-1));
    var pk: f32 = 0;
    for (l, r) |x, y| pk = @max(pk, @max(@abs(x), @abs(y)));
    try testing.expect(pk <= ceil);
    try testing.expect(pk > ceil * 0.97); // it is actually limiting
    // true peak as a 48-tap 4× meter reads it (BS.1770-class): at the ceiling. An ideal
    // reconstruction (127-tap) reads higher on broadband material: "true-peak-ish".
    var meter: [2]TruePeak = .{ .{}, .{} };
    var mtp: f32 = 0;
    for (l, r) |x, y| mtp = @max(mtp, @max(meter[0].push(x), meter[1].push(y)));
    const tp = @max(truePeak(&l), truePeak(&r));
    std.debug.print("limiter: sample peak {d:.3} dBFS, 48-tap true peak {d:.3} dBTP, ideal {d:.3} (ceiling -1)\n", .{ toDb(pk), toDb(mtp), toDb(tp) });
    try testing.expect(toDb(mtp) < -1 + 0.05);
    // a single impulse comes out exactly `latency` later (gain 1 below the ceiling)
    var m2 = try Limiter.init(gpa, fs);
    defer m2.deinit(gpa);
    const p2: LimParams = .{ .ceiling_db = 0, .lookahead_ms = 1 };
    var a: [200]f32 = @splat(0);
    var b: [200]f32 = @splat(0);
    a[3] = 0.25;
    m2.process(&p2, &a, &b);
    try testing.expectApproxEqAbs(@as(f32, 0.25), a[3 + Limiter.latency(fs, &p2)], 1e-6);
}

