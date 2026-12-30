//! Native algorithmic reverb (D61: the flagship reverb, modelled on the Pro-R 2 class).
//! Design notes, references and measurements: docs/reverb.md.
//!
//! Signal flow (stereo):
//!
//!   in ─► pre-delay ─┬─► early reflections (stereo tapped line, spread by Space + Distance) ─┐
//!                    └─► input diffusers (4 allpasses / channel) ─► 16-line FDN ─► late ────┤
//!                                                                                            ▼
//!     out ◄── mix ◄── output gain ◄── ducking ◄── post-EQ ◄── stereo width ◄── early + late
//!
//! The late field is a 16-line feedback delay network (Jot & Chaigne 1991) with a fast
//! Walsh–Hadamard feedback matrix (orthogonal, maximally dense). Every line has its own
//! absorption filter: a broadband gain times a 10-band octave graphic EQ (low shelf, 8 bells,
//! high shelf) whose band gains are fitted by least squares through a precomputed interaction
//! matrix (Välimäki & Liski 2017; Schlecht & Habets 2017 for FDNs) to the attenuation that line
//! must apply, −60·dᵢ/(fs·T60(f)) dB for a line of dᵢ samples. So T60(f), drawn by the user as
//! the decay-rate EQ curve, is what the tail actually does (tests measure it per octave).
//!
//! Character modulates every line with its own slow sine (Dattorro-style chorusing to break up
//! metallic modes); the high-frequency loss of the fractional read is compensated in the fit.
//! Freeze makes the loop lossless and mutes the input.
//!
//! Realtime rules: `init` allocates everything; `process` never allocates, locks or makes
//! syscalls. Parameters are applied on an internal 32-sample grid counted from `init`, and the
//! decay filters are redesigned at most every `redesign_every` samples, so the output depends
//! only on the per-sample input and parameters: offline == realtime for any block size.
const std = @import("std");
const fastm = @import("fastm.zig");
const core = @import("core");
const eqm = @import("eq.zig");
const shimmer_mod = @import("shimmer.zig");

pub const n_lines = 16;
const V = @Vector(n_lines, f32);
/// The absorption filters run in f64: their low-frequency gains are fractions of a dB, which
/// f32 coefficients cannot hold to the accuracy T60 needs.
const VD = @Vector(n_lines, f64);

/// Number of absorption-EQ bands per line (low shelf, 17 half-octave bells 44 Hz … 11.3 kHz,
/// high shelf).
pub const n_bands = 19;
/// Frequencies the absorption fit is made at: quarter octaves 31.25 Hz … 16 kHz.
const n_fit = 37;
const grid = 32;
const redesign_every = 256;

pub const max_predelay_s: f64 = 1.0;
/// Mean line length range (seconds): a small booth up to a cathedral.
pub const min_size_s: f64 = 0.006;
pub const max_size_s: f64 = 0.16;
const max_mod_s: f64 = 0.0012;

pub const Style = enum(u8) {
    /// Natural spaces (the transparent default).
    modern,
    /// Early-digital rack character: darker, grainier, lower bandwidth, more movement.
    vintage,
    /// Metal plate: no early reflections, instant dense build-up, bright, slightly metallic.
    plate,
    /// Octaved shimmer hall: feeds a +12 st dual-grain pitch-shifted tap back into the FDN tank.
    shimmer,

    pub const names = [_][]const u8{ "Modern", "Vintage", "Plate", "Shimmer" };
};

/// Voicing of a space: line-length scale, natural high-frequency decay (ratio and corner),
/// low-frequency decay, early reflection level and spread, input diffusion, modulation scale,
/// wet bandwidth (0 = full).
pub const Voice = struct { size: f64, hf_ratio: f64, hf_hz: f64, lf_ratio: f64, er: f64, diffusion: f64, er_spread: f64, mod: f64 = 1, bw_hz: f64 = 0 };

/// Room anchors along Space (decay seconds): Space blends between them steplessly, small
/// ambience → room → chamber → hall → cathedral.
const anchors = [_]struct { t: f64, v: Voice }{
    .{ .t = 0.2, .v = .{ .size = 0.55, .hf_ratio = 0.7, .hf_hz = 6000, .lf_ratio = 0.9, .er = 1.2, .diffusion = 0.55, .er_spread = 0.6 } },
    .{ .t = 0.7, .v = .{ .size = 0.75, .hf_ratio = 0.55, .hf_hz = 5000, .lf_ratio = 1.0, .er = 1.0, .diffusion = 0.62, .er_spread = 0.8 } },
    .{ .t = 1.5, .v = .{ .size = 0.9, .hf_ratio = 0.6, .hf_hz = 4000, .lf_ratio = 1.1, .er = 0.8, .diffusion = 0.68, .er_spread = 1.0 } },
    .{ .t = 3.0, .v = .{ .size = 1.0, .hf_ratio = 0.5, .hf_hz = 3500, .lf_ratio = 1.2, .er = 0.7, .diffusion = 0.68, .er_spread = 1.3 } },
    .{ .t = 8.0, .v = .{ .size = 1.4, .hf_ratio = 0.4, .hf_hz = 2500, .lf_ratio = 1.3, .er = 0.55, .diffusion = 0.7, .er_spread = 1.8 } },
};

pub fn voiceOf(space_s: f64, style: Style) Voice {
    const t = std.math.clamp(space_s, anchors[0].t, anchors[anchors.len - 1].t);
    var k: usize = 0;
    while (k + 2 < anchors.len and t > anchors[k + 1].t) k += 1;
    const a = anchors[k];
    const b = anchors[k + 1];
    const u = @log(t / a.t) / @log(b.t / a.t);
    var v: Voice = undefined;
    inline for (std.meta.fields(Voice)) |f| @field(v, f.name) = @field(a.v, f.name) + u * (@field(b.v, f.name) - @field(a.v, f.name));
    switch (style) {
        .modern => {},
        .vintage => {
            v.hf_ratio *= 0.65;
            v.hf_hz *= 0.8;
            v.er *= 0.6;
            v.diffusion = @min(0.75, v.diffusion + 0.05);
            v.mod = 1.8;
            v.bw_hz = 9000;
        },
        .plate => {
            v.size *= 0.6;
            v.hf_ratio = 0.85;
            v.hf_hz = 8000;
            v.lf_ratio = 0.85;
            v.er = 0;
            v.diffusion = 0.78;
            v.er_spread = 0.5;
        },
        .shimmer => {
            v.size *= 1.15;
            v.hf_ratio = @min(1.0, v.hf_ratio * 1.15);
            v.hf_hz = 9500;
            v.er *= 0.45;
            v.diffusion = @min(0.8, v.diffusion + 0.08);
            v.mod = 1.35;
        },
    }
    return v;
}

pub const Params = struct {
    /// Space: the decay time (RT60 at 1 kHz before the decay EQ), seconds. Also picks the room
    /// (size, early reflections, natural absorption), blended steplessly.
    space_s: f32 = 1.8,
    /// Decay rate: scales the decay time without changing the room (0.25…4).
    decay_rate: f32 = 1,
    style: Style = .modern,
    /// Pre-delay in samples (the caller resolves tempo sync / ms).
    predelay: f64 = 0,
    /// 0 = clean (static, transparent) … 0.5 = lively (modulation, stronger early
    /// reflections) … 1 = chorus-like.
    character: f32 = 0.25,
    /// 0 = airy and sparse … 1 = dense and saturated (acts on the reverb input).
    thickness: f32 = 0.5,
    /// 0 = close (strong, bright early reflections) … 1 = far (slow build-up, diffuse).
    distance: f32 = 0.3,
    /// −1 = dark (much more HF absorption) … 0 = the room's natural absorption … 1 = bright.
    brightness: f32 = 0,
    /// 0 = mono, 0.5 = full input cross-feed, 1 = independent channels, 2 = side ×2.
    width: f32 = 1,
    /// Ducking: wet attenuation (dB) while the input is playing (automatic threshold).
    duck_db: f32 = 0,
    /// Auto gate: the wet closes `gate_hold_ms` after the input stops.
    gate: bool = false,
    gate_hold_ms: f32 = 250,
    freeze: bool = false,
    /// Dry/wet, equal power.
    mix: f32 = 0.25,
    /// Output only the wet signal (send/return use); Mix is ignored.
    wet_only: bool = false,
    output_db: f32 = 0,
    /// Decay-rate EQ: ratio of decay time per frequency (1 = unchanged, 2 = twice as long).
    eq_low_hz: f32 = 200,
    eq_low: f32 = 1,
    eq_mid_hz: f32 = 1000,
    eq_mid: f32 = 1,
    eq_mid_q: f32 = 1,
    eq_high_hz: f32 = 6000,
    eq_high: f32 = 1,
    /// Post-EQ on the wet signal.
    post_lc_hz: f32 = 20,
    post_hc_hz: f32 = 20000,
    post_low_db: f32 = 0,
    post_high_db: f32 = 0,
};

pub const post_low_shelf_hz = 250.0;
pub const bright_tilt_hz = 3000.0;
pub const bright_tilt_db = 3.0;
/// Late-field level at a 1 s decay (sets the wet loudness; measured in reverb_test.zig).
const late_norm = 2.0;
pub const post_high_shelf_hz = 4000.0;

/// Design sample rate for the decay curve (fixed, so the curve does not depend on the
/// project rate and has no Nyquist cramping).
const curve_fs = 192000.0;

fn ratioDb(r: f32) f64 {
    return 20 * std.math.log10(@as(f64, std.math.clamp(r, 0.05, 20)));
}

/// The decay-EQ ratio curve (1 = unchanged), without the model or Brightness.
pub fn decayEqRatio(p: *const Params, f: f64) f64 {
    var db: f64 = 0;
    if (p.eq_low != 1) db += eqm.rbj(.ls, p.eq_low_hz, ratioDb(p.eq_low), 0.7071, curve_fs).magDb(f, curve_fs);
    if (p.eq_mid != 1) db += eqm.rbj(.bell, p.eq_mid_hz, ratioDb(p.eq_mid), std.math.clamp(p.eq_mid_q, 0.1, 10), curve_fs).magDb(f, curve_fs);
    if (p.eq_high != 1) db += eqm.rbj(.hs, p.eq_high_hz, ratioDb(p.eq_high), 0.7071, curve_fs).magDb(f, curve_fs);
    return fastm.pow(f64, 10, db / 20);
}

/// The room's natural HF decay ratio after Brightness (−1 → ¼ of it … 0 → as voiced … 1 → 1).
fn brightRatio(v: Voice, brightness: f32) f64 {
    const b: f64 = std.math.clamp(brightness, -1, 1);
    const lr = @log(v.hf_ratio);
    return @exp(if (b < 0) lr - b * @log(0.25) else lr * (1 - b));
}

/// RT60 (seconds) the tail has at frequency `f`: Space × Decay rate × room voicing ×
/// Brightness × decay-rate EQ. This is the curve the UI draws and the DSP realises.
pub fn decayTime(p: *const Params, f: f64) f64 {
    const v = voiceOf(p.space_s, p.style);
    const base: f64 = @as(f64, std.math.clamp(p.space_s, 0.05, 30)) * std.math.clamp(p.decay_rate, 0.1, 10);
    var db: f64 = 20 * std.math.log10(decayEqRatio(p, f));
    db += eqm.rbj(.hs, v.hf_hz, 20 * std.math.log10(brightRatio(v, p.brightness)), 0.6, curve_fs).magDb(f, curve_fs);
    if (v.lf_ratio != 1) db += eqm.rbj(.ls, 150, 20 * std.math.log10(v.lf_ratio), 0.6, curve_fs).magDb(f, curve_fs);
    return std.math.clamp(base * fastm.pow(f64, 10, db / 20), 0.05, 100);
}

/// Mean line length (seconds) for a decay time and style: bigger spaces ring longer.
pub fn sizeOf(p: *const Params) f64 {
    const v = voiceOf(p.space_s, p.style);
    const t: f64 = std.math.clamp(p.space_s, 0.05, 30);
    return std.math.clamp(0.045 * fastm.pow(f64, t / 1.0, 0.55) * v.size, min_size_s, max_size_s);
}

/// Post-EQ magnitude (dB) at f, for the UI curve.
pub fn postEqDb(p: *const Params, f: f64, fs: f64) f64 {
    var db: f64 = 0;
    if (p.post_lc_hz > 20.5) db += 2 * eqm.rbj(.hp2, p.post_lc_hz, 0, 0.7071, fs).magDb(f, fs);
    if (p.post_hc_hz < 19999) db += 2 * eqm.rbj(.lp2, @min(p.post_hc_hz, 0.45 * fs), 0, 0.7071, fs).magDb(f, fs);
    if (p.post_low_db != 0) db += eqm.rbj(.ls, post_low_shelf_hz, p.post_low_db, 0.7071, fs).magDb(f, fs);
    if (p.post_high_db != 0) db += eqm.rbj(.hs, post_high_shelf_hz, p.post_high_db, 0.7071, fs).magDb(f, fs);
    return db;
}

// Relative line lengths (mean ≈ 1); interleaved long/short so the Hadamard output rows mix both.
const rel_len = blk: {
    const raw = [n_lines]f64{ 1009, 2551, 1297, 2237, 1601, 1913, 1103, 2441, 1399, 2129, 1709, 1811, 1201, 2339, 1499, 2017 };
    var s: f64 = 0;
    for (raw) |x| s += x;
    var o: [n_lines]f32 = undefined;
    for (raw, 0..) |x, i| o[i] = @floatCast(x / (s / n_lines));
    break :blk o;
};
const max_rel: f64 = 2551.0 / ((1009 + 2551 + 1297 + 2237 + 1601 + 1913 + 1103 + 2441 + 1399 + 2129 + 1709 + 1811 + 1201 + 2339 + 1499 + 2017) / 16.0);

// LFO rates (Hz at character 1), one per line, spread and incommensurate.
const lfo_hz = [n_lines]f32{ 0.31, 0.47, 0.73, 0.59, 0.83, 0.41, 0.67, 0.97, 0.37, 0.53, 0.89, 0.43, 0.79, 0.61, 1.07, 0.71 };

// Early reflections at size 1 (ms) and gains, per channel.
const er_ms = [2][12]f32{
    .{ 4.3, 7.9, 11.4, 15.8, 19.7, 24.1, 29.3, 33.9, 39.8, 45.1, 52.6, 58.9 },
    .{ 5.1, 8.8, 12.6, 14.9, 21.2, 25.7, 28.1, 35.6, 41.3, 47.9, 50.8, 61.2 },
};
const er_gain = [2][12]f32{
    .{ 0.84, -0.71, 0.62, 0.55, -0.49, 0.41, -0.36, 0.33, 0.28, -0.24, 0.21, -0.18 },
    .{ 0.80, 0.74, -0.60, 0.57, 0.47, -0.43, 0.38, -0.31, 0.29, 0.25, -0.22, 0.19 },
};

// Input diffuser allpass lengths (ms) per channel.
const ap_ms = [2][4]f32{ .{ 4.77, 3.59, 12.73, 9.31 }, .{ 4.31, 3.93, 11.87, 8.63 } };

pub fn relLen(i: usize) f64 {
    return rel_len[i];
}

/// Fast Walsh–Hadamard transform, orthonormal (scaled by 1/4).
inline fn wht(x: V) V {
    var v = x;
    inline for (.{ 1, 2, 4, 8 }) |h| {
        comptime var mask: [n_lines]i32 = undefined;
        comptime var hi: [n_lines]bool = undefined;
        inline for (0..n_lines) |i| {
            mask[i] = @intCast(i ^ h);
            hi[i] = (i & h) != 0;
        }
        const p = @shuffle(f32, v, undefined, mask);
        const hv: @Vector(n_lines, bool) = hi;
        v = @select(f32, hv, p - v, v + p);
    }
    return v * @as(V, @splat(0.25));
}

/// Row k of the 16×16 Sylvester Hadamard matrix, ±1.
fn hadamardRow(k: usize) [n_lines]f32 {
    var o: [n_lines]f32 = undefined;
    for (0..n_lines) |i| o[i] = if (@popCount(i & k) % 2 == 0) 1 else -1;
    return o;
}

/// One-channel 2-pole filter in transposed direct form II, f64 state, with click-free
/// linear coefficient ramping over `ramp_len` samples when parameters change.
const Biquad = struct {
    c: eqm.Coefs = .{},
    step: eqm.Coefs = .{ .b0 = 0, .b1 = 0, .b2 = 0, .a1 = 0, .a2 = 0 },
    target: eqm.Coefs = .{},
    rem: u32 = 0,
    z1: f64 = 0,
    z2: f64 = 0,

    inline fn set(s: *Biquad, target: eqm.Coefs, ramp_len: u32) void {
        if (ramp_len == 0) {
            s.c = target;
            s.target = target;
            s.rem = 0;
            return;
        }
        const inv = 1.0 / @as(f64, @floatFromInt(ramp_len));
        s.target = target;
        s.step = .{
            .b0 = (target.b0 - s.c.b0) * inv,
            .b1 = (target.b1 - s.c.b1) * inv,
            .b2 = (target.b2 - s.c.b2) * inv,
            .a1 = (target.a1 - s.c.a1) * inv,
            .a2 = (target.a2 - s.c.a2) * inv,
        };
        s.rem = ramp_len;
    }

    inline fn tick(s: *Biquad, x: f64) f64 {
        if (s.rem > 0) {
            s.rem -= 1;
            if (s.rem == 0) {
                s.c = s.target;
            } else {
                s.c.b0 += s.step.b0;
                s.c.b1 += s.step.b1;
                s.c.b2 += s.step.b2;
                s.c.a1 += s.step.a1;
                s.c.a2 += s.step.a2;
            }
        }
        const y = s.c.b0 * x + s.z1;
        s.z1 = s.c.b1 * x - s.c.a1 * y + s.z2;
        s.z2 = s.c.b2 * x - s.c.a2 * y;
        return y;
    }
};

/// 1st-order ADAA tanh antiderivative: F1(x) = ln(cosh(x)) = |x| + ln(1 + e^(-2|x|)) - ln(2).
inline fn tanhF1(x: f64) f64 {
    const a = @abs(x);
    return a + @log(1.0 + @exp(-2.0 * a)) - std.math.ln2;
}

inline fn adaaTanh(x: f64, prev_x: *f64, prev_f1: *f64) f64 {
    const f1 = tanhF1(x);
    const dx = x - prev_x.*;
    const y = if (@abs(dx) > 1e-4) (f1 - prev_f1.*) / dx else std.math.tanh(0.5 * (x + prev_x.*));
    prev_x.* = x;
    prev_f1.* = f1;
    return y;
}

/// Absorption EQ prototype: fixed centre frequencies, Q, and the least-squares solver.
const Geq = struct {
    fc: [n_bands]f64,
    fit_hz: [n_fit]f64,
    /// Pseudo-inverse of the interaction matrix (n_bands × n_fit), in dB/dB.
    pinv: [n_bands][n_fit]f64,
    /// Mean HF loss (dB, ≤ 0) of the 4-point Hermite read at each fit frequency, over a
    /// uniformly distributed fraction (what modulation costs per pass).
    interp_loss: [n_fit]f64,
    /// Interaction matrix: response (dB) of band k at fit j per dB of band gain.
    B: [n_fit][n_bands]f64,
    /// cos/sin terms of each fit frequency for fast |H| evaluation (w, 2w, 3w).
    trig: [n_fit][4]f64,
    trig3: [n_fit][2]f64,
    fs: f64,

    const proto_db = 6.0;
    const bell_q = 1.9;
    const shelf_q = 0.7071;

    fn init(fs: f64) Geq {
        var g: Geq = undefined;
        g.fs = fs;
        const nyq = 0.45 * fs;
        g.fc[0] = 31.25; // low shelf corner
        for (1..n_bands - 1) |k| g.fc[k] = @min(44.19 * fastm.pow(f64, 2, @as(f64, @floatFromInt(k - 1)) / 2), 0.8 * nyq);
        g.fc[n_bands - 1] = @min(16000, 0.6 * nyq); // high shelf corner
        for (0..n_fit) |j| {
            const f = @min(31.25 * fastm.pow(f64, 2, @as(f64, @floatFromInt(j)) / 4), 0.95 * nyq);
            g.fit_hz[j] = f;
            const w = 2 * std.math.pi * f / fs;
            g.trig[j] = .{ @cos(w), @sin(w), @cos(2 * w), @sin(2 * w) };
            g.trig3[j] = .{ @cos(3 * w), @sin(3 * w) };
        }
        // interaction matrix B[j][k] = response of band k at fit j per dB of band gain
        for (0..n_bands) |k| {
            const c = g.design(k, proto_db);
            for (0..n_fit) |j| g.B[j][k] = g.magDbAt(c, j) / proto_db;
        }
        g.solve(&@as([n_fit]f64, @splat(1)), &g.pinv);
        // Hermite read loss vs fraction, averaged in the power domain
        for (0..n_fit) |j| {
            var acc: f64 = 0;
            const steps = 32;
            for (0..steps) |s| {
                const t = (@as(f64, @floatFromInt(s)) + 0.5) / steps;
                const h = hermiteTaps(t);
                const w = 2 * std.math.pi * g.fit_hz[j] / fs;
                var re: f64 = 0;
                var im: f64 = 0;
                for (h, 0..) |hk, k| {
                    re += hk * @cos(w * @as(f64, @floatFromInt(k)));
                    im -= hk * @sin(w * @as(f64, @floatFromInt(k)));
                }
                acc += re * re + im * im;
            }
            g.interp_loss[j] = 10 * std.math.log10(acc / steps);
        }
        return g;
    }

    /// |H| (dB) of the 4-point Hermite read at fraction `t`, fit frequency j.
    fn hermLossDb(g: *const Geq, j: usize, t: f64) f64 {
        const h = hermiteTaps(t);
        const c = [4]f64{ 1, g.trig[j][0], g.trig[j][2], g.trig3[j][0] };
        const sn = [4]f64{ 0, g.trig[j][1], g.trig[j][3], g.trig3[j][1] };
        var re: f64 = 0;
        var im: f64 = 0;
        for (0..4) |k| {
            re += h[k] * c[k];
            im -= h[k] * sn[k];
        }
        return 10 * std.math.log10(re * re + im * im);
    }

    /// |H| (dB) of the Hermite read at any frequency (tests, UI).
    pub fn hermLossAt(g: *const Geq, f: f64, t: f64) f64 {
        const h = hermiteTaps(t);
        const w = 2 * std.math.pi * f / g.fs;
        var re: f64 = 0;
        var im: f64 = 0;
        for (0..4) |k| {
            re += h[k] * @cos(w * @as(f64, @floatFromInt(k)));
            im -= h[k] * @sin(w * @as(f64, @floatFromInt(k)));
        }
        return 10 * std.math.log10(re * re + im * im);
    }

    fn design(g: *const Geq, k: usize, db: f64) eqm.Coefs {
        return switch (k) {
            0 => eqm.rbj(.ls, g.fc[0], db, shelf_q, g.fs),
            n_bands - 1 => eqm.rbj(.hs, g.fc[k], db, shelf_q, g.fs),
            else => eqm.rbj(.bell, g.fc[k], db, bell_q, g.fs),
        };
    }

    /// Weighted least squares: out = (BᵀWB)⁻¹BᵀW (Gauss–Jordan, small ridge). No allocation.
    fn solve(g: *const Geq, w: *const [n_fit]f64, out: *[n_bands][n_fit]f64) void {
        const B = &g.B;
        var A: [n_bands][2 * n_bands]f64 = undefined;
        for (0..n_bands) |r| for (0..n_bands) |c| {
            var s: f64 = 0;
            for (0..n_fit) |j| s += w[j] * B[j][r] * B[j][c];
            A[r][c] = s + @as(f64, if (r == c) 1e-6 else 0);
            A[r][n_bands + c] = @as(f64, if (r == c) 1 else 0);
        };
        for (0..n_bands) |col| {
            var piv = col;
            for (col + 1..n_bands) |r| if (@abs(A[r][col]) > @abs(A[piv][col])) {
                piv = r;
            };
            std.mem.swap([2 * n_bands]f64, &A[col], &A[piv]);
            const d = A[col][col];
            for (&A[col]) |*x| x.* /= d;
            for (0..n_bands) |r| if (r != col) {
                const m = A[r][col];
                if (m != 0) for (0..2 * n_bands) |c| {
                    A[r][c] -= m * A[col][c];
                };
            };
        }
        for (0..n_bands) |k| for (0..n_fit) |j| {
            var s: f64 = 0;
            for (0..n_bands) |m| s += A[k][n_bands + m] * B[j][m];
            out[k][j] = s * w[j];
        };
    }

    /// |H|² at fit frequency j.
    inline fn magSqAt(g: *const Geq, c: eqm.Coefs, j: usize) f64 {
        const t = g.trig[j];
        const nr = c.b0 + c.b1 * t[0] + c.b2 * t[2];
        const ni = -(c.b1 * t[1] + c.b2 * t[3]);
        const dr = 1 + c.a1 * t[0] + c.a2 * t[2];
        const di = -(c.a1 * t[1] + c.a2 * t[3]);
        return (nr * nr + ni * ni) / (dr * dr + di * di);
    }

    /// Sum of the bands' responses (dB) at fit frequency j.
    inline fn sumDbAt(g: *const Geq, cs: *const [n_bands]eqm.Coefs, j: usize) f64 {
        var prod: f64 = 1;
        for (cs) |c| prod *= g.magSqAt(c, j);
        return 10 * std.math.log10(prod);
    }

    inline fn magDbAt(g: *const Geq, c: eqm.Coefs, j: usize) f64 {
        const t = g.trig[j];
        const nr = c.b0 + c.b1 * t[0] + c.b2 * t[2];
        const ni = -(c.b1 * t[1] + c.b2 * t[3]);
        const dr = 1 + c.a1 * t[0] + c.a2 * t[2];
        const di = -(c.a1 * t[1] + c.a2 * t[3]);
        return 10 * std.math.log10((nr * nr + ni * ni) / (dr * dr + di * di));
    }
};

/// Hermite 4-point taps for fraction t, ordered [x(n−1)… newer, x(n), x(n+1), x(n+2)] as a
/// filter on "samples ago" starting one newer than the integer part.
fn hermiteTaps(t: f64) [4]f64 {
    // y = ((c3 t + c2) t + c1) t + x0 with c1 = (x1 − xm1)/2, c2 = xm1 − 2.5x0 + 2x1 − x2/2,
    // c3 = (x2 − xm1)/2 + 1.5(x0 − x1)
    const t2 = t * t;
    const t3 = t2 * t;
    return .{
        -0.5 * t + t2 - 0.5 * t3, // xm1
        1 - 2.5 * t2 + 1.5 * t3, // x0
        0.5 * t + 2 * t2 - 1.5 * t3, // x1
        -0.5 * t2 + 0.5 * t3, // x2
    };
}

/// Vectorised biquad stage over the 16 lines (TDF-II, f64).
const VStage = struct {
    b0: VD = @splat(1),
    b1: VD = @splat(0),
    b2: VD = @splat(0),
    a1: VD = @splat(0),
    a2: VD = @splat(0),
    z1: VD = @splat(0),
    z2: VD = @splat(0),

    inline fn tick(s: *VStage, x: VD) VD {
        const y = s.b0 * x + s.z1;
        s.z1 = s.b1 * x - s.a1 * y + s.z2;
        s.z2 = s.b2 * x - s.a2 * y;
        return y;
    }
};

const Allpass = struct {
    buf: []f32,
    len: usize,
    i: usize = 0,
    inline fn tick(a: *Allpass, x: f32, g: f32) f32 {
        const d = a.buf[a.i];
        const v = x + g * d;
        a.buf[a.i] = v;
        a.i += 1;
        if (a.i == a.len) a.i = 0;
        return d - g * v;
    }
};

/// Lock-free scope of the reverb's input and wet output for the UI's live spectrum: the audio
/// thread writes, any thread reads the newest `scope_len` samples (a torn read only blurs one
/// display frame).
pub const scope_len = 4096;
pub const Scope = struct {
    input: [scope_len]std.atomic.Value(u32) = @splat(.init(0)),
    wet: [scope_len]std.atomic.Value(u32) = @splat(.init(0)),
    pos: std.atomic.Value(u32) = .init(0),

    inline fn put(s: *Scope, i: u32, x: f32, w: f32) void {
        s.input[i & (scope_len - 1)].store(@bitCast(x), .monotonic);
        s.wet[i & (scope_len - 1)].store(@bitCast(w), .monotonic);
    }

    /// Copy the newest `out.len` samples (oldest first) of input (`which` = 0) or wet (1).
    pub fn read(s: *const Scope, which: u1, out: []f32) void {
        const end = s.pos.load(.acquire);
        const src = if (which == 0) &s.input else &s.wet;
        const n: u32 = @intCast(@min(out.len, scope_len));
        for (out[0..n], 0..) |*o, k| o.* = @bitCast(src[(end -% n +% @as(u32, @intCast(k))) & (scope_len - 1)].load(.monotonic));
    }
};

const n_post = 6;

pub const Reverb = struct {
    fs: f64,
    geq: Geq,
    lines: [n_lines][]f32,
    line_mask: usize,
    wp: usize = 0,
    pre: [2][]f32,
    pre_mask: usize,
    pre_wp: usize = 0,
    ap: [2][4]Allpass,
    stages: [n_bands]VStage = [_]VStage{.{}} ** n_bands,
    /// Broadband per-line gain (the absorption filter's mean).
    loop_gain: VD = @splat(0),

    // smoothed state
    size: f64 = 0,
    size_target: f64 = 0,
    len_int: [n_lines]f64 = @splat(4),
    pinv_w: [n_bands][n_fit]f64 = undefined,
    a_size: f64,
    pre_cur: f64 = 0,
    a_pre: f64,
    a_par: f64,
    in_gain: f64 = 1,
    mix_d: f64 = 1,
    mix_w: f64 = 0,
    width: f64 = 1,
    er_gain: f64 = 0,
    late_gain: f64 = 0,
    out_gain: f64 = 1,
    er_lp: [2]f64 = .{ 0, 0 },
    er_lp_a: f64 = 0,
    er_scale: f64 = 1,
    mod_depth: f64 = 0,
    mod_depth_target: f64 = 0,
    diffusion: f32 = 0.6,
    lfo_c: V = @splat(1),
    lfo_s: V = @splat(0),
    lfo_cw: V = @splat(1),
    lfo_sw: V = @splat(0),
    last_character: f32 = -1,
    /// Wet tone: post-EQ (cut, cut, shelf, shelf), Brightness tilt, Vintage bandwidth.
    post: [2][n_post]Biquad = [_][n_post]Biquad{[_]Biquad{.{}} ** n_post} ** 2,
    post_key: [n_post + 1]f32 = @splat(-1),
    voice: Voice = undefined,
    t_mix_d: f64 = 1,
    t_mix_w: f64 = 0,
    t_in: f64 = 1,
    t_late: f64 = 0,
    t_er: f64 = 0,
    t_out: f64 = 1,
    t_pre: f64 = 0,
    dc: [2]f64 = .{ 0, 0 },
    dc_x: [2]f64 = .{ 0, 0 },
    dc_a: f64,
    late_onset: f64 = 0,
    late_onset_target: f64 = 0,
    xfeed: f64 = 0,
    side: f64 = 1,
    drive: f32 = 0,
    adaa_x: [2]f64 = .{ 0, 0 },
    adaa_f1: [2]f64 = .{ 0, 0 },
    // input envelope for ducking and the auto gate (automatic threshold)
    env: f64 = 0,
    env_peak: f64 = 0,
    env_atk: f64,
    env_rel: f64,
    peak_rel: f64,
    duck_gain: f64 = 1,
    gate_gain: f64 = 1,
    gate_left: u64 = 0,
    gate_rel: f64,

    // decay design bookkeeping
    design_key: [16]f32 = @splat(std.math.nan(f32)),
    counter: u64 = 0,
    last_design: u64 = 0,
    primed: bool = false,
    /// Wet RMS-ish level (dB) for meters, written per grid step.
    wet_level: f32 = -120,
    scope: Scope = .{},
    shimmer: shimmer_mod.Shimmer,
    shim_fb: [2]f32 = .{ 0, 0 },

    pub fn init(gpa: std.mem.Allocator, fs: f64) !Reverb {
        const max_line = @as(usize, @intFromFloat(@ceil((max_size_s * max_rel + max_mod_s) * fs))) + 8;
        const ln = std.math.ceilPowerOfTwoAssert(usize, max_line);
        var lines: [n_lines][]f32 = undefined;
        var made: usize = 0;
        errdefer for (lines[0..made]) |b| gpa.free(b);
        for (&lines) |*b| {
            b.* = try gpa.alloc(f32, ln);
            @memset(b.*, 0);
            made += 1;
        }
        const pn = std.math.ceilPowerOfTwoAssert(usize, @as(usize, @intFromFloat(@ceil((max_predelay_s + 0.5) * fs))) + 8);
        const pl = try gpa.alloc(f32, pn);
        errdefer gpa.free(pl);
        const pr = try gpa.alloc(f32, pn);
        errdefer gpa.free(pr);
        @memset(pl, 0);
        @memset(pr, 0);
        var ap: [2][4]Allpass = undefined;
        var ap_made: usize = 0;
        errdefer for (0..ap_made) |k| gpa.free(ap[k / 4][k % 4].buf);
        for (0..2) |c| for (0..4) |k| {
            const n: usize = @max(1, @as(usize, @intFromFloat(@round(ap_ms[c][k] * 0.001 * fs))));
            const b = try gpa.alloc(f32, n);
            @memset(b, 0);
            ap[c][k] = .{ .buf = b, .len = n };
            ap_made += 1;
        };
        return .{
            .fs = fs,
            .geq = Geq.init(fs),
            .lines = lines,
            .line_mask = ln - 1,
            .pre = .{ pl, pr },
            .pre_mask = pn - 1,
            .ap = ap,
            .a_size = @exp(-1.0 / (0.08 * fs)),
            .a_pre = @exp(-1.0 / (0.05 * fs)),
            .a_par = @exp(-1.0 / (0.005 * fs)),
            .env_atk = @exp(-1.0 / (0.002 * fs)),
            .env_rel = @exp(-1.0 / (0.12 * fs)),
            .peak_rel = @exp(-1.0 / (1.5 * fs)),
            .gate_rel = @exp(-1.0 / (0.03 * fs)),
            .dc_a = @exp(-2 * std.math.pi * 8 / fs),
            .shimmer = shimmer_mod.Shimmer.init(fs),
        };
    }

    pub fn deinit(r: *Reverb, gpa: std.mem.Allocator) void {
        for (r.lines) |b| gpa.free(b);
        gpa.free(r.pre[0]);
        gpa.free(r.pre[1]);
        for (&r.ap) |*ch| for (ch) |a| gpa.free(a.buf);
        r.* = undefined;
    }

    /// Latency in samples (none: the dry path is untouched).
    pub const latency: u32 = 0;

    fn lineLen(r: *const Reverb, i: usize) f64 {
        return @max(4, r.size * rel_len[i] * r.fs);
    }

    /// Redesign every line's absorption filter for the current decay curve.
    pub fn design(r: *Reverb, p: *const Params) void {
        const g = &r.geq;
        // target lengths (what the lines are gliding to), samples
        var d: [n_lines]f64 = undefined;
        for (&d, 0..) |*x, i| x.* = r.len_int[i];
        if (p.freeze) {
            for (&r.stages) |*s| {
                s.b0 = @splat(1);
                s.b1 = @splat(0);
                s.b2 = @splat(0);
                s.a1 = @splat(0);
                s.a2 = @splat(0);
            }
            r.loop_gain = @splat(1.0 - 2e-7);
            return;
        }
        // attenuation per sample (dB) at each fit frequency
        const modfrac = std.math.clamp(r.mod_depth_target / 1.5, 0, 1);
        var per: [n_fit]f64 = undefined;
        for (0..n_fit) |j| per[j] = if (p.freeze) 0 else -60.0 / (r.fs * decayTime(p, g.fit_hz[j]));
        // weight the fit for relative (T60) error: a 0.1 dB miss on a slow band matters more
        // than on a fast one (Schlecht & Habets 2017)
        var wts: [n_fit]f64 = undefined;
        var wmax: f64 = 0;
        for (0..n_fit) |j| {
            wts[j] = 1 / @max(@abs(per[j]), 1e-9);
            wmax = @max(wmax, wts[j]);
        }
        for (&wts) |*x| x.* = @sqrt(x.* / wmax);
        g.solve(&wts, &r.pinv_w);
        // the loop's ceiling: always lose a little, so rounding can never build up
        const ceiling: f64 = if (p.freeze) -2e-5 else -1e-4;
        var b0: [n_bands][n_lines]f64 = undefined;
        var b1 = b0;
        var b2 = b0;
        var a1 = b0;
        var a2 = b0;
        var lg: [n_lines]f64 = undefined;
        for (0..n_lines) |i| {
            // the fractional read's own HF loss (static fraction, or the average over the
            // modulation) is part of the loop: the filter applies only the rest
            const len_i = d[i] + @round(r.mod_depth_target * 64) / 64 + 2;
            const frac = len_i - @floor(len_i);
            var loss: [n_fit]f64 = undefined;
            for (0..n_fit) |j| loss[j] = (1 - modfrac) * g.hermLossDb(j, frac) + modfrac * g.interp_loss[j];
            var t: [n_fit]f64 = undefined;
            var mean: f64 = 0;
            for (0..n_fit) |j| {
                t[j] = @min(d[i] * per[j] - loss[j], ceiling - loss[j]);
                mean += t[j];
            }
            // baseline = the least-attenuated point, so the bands only cut: no boost ripple
            // where the target is a fraction of a dB
            mean = -std.math.inf(f64);
            for (t) |x| mean = @max(mean, x);
            var gains: [n_bands]f64 = @splat(0);
            var resid: [n_fit]f64 = undefined;
            for (0..n_fit) |j| resid[j] = t[j] - mean;
            var cs: [n_bands]eqm.Coefs = undefined;
            // least squares, then refine once against the true (non-linear) responses
            var iter: usize = 0;
            while (iter < 4) : (iter += 1) {
                for (0..n_bands) |k| {
                    var s: f64 = 0;
                    for (0..n_fit) |j| s += r.pinv_w[k][j] * resid[j];
                    gains[k] = std.math.clamp(gains[k] + s, -60, 24);
                    cs[k] = g.design(k, gains[k]);
                }
                var worst: f64 = 0;
                for (0..n_fit) |j| {
                    const y = mean + g.sumDbAt(&cs, j);
                    resid[j] = t[j] - y;
                    worst = @max(worst, @abs(resid[j]) / @max(@abs(t[j]), 1e-6));
                }
                if (worst < 0.01) break;
            }
            // stability: the loop (filters + the read) must lose energy at every fit frequency
            var peak: f64 = -1e9;
            for (0..n_fit) |j| peak = @max(peak, t[j] - resid[j] + loss[j]);
            const total = mean - @max(0, peak - ceiling);
            lg[i] = fastm.pow(f64, 10, total / 20);
            for (cs, 0..) |c, k| {
                b0[k][i] = c.b0;
                b1[k][i] = c.b1;
                b2[k][i] = c.b2;
                a1[k][i] = c.a1;
                a2[k][i] = c.a2;
            }
        }
        for (&r.stages, 0..) |*s, k| {
            s.b0 = b0[k];
            s.b1 = b1[k];
            s.b2 = b2[k];
            s.a1 = a1[k];
            s.a2 = a2[k];
        }
        r.loop_gain = lg;
    }

    fn keyOf(p: *const Params, size: f64, depth: f64) [16]f32 {
        return .{
            p.space_s,        p.decay_rate,      p.brightness, @floatFromInt(@intFromEnum(p.style)),
            p.eq_low_hz,      p.eq_low,          p.eq_mid_hz,  p.eq_mid,
            p.eq_mid_q,       p.eq_high_hz,      p.eq_high,    if (p.freeze) 1 else 0,
            @floatCast(size), @floatCast(depth), 0,            0,
        };
    }

    fn updatePost(r: *Reverb, p: *const Params) void {
        const v = r.voice;
        const k = [n_post + 1]f32{ p.post_lc_hz, p.post_hc_hz, p.post_low_db, p.post_high_db, p.brightness, @floatCast(v.bw_hz), @floatFromInt(@intFromEnum(p.style)) };
        if (std.mem.eql(f32, &k, &r.post_key)) return;
        r.post_key = k;
        const fs = r.fs;
        const cs = [n_post]eqm.Coefs{
            eqm.rbj(.hp2, @max(p.post_lc_hz, 10), 0, 0.7071, fs), // 10 Hz floor: no DC in the wet
            if (p.post_hc_hz < 19999) eqm.rbj(.lp2, @min(p.post_hc_hz, 0.45 * fs), 0, 0.7071, fs) else .{},
            if (p.post_low_db != 0) eqm.rbj(.ls, post_low_shelf_hz, p.post_low_db, 0.7071, fs) else .{},
            if (p.post_high_db != 0) eqm.rbj(.hs, post_high_shelf_hz, p.post_high_db, 0.7071, fs) else .{},
            if (p.brightness != 0) eqm.rbj(.hs, bright_tilt_hz, bright_tilt_db * std.math.clamp(p.brightness, -1, 1), 0.5, fs) else .{},
            if (v.bw_hz > 0) eqm.rbj(.lp2, @min(v.bw_hz, 0.45 * fs), 0, 0.6, fs) else .{},
        };
        const ramp: u32 = if (r.primed) 128 else 0;
        for (&r.post) |*ch| for (ch, cs) |*b, c| {
            b.set(c, ramp);
        };
    }

    /// Per-grid-step control: targets, LFO rates, filter designs.
    fn control(r: *Reverb, p: *const Params) void {
        // LFO amplitude correction (keeps the rotation on the unit circle; on the grid, so
        // the result does not depend on the block size)
        const e = r.lfo_c * r.lfo_c + r.lfo_s * r.lfo_s;
        const corr = @as(V, @splat(1.5)) - @as(V, @splat(0.5)) * e;
        r.lfo_c *= corr;
        r.lfo_s *= corr;
        const v = voiceOf(p.space_s, p.style);
        r.voice = v;
        r.size_target = sizeOf(p);
        for (&r.len_int, 0..) |*x, i| x.* = @max(4, @round(r.size_target * rel_len[i] * r.fs));
        const ch: f64 = std.math.clamp(p.character, 0, 1);
        // Freeze holds the tank exactly: the lines stop moving (a moving read loses HF), so the
        // loop is lossless; the chorus resumes on release.
        r.mod_depth_target = if (p.freeze) 0 else fastm.pow(f64, ch, 1.6) * max_mod_s * r.fs * @min(v.mod, 1.5);
        const rate_key: f32 = @floatCast(ch * v.mod);
        if (rate_key != r.last_character) {
            r.last_character = rate_key;
            var cw: [n_lines]f32 = undefined;
            var sw: [n_lines]f32 = undefined;
            for (0..n_lines) |i| {
                const w = 2 * std.math.pi * lfo_hz[i] * (0.35 + 0.9 * ch) * v.mod / r.fs;
                cw[i] = @floatCast(@cos(w));
                sw[i] = @floatCast(@sin(w));
            }
            r.lfo_cw = cw;
            r.lfo_sw = sw;
        }
        const th: f64 = std.math.clamp(p.thickness, 0, 1);
        const dist: f64 = std.math.clamp(p.distance, 0, 1);
        r.diffusion = @floatCast(std.math.clamp(v.diffusion * (0.7 + 0.45 * th) + 0.06 * dist, 0.2, 0.8));
        r.drive = @floatCast(@max(0, th - 0.5) * 2);
        // ER spread follows size and the room; Distance pulls the reflections together
        r.er_scale = (0.35 + 0.65 * r.size_target / 0.045) * v.er_spread * (1 - 0.45 * dist);
        const er_hz = 16000 * fastm.pow(f64, 3500.0 / 16000.0, dist);
        r.er_lp_a = @exp(-2 * std.math.pi * @min(er_hz, 0.45 * r.fs) / r.fs);
        // a far source: the tail builds up later
        r.late_onset_target = dist * 0.04 * @min(r.size_target / 0.045, 2.5) * r.fs;
        // width: cross-feed up to 50 %, then independent, then side boost
        const w: f64 = std.math.clamp(p.width, 0, 2);
        r.xfeed = if (w <= 0.5) 0.5 else @max(0, 1 - w);
        r.side = if (w <= 0.5) w / 0.5 else @max(1, w);
        // level targets
        const mix: f64 = std.math.clamp(p.mix, 0, 1);
        r.t_mix_d = if (p.wet_only) 0 else @cos(mix * std.math.pi / 2);
        r.t_mix_w = if (p.wet_only) 1 else @sin(mix * std.math.pi / 2);
        r.t_in = if (p.freeze) 0 else 1;
        // the tail's energy grows with the decay time, partly normalised (∝ √T)
        const t1k = decayTime(p, 1000);
        r.t_late = late_norm * fastm.pow(f64, @max(t1k, 0.1), -0.25) * (0.8 + 0.4 * dist);
        // Distance and Character set the early reflections (Pro-R has no separate ER level)
        r.t_er = 0.9 * v.er * (1.15 - 0.85 * dist) * (0.75 + 0.5 * @min(ch / 0.5, 1));
        r.t_out = fastm.pow(f64, 10, std.math.clamp(p.output_db, -60, 24) / 20);
        r.t_pre = std.math.clamp(p.predelay, 0, max_predelay_s * r.fs);
        if (!r.primed) {
            r.size = r.size_target;
            r.mix_d = r.t_mix_d;
            r.mix_w = r.t_mix_w;
            r.in_gain = r.t_in;
            r.late_gain = r.t_late;
            r.er_gain = r.t_er;
            r.out_gain = r.t_out;
            r.width = r.side;
            r.mod_depth = r.mod_depth_target;
            r.late_onset = r.late_onset_target;
            r.pre_cur = std.math.clamp(p.predelay, 0, max_predelay_s * r.fs);
        }
        const key = keyOf(p, r.size_target, r.mod_depth_target);
        if (!std.mem.eql(u8, std.mem.asBytes(&key), std.mem.asBytes(&r.design_key)) and
            (!r.primed or r.counter - r.last_design >= redesign_every))
        {
            r.design(p);
            r.design_key = key;
            r.last_design = r.counter;
        }
        r.updatePost(p);
    }

    pub fn reset(r: *Reverb) void {
        for (r.lines) |b| @memset(b, 0);
        @memset(r.pre[0], 0);
        @memset(r.pre[1], 0);
        for (&r.ap) |*c| for (c) |*a| @memset(a.buf, 0);
        for (&r.stages) |*s| {
            s.z1 = @splat(0);
            s.z2 = @splat(0);
        }
        for (&r.post) |*c| for (c) |*b| {
            b.z1 = 0;
            b.z2 = 0;
        };
        r.er_lp = .{ 0, 0 };
        r.dc = .{ 0, 0 };
        r.dc_x = .{ 0, 0 };
        r.adaa_x = .{ 0, 0 };
        r.adaa_f1 = .{ 0, 0 };
        r.env = 0;
        r.env_peak = 0;
        r.shimmer.reset();
        r.shim_fb = .{ 0, 0 };
    }

    inline fn readPre(r: *const Reverb, ch: usize, t: f64) f64 {
        const b = r.pre[ch];
        const ti: usize = @intFromFloat(@floor(t));
        const fr = t - @floor(t);
        const base = r.pre_wp + b.len - 1;
        const x0: f64 = b[(base - ti) & r.pre_mask];
        const x1: f64 = b[(base - ti - 1) & r.pre_mask];
        // For t < 1 sample, base + 1 would wrap to the stale slot at pre_wp; use linear there.
        // For all ER taps (≥ 4.3 ms) and pre-delay ≥ 1 sample, use 4-point Hermite to avoid
        // Nyquist dulling and pre-delay glide aliasing.
        if (ti == 0) return x0 + fr * (x1 - x0);
        const xm1: f64 = b[(base - ti + 1) & r.pre_mask];
        const x2: f64 = b[(base - ti - 2) & r.pre_mask];
        const c1 = 0.5 * (x1 - xm1);
        const c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
        return ((c3 * fr + c2) * fr + c1) * fr + x0;
    }

    pub fn process(r: *Reverb, p: *const Params, l: []f32, rr: []f32) void {
        var i: usize = 0;
        while (i < l.len) {
            const phase: usize = @intCast(r.counter % grid);
            if (phase == 0 or !r.primed) {
                r.control(p);
                r.primed = true;
            }
            const n = @min(l.len - i, grid - phase);
            r.run(p, l[i..][0..n], rr[i..][0..n]);
            i += n;
            r.counter += n;
        }
    }

    fn run(r: *Reverb, p: *const Params, l: []f32, rr: []f32) void {
        const fs = r.fs;
        const ap_ = r.a_par;
        const md = r.t_mix_d;
        const mw = r.t_mix_w;
        const in_t = r.t_in;
        const late_t = r.t_late;
        const er_t = r.t_er;
        const out_t = r.t_out;
        const pre_t = r.t_pre;
        const duck_db: f64 = std.math.clamp(p.duck_db, 0, 60);
        const hold: u64 = @intFromFloat(std.math.clamp(p.gate_hold_ms, 1, 5000) * 0.001 * fs);
        const drive = r.drive;
        const oL: V = comptime hadamardRow(1);
        const oR: V = comptime hadamardRow(2);
        const inj_sign: V = comptime hadamardRow(5);
        const even: @Vector(n_lines, bool) = comptime blk: {
            var e: [n_lines]bool = undefined;
            for (0..n_lines) |k| e[k] = k % 2 == 0;
            break :blk e;
        };
        var wet_acc: f64 = 0;
        const pos0 = r.scope.pos.load(.monotonic);
        for (l, rr, 0..) |*xl, *xr, si| {
            const dl: f64 = xl.*;
            const dr: f64 = xr.*;
            // smoothing
            r.size = r.size_target + r.a_size * (r.size - r.size_target);
            r.mod_depth = r.mod_depth_target + r.a_size * (r.mod_depth - r.mod_depth_target);
            r.late_onset = r.late_onset_target + r.a_pre * (r.late_onset - r.late_onset_target);
            r.pre_cur = pre_t + r.a_pre * (r.pre_cur - pre_t);
            r.in_gain = in_t + ap_ * (r.in_gain - in_t);
            r.mix_d = md + ap_ * (r.mix_d - md);
            r.mix_w = mw + ap_ * (r.mix_w - mw);
            r.width = r.side + ap_ * (r.width - r.side);
            r.er_gain = er_t + ap_ * (r.er_gain - er_t);
            r.late_gain = late_t + ap_ * (r.late_gain - late_t);
            r.out_gain = out_t + ap_ * (r.out_gain - out_t);

            // input cross-feed (Width below 100 %), then the pre-delay line (also the ER tap line)
            // DC blocker (8 Hz) on the reverb input: rooms do not ring at DC
            const din = [2]f64{ dl, dr };
            var hp: [2]f64 = undefined;
            for (0..2) |c| {
                hp[c] = r.dc_a * (r.dc[c] + din[c] - r.dc_x[c]);
                r.dc_x[c] = din[c];
                r.dc[c] = hp[c];
            }
            const xf = r.xfeed;
            const il = (1 - xf) * hp[0] + xf * hp[1];
            const ir = (1 - xf) * hp[1] + xf * hp[0];
            r.pre[0][r.pre_wp] = @floatCast(il * r.in_gain);
            r.pre[1][r.pre_wp] = @floatCast(ir * r.in_gain);
            r.pre_wp = (r.pre_wp + 1) & r.pre_mask;
            const pd = r.pre_cur;
            const pin = [2]f64{ r.readPre(0, pd + r.late_onset), r.readPre(1, pd + r.late_onset) };

            // early reflections
            var er: [2]f64 = .{ 0, 0 };
            if (r.er_gain > 1e-5) {
                for (0..2) |c| {
                    var s: f64 = 0;
                    for (er_ms[c], er_gain[c]) |ms, gk| s += gk * r.readPre(c, pd + ms * 0.001 * fs * r.er_scale);
                    // a far source: reflections duller
                    r.er_lp[c] = s + r.er_lp_a * (r.er_lp[c] - s);
                    er[c] = r.er_lp[c] * r.er_gain;
                }
            }

            // Thickness: input saturation (above 50 %, 1st-order ADAA tanh) + diffusion → injection
            const shimmer_on = p.style == .shimmer;
            var u: [2]f32 = undefined;
            for (0..2) |c| {
                const shim_in: f64 = if (shimmer_on) @as(f64, r.shim_fb[c]) * 0.28 else 0.0;
                const src_c = pin[c] + shim_in;
                var x: f32 = @floatCast(src_c);
                if (drive > 0) {
                    const g: f64 = 1.0 + 3.0 * @as(f64, drive);
                    const sat_y = adaaTanh(g * src_c, &r.adaa_x[c], &r.adaa_f1[c]) / g;
                    x = @floatCast((1.0 - @as(f64, drive)) * src_c + @as(f64, drive) * sat_y);
                } else {
                    r.adaa_x[c] = 0;
                    r.adaa_f1[c] = 0;
                }
                for (&r.ap[c]) |*a| x = a.tick(x, r.diffusion);
                u[c] = x;
            }
            const inj: V = @select(f32, even, @as(V, @splat(u[0])), @as(V, @splat(u[1]))) * inj_sign * @as(V, @splat(0.5));

            // read the lines (4-point Hermite at the modulated length)
            const depth: f32 = @floatCast(r.mod_depth);
            const ma: [n_lines]f32 = r.lfo_s * @as(V, @splat(depth));
            var y: [n_lines]f32 = undefined;
            for (0..n_lines) |k| {
                // integer once settled (no read loss on a static tail), gliding while Space moves
                const t = r.len_int[k] + (r.size - r.size_target) * rel_len[k] * fs + depth + 2 + ma[k];
                const b = r.lines[k];
                const ti: usize = @intFromFloat(@floor(t));
                const fr: f32 = @floatCast(t - @floor(t));
                const bs = r.wp + b.len;
                const xm1 = b[(bs - ti + 1) & r.line_mask];
                const x0 = b[(bs - ti) & r.line_mask];
                const x1 = b[(bs - ti - 1) & r.line_mask];
                const x2 = b[(bs - ti - 2) & r.line_mask];
                const c1 = 0.5 * (x1 - xm1);
                const c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2;
                const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
                y[k] = ((c3 * fr + c2) * fr + c1) * fr + x0;
            }
            // absorption
            var zd: VD = @floatCast(@as(V, y));
            for (&r.stages) |*s| zd = s.tick(zd);
            const z: V = @floatCast(zd * r.loop_gain);
            // late output taps
            const lateL: f64 = @reduce(.Add, z * oL) * 0.25;
            const lateR: f64 = @reduce(.Add, z * oR) * 0.25;
            if (shimmer_on) {
                const sh = r.shimmer.processSample(@floatCast(std.math.tanh(lateL)), @floatCast(std.math.tanh(lateR)), 12.0);
                r.shim_fb = sh;
            } else {
                r.shim_fb = .{ 0, 0 };
            }
            // feedback + injection
            const fa: [n_lines]f32 = wht(z) + inj;
            for (0..n_lines) |k| r.lines[k][r.wp] = fa[k];
            r.wp = (r.wp + 1) & r.line_mask;

            // LFOs (rotation; renormalised each grid step)
            const nc = r.lfo_c * r.lfo_cw - r.lfo_s * r.lfo_sw;
            r.lfo_s = r.lfo_s * r.lfo_cw + r.lfo_c * r.lfo_sw;
            r.lfo_c = nc;

            // wet: early + late, width (side gain), tone
            var wl = er[0] + r.late_gain * lateL;
            var wr = er[1] + r.late_gain * lateR;
            const m = 0.5 * (wl + wr);
            const sd = 0.5 * (wl - wr) * r.width;
            wl = m + sd;
            wr = m - sd;
            for (&r.post[0]) |*b| wl = b.tick(wl);
            for (&r.post[1]) |*b| wr = b.tick(wr);

            // input envelope: ducking and auto gate with an automatic threshold (−20 dB under
            // the recent peak, never below −60 dBFS)
            const lvl = @max(@abs(dl), @abs(dr));
            r.env = lvl + (if (lvl > r.env) r.env_atk else r.env_rel) * (r.env - lvl);
            r.env_peak = @max(lvl, r.peak_rel * r.env_peak);
            const thr = @max(1e-3, 0.1 * r.env_peak);
            var dg: f64 = 1;
            if (duck_db > 0 and r.env > thr) {
                const over = 20 * std.math.log10(r.env / thr);
                dg = fastm.pow(f64, 10, -duck_db * (1 - @exp(-over / 6)) / 20);
            }
            r.duck_gain = dg + (if (dg < r.duck_gain) r.env_atk else r.env_rel) * (r.duck_gain - dg);
            if (p.gate) {
                if (r.env > thr) r.gate_left = hold;
                const open: f64 = if (r.gate_left > 0) 1 else 0;
                if (r.gate_left > 0) r.gate_left -= 1;
                r.gate_gain = open + (if (open > r.gate_gain) r.env_atk else r.gate_rel) * (r.gate_gain - open);
            } else r.gate_gain = 1 + r.gate_rel * (r.gate_gain - 1);
            const og = r.out_gain * r.duck_gain * r.gate_gain;
            wl *= og;
            wr *= og;
            wet_acc += wl * wl + wr * wr;
            r.scope.put(pos0 +% @as(u32, @intCast(si)), @floatCast(0.5 * (dl + dr)), @floatCast(0.5 * (wl + wr)));

            xl.* = @floatCast(r.mix_d * dl + r.mix_w * wl);
            xr.* = @floatCast(r.mix_d * dr + r.mix_w * wr);
        }
        r.scope.pos.store(pos0 +% @as(u32, @intCast(l.len)), .release);
        const ms = wet_acc / @as(f64, @floatFromInt(@max(l.len, 1))) / 2;
        r.wet_level = @floatCast(if (ms > 1e-12) 10 * std.math.log10(ms) else -120);
    }
};

// ---------------------------------------------------------------- display data (UI thread)

/// Points of the display curves, log-spaced 20 Hz … 20 kHz (the UI's graph mapping).
pub const view_bins = 96;
pub fn viewFreq(i: usize) f64 {
    return 20.0 * fastm.pow(f64, 1000.0, @as(f64, @floatFromInt(i)) / @as(f64, view_bins - 1));
}

/// Curves the panel draws: the user's decay-rate EQ (ratio), the effective decay
/// (T60(f) / (Space × Decay rate), room voicing and Brightness included), the post-EQ (dB).
pub fn viewCurves(p: *const Params, fs: f64, decay_eq: *[view_bins]f32, decay_eff: *[view_bins]f32, post_db: *[view_bins]f32) void {
    const base: f64 = @as(f64, std.math.clamp(p.space_s, 0.05, 30)) * std.math.clamp(p.decay_rate, 0.1, 10);
    for (0..view_bins) |i| {
        const f = viewFreq(i);
        decay_eq[i] = @floatCast(decayEqRatio(p, f));
        decay_eff[i] = @floatCast(decayTime(p, f) / base);
        post_db[i] = @floatCast(postEqDb(p, @min(f, 0.45 * fs), fs));
    }
}

/// Live analysis state of one reverb panel: the wet spectrum and its decay trails.
pub const ViewState = struct {
    pos: u32 = 0,
    primed: bool = false,
    spec_db: [view_bins]f32 = @splat(-120),
    trail_db: [view_bins]f32 = @splat(-120),
};

const view_fft = 2048;

/// Update `st` from the scope: Hann-windowed FFT of the newest wet samples into the view bins
/// (a full-scale sine reads 0 dB), and trails that fall at the decay rate of each frequency
/// (60 dB per T60(f)), aged by the audio time that passed (the scope's sample counter), so a
/// stopped transport freezes them and nothing moves on its own (D36: data, not animation).
pub fn analyze(scope: *const Scope, fs: f64, p: *const Params, st: *ViewState) void {
    const fft = @import("fft.zig");
    fft.ensure();
    var x: [view_fft]f32 = undefined;
    scope.read(1, &x);
    const pos = scope.pos.load(.acquire);
    for (&x, 0..) |*v, i| v.* *= @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / view_fft));
    var xr: [view_fft / 2 + 1]f32 = undefined;
    var xi: [view_fft / 2 + 1]f32 = undefined;
    var zr: [view_fft / 2]f32 = undefined;
    var zi: [view_fft / 2]f32 = undefined;
    fft.forward(&x, &xr, &xi, &zr, &zi);
    const norm = fastm.pow(f64, 4.0 / @as(f64, view_fft), 2);
    const hz_per_bin = fs / view_fft;
    const elapsed: f64 = if (st.primed) @as(f64, @floatFromInt(pos -% st.pos)) / fs else 0;
    st.pos = pos;
    st.primed = true;
    for (0..view_bins) |b| {
        const f = viewFreq(b);
        const lo = f / fastm.pow(f64, 1000.0, 0.5 / @as(f64, view_bins - 1));
        const hi = f * fastm.pow(f64, 1000.0, 0.5 / @as(f64, view_bins - 1));
        var k0: usize = @intFromFloat(@max(1, @floor(lo / hz_per_bin)));
        var k1: usize = @intFromFloat(@max(1, @ceil(hi / hz_per_bin)));
        k0 = @min(k0, view_fft / 2);
        k1 = @min(@max(k1, k0 + 1), view_fft / 2 + 1);
        var pw: f64 = 0;
        for (k0..k1) |k| pw = @max(pw, @as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k]);
        const db: f32 = @floatCast(if (pw * norm > 1e-14) 10 * std.math.log10(pw * norm) else -140);
        st.spec_db[b] = db;
        const fall: f32 = @floatCast(60 * @min(elapsed, 1) / decayTime(p, f));
        st.trail_db[b] = @max(db, st.trail_db[b] - fall);
    }
}

test "reverb view: a full-scale sine reads 0 dB in its bin; trails fall at the decay rate" {
    var sc: Scope = .{};
    const fs = 48000.0;
    const f0 = viewFreq(48);
    for (0..scope_len) |i| sc.put(@intCast(i), 0, @floatCast(@sin(2 * std.math.pi * f0 * @as(f64, @floatFromInt(i)) / fs)));
    sc.pos.store(scope_len, .release);
    var st: ViewState = .{};
    const p: Params = .{ .space_s = 2, .character = 0 };
    analyze(&sc, fs, &p, &st);
    try std.testing.expectApproxEqAbs(@as(f32, 0), st.spec_db[48], 0.5);
    try std.testing.expect(st.spec_db[30] < -40);
    // silence for 0.5 s of audio: the trail at that bin falls by 60·0.5/T60
    for (0..scope_len) |i| sc.put(@intCast(scope_len + i), 0, 0);
    sc.pos.store(scope_len + 24000, .release);
    analyze(&sc, fs, &p, &st);
    const want: f32 = @floatCast(-60 * 0.5 / decayTime(&p, f0));
    try std.testing.expectApproxEqAbs(want, st.trail_db[48], 0.6);
}

/// Map the device's real-valued param table (core.fx.reverb) to DSP params. `bpm` / `bpb`
/// resolve the tempo-synced pre-delay.
pub fn paramsOf(p: *const [core.fx.max_params]f32, bpm: f64, bpb: u8, fs: f64) Params {
    const R = core.fx.reverb;
    const sync: usize = @intFromFloat(std.math.clamp(@round(p[R.predelay_sync]), 0, @as(f32, @floatFromInt(core.fx.predelay_syncs.len - 1))));
    const pre_s: f64 = if (sync > 0)
        core.fx.predelaySyncQuarters(sync) * 60.0 / @max(bpm, 1) * std.math.clamp(p[R.predelay_offset], 0.5, 2)
    else
        p[R.predelay] * 0.001;
    _ = bpb;
    return .{
        .space_s = p[R.space],
        .decay_rate = p[R.decay_rate],
        .style = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(p[R.style]), 0, @as(f32, @floatFromInt(Style.names.len - 1)))))),
        .predelay = @min(pre_s, max_predelay_s) * fs,
        .character = p[R.character],
        .thickness = p[R.thickness],
        .distance = p[R.distance],
        .brightness = p[R.brightness],
        .width = p[R.width],
        .duck_db = p[R.ducking],
        .gate = p[R.gate] >= 0.5,
        .gate_hold_ms = p[R.gate_hold],
        .freeze = p[R.freeze] >= 0.5,
        .mix = p[R.mix],
        .wet_only = p[R.wet_only] >= 0.5,
        .output_db = p[R.output],
        .eq_low_hz = p[R.eq_low_hz],
        .eq_low = p[R.eq_low],
        .eq_mid_hz = p[R.eq_mid_hz],
        .eq_mid = p[R.eq_mid],
        .eq_mid_q = p[R.eq_mid_q],
        .eq_high_hz = p[R.eq_high_hz],
        .eq_high = p[R.eq_high],
        .post_lc_hz = p[R.post_lc],
        .post_hc_hz = p[R.post_hc],
        .post_low_db = p[R.post_low],
        .post_high_db = p[R.post_high],
    };
}

comptime {
    std.debug.assert(Style.names.len == @typeInfo(Style).@"enum".fields.len);
}

test {
    _ = @import("reverb_test.zig");
}
