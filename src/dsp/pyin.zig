//! Realtime pYIN pitch detector (M5 pitch correction, docs/m5/pitch.md).
//!
//! Built from the published papers, no code copied:
//!  - de Cheveigné & Kawahara 2002, "YIN, a fundamental frequency estimator for speech and
//!    music": difference function d(τ), cumulative-mean-normalised d'(τ), parabolic refinement.
//!  - Mauch & Dixon 2014, "pYIN: a fundamental frequency estimator using probabilistic threshold
//!    distributions": instead of one threshold, a Beta prior over 100 thresholds turns each
//!    frame into a set of (period, probability) candidates; an HMM over (pitch bin × voiced /
//!    unvoiced) states then picks the pitch track and the voicing decision.
//!
//! Realtime changes to the paper (offline Viterbi needs the whole file):
//!  - the HMM runs as a forward filter (posterior given the past only); the pitch is the
//!    candidate nearest the most probable voiced bin, voiced when P(voiced) > 0.5;
//!  - d(τ) comes from one cross-correlation via the real FFT (`fft.zig`) plus prefix sums of
//!    energy, so a frame costs three FFTs instead of W·τmax multiply-adds.
//!
//! Frames: integration window W = 512 samples at 48 kHz (scaled with the rate), lags up to
//! fs/fmin, hop 256 (scaled). Every input sample goes through `push`; a frame is analysed
//! every `hop` samples, so the result does not depend on the host's block size.
//! RT-safe after `init` (which needs `fft.ensure()` done): no allocation, no locks.
const std = @import("std");
const fft = @import("fft.zig");

pub const fmin_default: f64 = 70;
pub const fmax_default: f64 = 1600;

/// Pitch bins of the HMM: 5 per semitone (20 cents) from `fmin`.
pub const bins_per_semitone = 5;
pub const max_bins = 300;
/// Largest pitch jump between frames, in bins, and voicing switch probability (pYIN values).
const trans_width = 25;
const p_switch: f32 = 0.01;
/// Share of candidate mass the HMM trusts as voiced evidence (pYIN "yin trust").
const yin_trust: f32 = 0.5;
/// Probability given to the global minimum for thresholds with no dip below them.
const p_abs_min: f32 = 0.01;
const n_thresh = 100;
/// Frames quieter than this (RMS, linear) carry no pitch evidence.
const silence_rms: f64 = 1e-4; // −80 dBFS

const max_cands = 32;
const ring_len = 8192; // ≥ W + τmax at 192 kHz
const max_fft = fft.max_n;

pub const Candidate = struct { f0: f32, p: f32 };

pub const Frame = struct {
    /// Sample index (of the input stream) the frame describes: the middle of the compared span.
    center: i64 = 0,
    /// Fundamental in Hz (0 when no pitch was ever seen).
    f0: f32 = 0,
    voiced: bool = false,
    /// Posterior voicing probability.
    p_voiced: f32 = 0,
    /// Candidate mass this frame (sum of threshold probabilities, 0..1).
    p_cands: f32 = 0,
    /// The most probable voiced pitch this frame even when `voiced` is false (0 = none seen):
    /// lets a calibrated voicing decision (Tune, `calib.zig`) use frames the HMM called unvoiced.
    cand_f0: f32 = 0,
};

pub const Detector = struct {
    fs: f64 = 48_000,
    w: usize = 512,
    tau_min: usize = 30,
    tau_max: usize = 686,
    hop: usize = 256,
    n: usize = 2048,
    fmin: f64 = fmin_default,
    n_bins: usize = 0,

    /// Samples pushed so far.
    count: i64 = 0,
    since: usize = 0,
    ring: [ring_len]f32 = undefined,

    thresh_p: [n_thresh]f32 = undefined,
    tri: [2 * trans_width + 1]f32 = undefined,

    seg: [max_fft]f32 = undefined,
    win: [max_fft]f32 = undefined,
    ar: [max_fft / 2 + 1]f32 = undefined,
    ai: [max_fft / 2 + 1]f32 = undefined,
    br: [max_fft / 2 + 1]f32 = undefined,
    bi: [max_fft / 2 + 1]f32 = undefined,
    zr: [max_fft / 2]f32 = undefined,
    zi: [max_fft / 2]f32 = undefined,
    cor: [max_fft]f32 = undefined,
    pre: [ring_len + 1]f64 = undefined,
    dp: [ring_len]f32 = undefined,

    cands: [max_cands]Candidate = undefined,
    n_cands: usize = 0,

    /// Forward probabilities: [0, n_bins) voiced, [n_bins, 2·n_bins) unvoiced.
    alpha: [2 * max_bins]f32 = undefined,
    tmp: [2 * max_bins]f32 = undefined,
    obs: [2 * max_bins]f32 = undefined,

    last: Frame = .{},
    frames: u64 = 0,

    /// Set up for sample rate `fs` (control thread). `fft.ensure()` must have run.
    pub fn init(d: *Detector, fs: f64) void {
        d.* = .{};
        d.configure(fs, fmin_default, fmax_default);
    }

    fn configure(d: *Detector, fs: f64, fmin: f64, fmax: f64) void {
        const k = fs / 48_000.0;
        d.fs = fs;
        d.fmin = fmin;
        d.w = @intFromFloat(@round(512 * k));
        d.hop = @max(1, @as(usize, @intFromFloat(@round(256 * k))));
        d.tau_max = @intFromFloat(@ceil(fs / fmin));
        d.tau_min = @max(2, @as(usize, @intFromFloat(@floor(fs / fmax))));
        const need = d.w + d.tau_max + 1;
        std.debug.assert(need <= ring_len);
        d.n = std.math.ceilPowerOfTwo(usize, need) catch unreachable;
        std.debug.assert(d.n <= max_fft);
        d.n_bins = @min(max_bins, @as(usize, @intFromFloat(@floor(12 * bins_per_semitone * @log2(fmax / fmin)))) + 1);
        @memset(&d.ring, 0);
        // Beta(2, 18) prior over thresholds 0.01 .. 1.00 (pYIN's mean-0.1 distribution).
        var sum: f64 = 0;
        for (0..n_thresh) |i| {
            const s: f64 = @as(f64, @floatFromInt(i + 1)) / n_thresh;
            const v = s * std.math.pow(f64, 1 - s, 17);
            d.thresh_p[i] = @floatCast(v);
            sum += v;
        }
        for (&d.thresh_p) |*v| v.* = @floatCast(v.* / sum);
        // Triangular pitch-transition kernel.
        var ts: f32 = 0;
        for (&d.tri, 0..) |*v, i| {
            const dist: f32 = @floatFromInt(@abs(@as(i32, @intCast(i)) - trans_width));
            v.* = @as(f32, trans_width + 1) - dist;
            ts += v.*;
        }
        for (&d.tri) |*v| v.* /= ts;
        const nb = d.n_bins;
        for (d.alpha[0 .. 2 * nb]) |*v| v.* = 1 / @as(f32, @floatFromInt(2 * nb));
        d.last = .{};
    }

    /// Lag (samples) between the newest input sample and the centre of the frame it closes,
    /// for a period of `tau` samples.
    pub fn centerLag(d: *const Detector, tau: f64) f64 {
        const span: f64 = @floatFromInt(d.w + d.tau_max);
        return span - (@as(f64, @floatFromInt(d.w)) + tau) / 2;
    }

    /// Feed one sample. Returns true when a new frame was analysed (`last` updated).
    pub fn push(d: *Detector, x: f32) bool {
        d.ring[@as(usize, @intCast(@mod(d.count, ring_len)))] = x;
        d.count += 1;
        d.since += 1;
        if (d.since < d.hop) return false;
        d.since = 0;
        if (d.count < @as(i64, @intCast(d.w + d.tau_max))) return false;
        d.analyse();
        return true;
    }

    fn analyse(d: *Detector) void {
        const span = d.w + d.tau_max;
        const n = d.n;
        const start = d.count - @as(i64, @intCast(span));
        // seg = last `span` samples, zero padded to n
        for (0..span) |i| d.seg[i] = d.ring[@as(usize, @intCast(@mod(start + @as(i64, @intCast(i)), ring_len)))];
        @memset(d.seg[span..n], 0);
        // prefix sums of energy (f64) for E(τ) = Σ_{j<W} x_{j+τ}²
        d.pre[0] = 0;
        for (0..span) |i| d.pre[i + 1] = d.pre[i] + @as(f64, d.seg[i]) * d.seg[i];
        const ea = d.pre[d.w];
        const rms = @sqrt(ea / @as(f64, @floatFromInt(d.w)));

        d.n_cands = 0;
        if (rms > silence_rms) {
            // c(τ) = Σ_{j<W} a_j x_{j+τ}: conj(A)·B, inverse.
            @memcpy(d.win[0..d.w], d.seg[0..d.w]);
            @memset(d.win[d.w..n], 0);
            fft.forward(d.win[0..n], &d.ar, &d.ai, &d.zr, &d.zi);
            fft.forward(d.seg[0..n], &d.br, &d.bi, &d.zr, &d.zi);
            for (0..n / 2 + 1) |k| {
                const re = d.ar[k] * d.br[k] + d.ai[k] * d.bi[k];
                const im = d.ar[k] * d.bi[k] - d.ai[k] * d.br[k];
                d.ar[k] = re;
                d.ai[k] = im;
            }
            fft.inverse(d.ar[0 .. n / 2 + 1], d.ai[0 .. n / 2 + 1], d.cor[0..n], &d.zr, &d.zi);
            // d'(τ), cumulative mean normalised
            d.dp[0] = 1;
            var run: f64 = 0;
            for (1..d.tau_max + 1) |tau| {
                const et = d.pre[tau + d.w] - d.pre[tau];
                const df = @max(0, ea + et - 2 * @as(f64, d.cor[tau]));
                run += df;
                d.dp[tau] = if (run > 0) @floatCast(df * @as(f64, @floatFromInt(tau)) / run) else 1;
            }
            d.candidates();
        }
        d.hmm();
    }

    /// pYIN stage 1: threshold distribution → (period, probability) candidates.
    fn candidates(d: *Detector) void {
        // local minima of d' in [tau_min, tau_max), in lag order
        var mins: [max_cands]usize = undefined;
        var nm: usize = 0;
        var gmin: usize = d.tau_min;
        var tau = d.tau_min;
        while (tau < d.tau_max) : (tau += 1) {
            const v = d.dp[tau];
            if (v < d.dp[gmin]) gmin = tau;
            if (v < d.dp[tau - 1] and v <= d.dp[tau + 1] and nm < max_cands) {
                mins[nm] = tau;
                nm += 1;
            }
        }
        var probs: [max_cands]f32 = @splat(0);
        var p_global: f32 = 0;
        for (0..n_thresh) |i| {
            const s: f32 = @as(f32, @floatFromInt(i + 1)) / n_thresh;
            // the first minimum below s (in lag order)
            var k: usize = 0;
            while (k < nm and d.dp[mins[k]] >= s) k += 1;
            if (k < nm) {
                probs[k] += d.thresh_p[i];
            } else p_global += d.thresh_p[i] * p_abs_min;
        }
        d.n_cands = 0;
        for (0..nm) |k| if (probs[k] > 0) d.addCand(mins[k], probs[k]);
        if (p_global > 0) {
            // merge with an existing candidate at the same lag
            for (d.cands[0..d.n_cands]) |*c| {
                if (@abs(c.f0 - d.refineF0(gmin)) < 1e-3) {
                    c.p += p_global;
                    return;
                }
            }
            d.addCand(gmin, p_global);
        }
    }

    fn refineF0(d: *const Detector, tau: usize) f32 {
        var t: f64 = @floatFromInt(tau);
        if (tau > 1 and tau < d.tau_max) {
            const a: f64 = d.dp[tau - 1];
            const b: f64 = d.dp[tau];
            const c: f64 = d.dp[tau + 1];
            const den = a - 2 * b + c;
            if (den > 1e-12) t += std.math.clamp(0.5 * (a - c) / den, -0.5, 0.5);
        }
        return @floatCast(d.fs / t);
    }

    fn addCand(d: *Detector, tau: usize, p: f32) void {
        if (d.n_cands >= max_cands) return;
        d.cands[d.n_cands] = .{ .f0 = d.refineF0(tau), .p = p };
        d.n_cands += 1;
    }

    fn binOf(d: *const Detector, f0: f32) ?usize {
        const x = 12 * bins_per_semitone * @log2(@as(f64, f0) / d.fmin);
        const b = @round(x);
        if (b < 0 or b >= @as(f64, @floatFromInt(d.n_bins))) return null;
        return @intFromFloat(b);
    }

    fn binHz(d: *const Detector, b: usize) f64 {
        return d.fmin * std.math.pow(f64, 2, @as(f64, @floatFromInt(b)) / (12 * bins_per_semitone));
    }

    /// pYIN stage 2 as a forward filter.
    fn hmm(d: *Detector) void {
        const nb = d.n_bins;
        // observation probabilities
        var mass: f32 = 0;
        @memset(d.obs[0..nb], 0);
        for (d.cands[0..d.n_cands]) |c| {
            const b = d.binOf(c.f0) orelse continue;
            d.obs[b] += c.p * yin_trust;
            mass += c.p;
        }
        const unv = (1 - yin_trust * mass) / @as(f32, @floatFromInt(nb));
        @memset(d.obs[nb .. 2 * nb], unv);
        // predict: banded pitch transition within each voicing layer, then voicing switch
        for (0..2) |layer| {
            const src = d.alpha[layer * nb ..][0..nb];
            const dst = d.tmp[layer * nb ..][0..nb];
            for (0..nb) |j| {
                var acc: f32 = 0;
                const lo = if (j >= trans_width) j - trans_width else 0;
                const hi = @min(nb - 1, j + trans_width);
                for (lo..hi + 1) |i| acc += src[i] * d.tri[i + trans_width - j];
                dst[j] = acc;
            }
        }
        var sum: f32 = 0;
        var pv: f32 = 0;
        for (0..nb) |j| {
            const v = d.tmp[j];
            const u = d.tmp[nb + j];
            d.alpha[j] = ((1 - p_switch) * v + p_switch * u) * d.obs[j];
            d.alpha[nb + j] = ((1 - p_switch) * u + p_switch * v) * d.obs[nb + j];
            sum += d.alpha[j] + d.alpha[nb + j];
        }
        if (!(sum > 1e-30)) {
            for (d.alpha[0 .. 2 * nb]) |*v| v.* = 1 / @as(f32, @floatFromInt(2 * nb));
            sum = 1;
        } else {
            for (d.alpha[0 .. 2 * nb]) |*v| v.* /= sum;
        }
        var best: usize = 0;
        for (0..nb) |j| {
            pv += d.alpha[j];
            if (d.alpha[j] > d.alpha[best]) best = j;
        }
        var fr: Frame = .{ .p_voiced = pv, .p_cands = mass, .f0 = d.last.f0 };
        fr.voiced = pv > 0.5;
        if (d.n_cands > 0) {
            // the candidate nearest the best bin (within a semitone); else the bin centre
            const hz = d.binHz(best);
            var bestc: ?Candidate = null;
            var bd: f64 = 1.0;
            for (d.cands[0..d.n_cands]) |c| {
                const dist = @abs(12 * @log2(@as(f64, c.f0) / hz));
                if (dist < bd) {
                    bd = dist;
                    bestc = c;
                }
            }
            fr.cand_f0 = if (bestc) |c| c.f0 else @floatCast(hz);
        } else fr.cand_f0 = 0;
        if (fr.voiced) fr.f0 = if (fr.cand_f0 > 0) fr.cand_f0 else @floatCast(d.binHz(best));
        const tau = if (fr.f0 > 0) d.fs / fr.f0 else @as(f64, @floatFromInt(d.tau_max));
        fr.center = d.count - @as(i64, @intFromFloat(@round(d.centerLag(tau))));
        d.last = fr;
        d.frames += 1;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn cents(a: f64, b: f64) f64 {
    return 1200 * @log2(a / b);
}

const Stats = struct { voiced: usize = 0, frames: usize = 0, max_err: f64 = 0, sum_err: f64 = 0 };

/// Run `gen(t)` (t in samples) through a detector; compare voiced frames with `truth(center)`.
fn runDet(d: *Detector, len: usize, ctx: anytype, skip: usize) Stats {
    var st: Stats = .{};
    for (0..len) |i| {
        if (d.push(ctx.gen(i))) {
            if (i < skip) continue;
            st.frames += 1;
            if (d.last.voiced) {
                st.voiced += 1;
                if (ctx.truth(d.last.center)) |f| {
                    const e = @abs(cents(d.last.f0, f));
                    st.max_err = @max(st.max_err, e);
                    st.sum_err += e;
                }
            }
        }
    }
    return st;
}

const Tone = struct {
    fs: f64,
    f: f64,
    harm: bool = false,
    pub fn gen(c: Tone, i: usize) f32 {
        const t: f64 = @floatFromInt(i);
        const ph = 2 * std.math.pi * c.f * t / c.fs;
        if (!c.harm) return @floatCast(0.5 * @sin(ph));
        // a vowel-ish harmonic tone: falling partial amplitudes, weak fundamental
        var s: f64 = 0;
        var k: f64 = 1;
        while (k < 12) : (k += 1) s += (if (k == 1) 0.3 else 1.0 / k) * @sin(k * ph + k * 0.7);
        return @floatCast(0.2 * s);
    }
    pub fn truth(c: Tone, _: i64) ?f64 {
        return c.f;
    }
};

test "pyin: sines and harmonic tones across the range are found within 2 cents" {
    fft.ensure();
    const d = try testing.allocator.create(Detector);
    defer testing.allocator.destroy(d);
    for ([_]f64{ 44_100, 48_000, 96_000 }) |fs| {
        for ([_]f64{ 82.4, 110, 196, 261.63, 440, 880, 1318.5 }) |f| {
            for ([_]bool{ false, true }) |harm| {
                d.init(fs);
                const n: usize = @intFromFloat(fs * 0.5);
                const st = runDet(d, n, Tone{ .fs = fs, .f = f, .harm = harm }, @intFromFloat(fs * 0.05));
                try testing.expect(st.frames > 0);
                // every frame after the first 50 ms is voiced and on pitch
                try testing.expectEqual(st.frames, st.voiced);
                testing.expect(st.max_err < 2) catch |e| {
                    std.debug.print("fs {d} f {d} harm {} max err {d:.3} cents\n", .{ fs, f, harm, st.max_err });
                    return e;
                };
            }
        }
    }
}

const Vibrato = struct {
    fs: f64,
    f: f64,
    depth_cents: f64,
    rate: f64,
    pub fn inst(c: Vibrato, t: f64) f64 {
        return c.f * std.math.pow(f64, 2, c.depth_cents / 1200 * @sin(2 * std.math.pi * c.rate * t / c.fs));
    }
    pub fn truth(c: Vibrato, center: i64) ?f64 {
        return c.inst(@floatFromInt(center));
    }
};

/// Pre-rendered signal + truth function.
const Buf = struct {
    x: []const f32,
    vib: ?Vibrato = null,
    pub fn gen(c: Buf, i: usize) f32 {
        return c.x[i];
    }
    pub fn truth(c: Buf, center: i64) ?f64 {
        return if (c.vib) |v| v.truth(center) else null;
    }
};

pub fn renderVibrato(x: []f32, v: Vibrato, amp: f32) void {
    var ph: f64 = 0;
    for (x, 0..) |*s, i| {
        s.* = amp * @as(f32, @floatCast(@sin(ph)));
        ph += 2 * std.math.pi * v.inst(@floatFromInt(i)) / v.fs;
    }
}

test "pyin: vibrato (±100 cents, 5.5 Hz) is tracked within 15 cents" {
    fft.ensure();
    const d = try testing.allocator.create(Detector);
    defer testing.allocator.destroy(d);
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    const v: Vibrato = .{ .fs = fs, .f = 220, .depth_cents = 100, .rate = 5.5 };
    renderVibrato(x, v, 0.5);
    d.init(fs);
    const st = runDet(d, x.len, Buf{ .x = x, .vib = v }, 2400);
    try testing.expectEqual(st.frames, st.voiced);
    std.debug.print("\n[pyin] vibrato ±100 c @5.5 Hz: max err {d:.2} c, mean {d:.2} c over {d} frames\n", .{ st.max_err, st.sum_err / @as(f64, @floatFromInt(st.voiced)), st.voiced });
    try testing.expect(st.max_err < 15);
}

test "pyin: white noise and silence give no pitch" {
    fft.ensure();
    const d = try testing.allocator.create(Detector);
    defer testing.allocator.destroy(d);
    const x = try testing.allocator.alloc(f32, 48_000 * 3);
    defer testing.allocator.free(x);
    var prng = std.Random.DefaultPrng.init(11);
    for ([_]f32{ 0.5, 0.05, 0.001 }) |amp| {
        for (x) |*s| s.* = amp * (prng.random().float(f32) * 2 - 1);
        d.init(48_000);
        const st = runDet(d, x.len, Buf{ .x = x }, 0);
        std.debug.print("[pyin] white noise amp {d}: {d}/{d} frames voiced\n", .{ amp, st.voiced, st.frames });
        try testing.expectEqual(@as(usize, 0), st.voiced);
    }
    @memset(x, 0);
    d.init(48_000);
    const st = runDet(d, x.len, Buf{ .x = x }, 0);
    try testing.expectEqual(@as(usize, 0), st.voiced);
}

test "pyin: voicing follows tone → noise → tone within a few frames" {
    fft.ensure();
    const d = try testing.allocator.create(Detector);
    defer testing.allocator.destroy(d);
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 48_000 * 3);
    defer testing.allocator.free(x);
    var prng = std.Random.DefaultPrng.init(3);
    const tone: Tone = .{ .fs = fs, .f = 330, .harm = true };
    for (x, 0..) |*s, i| s.* = if (i >= 48_000 and i < 96_000) 0.2 * (prng.random().float(f32) * 2 - 1) else tone.gen(i);
    d.init(fs);
    var wrong: usize = 0;
    var frames: usize = 0;
    for (x, 0..) |s, i| if (d.push(s)) {
        const c = d.last.center;
        // ignore frames whose window straddles a boundary (plus 4 hops for the HMM to switch)
        const guard: i64 = @intCast(d.w + d.tau_max + 4 * d.hop);
        if (@abs(c - 48_000) < guard or @abs(c - 96_000) < guard or i < 4800) continue;
        frames += 1;
        const want = !(c >= 48_000 and c < 96_000);
        if (d.last.voiced != want) wrong += 1;
    };
    try testing.expect(frames > 400);
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "pyin: block size never matters (sample-driven)" {
    // push() is per sample, so this is structural; check two runs give identical frames anyway
    fft.ensure();
    const a = try testing.allocator.create(Detector);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(Detector);
    defer testing.allocator.destroy(b);
    a.init(48_000);
    b.init(48_000);
    const tone: Tone = .{ .fs = 48_000, .f = 247, .harm = true };
    for (0..24_000) |i| {
        const ra = a.push(tone.gen(i));
        const rb = b.push(tone.gen(i));
        try testing.expectEqual(ra, rb);
        if (ra) try testing.expectEqual(a.last, b.last);
    }
}
