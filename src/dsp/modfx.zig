//! Modulation Suite — Chorus / Flanger / Phaser (R37 §3 Priority 2):
//!   - Chorus:  2/3/4-voice polyphase LFO fractional 4-point Hermite delay lines + BBD HF warmth
//!   - Flanger: Short fractional 4-point Hermite delay line + bipolar feedback (-95%..+95%) + soft saturation
//!   - Phaser:  Cascade of 4/6/8/12 1st-order ZDF (TPT) allpass filters + bipolar feedback + warmth
//!
//! Zero heap allocations (inline fixed-size delay buffers supporting up to 192 kHz),
//! per-sample smoothed controls, block-size invariant, NaN/Inf hardened.
//!
//! Parameter Table (`Device.fx[0..12]`):
//!   0: mode         (0=Chorus, 1=Flanger, 2=Phaser, def 0)
//!   1: rate_hz      (0.05..10 Hz, def 0.5)
//!   2: sync         (0/1 bool, def 0)
//!   3: division     (0..12 index into 3DAW divisions table, def 8 = 1/4)
//!   4: depth        (0..1, def 0.5)
//!   5: feedback     (-0.95..+0.95, def 0.2)
//!   6: delay_ms     (0.3..30.0 ms, def 10.0; maps log-wise to 80..6000 Hz center in Phaser mode)
//!   7: stages       (0..3: Chorus 2/3/4/4 voices; Phaser 4/6/8/12 stages, def 1)
//!   8: stereo_phase (0..180 deg, def 90)
//!   9: warmth       (0..1, def 0.25; BBD HF rolloff + soft saturation)
//!  10: hpf_hz       (20..1000 Hz, def 20; wet high-pass)
//!  11: mix          (0..1, def 0.5)
const std = @import("std");

pub const latency: u32 = 0;

/// Power-of-two inline delay buffer length: 8192 samples = 170 ms @ 48 kHz, 42.6 ms @ 192 kHz.
const buf_len: usize = 8192;
const buf_mask: usize = buf_len - 1;
const smooth_ms: f64 = 5.0;
const max_stages: usize = 12;

pub const Mode = enum(u8) {
    chorus = 0,
    flanger = 1,
    phaser = 2,
};

pub const Params = struct {
    mode: Mode = .chorus,
    rate_hz: f32 = 0.5,
    sync: bool = false,
    division: u8 = 8,
    depth: f32 = 0.5,
    feedback: f32 = 0.2,
    delay_ms: f32 = 10.0,
    stages: u8 = 1,
    stereo_phase: f32 = 90.0,
    warmth: f32 = 0.25,
    hpf_hz: f32 = 20.0,
    mix: f32 = 0.5,
    /// Effective BPM/BPB resolved by `paramsOf` (used when `sync == true`).
    bpm: f64 = 120.0,
    bpb: u8 = 4,

    pub fn effectiveRateHz(self: *const Params) f64 {
        if (!self.sync) return std.math.clamp(@as(f64, self.rate_hz), 0.05, 10.0);
        const q = divisionQuarters(self.division, self.bpb);
        const bpm = std.math.clamp(self.bpm, 20.0, 300.0);
        const hz = bpm / (60.0 * @max(q, 0.0625));
        return std.math.clamp(hz, 0.05, 20.0);
    }

    pub fn phaserCenterHz(self: *const Params) f64 {
        const d = std.math.clamp(@as(f64, self.delay_ms), 0.3, 30.0);
        const u = @log(d / 0.3) / @log(30.0 / 0.3);
        return 80.0 * std.math.pow(f64, 6000.0 / 80.0, u);
    }

    pub fn chorusVoices(self: *const Params) usize {
        return switch (@min(self.stages, 3)) {
            0 => 2,
            1 => 3,
            else => 4,
        };
    }

    pub fn phaserStages(self: *const Params) usize {
        return switch (@min(self.stages, 3)) {
            0 => 4,
            1 => 6,
            2 => 8,
            else => 12,
        };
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
    const m_idx: u8 = @intFromFloat(std.math.clamp(@round(p[0]), 0.0, 2.0));
    const d_idx: u8 = @intFromFloat(std.math.clamp(@round(p[3]), 0.0, 12.0));
    const s_idx: u8 = @intFromFloat(std.math.clamp(@round(p[7]), 0.0, 3.0));
    return .{
        .mode = @enumFromInt(m_idx),
        .rate_hz = std.math.clamp(p[1], 0.05, 10.0),
        .sync = p[2] >= 0.5,
        .division = d_idx,
        .depth = std.math.clamp(p[4], 0.0, 1.0),
        .feedback = std.math.clamp(p[5], -0.95, 0.95),
        .delay_ms = std.math.clamp(p[6], 0.3, 30.0),
        .stages = s_idx,
        .stereo_phase = std.math.clamp(p[8], 0.0, 180.0),
        .warmth = std.math.clamp(p[9], 0.0, 1.0),
        .hpf_hz = std.math.clamp(p[10], 20.0, 1000.0),
        .mix = std.math.clamp(p[11], 0.0, 1.0),
        .bpm = bpm,
        .bpb = bpb,
    };
}

/// 1st-order ZDF (TPT) allpass stage: exact unit magnitude at all frequencies,
/// unconditionally stable under per-sample frequency modulation.
const Allpass1 = struct {
    s: f64 = 0.0,

    inline fn tick(self: *Allpass1, x: f64, g_coef: f64) f64 {
        const v = (x - self.s) * g_coef;
        const y_lp = v + self.s;
        self.s = y_lp + v;
        return 2.0 * y_lp - x;
    }
};

/// 2-pole TPT SVF (Butterworth) for wet HPF.
const Svf = struct {
    ic1: f64 = 0,
    ic2: f64 = 0,
    a1: f64 = 1,
    a2: f64 = 0,
    a3: f64 = 0,
    const k: f64 = std.math.sqrt2;

    inline fn setG(self: *Svf, g: f64) void {
        self.a1 = 1.0 / (1.0 + g * (g + k));
        self.a2 = g * self.a1;
        self.a3 = g * self.a2;
    }

    inline fn tickHP(self: *Svf, v0: f64) f64 {
        const v3 = v0 - self.ic2;
        const v1 = self.a1 * self.ic1 + self.a2 * v3;
        const v2 = self.ic2 + self.a2 * self.ic1 + self.a3 * v3;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        return v0 - k * v1 - v2;
    }
};

inline fn sanitize(x: f32) f64 {
    return if (std.math.isFinite(x)) @as(f64, x) else 0.0;
}

/// Bounded soft saturator used in feedback loops (smooth, never diverges even at ±0.95 fb).
inline fn satLoop(x: f64, warmth: f64) f64 {
    const drv = 1.0 + 1.8 * warmth;
    return std.math.tanh(x * drv) / drv * 1.15;
}

pub const ModFx = struct {
    fs: f64,
    a_sm: f64,
    buf: [2][buf_len]f32 = .{ @splat(0.0), @splat(0.0) },
    wp: usize = 0,

    // Phaser allpass cascades & feedback state
    ap: [2][max_stages]Allpass1 = .{ [_]Allpass1{.{}} ** max_stages, [_]Allpass1{.{}} ** max_stages },
    ap_fb: [2]f64 = .{ 0.0, 0.0 },
    // Chorus/Flanger feedback & BBD LP damping state
    bbd_lp: [2]f64 = .{ 0.0, 0.0 },
    hp: [2]Svf = .{ .{}, .{} },

    // LFO phase (0..2π)
    lfo_ph: f64 = 0.0,

    // Per-sample smoothed parameters
    rate_s: f64 = 0.5,
    depth_s: f64 = 0.5,
    fb_s: f64 = 0.2,
    delay_ms_s: f64 = 10.0,
    center_log_s: f64 = 6.5,
    st_rad_s: f64 = 0.5 * std.math.pi,
    warmth_s: f64 = 0.25,
    g_hp_s: f64 = 0.0,
    mix_s: f64 = 0.5,
    primed: bool = false,

    // Live metering fields
    lfo_l: f32 = 0.0,
    lfo_r: f32 = 0.0,
    wet_rms: [2]f32 = .{ 0.0, 0.0 },

    pub fn init(fs: f64) ModFx {
        const safe_fs = @max(fs, 8000.0);
        return .{
            .fs = safe_fs,
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * safe_fs)),
        };
    }

    pub fn reset(self: *ModFx) void {
        @memset(&self.buf[0], 0.0);
        @memset(&self.buf[1], 0.0);
        self.wp = 0;
        self.ap = .{ [_]Allpass1{.{}} ** max_stages, [_]Allpass1{.{}} ** max_stages };
        self.ap_fb = .{ 0.0, 0.0 };
        self.bbd_lp = .{ 0.0, 0.0 };
        self.hp = .{ .{}, .{} };
        self.lfo_ph = 0.0;
        self.primed = false;
        self.lfo_l = 0.0;
        self.lfo_r = 0.0;
        self.wet_rms = .{ 0.0, 0.0 };
    }

    /// 4-point Hermite fractional read from inline ring buffer (`t` in samples ago).
    inline fn readHermite(self: *const ModFx, ch: usize, t_in: f64) f64 {
        const b = &self.buf[ch];
        const t = std.math.clamp(t_in, 1.0, @as(f64, @floatFromInt(buf_len - 4)));
        const ti: usize = @intFromFloat(@floor(t));
        const fr = t - @floor(t);
        const base = self.wp + buf_len - 1;
        const xm1: f64 = b[(base - ti + 1) & buf_mask];
        const x0: f64 = b[(base - ti) & buf_mask];
        const x1: f64 = b[(base - ti - 1) & buf_mask];
        const x2: f64 = b[(base - ti - 2) & buf_mask];
        const c1 = 0.5 * (x1 - xm1);
        const c2 = xm1 - 2.5 * x0 + 2.0 * x1 - 0.5 * x2;
        const c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1);
        return ((c3 * fr + c2) * fr + c1) * fr + x0;
    }

    pub fn process(self: *ModFx, p: *const Params, l: []f32, r: []f32) void {
        const n = @min(l.len, r.len);
        if (n == 0) return;

        const rate_t = p.effectiveRateHz();
        const depth_t = std.math.clamp(@as(f64, p.depth), 0.0, 1.0);
        const fb_t = std.math.clamp(@as(f64, p.feedback), -0.95, 0.95);
        const delay_ms_t = std.math.clamp(@as(f64, p.delay_ms), 0.3, 30.0);
        const center_log_t = @log(p.phaserCenterHz());
        const st_rad_t = std.math.clamp(@as(f64, p.stereo_phase), 0.0, 180.0) * (std.math.pi / 180.0);
        const warmth_t = std.math.clamp(@as(f64, p.warmth), 0.0, 1.0);
        const hpf_hz = std.math.clamp(@as(f64, p.hpf_hz), 20.0, @min(1000.0, 0.45 * self.fs));
        const g_hp_t = @tan(std.math.pi * hpf_hz / self.fs);
        const mix_t = std.math.clamp(@as(f64, p.mix), 0.0, 1.0);
        const use_hp = p.hpf_hz > 20.5;

        if (!self.primed) {
            self.rate_s = rate_t;
            self.depth_s = depth_t;
            self.fb_s = fb_t;
            self.delay_ms_s = delay_ms_t;
            self.center_log_s = center_log_t;
            self.st_rad_s = st_rad_t;
            self.warmth_s = warmth_t;
            self.g_hp_s = g_hp_t;
            self.mix_s = mix_t;
            self.hp[0].setG(g_hp_t);
            self.hp[1].setG(g_hp_t);
            self.primed = true;
        }

        const a = self.a_sm;
        const b = 1.0 - a;
        const two_pi = 2.0 * std.math.pi;
        const ms_to_smp = 0.001 * self.fs;
        const n_voices = p.chorusVoices();
        const n_stages = p.phaserStages();

        var acc_l: f64 = 0.0;
        var acc_r: f64 = 0.0;
        var last_lfo_l: f64 = 0.0;
        var last_lfo_r: f64 = 0.0;

        for (l[0..n], r[0..n]) |*xl_p, *xr_p| {
            self.rate_s = a * self.rate_s + b * rate_t;
            self.depth_s = a * self.depth_s + b * depth_t;
            self.fb_s = a * self.fb_s + b * fb_t;
            self.delay_ms_s = a * self.delay_ms_s + b * delay_ms_t;
            self.center_log_s = a * self.center_log_s + b * center_log_t;
            self.st_rad_s = a * self.st_rad_s + b * st_rad_t;
            self.warmth_s = a * self.warmth_s + b * warmth_t;
            self.g_hp_s = a * self.g_hp_s + b * g_hp_t;
            self.mix_s = a * self.mix_s + b * mix_t;

            const in_l = sanitize(xl_p.*);
            const in_r = sanitize(xr_p.*);

            const ph_l = self.lfo_ph;
            var ph_r = ph_l + self.st_rad_s;
            if (ph_r >= two_pi) ph_r -= two_pi;
            last_lfo_l = @sin(ph_l);
            last_lfo_r = @sin(ph_r);

            self.lfo_ph += two_pi * self.rate_s / self.fs;
            if (self.lfo_ph >= two_pi) self.lfo_ph -= two_pi;

            // BBD warmth LP coefficient: 18 kHz (warmth=0) down to 3.2 kHz (warmth=1)
            const bbd_fc = 18000.0 * std.math.pow(f64, 3200.0 / 18000.0, self.warmth_s);
            const bbd_a = @exp(-two_pi * @min(bbd_fc, 0.45 * self.fs) / self.fs);

            var wet_l: f64 = 0.0;
            var wet_r: f64 = 0.0;

            switch (p.mode) {
                .chorus => {
                    const base_ms = @max(self.delay_ms_s, 1.5);
                    const max_exc_ms = @min(base_ms * 0.45, 5.5) * self.depth_s;
                    const inv_v = 1.0 / @as(f64, @floatFromInt(n_voices));
                    var sum_l: f64 = 0.0;
                    var sum_r: f64 = 0.0;
                    const step = two_pi * inv_v;
                    // Scale stereo phase within one inter-voice sector so 90°/180° never aliases onto L's voice set (e.g. 4 voices @ 90°).
                    const ph_r_ch = ph_l + self.st_rad_s * inv_v;
                    for (0..n_voices) |v| {
                        const off = @as(f64, @floatFromInt(v)) * step;
                        const dl = (base_ms + max_exc_ms * @sin(ph_l + off)) * ms_to_smp;
                        const dr = (base_ms + max_exc_ms * @sin(ph_r_ch + off)) * ms_to_smp;
                        sum_l += self.readHermite(0, dl);
                        sum_r += self.readHermite(1, dr);
                    }
                    sum_l *= inv_v;
                    sum_r *= inv_v;

                    // BBD HF rolloff + soft saturation
                    self.bbd_lp[0] = sum_l + bbd_a * (self.bbd_lp[0] - sum_l);
                    self.bbd_lp[1] = sum_r + bbd_a * (self.bbd_lp[1] - sum_r);
                    wet_l = sum_l + self.warmth_s * (self.bbd_lp[0] - sum_l);
                    wet_r = sum_r + self.warmth_s * (self.bbd_lp[1] - sum_r);

                    const fb_l = satLoop(self.fb_s * wet_l, self.warmth_s);
                    const fb_r = satLoop(self.fb_s * wet_r, self.warmth_s);
                    self.buf[0][self.wp] = @floatCast(in_l + fb_l);
                    self.buf[1][self.wp] = @floatCast(in_r + fb_r);
                    self.wp = (self.wp + 1) & buf_mask;
                },
                .flanger => {
                    const base_ms = std.math.clamp(self.delay_ms_s, 0.3, 15.0);
                    const exc_ms = (base_ms - 0.15) * 0.85 * self.depth_s;
                    const dl = @max(1.0, (base_ms + exc_ms * last_lfo_l) * ms_to_smp);
                    const dr = @max(1.0, (base_ms + exc_ms * last_lfo_r) * ms_to_smp);
                    const raw_l = self.readHermite(0, dl);
                    const raw_r = self.readHermite(1, dr);

                    self.bbd_lp[0] = raw_l + bbd_a * (self.bbd_lp[0] - raw_l);
                    self.bbd_lp[1] = raw_r + bbd_a * (self.bbd_lp[1] - raw_r);
                    wet_l = raw_l + 0.5 * self.warmth_s * (self.bbd_lp[0] - raw_l);
                    wet_r = raw_r + 0.5 * self.warmth_s * (self.bbd_lp[1] - raw_r);

                    const fb_l = satLoop(self.fb_s * wet_l, self.warmth_s);
                    const fb_r = satLoop(self.fb_s * wet_r, self.warmth_s);
                    self.buf[0][self.wp] = @floatCast(in_l + fb_l);
                    self.buf[1][self.wp] = @floatCast(in_r + fb_r);
                    self.wp = (self.wp + 1) & buf_mask;
                },
                .phaser => {
                    const span_oct = 2.4 * self.depth_s;
                    const base_fc = @exp(self.center_log_s);
                    const fc_l = std.math.clamp(base_fc * std.math.exp2(span_oct * last_lfo_l), 25.0, 0.42 * self.fs);
                    const fc_r = std.math.clamp(base_fc * std.math.exp2(span_oct * last_lfo_r), 25.0, 0.42 * self.fs);
                    const gl = @tan(std.math.pi * fc_l / self.fs);
                    const gr = @tan(std.math.pi * fc_r / self.fs);
                    const coef_l = gl / (1.0 + gl);
                    const coef_r = gr / (1.0 + gr);

                    var yl = satLoop(in_l + self.fb_s * self.ap_fb[0], self.warmth_s);
                    var yr = satLoop(in_r + self.fb_s * self.ap_fb[1], self.warmth_s);
                    for (0..n_stages) |st| {
                        yl = self.ap[0][st].tick(yl, coef_l);
                        yr = self.ap[1][st].tick(yr, coef_r);
                    }
                    self.ap_fb[0] = yl;
                    self.ap_fb[1] = yr;

                    // Classic phaser wet sum: 0.5 * (in + allpass) yields maximum notch depth at mix=1
                    wet_l = 0.5 * (in_l + yl);
                    wet_r = 0.5 * (in_r + yr);
                },
            }

            // Optional wet HPF (always ticked for click-free automation)
            self.hp[0].setG(self.g_hp_s);
            self.hp[1].setG(self.g_hp_s);
            const hpl = self.hp[0].tickHP(wet_l);
            const hpr = self.hp[1].tickHP(wet_r);
            if (use_hp) {
                wet_l = hpl;
                wet_r = hpr;
            }

            acc_l += wet_l * wet_l;
            acc_r += wet_r * wet_r;

            xl_p.* = @floatCast(in_l + self.mix_s * (wet_l - in_l));
            xr_p.* = @floatCast(in_r + self.mix_s * (wet_r - in_r));
        }

        const inv_n = 1.0 / @as(f64, @floatFromInt(n));
        self.lfo_l = @floatCast(last_lfo_l);
        self.lfo_r = @floatCast(last_lfo_r);
        self.wet_rms = .{ @floatCast(@sqrt(acc_l * inv_n)), @floatCast(@sqrt(acc_r * inv_n)) };
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "modfx: all 3 modes produce bounded stereo modulation" {
    const fs = 48000.0;
    const n = 24000;
    for ([_]Mode{ .chorus, .flanger, .phaser }) |m| {
        var fx = ModFx.init(fs);
        const p: Params = .{
            .mode = m,
            .rate_hz = 1.5,
            .depth = 0.8,
            .feedback = 0.4,
            .delay_ms = if (m == .flanger) 2.5 else 10.0,
            .stages = 2,
            .stereo_phase = 90.0,
            .warmth = 0.3,
            .mix = 0.7,
        };
        var l: [n]f32 = undefined;
        var r: [n]f32 = undefined;
        for (&l, &r, 0..) |*a, *b, i| {
            const t = @as(f64, @floatFromInt(i)) / fs;
            // Rich harmonic signal (saw-like sum)
            const s = 0.25 * @sin(2.0 * std.math.pi * 220.0 * t) +
                0.15 * @sin(2.0 * std.math.pi * 660.0 * t) +
                0.1 * @sin(2.0 * std.math.pi * 1540.0 * t);
            a.* = @floatCast(s);
            b.* = @floatCast(s);
        }
        fx.process(&p, &l, &r);
        var pk: f32 = 0;
        var diff: f64 = 0;
        for (l[4800..], r[4800..]) |a, b| {
            try testing.expect(std.math.isFinite(a) and std.math.isFinite(b));
            pk = @max(pk, @max(@abs(a), @abs(b)));
            diff += @abs(@as(f64, a) - @as(f64, b));
        }
        try testing.expect(pk > 0.05 and pk < 4.0);
        // 90° stereo phase must produce audible stereo difference from mono input
        try testing.expect(diff / @as(f64, n - 4800) > 0.005);
    }
}

test "modfx: zero NaN/Inf and bounded output at +/-0.95 feedback across all modes" {
    const fs = 48000.0;
    const n = 24000;
    for ([_]Mode{ .chorus, .flanger, .phaser }) |m| {
        for ([_]f32{ -0.95, 0.95 }) |fb| {
            var fx = ModFx.init(fs);
            const p: Params = .{
                .mode = m,
                .rate_hz = 2.0,
                .depth = 1.0,
                .feedback = fb,
                .delay_ms = if (m == .flanger) 1.0 else 8.0,
                .stages = 3,
                .warmth = 0.5,
                .mix = 1.0,
            };
            var l: [n]f32 = undefined;
            var r: [n]f32 = undefined;
            for (&l, &r, 0..) |*a, *b, i| {
                const s: f32 = if (i < 480) @floatCast(0.9 * @sin(2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i)) / fs)) else 0.0;
                a.* = s;
                b.* = s;
            }
            fx.process(&p, &l, &r);
            var pk: f32 = 0;
            for (l, r) |a, b| {
                try testing.expect(std.math.isFinite(a));
                try testing.expect(std.math.isFinite(b));
                pk = @max(pk, @max(@abs(a), @abs(b)));
            }
            try testing.expect(pk < 4.0);
        }
    }
}

test "modfx: smooth mix and rate automation (no clicks)" {
    const fs = 48000.0;
    var fx = ModFx.init(fs);
    var p: Params = .{ .mode = .chorus, .rate_hz = 0.2, .depth = 0.6, .mix = 0.0 };
    var prev: f32 = 0;
    var max_step: f32 = 0;
    var i: usize = 0;
    while (i < 16384) : (i += 64) {
        var l: [64]f32 = undefined;
        var r: [64]f32 = undefined;
        for (&l, &r, 0..) |*a, *b, k| {
            const s: f32 = @floatCast(0.4 * @sin(2.0 * std.math.pi * 330.0 * @as(f64, @floatFromInt(i + k)) / fs));
            a.* = s;
            b.* = s;
        }
        const u = @as(f32, @floatFromInt(i)) / 16384.0;
        p.mix = u;
        p.rate_hz = 0.2 + 6.0 * u;
        fx.process(&p, &l, &r);
        for (l, 0..) |v, k| {
            if (i + k > 256) max_step = @max(max_step, @abs(v - prev));
            prev = v;
        }
    }
    try testing.expect(max_step < 0.06);
}

test "modfx: block-size invariance (1 / 37 / 128 / 512)" {
    const fs = 48000.0;
    const n = 1024;
    var in_l: [n]f32 = undefined;
    var in_r: [n]f32 = undefined;
    for (&in_l, &in_r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        a.* = @floatCast(0.4 * @sin(2.0 * std.math.pi * 300.0 * t) + 0.2 * @sin(2.0 * std.math.pi * 1100.0 * t));
        b.* = @floatCast(0.35 * @cos(2.0 * std.math.pi * 450.0 * t));
    }

    for ([_]Mode{ .chorus, .flanger, .phaser }) |m| {
        const p: Params = .{
            .mode = m,
            .rate_hz = 1.2,
            .depth = 0.7,
            .feedback = 0.5,
            .delay_ms = 6.0,
            .stages = 2,
            .stereo_phase = 110.0,
            .warmth = 0.4,
            .hpf_hz = 120.0,
            .mix = 0.65,
        };
        var ref_l = in_l;
        var ref_r = in_r;
        var ref_fx = ModFx.init(fs);
        ref_fx.process(&p, &ref_l, &ref_r);

        for ([_]usize{ 1, 37, 128, 512 }) |bs| {
            var tl = in_l;
            var tr = in_r;
            var fx = ModFx.init(fs);
            var off: usize = 0;
            while (off < n) {
                const end = @min(n, off + bs);
                fx.process(&p, tl[off..end], tr[off..end]);
                off = end;
            }
            for (tl, ref_l, tr, ref_r) |a, ra, b, rb| {
                try testing.expectEqual(ra, a);
                try testing.expectEqual(rb, b);
            }
        }
    }
}
