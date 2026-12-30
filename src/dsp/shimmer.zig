//! Dual-Grain Pitch Shifter for Reverb Shimmer Mode (R37 §3 Priority 5):
//! Stereo dual-grain overlap-add Hann-windowed pitch shifter supporting continuous -12..+12 st
//! (classic +12 st octave shimmer, +7 st fifth shimmer, -12 st sub-octave shimmer) using 40 ms
//! crossfaded Hann grains (`sin^2(pi*u) + cos^2(pi*u) == 1.0`) and 4-point Hermite fractional
//! delay reads over fixed inline ring buffers.
//!
//! RT-safe: zero heap allocations, click-free grain handoffs (zero amplitude & slope at wrap),
//! smooth continuous pitch sweeping across 0 st, and block-size invariance.
const std = @import("std");

/// Inline stereo ring buffer length (power of 2; 16384 covers >85 ms even at 192 kHz).
const buf_len: usize = 16384;
const buf_mask: usize = buf_len - 1;
const grain_ms: f64 = 55.0;
const min_delay: f64 = 4.0;
const smooth_ms: f64 = 5.0;

pub const Shimmer = struct {
    fs: f64,
    grain_len: f64,
    a_sm: f64,

    // Inline stereo ring buffers (zero heap allocations)
    buf: [2][buf_len]f32 = .{ @splat(0.0), @splat(0.0) },
    wp: usize = 0,

    // Grain 0 normalized phase u in [0, 1); grain 1 is always frac(u + 0.5).
    // Initialized at 0.0 so at 0 st grain 0 weight is 0 and grain 1 weight is 1 (no comb).
    phase: f64 = 0.0,

    // Smoothed parameters
    semi_sm: f64 = 12.0,
    semi_primed: bool = false,
    mix_sm: f64 = 1.0,
    mix_primed: bool = false,

    pub fn init(fs: f64) Shimmer {
        const sr = if (fs > 1000.0) fs else 48000.0;
        const max_grain: f64 = @floatFromInt(buf_len - 16);
        const w = std.math.clamp(@round(grain_ms * 0.001 * sr), 64.0, max_grain);
        return .{
            .fs = sr,
            .grain_len = w,
            .a_sm = 1.0 - @exp(-1.0 / @max(1.0, smooth_ms * 0.001 * sr)),
        };
    }

    pub fn reset(s: *Shimmer) void {
        s.buf = .{ @splat(0.0), @splat(0.0) };
        s.wp = 0;
        s.phase = 0.0;
        s.semi_primed = false;
        s.mix_primed = false;
    }

    inline fn readHermite(s: *const Shimmer, ch: usize, delay: f64) f64 {
        const max_d: f64 = @floatFromInt(buf_len - 4);
        const d = std.math.clamp(delay, 1.0, max_d);
        const k: usize = @intFromFloat(@floor(d));
        const f: f64 = d - @as(f64, @floatFromInt(k));
        const b = &s.buf[ch];
        const ym1: f64 = b[(s.wp -% (k - 1)) & buf_mask];
        const y0: f64 = b[(s.wp -% k) & buf_mask];
        const y1: f64 = b[(s.wp -% (k + 1)) & buf_mask];
        const y2: f64 = b[(s.wp -% (k + 2)) & buf_mask];
        const c0 = y0;
        const c1 = 0.5 * (y1 - ym1);
        const c2 = ym1 - 2.5 * y0 + 2.0 * y1 - 0.5 * y2;
        const c3 = 0.5 * (y2 - ym1) + 1.5 * (y0 - y1);
        return ((c3 * f + c2) * f + c1) * f + c0;
    }

    /// Process one stereo sample through the dual-grain pitch shifter and return wet `[L, R]`.
    pub fn processSample(s: *Shimmer, in_l: f32, in_r: f32, semitones: f32) [2]f32 {
        const semi_tgt: f64 = std.math.clamp(@as(f64, if (std.math.isFinite(semitones)) semitones else 0.0), -12.0, 12.0);
        if (!s.semi_primed) {
            s.semi_sm = semi_tgt;
            s.semi_primed = true;
        } else {
            s.semi_sm += s.a_sm * (semi_tgt - s.semi_sm);
        }

        const safe_l: f32 = if (std.math.isFinite(in_l)) in_l else 0.0;
        const safe_r: f32 = if (std.math.isFinite(in_r)) in_r else 0.0;
        s.buf[0][s.wp] = safe_l;
        s.buf[1][s.wp] = safe_r;

        const ph0 = s.phase;
        var ph1 = ph0 + 0.5;
        if (ph1 >= 1.0) ph1 -= 1.0;

        // Hann window: w(u) = 0.5*(1 - cos(2*pi*u)) = sin^2(pi*u).
        // Exact constant-sum pair: w(ph0) + w(ph1) == 1.0, and w(0) = w'(0) = 0.
        const c = @cos(2.0 * std.math.pi * ph0);
        const w0 = 0.5 * (1.0 - c);
        const w1 = 0.5 * (1.0 + c);

        const d0 = min_delay + ph0 * s.grain_len;
        const d1 = min_delay + ph1 * s.grain_len;

        const out_l = w0 * s.readHermite(0, d0) + w1 * s.readHermite(0, d1);
        const out_r = w0 * s.readHermite(1, d0) + w1 * s.readHermite(1, d1);

        // Advance write pointer and unified signed phase increment:
        // du = (1 - ratio) / W  =>  read position advances at exact speed `ratio`.
        s.wp = (s.wp + 1) & buf_mask;
        const ratio = std.math.exp2(s.semi_sm / 12.0);
        const du = (1.0 - ratio) / s.grain_len;
        var ph = s.phase + du;
        if (ph >= 1.0) {
            ph -= @floor(ph);
        } else if (ph < 0.0) {
            ph -= @floor(ph);
            if (ph >= 1.0) ph = 0.0;
        }
        s.phase = ph;

        return .{ @floatCast(out_l), @floatCast(out_r) };
    }

    /// Process a stereo block in place with dry/wet `mix` in [0, 1].
    pub fn processBlock(s: *Shimmer, semitones: f32, mix: f32, l: []f32, r: []f32) void {
        const n = @min(l.len, r.len);
        const mx_tgt: f64 = std.math.clamp(@as(f64, if (std.math.isFinite(mix)) mix else 0.0), 0.0, 1.0);
        for (0..n) |i| {
            if (!s.mix_primed) {
                s.mix_sm = mx_tgt;
                s.mix_primed = true;
            } else {
                s.mix_sm += s.a_sm * (mx_tgt - s.mix_sm);
            }
            const dry_l = l[i];
            const dry_r = r[i];
            const wet = s.processSample(dry_l, dry_r, semitones);
            const mx: f32 = @floatCast(s.mix_sm);
            l[i] = dry_l + mx * (wet[0] - dry_l);
            r[i] = dry_r + mx * (wet[1] - dry_r);
        }
    }
};

pub const init = Shimmer.init;
pub const reset = Shimmer.reset;
pub const processSample = Shimmer.processSample;
pub const processBlock = Shimmer.processBlock;

// --------------------------------------------------------------------------- tests

const testing = std.testing;

/// Estimate dominant frequency via rising zero-crossing count over a steady-state slice.
fn measureFreqHz(x: []const f32, fs: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var crossings: usize = 0;
    for (1..x.len) |i| {
        const a: f64 = x[i - 1];
        const b: f64 = x[i];
        if (a <= 0.0 and b > 0.0) {
            const frac = if (b - a > 1e-12) (-a / (b - a)) else 0.0;
            const pos = @as(f64, @floatFromInt(i - 1)) + frac;
            if (first == null) first = pos;
            last = pos;
            crossings += 1;
        }
    }
    if (crossings < 2) return 0.0;
    const span = last - first.?;
    if (span <= 0.0) return 0.0;
    return @as(f64, @floatFromInt(crossings - 1)) * fs / span;
}

test "shimmer: +12 st shifts 440 Hz sine to 880 Hz within +-2%" {
    const fs: f64 = 48000.0;
    const n = 24000; // 0.5 s (>12 grain cycles)
    var sh = init(fs);
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l[i] = @floatCast(0.8 * @sin(2.0 * std.math.pi * 440.0 * t));
        r[i] = l[i];
    }
    processBlock(&sh, 12.0, 1.0, &l, &r);

    // Measure after 80 ms warmup
    const f_l = measureFreqHz(l[4096..], fs);
    const f_r = measureFreqHz(r[4096..], fs);
    try testing.expectApproxEqRel(@as(f64, 880.0), f_l, 0.02);
    try testing.expectApproxEqRel(@as(f64, 880.0), f_r, 0.02);
}

test "shimmer: -12 st shifts 440 Hz sine to 220 Hz within +-2%" {
    const fs: f64 = 48000.0;
    const n = 24000;
    var sh = init(fs);
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l[i] = @floatCast(0.8 * @sin(2.0 * std.math.pi * 440.0 * t));
        r[i] = l[i];
    }
    processBlock(&sh, -12.0, 1.0, &l, &r);

    const f_l = measureFreqHz(l[4096..], fs);
    try testing.expectApproxEqRel(@as(f64, 220.0), f_l, 0.02);
}

test "shimmer: +7 st shifts 440 Hz to ~659.25 Hz (perfect fifth)" {
    const fs: f64 = 48000.0;
    const n = 24000;
    var sh = init(fs);
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l[i] = @floatCast(0.8 * @sin(2.0 * std.math.pi * 440.0 * t));
        r[i] = l[i];
    }
    processBlock(&sh, 7.0, 1.0, &l, &r);

    const expected = 440.0 * std.math.exp2(7.0 / 12.0);
    const f_l = measureFreqHz(l[4096..], fs);
    try testing.expectApproxEqRel(expected, f_l, 0.02);
}

test "shimmer: 0 st is smooth, bounded, and preserves 440 Hz" {
    const fs: f64 = 48000.0;
    const n = 16384;
    var sh = init(fs);
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l[i] = @floatCast(0.75 * @sin(2.0 * std.math.pi * 440.0 * t));
        r[i] = @floatCast(0.75 * @cos(2.0 * std.math.pi * 440.0 * t));
    }
    processBlock(&sh, 0.0, 1.0, &l, &r);

    var peak: f32 = 0.0;
    for (4096..n) |i| {
        try testing.expect(std.math.isFinite(l[i]));
        try testing.expect(std.math.isFinite(r[i]));
        peak = @max(peak, @max(@abs(l[i]), @abs(r[i])));
    }
    try testing.expect(peak >= 0.70 and peak <= 0.80);
    const f_l = measureFreqHz(l[4096..], fs);
    try testing.expectApproxEqRel(@as(f64, 440.0), f_l, 0.01);
}

test "shimmer: zero clicks across grain handoffs and zero NaN/Inf on pitch sweep" {
    const fs: f64 = 48000.0;
    const n = 24000;
    var sh = init(fs);
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        const x: f32 = @floatCast(0.8 * @sin(2.0 * std.math.pi * 440.0 * t));
        const y = processSample(&sh, x, x, 12.0);
        l[i] = y[0];
        r[i] = y[1];
    }

    // Max theoretical sample-to-sample derivative of 0.8 * sin(2*pi*880*t) is 0.8 * 2*pi*880/48000 ~= 0.092.
    // A grain wrap click would spike > 0.4; smooth Hann handoff stays well below 0.16.
    var max_diff: f32 = 0.0;
    for (4096..n) |i| {
        try testing.expect(std.math.isFinite(l[i]));
        try testing.expect(std.math.isFinite(r[i]));
        max_diff = @max(max_diff, @abs(l[i] - l[i - 1]));
    }
    try testing.expect(max_diff < 0.16);

    // Continuous pitch sweep from -12 st through 0 st to +12 st: bounded and click-free
    reset(&sh);
    var prev: f32 = 0.0;
    var sweep_max_diff: f32 = 0.0;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        const semi: f32 = @floatCast(-12.0 + 24.0 * (@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n))));
        const x: f32 = @floatCast(0.7 * @sin(2.0 * std.math.pi * 300.0 * t));
        const y = processSample(&sh, x, x, semi);
        try testing.expect(std.math.isFinite(y[0]) and std.math.isFinite(y[1]));
        try testing.expect(@abs(y[0]) <= 1.05 and @abs(y[1]) <= 1.05);
        if (i >= 4096) sweep_max_diff = @max(sweep_max_diff, @abs(y[0] - prev));
        prev = y[0];
    }
    try testing.expect(sweep_max_diff < 0.15);
}
