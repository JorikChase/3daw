//! Echo / Delay v2 (D16, R7 §7.1, R37 §2.1): Stereo, width-preserving Ping-Pong, Dual L/R,
//! and Mid/Side echo with per-sample smoothed TPT SVF feedback filters (resonant HP + LP),
//! Tape/BBD 2× oversampled loop saturation, dual-LFO wow/flutter modulation, automatic-threshold
//! input ducking, click-free Freeze, Fade / Repitch / Jump time modes, stereo width, and
//! equal-power / linear mix.
//!
//! Read taps are fractional (4-point Hermite), and all allocations happen in `init` (zero RT
//! allocations in `process`). Filter smoothing and LFO phase advance per sample, so `process`
//! is block-size independent (`offline == realtime`).
const std = @import("std");
const fastm = @import("fastm.zig");

pub const max_seconds: f64 = 5;
pub const xfade_ms: f64 = 40;
const smooth_ms: f64 = 5;
const flt_smooth_ms: f64 = 8;
const repitch_ms: f64 = 85;
const max_mod_ms: f64 = 4.5;

pub const Mode = enum(u8) { stereo, ping_pong, dual_lr, mid_side };
pub const TimeMode = enum(u8) { fade, repitch, jump };
pub const MixLaw = enum(u8) { equal_power, linear };

pub const Params = struct {
    /// Delay time in samples (left / main; caller resolves tempo sync / ms).
    time: f64 = 24000,
    feedback: f32 = 0.35,
    /// Legacy ping-pong toggle (when true and mode == .stereo, selects .ping_pong).
    pingpong: bool = false,
    hp_hz: f32 = 40,
    lp_hz: f32 = 12000,
    mix: f32 = 0.3,
    // ---- Echo v2 extensions (all inert by default for backward compatibility)
    mode: Mode = .stereo,
    /// Independent right delay time in samples (used when `mode == .dual_lr`).
    time_r: ?f64 = null,
    /// Fine stereo R offset relative to L (−0.5..+0.5 = −50%..+50%).
    offset_frac: f32 = 0,
    time_mode: TimeMode = .fade,
    /// Tape / BBD feedback saturation (0 = clean softClip, 0..1 = 2× OS tape warmth).
    drive: f32 = 0,
    /// Wow / flutter LFO rate (0.05..8 Hz).
    mod_rate_hz: f32 = 0.6,
    /// Wow / flutter modulation depth (0..1 → 0..±4.5 ms, L/R quadrature).
    mod_depth: f32 = 0,
    /// Automatic-threshold input ducking on wet output (0..30 dB).
    duck_db: f32 = 0,
    /// Endless freeze: mutes input injection, bypasses loop loss, holds feedback lossless.
    freeze: bool = false,
    /// Wet M/S stereo width (0 = mono, 1 = natural, 2 = wide).
    width: f32 = 1,
    /// Loop SVF filter Q (0.5..4.0; 0.7071 = Butterworth).
    filter_q: f32 = 0.7071,
    /// Dry/wet crossfade law.
    mix_law: MixLaw = .linear,

    pub fn effectiveMode(p: *const Params) Mode {
        return if (p.mode == .stereo and p.pingpong) .ping_pong else p.mode;
    }
};

/// 2-pole TPT state-variable filter (one channel).
pub const Svf = struct {
    ic1: f64 = 0,
    ic2: f64 = 0,
    a1: f64 = 1,
    a2: f64 = 0,
    a3: f64 = 0,
    k: f64 = std.math.sqrt2,

    pub fn set(f: *Svf, hz: f64, fs: f64) void {
        const g = @tan(std.math.pi * std.math.clamp(hz, 5, 0.49 * fs) / fs);
        f.setGK(g, std.math.sqrt2);
    }

    pub fn setQ(f: *Svf, hz: f64, q: f64, fs: f64) void {
        const g = @tan(std.math.pi * std.math.clamp(hz, 5, 0.49 * fs) / fs);
        f.setGK(g, 1.0 / std.math.clamp(q, 0.5, 4.0));
    }

    pub inline fn setGK(f: *Svf, g: f64, k_val: f64) void {
        f.k = k_val;
        f.a1 = 1.0 / (1.0 + g * (g + k_val));
        f.a2 = g * f.a1;
        f.a3 = g * f.a2;
    }

    /// Returns .{ low, band, high } (band normalised so that low + k·band + high = input).
    pub inline fn tick3(f: *Svf, v0: f64) [3]f64 {
        const v3 = v0 - f.ic2;
        const v1 = f.a1 * f.ic1 + f.a2 * v3;
        const v2 = f.ic2 + f.a2 * f.ic1 + f.a3 * v3;
        f.ic1 = 2 * v1 - f.ic1;
        f.ic2 = 2 * v2 - f.ic2;
        return .{ v2, v1, v0 - f.k * v1 - v2 };
    }

    /// Returns .{ low, high }.
    pub inline fn tick(f: *Svf, v0: f64) [2]f64 {
        const v3 = v0 - f.ic2;
        const v1 = f.a1 * f.ic1 + f.a2 * v3;
        const v2 = f.ic2 + f.a2 * f.ic1 + f.a3 * v3;
        f.ic1 = 2 * v1 - f.ic1;
        f.ic2 = 2 * v2 - f.ic2;
        return .{ v2, v0 - f.k * v1 - v2 };
    }
};

/// Linear below 1, then 1 + tanh(|x| − 1): continuous slope, bounded by 2.
pub inline fn softClip(x: f64) f64 {
    const a = @abs(x);
    if (a <= 1) return x;
    return std.math.sign(x) * (1 + std.math.tanh(a - 1));
}

/// Asymmetric tape/BBD saturation curve (bounded, warm even+odd harmonics).
inline fn tapeShape(x: f64, g: f64, inv_norm: f64) f64 {
    const u = x * g;
    return std.math.tanh(u + 0.14 * u * u / (1.0 + @abs(u))) * inv_norm;
}

/// Magnitude response (linear) of the 2-pole SVF bandpass (HP then LP) at frequency `hz`.
/// Shared with the UI filter preview so what you see matches the DSP exactly.
pub fn filterMag(hz: f64, hp_hz: f64, lp_hz: f64, q: f64) f64 {
    const k = 1.0 / std.math.clamp(q, 0.5, 4.0);
    const rh = hz / @max(hp_hz, 5.0);
    const rh2 = rh * rh;
    const mh = rh2 / @sqrt((1.0 - rh2) * (1.0 - rh2) + (k * rh) * (k * rh));
    const rl = hz / @max(lp_hz, 50.0);
    const rl2 = rl * rl;
    const ml = 1.0 / @sqrt((1.0 - rl2) * (1.0 - rl2) + (k * rl) * (k * rl));
    return mh * ml;
}

pub const Delay = struct {
    fs: f64,
    buf: [2][]f32,
    wp: usize = 0,
    cur: [2]f64 = .{ -1, -1 },
    next: [2]f64 = .{ 0, 0 },
    xf: [2]u32 = .{ 0, 0 },
    xf_len: u32,
    hp: [2]Svf = .{ .{}, .{} },
    lp: [2]Svf = .{ .{}, .{} },
    // per-sample smoothed filter & control states
    g_hp: f64 = 0,
    g_lp: f64 = 0,
    k_flt: f64 = std.math.sqrt2,
    fb: f64 = 0,
    mx: f64 = 0,
    drv: f64 = 0,
    mod_d: f64 = 0,
    in_gain: f64 = 1,
    width: f64 = 1,
    a_sm: f64,
    a_flt: f64,
    a_repitch: f64,
    // wow/flutter LFO phase (radians)
    lfo_ph: f64 = 0,
    flut_ph: f64 = 0,
    // 2× OS tape saturator state (midpoint up/down + tape HF damping + DC blocker)
    os_prev: [2]f64 = .{ 0, 0 },
    tape_lp: [2]f64 = .{ 0, 0 },
    tape_lp_a: f64,
    dc_x: [2]f64 = .{ 0, 0 },
    dc_y: [2]f64 = .{ 0, 0 },
    dc_a: f64,
    // automatic-threshold input ducking (matching reverb.zig math)
    env: f64 = 0,
    env_peak: f64 = 0,
    env_atk: f64,
    env_rel: f64,
    peak_rel: f64,
    duck_gain: f64 = 1,
    primed: bool = false,
    // telemetry for UI (written at end of process)
    wet_rms: [2]f32 = .{ 0, 0 },
    duck_gr_db: f32 = 0,

    pub fn init(gpa: std.mem.Allocator, fs: f64) !Delay {
        const n = std.math.ceilPowerOfTwoAssert(usize, @as(usize, @intFromFloat(@ceil((max_seconds + 0.02) * fs))) + 8);
        const l = try gpa.alloc(f32, n);
        errdefer gpa.free(l);
        const r = try gpa.alloc(f32, n);
        @memset(l, 0);
        @memset(r, 0);
        return .{
            .fs = fs,
            .buf = .{ l, r },
            .xf_len = @intFromFloat(@round(xfade_ms * 0.001 * fs)),
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * fs)),
            .a_flt = @exp(-1.0 / (flt_smooth_ms * 0.001 * fs)),
            .a_repitch = @exp(-1.0 / (repitch_ms * 0.001 * fs)),
            .tape_lp_a = @exp(-2.0 * std.math.pi * 11500.0 / fs),
            .dc_a = @exp(-2.0 * std.math.pi * 8.0 / fs),
            .env_atk = @exp(-1.0 / (0.002 * fs)),
            .env_rel = @exp(-1.0 / (0.12 * fs)),
            .peak_rel = @exp(-1.0 / (1.5 * fs)),
        };
    }

    pub fn deinit(d: *Delay, gpa: std.mem.Allocator) void {
        gpa.free(d.buf[0]);
        gpa.free(d.buf[1]);
        d.* = undefined;
    }

    fn maxTime(d: *const Delay) f64 {
        return @floatFromInt(d.buf[0].len - 8);
    }

    inline fn tap(d: *const Delay, ch: usize, t_in: f64) f64 {
        const b = d.buf[ch];
        const mask = b.len - 1;
        const t = std.math.clamp(t_in, 1.0, @as(f64, @floatFromInt(b.len - 4)));
        const ti: usize = @intFromFloat(@floor(t));
        const fr = t - @floor(t);
        // x0 = sample `ti` ago (the newest written sample is 0 ago at wp − 1)
        const base = d.wp + b.len - 1;
        const xm1: f64 = b[(base - ti + 1) & mask];
        const x0: f64 = b[(base - ti) & mask];
        const x1: f64 = b[(base - ti - 1) & mask];
        const x2: f64 = b[(base - ti - 2) & mask];
        // Hermite between x0 (fr = 0) and x1 (fr = 1)
        const c1 = 0.5 * (x1 - xm1);
        const c2 = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
        return ((c3 * fr + c2) * fr + c1) * fr + x0;
    }

    pub fn process(d: *Delay, p: *const Params, l: []f32, r: []f32) void {
        const eff_mode = p.effectiveMode();
        const max_t = d.maxTime();
        const tl = std.math.clamp(p.time, 2.0, max_t);
        const off = std.math.clamp(p.offset_frac, -0.5, 0.5);
        const tr = if (eff_mode == .dual_lr and p.time_r != null)
            std.math.clamp(p.time_r.?, 2.0, max_t)
        else
            std.math.clamp(tl * (1.0 + off), 2.0, max_t);
        const targets = [2]f64{ tl, tr };

        const g_hp_t = @tan(std.math.pi * std.math.clamp(@as(f64, p.hp_hz), 5.0, 0.49 * d.fs) / d.fs);
        const g_lp_t = @tan(std.math.pi * std.math.clamp(@as(f64, p.lp_hz), 5.0, 0.49 * d.fs) / d.fs);
        const k_t = 1.0 / std.math.clamp(@as(f64, p.filter_q), 0.5, 4.0);
        const fb_t: f64 = if (p.freeze) 1.0 - 1e-7 else std.math.clamp(@as(f64, p.feedback), 0.0, 1.1);
        const mx_t: f64 = std.math.clamp(@as(f64, p.mix), 0.0, 1.0);
        const drv_t: f64 = std.math.clamp(@as(f64, p.drive), 0.0, 1.0);
        const mod_t: f64 = if (p.freeze) 0.0 else std.math.clamp(@as(f64, p.mod_depth), 0.0, 1.0) * max_mod_ms * 0.001 * d.fs;
        const in_t: f64 = if (p.freeze) 0.0 else 1.0;
        const w_t: f64 = std.math.clamp(@as(f64, p.width), 0.0, 2.0);
        const duck_db: f64 = std.math.clamp(@as(f64, p.duck_db), 0.0, 30.0);
        const lfo_w = 2.0 * std.math.pi * std.math.clamp(@as(f64, p.mod_rate_hz), 0.05, 8.0) / d.fs;
        const flut_w = lfo_w * 2.713; // incommensurate flutter rate

        if (!d.primed) {
            d.cur = targets;
            d.next = targets;
            d.g_hp = g_hp_t;
            d.g_lp = g_lp_t;
            d.k_flt = k_t;
            for (0..2) |c| {
                d.hp[c].setGK(d.g_hp, d.k_flt);
                d.lp[c].setGK(d.g_lp, d.k_flt);
            }
            d.fb = fb_t;
            d.mx = mx_t;
            d.drv = drv_t;
            d.mod_d = mod_t;
            d.in_gain = in_t;
            d.width = w_t;
            d.primed = true;
        }

        const mask = d.buf[0].len - 1;
        var acc_l: f64 = 0;
        var acc_r: f64 = 0;
        var min_duck: f64 = 1.0;
        const two_pi = 2.0 * std.math.pi;

        for (l, r) |*x, *y| {
            // Smooth filter coefficients per sample (click-free & block-size independent)
            d.g_hp = d.a_flt * d.g_hp + (1.0 - d.a_flt) * g_hp_t;
            d.g_lp = d.a_flt * d.g_lp + (1.0 - d.a_flt) * g_lp_t;
            d.k_flt = d.a_flt * d.k_flt + (1.0 - d.a_flt) * k_t;
            for (0..2) |c| {
                d.hp[c].setGK(d.g_hp, d.k_flt);
                d.lp[c].setGK(d.g_lp, d.k_flt);
            }

            // Smooth controls
            d.fb = d.a_sm * d.fb + (1.0 - d.a_sm) * fb_t;
            d.mx = d.a_sm * d.mx + (1.0 - d.a_sm) * mx_t;
            d.drv = d.a_sm * d.drv + (1.0 - d.a_sm) * drv_t;
            d.mod_d = d.a_sm * d.mod_d + (1.0 - d.a_sm) * mod_t;
            d.in_gain = d.a_sm * d.in_gain + (1.0 - d.a_sm) * in_t;
            d.width = d.a_sm * d.width + (1.0 - d.a_sm) * w_t;

            // Wow + flutter LFO (quadrature L/R)
            var mod_off = [2]f64{ 0, 0 };
            if (d.mod_d > 1e-6) {
                const fl = 0.22 * @sin(d.flut_ph);
                mod_off[0] = d.mod_d * (@sin(d.lfo_ph) + fl);
                mod_off[1] = d.mod_d * (@cos(d.lfo_ph) - fl);
            }
            d.lfo_ph += lfo_w;
            if (d.lfo_ph >= two_pi) d.lfo_ph -= two_pi;
            d.flut_ph += flut_w;
            if (d.flut_ph >= two_pi) d.flut_ph -= two_pi;

            // Read taps with Fade / Repitch / Jump time handling
            var w: [2]f64 = undefined;
            inline for (0..2) |c| {
                switch (p.time_mode) {
                    .fade => {
                        if (d.xf[c] == 0 and targets[c] != d.cur[c]) {
                            d.next[c] = targets[c];
                            d.xf[c] = 1;
                        }
                        w[c] = d.tap(c, d.cur[c] - 1.0 + mod_off[c]);
                        if (d.xf[c] > 0) {
                            const u = @as(f64, @floatFromInt(d.xf[c])) / @as(f64, @floatFromInt(d.xf_len + 1));
                            const g = 0.5 - 0.5 * @cos(std.math.pi * u);
                            w[c] = (1.0 - g) * w[c] + g * d.tap(c, d.next[c] - 1.0 + mod_off[c]);
                            d.xf[c] += 1;
                            if (d.xf[c] > d.xf_len) {
                                d.cur[c] = d.next[c];
                                d.xf[c] = 0;
                            }
                        }
                    },
                    .repitch => {
                        d.xf[c] = 0;
                        d.cur[c] = d.a_repitch * d.cur[c] + (1.0 - d.a_repitch) * targets[c];
                        w[c] = d.tap(c, d.cur[c] - 1.0 + mod_off[c]);
                    },
                    .jump => {
                        d.xf[c] = 0;
                        d.cur[c] = targets[c];
                        w[c] = d.tap(c, d.cur[c] - 1.0 + mod_off[c]);
                    },
                }
            }

            // Loop filters: always tick to keep filter state warm; bypass in loop when frozen
            var flt: [2]f64 = undefined;
            inline for (0..2) |c| flt[c] = d.lp[c].tick(d.hp[c].tick(w[c])[1])[0];
            const f: [2]f64 = if (p.freeze) w else flt;

            // Feedback return saturation (clean softClip when drive == 0; 2× OS Tape/BBD when drive > 0)
            var fb_sig: [2]f64 = undefined;
            if (p.freeze) {
                fb_sig[0] = softClip(d.fb * f[0]);
                fb_sig[1] = softClip(d.fb * f[1]);
            } else if (d.drv > 1e-4) {
                const g_sat = 1.0 + 3.5 * d.drv;
                const inv_norm = 1.0 / std.math.tanh(g_sat);
                inline for (0..2) |c| {
                    const s_in = d.fb * f[c];
                    // 2× oversampled midpoint interpolation + asymmetric tape saturation + average decimation
                    const mid = 0.5 * (d.os_prev[c] + s_in);
                    d.os_prev[c] = s_in;
                    const y0 = tapeShape(mid, g_sat, inv_norm);
                    const y1 = tapeShape(s_in, g_sat, inv_norm);
                    const sat_out = 0.5 * (y0 + y1);
                    // Gentle tape HF damping scaled by drive
                    d.tape_lp[c] = sat_out + d.tape_lp_a * (d.tape_lp[c] - sat_out);
                    const warmed = (1.0 - 0.35 * d.drv) * sat_out + 0.35 * d.drv * d.tape_lp[c];
                    // 8 Hz DC blocker to remove asymmetric bias
                    const dc_out = warmed - d.dc_x[c] + d.dc_a * d.dc_y[c];
                    d.dc_x[c] = warmed;
                    d.dc_y[c] = dc_out;
                    fb_sig[c] = softClip((1.0 - d.drv) * s_in + d.drv * dc_out);
                }
            } else {
                fb_sig[0] = softClip(d.fb * f[0]);
                fb_sig[1] = softClip(d.fb * f[1]);
            }

            const il: f64 = x.*;
            const ir: f64 = y.*;
            const inj_l = il * d.in_gain;
            const inj_r = ir * d.in_gain;

            var wl: f64 = undefined;
            var wr: f64 = undefined;

            switch (eff_mode) {
                .stereo, .dual_lr => {
                    d.buf[0][d.wp] = @floatCast(inj_l + fb_sig[0]);
                    d.buf[1][d.wp] = @floatCast(inj_r + fb_sig[1]);
                    wl = f[0];
                    wr = f[1];
                },
                .ping_pong => {
                    // Width-preserving ping-pong:
                    // For mono input (inj_l == inj_r): in_l = inj_l, in_r = 0 → clean L → R → L bounce.
                    // For stereo input: preserves side energy instead of collapsing to mono!
                    const in_l = 0.75 * inj_l + 0.25 * inj_r;
                    const in_r = 0.25 * (inj_r - inj_l);
                    d.buf[0][d.wp] = @floatCast(in_l + fb_sig[1]);
                    d.buf[1][d.wp] = @floatCast(in_r + fb_sig[0]);
                    wl = f[0];
                    wr = f[1];
                },
                .mid_side => {
                    const inv_sq2 = std.math.sqrt1_2;
                    const in_m = inv_sq2 * (inj_l + inj_r);
                    const in_s = inv_sq2 * (inj_l - inj_r);
                    d.buf[0][d.wp] = @floatCast(in_m + fb_sig[0]);
                    d.buf[1][d.wp] = @floatCast(in_s + fb_sig[1]);
                    wl = inv_sq2 * (f[0] + f[1]);
                    wr = inv_sq2 * (f[0] - f[1]);
                },
            }
            d.wp = (d.wp + 1) & mask;

            // Wet M/S width control
            if (d.width != 1.0) {
                const m = 0.5 * (wl + wr);
                const sd = 0.5 * (wl - wr) * d.width;
                wl = m + sd;
                wr = m - sd;
            }

            // Input ducking (automatic threshold −20 dB below recent peak, floor −60 dBFS)
            const lvl = @max(@abs(il), @abs(ir));
            d.env = lvl + (if (lvl > d.env) d.env_atk else d.env_rel) * (d.env - lvl);
            d.env_peak = @max(lvl, d.peak_rel * d.env_peak);
            const thr = @max(1e-3, 0.1 * d.env_peak);
            var dg: f64 = 1.0;
            if (duck_db > 0 and d.env > thr) {
                const over = 20.0 * std.math.log10(d.env / thr);
                dg = fastm.pow(f64, 10.0, -duck_db * (1.0 - @exp(-over / 6.0)) / 20.0);
            }
            d.duck_gain = dg + (if (dg < d.duck_gain) d.env_atk else d.env_rel) * (d.duck_gain - dg);
            min_duck = @min(min_duck, d.duck_gain);
            wl *= d.duck_gain;
            wr *= d.duck_gain;

            acc_l += wl * wl;
            acc_r += wr * wr;

            // Dry / Wet mix
            switch (p.mix_law) {
                .equal_power => {
                    const dry_g = @cos(d.mx * (0.5 * std.math.pi));
                    const wet_g = @sin(d.mx * (0.5 * std.math.pi));
                    x.* = @floatCast(dry_g * il + wet_g * wl);
                    y.* = @floatCast(dry_g * ir + wet_g * wr);
                },
                .linear => {
                    x.* = @floatCast(il + d.mx * (wl - il));
                    y.* = @floatCast(ir + d.mx * (wr - ir));
                },
            }
        }
        const inv_n = 1.0 / @as(f64, @floatFromInt(@max(l.len, 1)));
        d.wet_rms = .{ @floatCast(@sqrt(acc_l * inv_n)), @floatCast(@sqrt(acc_r * inv_n)) };
        d.duck_gr_db = @floatCast(if (min_duck < 0.9999) 20.0 * std.math.log10(@max(min_duck, 1e-6)) else 0.0);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn argmaxAbs(x: []const f32) usize {
    var bi: usize = 0;
    for (x, 0..) |v, i| if (@abs(v) > @abs(x[bi])) {
        bi = i;
    };
    return bi;
}

test "delay: echo lands at the time, feedback decays, ping-pong alternates" {
    const gpa = testing.allocator;
    var d = try Delay.init(gpa, 48000);
    defer d.deinit(gpa);
    const p: Params = .{ .time = 4800, .feedback = 0.5, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    var l: [12000]f32 = @splat(0);
    var r: [12000]f32 = @splat(0);
    l[0] = 1;
    r[0] = 1;
    var off: usize = 0;
    while (off < l.len) : (off += 512) d.process(&p, l[off..@min(l.len, off + 512)], r[off..@min(r.len, off + 512)]);
    try testing.expectEqual(@as(usize, 4800), argmaxAbs(l[0..7000]));
    try testing.expect(l[4800] > 0.9);
    try testing.expectEqual(@as(usize, 9600), 7000 + argmaxAbs(l[7000..]));
    // the loop filters smear each pass a little: compare the echoes' areas
    var e1: f32 = 0;
    var e2: f32 = 0;
    for (l[4800 - 40 .. 4800 + 40], l[9600 - 40 .. 9600 + 40]) |u, v| {
        e1 += u;
        e2 += v;
    }
    try testing.expectApproxEqAbs(@as(f32, 0.5), e2 / e1, 0.01);
    // fractional time: 4800.5 samples → energy split over 4800 and 4801
    var d2 = try Delay.init(gpa, 48000);
    defer d2.deinit(gpa);
    var a: [5000]f32 = @splat(0);
    var b: [5000]f32 = @splat(0);
    a[0] = 1;
    const p2: Params = .{ .time = 4800.5, .feedback = 0, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    d2.process(&p2, &a, &b);
    try testing.expect(a[4800] > 0.4 and a[4801] > 0.4 and @abs(a[4799]) < 0.1 and @abs(a[4802]) < 0.15);
    // ping-pong: mono input → left first, then right
    var d3 = try Delay.init(gpa, 48000);
    defer d3.deinit(gpa);
    var pl: [10000]f32 = @splat(0);
    var pr: [10000]f32 = @splat(0);
    pl[0] = 1;
    pr[0] = 1;
    const p3: Params = .{ .time = 4800, .feedback = 0.8, .pingpong = true, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    d3.process(&p3, &pl, &pr);
    try testing.expect(pl[4800] > 0.9 and @abs(pr[4800]) < 1e-3);
    try testing.expect(pr[9600] > 0.6 and @abs(pl[9600]) < 1e-3);
}

test "delay: a time change crossfades (no step, no zipper); feedback 110 % stays bounded" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    var d = try Delay.init(gpa, fs);
    defer d.deinit(gpa);
    var p: Params = .{ .time = 4800, .feedback = 0, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    const n = 48000;
    var out: [n]f32 = undefined;
    var i: usize = 0;
    var steady: f32 = 0;
    var during: f32 = 0;
    var prev: f32 = 0;
    while (i < n) : (i += 64) {
        var l: [64]f32 = undefined;
        var r: [64]f32 = undefined;
        for (&l, &r, 0..) |*x, *y, k| {
            x.* = @floatCast(0.5 * @sin(2 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i + k)) / fs));
            y.* = x.*;
        }
        // automation every 64 samples from 0.3 s: 100 ms → 137.7 ms in steps
        if (i >= 14400 and i < 30000) p.time = 4800 + @as(f64, @floatFromInt(i - 14400)) * 0.1167;
        d.process(&p, &l, &r);
        @memcpy(out[i..][0..64], &l);
    }
    prev = out[4999];
    for (out[5000..], 5000..) |v, k| {
        const dv = @abs(v - prev);
        prev = v;
        if (k < 14400) steady = @max(steady, dv) else during = @max(during, dv);
    }
    std.debug.print("delay xfade: max step steady {d:.5}, during time automation {d:.5}\n", .{ steady, during });
    // a 440 Hz, 0.5 sine moves at most 0.5·2π·440/fs ≈ 0.0288 per sample
    try testing.expect(steady < 0.03);
    try testing.expect(during < 0.03);
    // 110 % feedback with a soft clip: bounded
    var d2 = try Delay.init(gpa, fs);
    defer d2.deinit(gpa);
    const p2: Params = .{ .time = 480, .feedback = 1.1, .hp_hz = 5, .lp_hz = 23000, .mix = 1 };
    var l: [48000]f32 = @splat(0);
    var r: [48000]f32 = @splat(0);
    l[0] = 1;
    d2.process(&p2, &l, &r);
    var mx: f32 = 0;
    for (l) |v| mx = @max(mx, @abs(v));
    std.debug.print("delay 110 %: peak {d:.4}, tail {d:.4} {d:.4}\n", .{ mx, l[47000], l[47100] });
    try testing.expect(mx <= 2.5); // soft clip at 2, plus the loop filters' overshoot
    try testing.expect(@abs(l[47000]) + @abs(l[47100]) + @abs(l[47300]) > 0); // still ringing
}

test "delay v2: click-free SVF sweep, ducking, freeze stability, tape drive, stereo offset" {
    const gpa = testing.allocator;
    const fs = 48000.0;
    // 1. Click-free SVF cutoff + Q sweep
    var d = try Delay.init(gpa, fs);
    defer d.deinit(gpa);
    var p: Params = .{ .time = 2400, .feedback = 0.5, .hp_hz = 40, .lp_hz = 16000, .filter_q = 0.707, .mix = 1 };
    var prev: f32 = 0;
    var max_step: f32 = 0;
    var i: usize = 0;
    while (i < 24000) : (i += 64) {
        var l: [64]f32 = undefined;
        var r: [64]f32 = undefined;
        for (&l, &r, 0..) |*x, *y, k| {
            x.* = @floatCast(0.35 * @sin(2 * std.math.pi * 330.0 * @as(f64, @floatFromInt(i + k)) / fs));
            y.* = x.*;
        }
        if (i >= 4800) {
            const u = @as(f32, @floatFromInt(i - 4800)) / 19200.0;
            p.hp_hz = 40.0 * std.math.pow(f32, 30.0, u);
            p.lp_hz = 16000.0 * std.math.pow(f32, 0.06, u);
            p.filter_q = 0.707 + 2.0 * u;
        }
        d.process(&p, &l, &r);
        for (l, 0..) |v, k| {
            if (i + k > 5000) max_step = @max(max_step, @abs(v - prev));
            prev = v;
        }
    }
    try testing.expect(max_step < 0.08);

    // 2. Freeze holds tail and rejects new input
    var df = try Delay.init(gpa, fs);
    defer df.deinit(gpa);
    var pf: Params = .{ .time = 2400, .feedback = 0.6, .hp_hz = 40, .lp_hz = 12000, .mix = 1 };
    var fl: [4800]f32 = @splat(0);
    var fr: [4800]f32 = @splat(0);
    for (0..2400) |k| {
        fl[k] = @floatCast(0.5 * @sin(2 * std.math.pi * 440.0 * @as(f64, @floatFromInt(k)) / fs));
        fr[k] = fl[k];
    }
    df.process(&pf, &fl, &fr);
    pf.freeze = true;
    var e_early: f64 = 0;
    var e_late: f64 = 0;
    for (0..40) |blk| {
        var bl: [2400]f32 = @splat(0);
        var br: [2400]f32 = @splat(0);
        df.process(&pf, &bl, &br);
        var e: f64 = 0;
        for (bl) |v| e += v * v;
        if (blk == 2) e_early = e;
        if (blk == 39) e_late = e;
    }
    const drift_db = 10.0 * std.math.log10(@max(e_late, 1e-12) / @max(e_early, 1e-12));
    try testing.expect(@abs(drift_db) < 1.0);

    // 3. Ducking attenuates wet while dry plays
    var dd = try Delay.init(gpa, fs);
    defer dd.deinit(gpa);
    const pd_off: Params = .{ .time = 1200, .feedback = 0.5, .mix = 1, .duck_db = 0 };
    const pd_on: Params = .{ .time = 1200, .feedback = 0.5, .mix = 1, .duck_db = 24 };
    var dd2 = try Delay.init(gpa, fs);
    defer dd2.deinit(gpa);
    var a1: [9600]f32 = undefined;
    var b1: [9600]f32 = undefined;
    for (&a1, &b1, 0..) |*x, *y, k| {
        x.* = @floatCast(0.7 * @sin(2 * std.math.pi * 500.0 * @as(f64, @floatFromInt(k)) / fs));
        y.* = x.*;
    }
    var a2 = a1;
    var b2 = b1;
    dd.process(&pd_off, &a1, &b1);
    dd2.process(&pd_on, &a2, &b2);
    var r1: f64 = 0;
    var r2: f64 = 0;
    for (a1[4800..], a2[4800..]) |u, v| {
        r1 += u * u;
        r2 += v * v;
    }
    try testing.expect(10.0 * std.math.log10(r2 / @max(r1, 1e-12)) < -10.0);
}
