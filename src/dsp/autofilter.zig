//! Auto-Filter (R37 §3 Priority 3):
//!   - Topologies: ZDF 2-pole TPT SVF (`svf12`), ZDF 4-pole TPT SVF (`svf24`),
//!     and 2× oversampled nonlinear 4-pole Moog Ladder (`ladder24`) with per-stage tanh
//!     saturation (stable up to self-oscillation + 24 dB drive) and Oberheim Xpander pole-mixing.
//!   - Modes: LP, HP, BP, Notch, Morph (smooth continuous LP -> BP -> HP -> Notch).
//!   - Modulation: Per-sample smoothed log-cutoff modulation from internal or external sidechain
//!     envelope follower + 5-shape stereo LFO (Sine / Tri / Saw / Sq / S&H, free or tempo-synced).
//!
//! Zero heap allocations, zero latency (polyphase IIR 2× oversampler for Ladder),
//! block-size invariant, NaN/Inf hardened.
//!
//! Parameter Table (`Device.fx[0..16]`):
//!   0: topology    (0=SVF 12, 1=SVF 24, 2=Ladder 24, def 0)
//!   1: ftype       (0=LP, 1=HP, 2=BP, 3=Notch, 4=Morph, def 0)
//!   2: cutoff_hz   (20..20000 Hz, def 1200)
//!   3: resonance   (0..1, def 0.25)
//!   4: drive_db    (0..24 dB, def 0)
//!   5: env_amt     (-1..+1, def 0)
//!   6: env_atk_ms  (0.5..200 ms, def 10)
//!   7: env_rel_ms  (5..1000 ms, def 120)
//!   8: lfo_shape   (0=Sine, 1=Tri, 2=Saw, 3=Square, 4=S&H, def 0)
//!   9: lfo_rate_hz (0.05..20 Hz, def 1.0)
//!  10: lfo_sync    (0/1 bool, def 0)
//!  11: lfo_div     (0..12 index into 3DAW divisions table, def 8 = 1/4)
//!  12: lfo_amt     (0..1, def 0)
//!  13: lfo_phase   (0..180 deg, def 0)
//!  14: mix         (0..1, def 1.0)
//!  15: output_db   (-24..+24 dB, def 0)
const std = @import("std");

pub const latency: u32 = 0;

const smooth_ms: f64 = 5.0;

pub const Topology = enum(u8) {
    svf12 = 0,
    svf24 = 1,
    ladder24 = 2,
};

pub const FilterType = enum(u8) {
    lp = 0,
    hp = 1,
    bp = 2,
    notch = 3,
    morph = 4,
};

pub const LfoShape = enum(u8) {
    sine = 0,
    tri = 1,
    saw = 2,
    sq = 3,
    sh = 4,
};

pub const Params = struct {
    topology: Topology = .svf12,
    ftype: FilterType = .lp,
    cutoff_hz: f32 = 1200.0,
    resonance: f32 = 0.25,
    drive_db: f32 = 0.0,
    env_amt: f32 = 0.0,
    env_atk_ms: f32 = 10.0,
    env_rel_ms: f32 = 120.0,
    lfo_shape: LfoShape = .sine,
    lfo_rate_hz: f32 = 1.0,
    lfo_sync: bool = false,
    lfo_div: u8 = 8,
    lfo_amt: f32 = 0.0,
    lfo_phase: f32 = 0.0,
    mix: f32 = 1.0,
    output_db: f32 = 0.0,
    bpm: f64 = 120.0,
    bpb: u8 = 4,

    pub fn effectiveLfoRateHz(self: *const Params) f64 {
        if (!self.lfo_sync) return std.math.clamp(@as(f64, self.lfo_rate_hz), 0.05, 20.0);
        const q = divisionQuarters(self.lfo_div, self.bpb);
        const bpm = std.math.clamp(self.bpm, 20.0, 300.0);
        return std.math.clamp(bpm / (60.0 * @max(q, 0.0625)), 0.05, 40.0);
    }
};

fn divisionQuarters(idx: u8, beats_per_bar: u8) f64 {
    const q = [_]f64{ 0.125, 1.0 / 6.0, 0.25, 0.375, 1.0 / 3.0, 0.5, 0.75, 2.0 / 3.0, 1.0, 1.5, 2.0 };
    const bpb: f64 = @floatFromInt(@max(beats_per_bar, 1));
    return switch (@min(idx, 12)) {
        11 => bpb,
        12 => 2.0 * bpb,
        else => |k| q[k],
    };
}

pub fn paramsOf(p: *const [32]f32, bpm: f64, bpb: u8) Params {
    const top_i: u8 = @intFromFloat(std.math.clamp(@round(p[0]), 0.0, 2.0));
    const typ_i: u8 = @intFromFloat(std.math.clamp(@round(p[1]), 0.0, 4.0));
    const shp_i: u8 = @intFromFloat(std.math.clamp(@round(p[8]), 0.0, 4.0));
    const div_i: u8 = @intFromFloat(std.math.clamp(@round(p[11]), 0.0, 12.0));
    return .{
        .topology = @enumFromInt(top_i),
        .ftype = @enumFromInt(typ_i),
        .cutoff_hz = std.math.clamp(p[2], 20.0, 20000.0),
        .resonance = std.math.clamp(p[3], 0.0, 1.0),
        .drive_db = std.math.clamp(p[4], 0.0, 24.0),
        .env_amt = std.math.clamp(p[5], -1.0, 1.0),
        .env_atk_ms = std.math.clamp(p[6], 0.5, 200.0),
        .env_rel_ms = std.math.clamp(p[7], 5.0, 1000.0),
        .lfo_shape = @enumFromInt(shp_i),
        .lfo_rate_hz = std.math.clamp(p[9], 0.05, 20.0),
        .lfo_sync = p[10] >= 0.5,
        .lfo_div = div_i,
        .lfo_amt = std.math.clamp(p[12], 0.0, 1.0),
        .lfo_phase = std.math.clamp(p[13], 0.0, 180.0),
        .mix = std.math.clamp(p[14], 0.0, 1.0),
        .output_db = std.math.clamp(p[15], -24.0, 24.0),
        .bpm = bpm,
        .bpb = bpb,
    };
}

/// 2-pole TPT SVF cell.
const Svf2 = struct {
    ic1: f64 = 0,
    ic2: f64 = 0,

    inline fn tick(self: *Svf2, v0: f64, g: f64, k: f64, ftype: FilterType, morph_u: f64) f64 {
        const a1 = 1.0 / (1.0 + g * (g + k));
        const a2 = g * a1;
        const a3 = g * a2;
        const v3 = v0 - self.ic2;
        const v1 = a1 * self.ic1 + a2 * v3;
        const v2 = self.ic2 + a2 * self.ic1 + a3 * v3;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        const lp = v2;
        const bp = k * v1;
        const hp = v0 - bp - lp;
        const notch = lp + hp;
        return switch (ftype) {
            .lp => lp,
            .hp => hp,
            .bp => bp,
            .notch => notch,
            .morph => morph4(lp, bp, hp, notch, morph_u),
        };
    }
};

inline fn morph4(lp: f64, bp: f64, hp: f64, notch: f64, u_in: f64) f64 {
    const u = std.math.clamp(u_in, 0.0, 1.0) * 3.0;
    if (u < 1.0) return lp + u * (bp - lp);
    if (u < 2.0) return bp + (u - 1.0) * (hp - bp);
    return hp + (u - 2.0) * (notch - hp);
}

/// Polyphase IIR half-band 2× oversampler (HIIR 4-coeff elliptic: >70 dB stopband, 0-alloc, ~1 smp phase).
const HalfBand2x = struct {
    // Branch 0 (even) and Branch 1 (odd) 2-stage allpass coefficients
    const a0 = [2]f64{ 0.07986642623635751, 0.5453536510711322 };
    const a1 = [2]f64{ 0.28382934487410993, 0.8344118914807379 };

    up_x0: [2]f64 = .{ 0, 0 },
    up_y0: [2]f64 = .{ 0, 0 },
    up_x1: [2]f64 = .{ 0, 0 },
    up_y1: [2]f64 = .{ 0, 0 },

    dn_x0: [2]f64 = .{ 0, 0 },
    dn_y0: [2]f64 = .{ 0, 0 },
    dn_x1: [2]f64 = .{ 0, 0 },
    dn_y1: [2]f64 = .{ 0, 0 },
    dn_prev1: f64 = 0,

    inline fn ap2(x_in: f64, coef: [2]f64, xp: *[2]f64, yp: *[2]f64) f64 {
        var x = x_in;
        inline for (0..2) |i| {
            const y = coef[i] * (x - yp[i]) + xp[i];
            xp[i] = x;
            yp[i] = y;
            x = y;
        }
        return x;
    }

    inline fn upsample(self: *HalfBand2x, x: f64) [2]f64 {
        const up0 = ap2(x, a0, &self.up_x0, &self.up_y0);
        const up1 = ap2(x, a1, &self.up_x1, &self.up_y1);
        return .{ up0, up1 };
    }

    inline fn downsample(self: *HalfBand2x, v0: f64, v1: f64) f64 {
        const d0 = ap2(v0, a0, &self.dn_x0, &self.dn_y0);
        const d1 = ap2(self.dn_prev1, a1, &self.dn_x1, &self.dn_y1);
        self.dn_prev1 = v1;
        return 0.5 * (d0 + d1);
    }
};

/// 4-pole ZDF nonlinear Moog ladder (runs at 2× rate via HalfBand2x).
/// Per-stage tanh transistor saturation guarantees bounded self-oscillation at res=1 + 24 dB drive.
const MoogLadder = struct {
    s: [4]f64 = .{ 0, 0, 0, 0 },

    inline fn tick(self: *MoogLadder, x_in: f64, g_in: f64, res: f64, ftype: FilterType, morph_u: f64) f64 {
        const g = std.math.clamp(g_in, 1e-5, 0.92);
        const G = g / (1.0 + g);
        const h = 1.0 - G;
        const G2 = G * G;
        const G3 = G2 * G;
        const G4 = G2 * G2;
        const k = 3.98 * std.math.clamp(res, 0.0, 1.0);

        // Zero-delay-feedback estimate + 2 Newton iterations for u = tanh(x - k*(G^4*u + S))
        const S = h * (G3 * self.s[0] + G2 * self.s[1] + G * self.s[2] + self.s[3]);
        const b = k * G4;
        const a = x_in - k * S;
        var u = std.math.tanh(a / (1.0 + b));
        inline for (0..2) |_| {
            const t = std.math.tanh(a - b * u);
            const f = u - t;
            const df = 1.0 + b * (1.0 - t * t);
            u -= f / df;
        }

        // 4 cascaded TPT 1-pole stages with tanh saturation
        var sig = u;
        var y: [4]f64 = undefined;
        inline for (0..4) |i| {
            const v = (sig - self.s[i]) * G;
            const yi = v + self.s[i];
            self.s[i] = std.math.tanh(yi + v);
            y[i] = yi;
            sig = std.math.tanh(yi);
        }

        // Oberheim Xpander 4-pole pole-mixing outputs
        const lp = y[3];
        const hp = u - 4.0 * y[0] + 6.0 * y[1] - 4.0 * y[2] + y[3];
        const bp = 4.0 * (y[1] - 2.0 * y[2] + y[3]);
        const notch = u - bp;
        return switch (ftype) {
            .lp => lp,
            .hp => hp,
            .bp => bp,
            .notch => notch,
            .morph => morph4(lp, bp, hp, notch, morph_u),
        };
    }
};

inline fn sanitize(x: f32) f64 {
    return if (std.math.isFinite(x)) @as(f64, x) else 0.0;
}

inline fn evalLfoWave(shape: LfoShape, phase_01: f64, sh_val: f64) f64 {
    const p = phase_01 - @floor(phase_01);
    return switch (shape) {
        .sine => @sin(2.0 * std.math.pi * p),
        .tri => 1.0 - 4.0 * @abs(p - 0.5),
        .saw => 2.0 * p - 1.0,
        .sq => if (p < 0.5) 1.0 else -1.0,
        .sh => sh_val,
    };
}

pub const AutoFilter = struct {
    fs: f64,
    a_sm: f64,

    // Per-channel filter states
    svf_a: [2]Svf2 = .{ .{}, .{} },
    svf_b: [2]Svf2 = .{ .{}, .{} },
    ladder: [2]MoogLadder = .{ .{}, .{} },
    os: [2]HalfBand2x = .{ .{}, .{} },

    // Envelope follower
    env: f64 = 0.0,

    // LFO state + deterministic S&H PRNG
    lfo_ph: f64 = 0.0, // normalized 0..1
    lfo_prev_r: f64 = 0.0,
    sh_state: u64 = 0x9E3779B97F4A7C15,
    sh_val: [2]f64 = .{ 0.0, 0.0 },

    // Per-sample smoothed parameters
    cut_log_s: f64 = 7.09, // ln(1200)
    res_s: f64 = 0.25,
    drv_s: f64 = 1.0,
    env_amt_s: f64 = 0.0,
    lfo_amt_s: f64 = 0.0,
    lfo_rate_s: f64 = 1.0,
    lfo_ph_off_s: f64 = 0.0,
    mix_s: f64 = 1.0,
    out_g_s: f64 = 1.0,
    primed: bool = false,

    // Live metering fields
    cutoff_hz: f32 = 1200.0,
    env_val: f32 = 0.0,
    lfo_val: f32 = 0.0,

    pub fn init(fs: f64) AutoFilter {
        const safe_fs = @max(fs, 8000.0);
        return .{
            .fs = safe_fs,
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * safe_fs)),
        };
    }

    pub fn reset(self: *AutoFilter) void {
        self.svf_a = .{ .{}, .{} };
        self.svf_b = .{ .{}, .{} };
        self.ladder = .{ .{}, .{} };
        self.os = .{ .{}, .{} };
        self.env = 0.0;
        self.lfo_ph = 0.0;
        self.lfo_prev_r = 0.0;
        self.sh_state = 0x9E3779B97F4A7C15;
        self.sh_val = .{ 0.0, 0.0 };
        self.primed = false;
        self.cutoff_hz = 1200.0;
        self.env_val = 0.0;
        self.lfo_val = 0.0;
    }

    inline fn nextSh(self: *AutoFilter) f64 {
        // SplitMix64 deterministic step -> [-1, 1]
        self.sh_state +%= 0x9E3779B97F4A7C15;
        var z = self.sh_state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        z = z ^ (z >> 31);
        const u = @as(f64, @floatFromInt(z >> 11)) * (1.0 / 9007199254740992.0);
        return 2.0 * u - 1.0;
    }

    pub fn process(
        self: *AutoFilter,
        p: *const Params,
        l: []f32,
        r: []f32,
        key_l: ?[]const f32,
        key_r: ?[]const f32,
    ) void {
        const n = @min(l.len, r.len);
        if (n == 0) return;

        const cut_t = std.math.clamp(@as(f64, p.cutoff_hz), 20.0, @min(20000.0, 0.45 * self.fs));
        const cut_log_t = @log(cut_t);
        const res_t = std.math.clamp(@as(f64, p.resonance), 0.0, 1.0);
        const drv_t = std.math.pow(f64, 10.0, std.math.clamp(@as(f64, p.drive_db), 0.0, 24.0) / 20.0);
        const env_amt_t = std.math.clamp(@as(f64, p.env_amt), -1.0, 1.0);
        const lfo_amt_t = std.math.clamp(@as(f64, p.lfo_amt), 0.0, 1.0);
        const lfo_rate_t = p.effectiveLfoRateHz();
        const lfo_ph_off_t = std.math.clamp(@as(f64, p.lfo_phase), 0.0, 180.0) / 360.0;
        const mix_t = std.math.clamp(@as(f64, p.mix), 0.0, 1.0);
        const out_g_t = std.math.pow(f64, 10.0, std.math.clamp(@as(f64, p.output_db), -24.0, 24.0) / 20.0);

        const a_env_atk = @exp(-1.0 / (std.math.clamp(@as(f64, p.env_atk_ms), 0.5, 200.0) * 0.001 * self.fs));
        const a_env_rel = @exp(-1.0 / (std.math.clamp(@as(f64, p.env_rel_ms), 5.0, 1000.0) * 0.001 * self.fs));

        if (!self.primed) {
            self.cut_log_s = cut_log_t;
            self.res_s = res_t;
            self.drv_s = drv_t;
            self.env_amt_s = env_amt_t;
            self.lfo_amt_s = lfo_amt_t;
            self.lfo_rate_s = lfo_rate_t;
            self.lfo_ph_off_s = lfo_ph_off_t;
            self.mix_s = mix_t;
            self.out_g_s = out_g_t;
            self.sh_val[0] = self.nextSh();
            self.sh_val[1] = self.nextSh();
            self.primed = true;
        }

        const a = self.a_sm;
        const b = 1.0 - a;
        const max_fc = @min(20000.0, 0.45 * self.fs);
        const fs2 = 2.0 * self.fs;
        const use_key = (key_l != null and key_r != null and key_l.?.len >= n and key_r.?.len >= n);

        var last_fc: f64 = cut_t;
        var last_lfo: f64 = 0.0;

        for (0..n) |i| {
            self.cut_log_s = a * self.cut_log_s + b * cut_log_t;
            self.res_s = a * self.res_s + b * res_t;
            self.drv_s = a * self.drv_s + b * drv_t;
            self.env_amt_s = a * self.env_amt_s + b * env_amt_t;
            self.lfo_amt_s = a * self.lfo_amt_s + b * lfo_amt_t;
            self.lfo_rate_s = a * self.lfo_rate_s + b * lfo_rate_t;
            self.lfo_ph_off_s = a * self.lfo_ph_off_s + b * lfo_ph_off_t;
            self.mix_s = a * self.mix_s + b * mix_t;
            self.out_g_s = a * self.out_g_s + b * out_g_t;

            const in_l = sanitize(l[i]);
            const in_r = sanitize(r[i]);
            const kl = if (use_key) sanitize(key_l.?[i]) else in_l;
            const kr = if (use_key) sanitize(key_r.?[i]) else in_r;

            // Envelope follower (0..1+)
            const lvl = @min(2.0, @max(@abs(kl), @abs(kr)));
            const a_e = if (lvl > self.env) a_env_atk else a_env_rel;
            self.env = a_e * self.env + (1.0 - a_e) * lvl;

            // Stereo LFO
            const ph_l = self.lfo_ph;
            const ph_r_raw = ph_l + self.lfo_ph_off_s;
            const ph_r = ph_r_raw - @floor(ph_r_raw);
            if (ph_r < self.lfo_prev_r) {
                self.sh_val[1] = self.nextSh();
            }
            self.lfo_prev_r = ph_r;

            const lfo_l = evalLfoWave(p.lfo_shape, ph_l, self.sh_val[0]);
            const lfo_r = evalLfoWave(p.lfo_shape, ph_r, self.sh_val[1]);
            last_lfo = lfo_l;

            self.lfo_ph += self.lfo_rate_s / self.fs;
            if (self.lfo_ph >= 1.0) {
                self.lfo_ph -= @floor(self.lfo_ph);
                self.sh_val[0] = self.nextSh();
            }

            // Log-cutoff modulation (up to ±6 oct from env, ±4 oct from LFO)
            const base_fc = @exp(self.cut_log_s);
            const mod_l = self.env * self.env_amt_s * 6.0 + lfo_l * self.lfo_amt_s * 4.0;
            const mod_r = self.env * self.env_amt_s * 6.0 + lfo_r * self.lfo_amt_s * 4.0;
            const fc_l = std.math.clamp(base_fc * std.math.exp2(mod_l), 20.0, max_fc);
            const fc_r = std.math.clamp(base_fc * std.math.exp2(mod_r), 20.0, max_fc);
            last_fc = fc_l;

            const morph_l = std.math.clamp(0.5 + 0.5 * (self.env * self.env_amt_s + lfo_l * self.lfo_amt_s), 0.0, 1.0);
            const morph_r = std.math.clamp(0.5 + 0.5 * (self.env * self.env_amt_s + lfo_r * self.lfo_amt_s), 0.0, 1.0);

            var wet_l: f64 = undefined;
            var wet_r: f64 = undefined;

            switch (p.topology) {
                .svf12 => {
                    const gl = @tan(std.math.pi * fc_l / self.fs);
                    const gr = @tan(std.math.pi * fc_r / self.fs);
                    const k = std.math.sqrt2 * std.math.pow(f64, 0.04, self.res_s);
                    const dl = if (self.drv_s > 1.001) std.math.tanh(in_l * self.drv_s) else in_l;
                    const dr = if (self.drv_s > 1.001) std.math.tanh(in_r * self.drv_s) else in_r;
                    wet_l = self.svf_a[0].tick(dl, gl, k, p.ftype, morph_l);
                    wet_r = self.svf_a[1].tick(dr, gr, k, p.ftype, morph_r);
                },
                .svf24 => {
                    const gl = @tan(std.math.pi * fc_l / self.fs);
                    const gr = @tan(std.math.pi * fc_r / self.fs);
                    const k = std.math.sqrt2 * std.math.pow(f64, 0.08, self.res_s);
                    const dl = if (self.drv_s > 1.001) std.math.tanh(in_l * self.drv_s) else in_l;
                    const dr = if (self.drv_s > 1.001) std.math.tanh(in_r * self.drv_s) else in_r;
                    const mid_l = self.svf_a[0].tick(dl, gl, k, p.ftype, morph_l);
                    const mid_r = self.svf_a[1].tick(dr, gr, k, p.ftype, morph_r);
                    wet_l = self.svf_b[0].tick(mid_l, gl, k, p.ftype, morph_l);
                    wet_r = self.svf_b[1].tick(mid_r, gr, k, p.ftype, morph_r);
                },
                .ladder24 => {
                    const gl2 = @tan(std.math.pi * fc_l / fs2);
                    const gr2 = @tan(std.math.pi * fc_r / fs2);
                    const ul = self.os[0].upsample(in_l * self.drv_s);
                    const ur = self.os[1].upsample(in_r * self.drv_s);
                    const vl0 = self.ladder[0].tick(ul[0], gl2, self.res_s, p.ftype, morph_l);
                    const vl1 = self.ladder[0].tick(ul[1], gl2, self.res_s, p.ftype, morph_l);
                    const vr0 = self.ladder[1].tick(ur[0], gr2, self.res_s, p.ftype, morph_r);
                    const vr1 = self.ladder[1].tick(ur[1], gr2, self.res_s, p.ftype, morph_r);
                    wet_l = self.os[0].downsample(vl0, vl1);
                    wet_r = self.os[1].downsample(vr0, vr1);
                },
            }

            const out_l = (in_l + self.mix_s * (wet_l - in_l)) * self.out_g_s;
            const out_r = (in_r + self.mix_s * (wet_r - in_r)) * self.out_g_s;
            l[i] = @floatCast(out_l);
            r[i] = @floatCast(out_r);
        }

        self.cutoff_hz = @floatCast(last_fc);
        self.env_val = @floatCast(self.env);
        self.lfo_val = @floatCast(last_lfo);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn measureRms(x: []const f32) f64 {
    var acc: f64 = 0;
    for (x) |v| acc += @as(f64, v) * @as(f64, v);
    return @sqrt(acc / @as(f64, @floatFromInt(x.len)));
}

test "autofilter: LP attenuates 10 kHz > 20 dB at 500 Hz cutoff across all topologies" {
    const fs = 48000.0;
    const n = 9600;
    for ([_]Topology{ .svf12, .svf24, .ladder24 }) |top| {
        var af = AutoFilter.init(fs);
        const p: Params = .{ .topology = top, .ftype = .lp, .cutoff_hz = 500.0, .resonance = 0.0 };
        var l: [n]f32 = undefined;
        var r: [n]f32 = undefined;
        for (&l, &r, 0..) |*a, *b, i| {
            const s: f32 = @floatCast(0.5 * @sin(2.0 * std.math.pi * 10000.0 * @as(f64, @floatFromInt(i)) / fs));
            a.* = s;
            b.* = s;
        }
        const in_rms = measureRms(l[2400..]);
        af.process(&p, &l, &r, null, null);
        const out_rms = measureRms(l[2400..]);
        const atten_db = 20.0 * std.math.log10(@max(out_rms, 1e-12) / in_rms);
        try testing.expect(atten_db < -20.0);
    }
}

test "autofilter: HP attenuates 100 Hz while passing 4 kHz" {
    const fs = 48000.0;
    const n = 9600;
    for ([_]Topology{ .svf12, .svf24, .ladder24 }) |top| {
        var af = AutoFilter.init(fs);
        const p: Params = .{ .topology = top, .ftype = .hp, .cutoff_hz = 1000.0, .resonance = 0.0 };
        var l_lo: [n]f32 = undefined;
        var r_lo: [n]f32 = undefined;
        for (&l_lo, &r_lo, 0..) |*a, *b, i| {
            const s: f32 = @floatCast(0.4 * @sin(2.0 * std.math.pi * 100.0 * @as(f64, @floatFromInt(i)) / fs));
            a.* = s;
            b.* = s;
        }
        const in_lo = measureRms(l_lo[2400..]);
        af.process(&p, &l_lo, &r_lo, null, null);
        const atten_lo = 20.0 * std.math.log10(@max(measureRms(l_lo[2400..]), 1e-12) / in_lo);
        try testing.expect(atten_lo < -20.0);

        af.reset();
        var l_hi: [n]f32 = undefined;
        var r_hi: [n]f32 = undefined;
        for (&l_hi, &r_hi, 0..) |*a, *b, i| {
            const s: f32 = @floatCast(0.4 * @sin(2.0 * std.math.pi * 4000.0 * @as(f64, @floatFromInt(i)) / fs));
            a.* = s;
            b.* = s;
        }
        const in_hi = measureRms(l_hi[2400..]);
        af.process(&p, &l_hi, &r_hi, null, null);
        const gain_hi = 20.0 * std.math.log10(@max(measureRms(l_hi[2400..]), 1e-12) / in_hi);
        try testing.expect(gain_hi > -3.0);
    }
}

test "autofilter: Ladder stays strictly bounded at 99% resonance + 24 dB drive" {
    const fs = 48000.0;
    const n = 24000;
    var af = AutoFilter.init(fs);
    const p: Params = .{
        .topology = .ladder24,
        .ftype = .lp,
        .cutoff_hz = 1200.0,
        .resonance = 0.99,
        .drive_db = 24.0,
    };
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const s: f32 = @floatCast(0.8 * @sin(2.0 * std.math.pi * 220.0 * @as(f64, @floatFromInt(i)) / fs));
        a.* = s;
        b.* = -s;
    }
    af.process(&p, &l, &r, null, null);
    var pk: f32 = 0;
    for (l, r) |a, b| {
        try testing.expect(std.math.isFinite(a));
        try testing.expect(std.math.isFinite(b));
        pk = @max(pk, @max(@abs(a), @abs(b)));
    }
    try testing.expect(pk > 0.1 and pk < 3.0);
}

test "autofilter: envelope follower opens filter on transient (internal and external key)" {
    const fs = 48000.0;
    const n = 4800;
    // Closed at 200 Hz, +1.0 env_amt -> bright 3 kHz tone passes when loud external key hits
    var af_quiet = AutoFilter.init(fs);
    var af_hit = AutoFilter.init(fs);
    const p: Params = .{
        .topology = .svf24,
        .ftype = .lp,
        .cutoff_hz = 200.0,
        .resonance = 0.0,
        .env_amt = 1.0,
        .env_atk_ms = 2.0,
        .env_rel_ms = 80.0,
    };
    var l1: [n]f32 = undefined;
    var r1: [n]f32 = undefined;
    for (&l1, &r1, 0..) |*a, *b, i| {
        const s: f32 = @floatCast(0.2 * @sin(2.0 * std.math.pi * 3000.0 * @as(f64, @floatFromInt(i)) / fs));
        a.* = s;
        b.* = s;
    }
    var l2 = l1;
    var r2 = r1;
    const key_zero: [n]f32 = @splat(0.0);
    const key_loud: [n]f32 = @splat(0.95);
    af_quiet.process(&p, &l1, &r1, &key_zero, &key_zero);
    af_hit.process(&p, &l2, &r2, &key_loud, &key_loud);
    const rms_closed = measureRms(l1[1200..]);
    const rms_open = measureRms(l2[1200..]);
    try testing.expect(rms_open > rms_closed * 10.0);
    try testing.expect(af_hit.cutoff_hz > 2500.0);
}

test "autofilter: block-size invariance (1 / 37 / 128 / 512)" {
    const fs = 48000.0;
    const n = 1024;
    var in_l: [n]f32 = undefined;
    var in_r: [n]f32 = undefined;
    for (&in_l, &in_r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        a.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 220.0 * t) + 0.25 * @sin(2.0 * std.math.pi * 1760.0 * t));
        b.* = @floatCast(0.4 * @cos(2.0 * std.math.pi * 330.0 * t));
    }

    for ([_]Topology{ .svf12, .svf24, .ladder24 }) |top| {
        const p: Params = .{
            .topology = top,
            .ftype = .lp,
            .cutoff_hz = 800.0,
            .resonance = 0.6,
            .drive_db = 8.0,
            .env_amt = 0.4,
            .lfo_shape = .sh,
            .lfo_rate_hz = 7.0,
            .lfo_amt = 0.35,
            .lfo_phase = 90.0,
            .mix = 0.85,
            .output_db = -2.0,
        };
        var ref_l = in_l;
        var ref_r = in_r;
        var af_ref = AutoFilter.init(fs);
        af_ref.process(&p, &ref_l, &ref_r, null, null);

        for ([_]usize{ 1, 37, 128, 512 }) |bs| {
            var tl = in_l;
            var tr = in_r;
            var af = AutoFilter.init(fs);
            var off: usize = 0;
            while (off < n) {
                const end = @min(n, off + bs);
                af.process(&p, tl[off..end], tr[off..end], null, null);
                off = end;
            }
            for (tl, ref_l, tr, ref_r) |a, ra, b, rb| {
                try testing.expectEqual(ra, a);
                try testing.expectEqual(rb, b);
            }
        }
    }
}
