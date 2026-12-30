//! Utility (R37 §3 Priority 1): Studio gain, equal-power stereo pan, M/S width, Mono,
//! phase-coherent LR4 Bass Mono + Bass Audition, independent L/R phase invert, channel routing
//! (Stereo / Swap / Left / Right), 5 Hz 1-pole DC blocker, and click-free Mute.
//!
//! 100% realtime-safe: zero heap allocations, zero locks, per-sample smoothed controls,
//! block-size invariant, NaN/Inf hardened.
//!
//! Parameter Table (`Device.fx[0..12]`):
//!   0: gain_db       (-96..+35 dB, def 0; <= -95.5 dB = -inf / silence)
//!   1: pan           (-1..+1, def 0; equal-power -3 dB pan law, unity at 0)
//!   2: width         (0..4, def 1; M/S stereo width 0%..400%)
//!   3: mono          (0/1 bool, def 0)
//!   4: bass_mono     (0/1 bool, def 0; mono-sums frequencies below bass_freq)
//!   5: bass_freq     (50..500 Hz, def 120; LR4 crossover frequency)
//!   6: bass_audition (0/1 bool, def 0; solos the < bass_freq band)
//!   7: phase_l       (0/1 bool, def 0; inverts left polarity)
//!   8: phase_r       (0/1 bool, def 0; inverts right polarity)
//!   9: channel_mode  (0=Stereo, 1=Swap, 2=Left, 3=Right, def 0)
//!  10: dc_filter     (0/1 bool, def 0; 5 Hz 1-pole DC blocker)
//!  11: mute          (0/1 bool, def 0)
const std = @import("std");

pub const latency: u32 = 0;

const smooth_ms: f64 = 5.0;
const dc_hz: f64 = 5.0;

pub const ChannelMode = enum(u8) {
    stereo = 0,
    swap = 1,
    left = 2,
    right = 3,
};

pub const Params = struct {
    gain_db: f32 = 0.0,
    pan: f32 = 0.0,
    width: f32 = 1.0,
    mono: bool = false,
    bass_mono: bool = false,
    bass_freq: f32 = 120.0,
    bass_audition: bool = false,
    phase_l: bool = false,
    phase_r: bool = false,
    channel_mode: ChannelMode = .stereo,
    dc_filter: bool = false,
    mute: bool = false,
};

pub fn paramsOf(p: *const [32]f32) Params {
    const ch_idx: u8 = @intFromFloat(std.math.clamp(@round(p[9]), 0.0, 3.0));
    return .{
        .gain_db = std.math.clamp(p[0], -96.0, 35.0),
        .pan = std.math.clamp(p[1], -1.0, 1.0),
        .width = std.math.clamp(p[2], 0.0, 4.0),
        .mono = p[3] >= 0.5,
        .bass_mono = p[4] >= 0.5,
        .bass_freq = std.math.clamp(p[5], 50.0, 500.0),
        .bass_audition = p[6] >= 0.5,
        .phase_l = p[7] >= 0.5,
        .phase_r = p[8] >= 0.5,
        .channel_mode = @enumFromInt(ch_idx),
        .dc_filter = p[10] >= 0.5,
        .mute = p[11] >= 0.5,
    };
}

/// 2-pole TPT state-variable filter (Butterworth k = sqrt(2)).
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

    inline fn tickLP(self: *Svf, v0: f64) f64 {
        const v3 = v0 - self.ic2;
        const v1 = self.a1 * self.ic1 + self.a2 * v3;
        const v2 = self.ic2 + self.a2 * self.ic1 + self.a3 * v3;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        return v2;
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

/// 4th-order Linkwitz-Riley split (LP4 + HP4 = exact 2-pole all-pass with flat magnitude).
const Lr4Split = struct {
    lp: [2]Svf = .{ .{}, .{} },
    hp: [2]Svf = .{ .{}, .{} },

    inline fn setG(self: *Lr4Split, g: f64) void {
        self.lp[0].setG(g);
        self.lp[1].setG(g);
        self.hp[0].setG(g);
        self.hp[1].setG(g);
    }

    inline fn tick(self: *Lr4Split, x: f64) [2]f64 {
        const lo = self.lp[1].tickLP(self.lp[0].tickLP(x));
        const hi = self.hp[1].tickHP(self.hp[0].tickHP(x));
        return .{ lo, hi };
    }
};

inline fn sanitize(x: f32) f64 {
    return if (std.math.isFinite(x)) @as(f64, x) else 0.0;
}

pub const Utility = struct {
    fs: f64,
    a_sm: f64,
    dc_r: f64,
    dc_g: f64,

    // Per-sample smoothed control states
    gain_s: f64 = 1.0,
    pan_l_s: f64 = 1.0,
    pan_r_s: f64 = 1.0,
    width_s: f64 = 1.0,
    ph_l_s: f64 = 1.0,
    ph_r_s: f64 = 1.0,
    bm_s: f64 = 0.0,
    ba_s: f64 = 0.0,
    dc_s: f64 = 0.0,
    g_bass_s: f64 = 0.0,
    primed: bool = false,

    // Filter states
    split: [2]Lr4Split = .{ .{}, .{} },
    dc_x: [2]f64 = .{ 0, 0 },
    dc_y: [2]f64 = .{ 0, 0 },

    // Live metering fields
    peak_l: f32 = 0.0,
    peak_r: f32 = 0.0,
    out_db: f32 = -120.0,
    corr: f32 = 1.0,

    pub fn init(fs: f64) Utility {
        const safe_fs = @max(fs, 8000.0);
        const r = @exp(-2.0 * std.math.pi * dc_hz / safe_fs);
        return .{
            .fs = safe_fs,
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * safe_fs)),
            .dc_r = r,
            .dc_g = 0.5 * (1.0 + r),
        };
    }

    pub fn reset(self: *Utility) void {
        self.primed = false;
        self.split = .{ .{}, .{} };
        self.dc_x = .{ 0, 0 };
        self.dc_y = .{ 0, 0 };
        self.peak_l = 0.0;
        self.peak_r = 0.0;
        self.out_db = -120.0;
        self.corr = 1.0;
    }

    pub fn process(self: *Utility, p: *const Params, l: []f32, r: []f32) void {
        const n = @min(l.len, r.len);
        if (n == 0) return;

        const gain_t: f64 = if (p.mute or p.gain_db <= -95.5)
            0.0
        else
            std.math.pow(f64, 10.0, std.math.clamp(@as(f64, p.gain_db), -96.0, 35.0) / 20.0);

        const pan_c = std.math.clamp(@as(f64, p.pan), -1.0, 1.0);
        const pan_l_t: f64 = if (pan_c == 0.0) 1.0 else std.math.sqrt2 * @cos((pan_c + 1.0) * (0.25 * std.math.pi));
        const pan_r_t: f64 = if (pan_c == 0.0) 1.0 else std.math.sqrt2 * @sin((pan_c + 1.0) * (0.25 * std.math.pi));

        const width_t: f64 = if (p.mono) 0.0 else std.math.clamp(@as(f64, p.width), 0.0, 4.0);
        const ph_l_t: f64 = if (p.phase_l) -1.0 else 1.0;
        const ph_r_t: f64 = if (p.phase_r) -1.0 else 1.0;
        const bm_t: f64 = if (p.bass_mono) 1.0 else 0.0;
        const ba_t: f64 = if (p.bass_audition) 1.0 else 0.0;
        const dc_t: f64 = if (p.dc_filter) 1.0 else 0.0;
        const bf = std.math.clamp(@as(f64, p.bass_freq), 50.0, @min(500.0, 0.45 * self.fs));
        const g_bass_t = @tan(std.math.pi * bf / self.fs);

        if (!self.primed) {
            self.gain_s = gain_t;
            self.pan_l_s = pan_l_t;
            self.pan_r_s = pan_r_t;
            self.width_s = width_t;
            self.ph_l_s = ph_l_t;
            self.ph_r_s = ph_r_t;
            self.bm_s = bm_t;
            self.ba_s = ba_t;
            self.dc_s = dc_t;
            self.g_bass_s = g_bass_t;
            self.split[0].setG(g_bass_t);
            self.split[1].setG(g_bass_t);
            self.primed = true;
        }

        const a = self.a_sm;
        const b = 1.0 - a;
        var pk_l: f64 = 0.0;
        var pk_r: f64 = 0.0;
        var sum_ll: f64 = 0.0;
        var sum_rr: f64 = 0.0;
        var sum_lr: f64 = 0.0;

        for (l[0..n], r[0..n]) |*xl_p, *xr_p| {
            self.gain_s = a * self.gain_s + b * gain_t;
            self.pan_l_s = a * self.pan_l_s + b * pan_l_t;
            self.pan_r_s = a * self.pan_r_s + b * pan_r_t;
            self.width_s = a * self.width_s + b * width_t;
            self.ph_l_s = a * self.ph_l_s + b * ph_l_t;
            self.ph_r_s = a * self.ph_r_s + b * ph_r_t;
            self.bm_s = a * self.bm_s + b * bm_t;
            self.ba_s = a * self.ba_s + b * ba_t;
            self.dc_s = a * self.dc_s + b * dc_t;
            self.g_bass_s = a * self.g_bass_s + b * g_bass_t;

            const in_l = sanitize(xl_p.*);
            const in_r = sanitize(xr_p.*);

            // 1. Channel routing
            var sl: f64 = undefined;
            var sr: f64 = undefined;
            switch (p.channel_mode) {
                .stereo => {
                    sl = in_l;
                    sr = in_r;
                },
                .swap => {
                    sl = in_r;
                    sr = in_l;
                },
                .left => {
                    sl = in_l;
                    sr = in_l;
                },
                .right => {
                    sl = in_r;
                    sr = in_r;
                },
            }

            // 2. Phase invert (per-channel smoothed polarity)
            sl *= self.ph_l_s;
            sr *= self.ph_r_s;

            // 3. DC blocker (always tick state so toggling is click-free)
            const dcl = self.dc_g * (sl - self.dc_x[0]) + self.dc_r * self.dc_y[0];
            self.dc_x[0] = sl;
            self.dc_y[0] = dcl;
            const dcr = self.dc_g * (sr - self.dc_x[1]) + self.dc_r * self.dc_y[1];
            self.dc_x[1] = sr;
            self.dc_y[1] = dcr;
            if (self.dc_s > 1e-9) {
                sl = sl + self.dc_s * (dcl - sl);
                sr = sr + self.dc_s * (dcr - sr);
            }

            // 4. M/S Width & Mono
            if (self.width_s != 1.0) {
                const mid = 0.5 * (sl + sr);
                const side = 0.5 * (sl - sr) * self.width_s;
                sl = mid + side;
                sr = mid - side;
            }

            // 5. Bass Mono & Bass Audition (phase-coherent LR4 split)
            const use_bass = (self.bm_s > 1e-9) or (self.ba_s > 1e-9);
            self.split[0].setG(self.g_bass_s);
            self.split[1].setG(self.g_bass_s);
            const sp_l = self.split[0].tick(sl);
            const sp_r = self.split[1].tick(sr);
            if (use_bass) {
                const lo_mono = 0.5 * (sp_l[0] + sp_r[0]);
                const lo_l = sp_l[0] + self.bm_s * (lo_mono - sp_l[0]);
                const lo_r = sp_r[0] + self.bm_s * (lo_mono - sp_r[0]);
                const hi_gain = 1.0 - self.ba_s;
                const proc_l = lo_l + hi_gain * sp_l[1];
                const proc_r = lo_r + hi_gain * sp_r[1];
                const active = @max(self.bm_s, self.ba_s);
                sl = sl + active * (proc_l - sl);
                sr = sr + active * (proc_r - sr);
            }

            // 6. Pan & Output Gain (includes Mute)
            const out_l = sl * self.pan_l_s * self.gain_s;
            const out_r = sr * self.pan_r_s * self.gain_s;

            xl_p.* = @floatCast(out_l);
            xr_p.* = @floatCast(out_r);

            pk_l = @max(pk_l, @abs(out_l));
            pk_r = @max(pk_r, @abs(out_r));
            sum_ll += out_l * out_l;
            sum_rr += out_r * out_r;
            sum_lr += out_l * out_r;
        }

        self.peak_l = @floatCast(pk_l);
        self.peak_r = @floatCast(pk_r);
        const pk = @max(pk_l, pk_r);
        self.out_db = @floatCast(if (pk > 1e-6) 20.0 * std.math.log10(pk) else -120.0);
        const denom = @sqrt(sum_ll * sum_rr);
        self.corr = @floatCast(if (denom > 1e-12) std.math.clamp(sum_lr / denom, -1.0, 1.0) else 1.0);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "utility: unity passthrough is exact" {
    var u = Utility.init(48000);
    const p: Params = .{};
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000.0;
        a.* = @floatCast(0.6 * @sin(2.0 * std.math.pi * 440.0 * t));
        b.* = @floatCast(-0.4 * @cos(2.0 * std.math.pi * 880.0 * t));
    }
    const orig_l = l;
    const orig_r = r;
    u.process(&p, &l, &r);
    for (l, orig_l, r, orig_r) |a, oa, b, ob| {
        try testing.expectApproxEqAbs(oa, a, 1e-6);
        try testing.expectApproxEqAbs(ob, b, 1e-6);
    }
}

test "utility: phase invert cancellation, L/R swap, and mute" {
    const fs = 48000.0;
    var u = Utility.init(fs);
    const p_inv: Params = .{ .phase_l = true, .phase_r = true };
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        a.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 300.0 * @as(f64, @floatFromInt(i)) / fs));
        b.* = @floatCast(0.3 * @cos(2.0 * std.math.pi * 700.0 * @as(f64, @floatFromInt(i)) / fs));
    }
    const orig_l = l;
    const orig_r = r;
    u.process(&p_inv, &l, &r);
    for (l, orig_l, r, orig_r) |a, oa, b, ob| {
        try testing.expectApproxEqAbs(@as(f32, 0.0), a + oa, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0.0), b + ob, 1e-6);
    }

    // L/R swap
    var u_swap = Utility.init(fs);
    const p_swap: Params = .{ .channel_mode = .swap };
    var sl = orig_l;
    var sr = orig_r;
    u_swap.process(&p_swap, &sl, &sr);
    for (sl, orig_r, sr, orig_l) |a, ob, b, oa| {
        try testing.expectApproxEqAbs(ob, a, 1e-6);
        try testing.expectApproxEqAbs(oa, b, 1e-6);
    }

    // Mute
    var u_mute = Utility.init(fs);
    const p_mute: Params = .{ .mute = true };
    var ml = orig_l;
    var mr = orig_r;
    u_mute.process(&p_mute, &ml, &mr);
    for (ml, mr) |a, b| {
        try testing.expectEqual(@as(f32, 0.0), a);
        try testing.expectEqual(@as(f32, 0.0), b);
    }
}

test "utility: bass mono flattens 60 Hz side to ~0 while preserving 2 kHz side" {
    const fs = 48000.0;
    const n = 24000;
    var u = Utility.init(fs);
    const p: Params = .{ .bass_mono = true, .bass_freq = 200.0 };

    // Pure side signal at 60 Hz (L = +s, R = -s)
    var l60: [n]f32 = undefined;
    var r60: [n]f32 = undefined;
    for (&l60, &r60, 0..) |*a, *b, i| {
        const s: f32 = @floatCast(0.5 * @sin(2.0 * std.math.pi * 60.0 * @as(f64, @floatFromInt(i)) / fs));
        a.* = s;
        b.* = -s;
    }
    u.process(&p, &l60, &r60);
    var side60_rms: f64 = 0;
    for (l60[8000..], r60[8000..]) |a, b| {
        const sd = 0.5 * (@as(f64, a) - @as(f64, b));
        side60_rms += sd * sd;
    }
    side60_rms = @sqrt(side60_rms / @as(f64, n - 8000));
    // Input side RMS was 0.5 / sqrt(2) ≈ 0.3536; 60 Hz is ~1.74 oct below 200 Hz -> LR4 -40 dB
    try testing.expect(side60_rms < 0.01);

    // Pure side signal at 2 kHz (L = +s, R = -s)
    u.reset();
    var l2k: [n]f32 = undefined;
    var r2k: [n]f32 = undefined;
    for (&l2k, &r2k, 0..) |*a, *b, i| {
        const s: f32 = @floatCast(0.5 * @sin(2.0 * std.math.pi * 2000.0 * @as(f64, @floatFromInt(i)) / fs));
        a.* = s;
        b.* = -s;
    }
    u.process(&p, &l2k, &r2k);
    var side2k_rms: f64 = 0;
    for (l2k[8000..], r2k[8000..]) |a, b| {
        const sd = 0.5 * (@as(f64, a) - @as(f64, b));
        side2k_rms += sd * sd;
    }
    side2k_rms = @sqrt(side2k_rms / @as(f64, n - 8000));
    try testing.expectApproxEqAbs(@as(f64, 0.5 * std.math.sqrt1_2), side2k_rms, 0.005);
}

test "utility: DC filter rejects DC while passing 1 kHz" {
    const fs = 48000.0;
    const n = 48000;
    var u = Utility.init(fs);
    const p: Params = .{ .dc_filter = true };
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const ac = 0.3 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / fs);
        a.* = @floatCast(0.5 + ac);
        b.* = @floatCast(-0.5 + ac);
    }
    u.process(&p, &l, &r);
    var mean_l: f64 = 0;
    var rms_l: f64 = 0;
    // Exact integer number of 1 kHz cycles (334 * 48 = 16032 samples) so AC mean cancels to 0.
    const start_idx: usize = 31968;
    for (l[start_idx..]) |v| {
        mean_l += v;
        rms_l += @as(f64, v) * @as(f64, v);
    }
    const cnt = @as(f64, n - start_idx);
    mean_l /= cnt;
    rms_l = @sqrt(rms_l / cnt);
    try testing.expect(@abs(mean_l) < 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.3 * std.math.sqrt1_2), rms_l, 0.005);
}

test "utility: block-size invariance (1 / 37 / 128 / 512) and NaN hardening" {
    const fs = 48000.0;
    const n = 1024;
    const p: Params = .{
        .gain_db = 3.5,
        .pan = -0.35,
        .width = 1.4,
        .bass_mono = true,
        .bass_freq = 150.0,
        .dc_filter = true,
        .phase_r = true,
    };
    var in_l: [n]f32 = undefined;
    var in_r: [n]f32 = undefined;
    for (&in_l, &in_r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        a.* = @floatCast(0.2 + 0.4 * @sin(2.0 * std.math.pi * 80.0 * t) + 0.2 * @sin(2.0 * std.math.pi * 1800.0 * t));
        b.* = @floatCast(-0.1 + 0.3 * @cos(2.0 * std.math.pi * 110.0 * t) - 0.25 * @sin(2.0 * std.math.pi * 2400.0 * t));
    }

    var ref_l = in_l;
    var ref_r = in_r;
    var u_ref = Utility.init(fs);
    u_ref.process(&p, &ref_l, &ref_r);

    for ([_]usize{ 1, 37, 128, 512 }) |bs| {
        var tl = in_l;
        var tr = in_r;
        var u = Utility.init(fs);
        var off: usize = 0;
        while (off < n) {
            const end = @min(n, off + bs);
            u.process(&p, tl[off..end], tr[off..end]);
            off = end;
        }
        for (tl, ref_l, tr, ref_r) |a, ra, b, rb| {
            try testing.expectEqual(ra, a);
            try testing.expectEqual(rb, b);
        }
    }

    // NaN / Inf hardening
    var u_nan = Utility.init(fs);
    var nl = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 0.5 };
    var nr = [_]f32{ -std.math.nan(f32), 0.25, std.math.inf(f32), -0.5 };
    u_nan.process(&p, &nl, &nr);
    for (nl, nr) |a, b| {
        try testing.expect(std.math.isFinite(a));
        try testing.expect(std.math.isFinite(b));
    }
}
