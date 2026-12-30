//! Bitcrusher / Lo-Fi DSP (R37 §3 Priority 5):
//! Continuous 1..24-bit mid-tread quantizer with optional TPDF dither, continuous fractional
//! 1..64x sample-and-hold downsampler with deterministic clock jitter, optional anti-aliasing
//! pre-filter, smooth TPT SVF post-reconstruction low-pass, inline Hermite-interpolated
//! wow/flutter modulated delay line, vinyl/tape hiss + gentle crackle noise generator,
//! soft drive, and dry/wet mix.
//!
//! RT-safe: zero heap allocations, deterministic PRNG, per-sample parameter smoothing for
//! click-free automation and bit-exact block-size invariance (`offline == realtime`).
const std = @import("std");

const delay_len: usize = 4096;
const delay_mask: usize = delay_len - 1;
const smooth_ms: f64 = 5.0;

/// Parameter indices for `paramsOf(p: *const [32]f32)` (maps 1:1 to `core.fx`).
pub const param = struct {
    pub const bit_depth = 0; // 1..24 bits, continuous, def 24
    pub const downsample = 1; // 1..64x, continuous fractional, def 1
    pub const jitter = 2; // 0..1, def 0
    pub const dither = 3; // bool (TPDF), def false
    pub const pre_filter = 4; // bool, def false
    pub const post_lp_hz = 5; // 500..20000 Hz, def 20000
    pub const wow_flutter = 6; // 0..1, def 0
    pub const noise = 7; // 0..1, def 0
    pub const drive_db = 8; // 0..24 dB, def 0
    pub const mix = 9; // 0..1, def 1
};

pub const Params = struct {
    bit_depth: f32 = 24.0,
    downsample: f32 = 1.0,
    jitter: f32 = 0.0,
    dither: bool = false,
    pre_filter: bool = false,
    post_lp_hz: f32 = 20000.0,
    wow_flutter: f32 = 0.0,
    noise: f32 = 0.0,
    drive_db: f32 = 0.0,
    mix: f32 = 1.0,
};

pub fn paramsOf(p: *const [32]f32) Params {
    return .{
        .bit_depth = std.math.clamp(p[param.bit_depth], 1.0, 24.0),
        .downsample = std.math.clamp(p[param.downsample], 1.0, 64.0),
        .jitter = std.math.clamp(p[param.jitter], 0.0, 1.0),
        .dither = p[param.dither] >= 0.5,
        .pre_filter = p[param.pre_filter] >= 0.5,
        .post_lp_hz = std.math.clamp(p[param.post_lp_hz], 500.0, 20000.0),
        .wow_flutter = std.math.clamp(p[param.wow_flutter], 0.0, 1.0),
        .noise = std.math.clamp(p[param.noise], 0.0, 1.0),
        .drive_db = std.math.clamp(p[param.drive_db], 0.0, 24.0),
        .mix = std.math.clamp(p[param.mix], 0.0, 1.0),
    };
}

/// Deterministic xorshift64* PRNG (fast, zero-alloc, reproducible across runs).
const Rng = struct {
    state: u64 = 0x9E3779B97F4A7C15,

    fn nextU64(r: *Rng) u64 {
        var x = r.state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        r.state = x;
        return x *% 0x2545F4914F6CDD1D;
    }

    /// Uniform float in [0, 1).
    inline fn nextUniform(r: *Rng) f64 {
        const v = r.nextU64() >> 11;
        return @as(f64, @floatFromInt(v)) * (1.0 / 9007199254740992.0);
    }

    /// Uniform float in [-1, 1).
    inline fn nextBipolar(r: *Rng) f64 {
        return r.nextUniform() * 2.0 - 1.0;
    }

    /// TPDF noise in [-1, 1] with zero mean (sum of two uniform [-0.5, 0.5]).
    inline fn nextTpdf(r: *Rng) f64 {
        return (r.nextUniform() - 0.5) + (r.nextUniform() - 0.5);
    }
};

/// 2-pole Butterworth TPT State-Variable Filter (low-pass).
const SvfLp = struct {
    ic1: f64 = 0.0,
    ic2: f64 = 0.0,
    a1: f64 = 1.0,
    a2: f64 = 0.0,
    a3: f64 = 0.0,

    fn set(f: *SvfLp, hz: f64, fs: f64) void {
        const fc = std.math.clamp(hz, 20.0, 0.45 * fs);
        const g = @tan(std.math.pi * fc / fs);
        const k = std.math.sqrt2;
        f.a1 = 1.0 / (1.0 + g * (g + k));
        f.a2 = g * f.a1;
        f.a3 = g * f.a2;
    }

    inline fn tick(f: *SvfLp, v0: f64) f64 {
        const v3 = v0 - f.ic2;
        const v1 = f.a1 * f.ic1 + f.a2 * v3;
        const v2 = f.ic2 + f.a2 * f.ic1 + f.a3 * v3;
        f.ic1 = 2.0 * v1 - f.ic1;
        f.ic2 = 2.0 * v2 - f.ic2;
        return v2;
    }

    fn reset(f: *SvfLp) void {
        f.ic1 = 0.0;
        f.ic2 = 0.0;
    }
};

pub const LoFi = struct {
    fs: f64,
    a_sm: f64,
    primed: bool = false,

    // Smoothed controls
    drive_sm: f64 = 0.0,
    wf_sm: f64 = 0.0,
    noise_sm: f64 = 0.0,
    post_lp_sm: f64 = 20000.0,
    pre_lp_sm: f64 = 20000.0,
    mix_sm: f64 = 1.0,

    // Inline wow/flutter modulated delay line (zero heap allocs)
    delay_buf: [2][delay_len]f32 = .{ @splat(0.0), @splat(0.0) },
    wp: usize = 0,
    wow_ph: f64 = 0.0,
    drift_ph: f64 = 0.0,
    flut_ph: f64 = 0.0,

    // Anti-aliasing pre-filter & reconstruction post-LP SVFs
    pre_lp: [2]SvfLp = .{ .{}, .{} },
    post_lp: [2]SvfLp = .{ .{}, .{} },

    // Sample-and-hold downsampler state
    ds_phase: f64 = 0.0,
    held: [2]f64 = .{ 0.0, 0.0 },
    ds_started: bool = false,

    // Vinyl/tape noise + crackle state
    rng: Rng = .{},
    hiss_lp: [2]f64 = .{ 0.0, 0.0 },
    hiss_a: f64 = 0.35,
    crackle_env: [2]f64 = .{ 0.0, 0.0 },
    crackle_decay: f64 = 0.92,

    pub fn init(fs: f64) LoFi {
        const sr = if (fs > 1000.0) fs else 48000.0;
        var st: LoFi = .{
            .fs = sr,
            .a_sm = 1.0 - @exp(-1.0 / (@max(1.0, smooth_ms * 0.001 * sr))),
            .hiss_a = 1.0 - @exp(-2.0 * std.math.pi * 3600.0 / sr),
            .crackle_decay = @exp(-1.0 / (@max(1.0, 0.00045 * sr))),
        };
        for (0..2) |c| {
            st.pre_lp[c].set(20000.0, sr);
            st.post_lp[c].set(20000.0, sr);
        }
        return st;
    }

    pub fn reset(st: *LoFi) void {
        st.primed = false;
        st.drive_sm = 0.0;
        st.wf_sm = 0.0;
        st.noise_sm = 0.0;
        st.post_lp_sm = 20000.0;
        st.pre_lp_sm = 20000.0;
        st.mix_sm = 1.0;
        st.delay_buf = .{ @splat(0.0), @splat(0.0) };
        st.wp = 0;
        st.wow_ph = 0.0;
        st.drift_ph = 0.0;
        st.flut_ph = 0.0;
        for (0..2) |c| {
            st.pre_lp[c].reset();
            st.post_lp[c].reset();
        }
        st.ds_phase = 0.0;
        st.held = .{ 0.0, 0.0 };
        st.ds_started = false;
        st.rng = .{};
        st.hiss_lp = .{ 0.0, 0.0 };
        st.crackle_env = .{ 0.0, 0.0 };
    }

    inline fn readDelay(st: *const LoFi, ch: usize, d_in: f64) f64 {
        const max_d: f64 = @floatFromInt(delay_len - 4);
        const d = std.math.clamp(d_in, 0.0, max_d);
        if (d <= 1e-9) return @as(f64, st.delay_buf[ch][st.wp]);
        const buf = &st.delay_buf[ch];
        if (d < 1.0) {
            const y0: f64 = buf[st.wp];
            const y1: f64 = buf[(st.wp -% 1) & delay_mask];
            return y0 + d * (y1 - y0);
        }
        const k: usize = @intFromFloat(@floor(d));
        const f: f64 = d - @as(f64, @floatFromInt(k));
        const ym1: f64 = buf[(st.wp -% (k - 1)) & delay_mask];
        const y0: f64 = buf[(st.wp -% k) & delay_mask];
        const y1: f64 = buf[(st.wp -% (k + 1)) & delay_mask];
        const y2: f64 = buf[(st.wp -% (k + 2)) & delay_mask];
        // 4-point cubic Hermite (Catmull-Rom)
        const c0 = y0;
        const c1 = 0.5 * (y1 - ym1);
        const c2 = ym1 - 2.5 * y0 + 2.0 * y1 - 0.5 * y2;
        const c3 = 0.5 * (y2 - ym1) + 1.5 * (y0 - y1);
        return ((c3 * f + c2) * f + c1) * f + c0;
    }

    inline fn applyDrive(x: f64, drive_db: f64) f64 {
        if (drive_db <= 1e-6) return x;
        const g = std.math.pow(f64, 10.0, drive_db / 20.0);
        const sat = std.math.tanh(x * g);
        const blend = std.math.clamp(drive_db / 2.0, 0.0, 1.0);
        return x + blend * (sat - x);
    }

    pub fn process(st: *LoFi, p: *const Params, l: []f32, r: []f32) void {
        const n = @min(l.len, r.len);
        if (n == 0) return;

        const bit_depth: f64 = std.math.clamp(@as(f64, p.bit_depth), 1.0, 24.0);
        const ds: f64 = std.math.clamp(@as(f64, p.downsample), 1.0, 64.0);
        const jitter: f64 = std.math.clamp(@as(f64, p.jitter), 0.0, 1.0);
        const post_lp_tgt: f64 = std.math.clamp(@as(f64, p.post_lp_hz), 500.0, 20000.0);
        const wf_tgt: f64 = std.math.clamp(@as(f64, p.wow_flutter), 0.0, 1.0);
        const noise_tgt: f64 = std.math.clamp(@as(f64, p.noise), 0.0, 1.0);
        const drive_tgt: f64 = std.math.clamp(@as(f64, p.drive_db), 0.0, 24.0);
        const mix_tgt: f64 = std.math.clamp(@as(f64, p.mix), 0.0, 1.0);

        const pre_lp_tgt: f64 = if (p.pre_filter and ds > 1.001)
            std.math.clamp(0.45 * (st.fs / ds), 40.0, 0.45 * st.fs)
        else
            0.45 * st.fs;

        const quant_active = (bit_depth < 23.999) or p.dither;
        const q_steps: f64 = if (quant_active) std.math.exp2(bit_depth - 1.0) else 1.0;
        const inv_q: f64 = 1.0 / q_steps;

        const ds_active = (ds > 1.0001) or (jitter > 1e-6);

        const two_pi = 2.0 * std.math.pi;
        const wow_inc = two_pi * 0.55 / st.fs;
        const drift_inc = two_pi * 0.17 / st.fs;
        const flut_inc = two_pi * 6.3 / st.fs;
        const ms_to_smp = st.fs * 0.001;
        // Crackle event probability per sample (approx 16 impulses/sec at noise = 1.0)
        const crackle_rate = 16.0 / st.fs;

        for (0..n) |i| {
            if (!st.primed) {
                st.drive_sm = drive_tgt;
                st.wf_sm = wf_tgt;
                st.noise_sm = noise_tgt;
                st.post_lp_sm = post_lp_tgt;
                st.pre_lp_sm = pre_lp_tgt;
                st.mix_sm = mix_tgt;
                for (0..2) |c| {
                    st.pre_lp[c].set(st.pre_lp_sm, st.fs);
                    st.post_lp[c].set(st.post_lp_sm, st.fs);
                }
                st.primed = true;
            } else {
                const a = st.a_sm;
                st.drive_sm += a * (drive_tgt - st.drive_sm);
                st.wf_sm += a * (wf_tgt - st.wf_sm);
                st.noise_sm += a * (noise_tgt - st.noise_sm);
                st.post_lp_sm += a * (post_lp_tgt - st.post_lp_sm);
                st.pre_lp_sm += a * (pre_lp_tgt - st.pre_lp_sm);
                st.mix_sm += a * (mix_tgt - st.mix_sm);
                if (st.drive_sm < 1e-6 and drive_tgt == 0.0) st.drive_sm = 0.0;
                if (st.wf_sm < 1e-6 and wf_tgt == 0.0) st.wf_sm = 0.0;
                if (st.noise_sm < 1e-6 and noise_tgt == 0.0) st.noise_sm = 0.0;
            }

            const dry_l: f64 = l[i];
            const dry_r: f64 = r[i];

            // 1. Soft drive
            var xl = applyDrive(dry_l, st.drive_sm);
            var xr = applyDrive(dry_r, st.drive_sm);

            // 2. Inline wow/flutter modulated delay
            st.delay_buf[0][st.wp] = @floatCast(xl);
            st.delay_buf[1][st.wp] = @floatCast(xr);
            if (st.wf_sm > 0.0) {
                const w0 = @sin(st.wow_ph) * 0.75 + @sin(st.drift_ph) * 0.25;
                const w1 = @sin(st.wow_ph + 0.55) * 0.75 + @sin(st.drift_ph + 0.35) * 0.25;
                const f0 = @sin(st.flut_ph);
                const f1 = @sin(st.flut_ph + 0.9);
                const d_l = st.wf_sm * (6.0 + 3.2 * w0 + 0.85 * f0) * ms_to_smp;
                const d_r = st.wf_sm * (6.0 + 3.2 * w1 + 0.85 * f1) * ms_to_smp;
                xl = st.readDelay(0, d_l);
                xr = st.readDelay(1, d_r);
            }
            st.wp = (st.wp + 1) & delay_mask;
            st.wow_ph += wow_inc;
            if (st.wow_ph >= two_pi) st.wow_ph -= two_pi;
            st.drift_ph += drift_inc;
            if (st.drift_ph >= two_pi) st.drift_ph -= two_pi;
            st.flut_ph += flut_inc;
            if (st.flut_ph >= two_pi) st.flut_ph -= two_pi;

            // 3. Optional anti-aliasing pre-filter
            if (p.pre_filter and ds > 1.001) {
                st.pre_lp[0].set(st.pre_lp_sm, st.fs);
                st.pre_lp[1].set(st.pre_lp_sm, st.fs);
                xl = st.pre_lp[0].tick(xl);
                xr = st.pre_lp[1].tick(xr);
            } else {
                // Keep filter states settled at zero when inactive
                st.pre_lp[0].reset();
                st.pre_lp[1].reset();
            }

            // 4. Fractional sample-and-hold downsampler with optional clock jitter
            if (ds_active) {
                if (!st.ds_started or st.ds_phase <= 0.0) {
                    st.held[0] = xl;
                    st.held[1] = xr;
                    st.ds_started = true;
                    const base = if (ds <= 1.0001) 1.0 + jitter * 0.5 else ds;
                    const j_mod = if (jitter > 1e-6) (1.0 + jitter * 0.45 * st.rng.nextBipolar()) else 1.0;
                    st.ds_phase += @max(1.0, base * j_mod);
                }
                xl = st.held[0];
                xr = st.held[1];
                st.ds_phase -= 1.0;
            } else {
                st.ds_phase = 0.0;
                st.ds_started = false;
            }

            // 5. Continuous bit-depth mid-tread quantizer + optional TPDF dither
            if (quant_active) {
                const dl = if (p.dither) st.rng.nextTpdf() * inv_q else 0.0;
                const dr = if (p.dither) st.rng.nextTpdf() * inv_q else 0.0;
                xl = @round((xl + dl) * q_steps) * inv_q;
                xr = @round((xr + dr) * q_steps) * inv_q;
            }

            // 6. Vinyl / tape hiss + gentle crackle
            if (st.noise_sm > 0.0) {
                const w_l = st.rng.nextBipolar();
                const w_r = st.rng.nextBipolar();
                st.hiss_lp[0] += st.hiss_a * (w_l - st.hiss_lp[0]);
                st.hiss_lp[1] += st.hiss_a * (w_r - st.hiss_lp[1]);

                // Gentle sparse crackle impulses
                const u_c = st.rng.nextUniform();
                if (u_c < crackle_rate * st.noise_sm) {
                    const amp = (0.35 + 0.65 * st.rng.nextUniform()) * (if (st.rng.nextUniform() < 0.5) @as(f64, 1.0) else @as(f64, -1.0));
                    const pan_r = st.rng.nextUniform();
                    st.crackle_env[0] = std.math.clamp(st.crackle_env[0] + amp * (1.0 - 0.5 * pan_r), -1.0, 1.0);
                    st.crackle_env[1] = std.math.clamp(st.crackle_env[1] + amp * (0.5 + 0.5 * pan_r), -1.0, 1.0);
                }
                const c_l = st.crackle_env[0];
                const c_r = st.crackle_env[1];
                st.crackle_env[0] *= st.crackle_decay;
                st.crackle_env[1] *= st.crackle_decay;

                xl += st.noise_sm * (0.025 * st.hiss_lp[0] + 0.09 * c_l);
                xr += st.noise_sm * (0.025 * st.hiss_lp[1] + 0.09 * c_r);
            }

            // 7. Smooth TPT SVF reconstruction low-pass (bit-exact bypass at >= 19990 Hz)
            if (st.post_lp_sm < 19990.0 or post_lp_tgt < 19990.0) {
                st.post_lp[0].set(st.post_lp_sm, st.fs);
                st.post_lp[1].set(st.post_lp_sm, st.fs);
                const fl = st.post_lp[0].tick(xl);
                const fr = st.post_lp[1].tick(xr);
                if (st.post_lp_sm > 19000.0) {
                    const bp = std.math.clamp((st.post_lp_sm - 19000.0) / 990.0, 0.0, 1.0);
                    xl = fl + bp * (xl - fl);
                    xr = fr + bp * (xr - fr);
                } else {
                    xl = fl;
                    xr = fr;
                }
            } else {
                // Keep filter tracking passively at Nyquist edge when bypassed
                st.post_lp[0].reset();
                st.post_lp[1].reset();
            }

            // 8. Dry/wet mix
            const mx = st.mix_sm;
            l[i] = @floatCast(dry_l + mx * (xl - dry_l));
            r[i] = @floatCast(dry_r + mx * (xr - dry_r));
        }
    }
};

pub const init = LoFi.init;
pub const reset = LoFi.reset;
pub const process = LoFi.process;

// --------------------------------------------------------------------------- tests

const testing = std.testing;

test "lofi: 24-bit 1x default passthrough is transparent" {
    const fs: f64 = 48000.0;
    var fx = init(fs);
    const p: Params = .{};
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    var ref_l: [512]f32 = undefined;
    var ref_r: [512]f32 = undefined;
    for (0..512) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l[i] = @floatCast(0.7 * @sin(2.0 * std.math.pi * 440.0 * t));
        r[i] = @floatCast(0.5 * @cos(2.0 * std.math.pi * 660.0 * t));
        ref_l[i] = l[i];
        ref_r[i] = r[i];
    }
    process(&fx, &p, &l, &r);
    for (0..512) |i| {
        try testing.expectApproxEqAbs(ref_l[i], l[i], 1e-6);
        try testing.expectApproxEqAbs(ref_r[i], r[i], 1e-6);
    }
}

test "lofi: 4-bit quantization reduces dynamic levels cleanly" {
    const fs: f64 = 48000.0;
    var fx = init(fs);
    const p: Params = .{ .bit_depth = 4.0, .dither = false };
    var l: [2048]f32 = undefined;
    var r: [2048]f32 = undefined;
    for (0..2048) |i| {
        const x: f32 = @floatCast(@sin(2.0 * std.math.pi * 100.0 * @as(f64, @floatFromInt(i)) / fs));
        l[i] = x;
        r[i] = x;
    }
    process(&fx, &p, &l, &r);

    // 4-bit mid-tread => Q = 2^(4-1) = 8 => every sample is an exact multiple of 0.125 (17 levels max)
    var unique: [32]f32 = undefined;
    var n_unique: usize = 0;
    for (l) |v| {
        const scaled = v * 8.0;
        try testing.expectApproxEqAbs(@round(scaled), scaled, 1e-5);
        var seen = false;
        for (unique[0..n_unique]) |u| {
            if (@abs(u - v) < 1e-5) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            try testing.expect(n_unique < unique.len);
            unique[n_unique] = v;
            n_unique += 1;
        }
    }
    try testing.expect(n_unique >= 10 and n_unique <= 17);
}

test "lofi: 8x downsample creates stair-stepped hold" {
    const fs: f64 = 48000.0;
    var fx = init(fs);
    const p: Params = .{ .downsample = 8.0 };
    var l: [128]f32 = undefined;
    var r: [128]f32 = undefined;
    for (0..128) |i| {
        const x: f32 = @floatCast(@sin(2.0 * std.math.pi * 313.0 * @as(f64, @floatFromInt(i)) / fs));
        l[i] = x;
        r[i] = x;
    }
    process(&fx, &p, &l, &r);

    // Every 8-sample group must be constant
    var g: usize = 0;
    while (g < 128) : (g += 8) {
        const base = l[g];
        for (1..8) |k| {
            try testing.expectEqual(base, l[g + k]);
            try testing.expectEqual(base, r[g + k]);
        }
    }
    // Adjacent groups differ
    try testing.expect(@abs(l[0] - l[8]) > 0.05);
}

test "lofi: post-LP removes high-frequency stair-step harmonics" {
    const fs: f64 = 48000.0;
    const n = 4096;
    var l_raw: [n]f32 = undefined;
    var r_raw: [n]f32 = undefined;
    var l_flt: [n]f32 = undefined;
    var r_flt: [n]f32 = undefined;
    for (0..n) |i| {
        const x: f32 = @floatCast(0.8 * @sin(2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i)) / fs));
        l_raw[i] = x;
        r_raw[i] = x;
        l_flt[i] = x;
        r_flt[i] = x;
    }

    var fx_raw = init(fs);
    const p_raw: Params = .{ .downsample = 8.0, .post_lp_hz = 20000.0 };
    process(&fx_raw, &p_raw, &l_raw, &r_raw);

    var fx_flt = init(fs);
    const p_flt: Params = .{ .downsample = 8.0, .post_lp_hz = 1200.0 };
    process(&fx_flt, &p_flt, &l_flt, &r_flt);

    // Measure high-frequency energy via first-difference RMS (approximates |H(w)| ~ w)
    var hf_raw: f64 = 0.0;
    var hf_flt: f64 = 0.0;
    for (512..n) |i| {
        const d_raw = @as(f64, l_raw[i]) - @as(f64, l_raw[i - 1]);
        const d_flt = @as(f64, l_flt[i]) - @as(f64, l_flt[i - 1]);
        hf_raw += d_raw * d_raw;
        hf_flt += d_flt * d_flt;
    }
    // Filtered signal must have dramatically less high-frequency step energy (>10 dB reduction)
    try testing.expect(hf_flt < hf_raw * 0.15);
}

test "lofi: wow/flutter, drive, and noise stay bounded with no NaN/Inf" {
    const fs: f64 = 48000.0;
    var fx = init(fs);
    const p: Params = .{
        .bit_depth = 12.0,
        .downsample = 3.5,
        .jitter = 0.6,
        .dither = true,
        .pre_filter = true,
        .post_lp_hz = 8000.0,
        .wow_flutter = 1.0,
        .noise = 1.0,
        .drive_db = 18.0,
        .mix = 1.0,
    };
    var l: [4096]f32 = undefined;
    var r: [4096]f32 = undefined;
    for (0..4096) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l[i] = @floatCast(0.6 * @sin(2.0 * std.math.pi * 330.0 * t));
        r[i] = @floatCast(0.6 * @sin(2.0 * std.math.pi * 495.0 * t));
    }
    process(&fx, &p, &l, &r);

    var peak: f32 = 0.0;
    var energy: f64 = 0.0;
    for (0..4096) |i| {
        try testing.expect(std.math.isFinite(l[i]));
        try testing.expect(std.math.isFinite(r[i]));
        peak = @max(peak, @max(@abs(l[i]), @abs(r[i])));
        energy += @as(f64, l[i]) * @as(f64, l[i]) + @as(f64, r[i]) * @as(f64, r[i]);
    }
    try testing.expect(peak <= 1.5);
    try testing.expect(energy > 10.0);
}

test "lofi: block-size invariance (1, 97, 512 samples match bit-exact)" {
    const fs: f64 = 48000.0;
    const n = 1024;
    var src_l: [n]f32 = undefined;
    var src_r: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        src_l[i] = @floatCast(0.5 * @sin(2.0 * std.math.pi * 220.0 * t) + 0.3 * @sin(2.0 * std.math.pi * 1760.0 * t));
        src_r[i] = @floatCast(0.4 * @cos(2.0 * std.math.pi * 330.0 * t) + 0.25 * @sin(2.0 * std.math.pi * 1320.0 * t));
    }
    const p: Params = .{
        .bit_depth = 6.5,
        .downsample = 4.3,
        .jitter = 0.35,
        .dither = true,
        .pre_filter = true,
        .post_lp_hz = 4500.0,
        .wow_flutter = 0.5,
        .noise = 0.4,
        .drive_db = 9.0,
        .mix = 0.85,
    };

    var ref_l = src_l;
    var ref_r = src_r;
    var fx_ref = init(fs);
    process(&fx_ref, &p, &ref_l, &ref_r);

    const sizes = [_]usize{ 1, 97, 512 };
    for (sizes) |bs| {
        var out_l = src_l;
        var out_r = src_r;
        var fx = init(fs);
        var pos: usize = 0;
        while (pos < n) {
            const end = @min(pos + bs, n);
            process(&fx, &p, out_l[pos..end], out_r[pos..end]);
            pos = end;
        }
        for (0..n) |i| {
            try testing.expectEqual(ref_l[i], out_l[i]);
            try testing.expectEqual(ref_r[i], out_r[i]);
        }
    }
}

test "lofi: paramsOf clamps and decodes toggles" {
    var raw: [32]f32 = @splat(0.0);
    raw[param.bit_depth] = 8.5;
    raw[param.downsample] = 12.0;
    raw[param.jitter] = 0.25;
    raw[param.dither] = 1.0;
    raw[param.pre_filter] = 1.0;
    raw[param.post_lp_hz] = 3200.0;
    raw[param.wow_flutter] = 0.4;
    raw[param.noise] = 0.2;
    raw[param.drive_db] = 12.0;
    raw[param.mix] = 0.75;
    const p = paramsOf(&raw);
    try testing.expectApproxEqAbs(@as(f32, 8.5), p.bit_depth, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 12.0), p.downsample, 1e-6);
    try testing.expect(p.dither);
    try testing.expect(p.pre_filter);
    try testing.expectApproxEqAbs(@as(f32, 3200.0), p.post_lp_hz, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.75), p.mix, 1e-6);
}
