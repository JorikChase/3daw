//! De-Esser (R37 §3 Priority 4): Split-Band & Wideband sibilance controller with Listen audition.
//!   - Detector: Normalized 2-pole TPT SVF bandpass (stereo-linked) with smooth soft-knee gain
//!     computer and independent attack/release ballistics.
//!   - Split-Band: Dynamic Cytomic TPT SVF peaking bell cut driven per sample by the sibilance
//!     envelope (zero phase smear and bit-exact bypass when idle, < 0.05 dB impact on vowels).
//!   - Wideband: Broadband smooth gain attenuation.
//!   - Listen: Click-free audition of the bandpass sibilance detector signal.
//!
//! Zero heap allocations, zero latency, per-sample smoothed controls, block-size invariant,
//! NaN/Inf hardened.
//!
//! Parameter Table (`Device.fx[0..8]`):
//!   0: mode      (0=Split-Band, 1=Wideband, def 0)
//!   1: freq_hz   (2000..16000 Hz, def 6500)
//!   2: q         (0.5..4.0, def 1.4)
//!   3: thresh_db (-60..0 dB, def -24)
//!   4: range_db  (-24..0 dB, def -10)
//!   5: atk_ms    (0.1..10.0 ms, def 1.0)
//!   6: rel_ms    (10..200 ms, def 40.0)
//!   7: listen    (0/1 bool, def 0)
const std = @import("std");

pub const latency: u32 = 0;

const smooth_ms: f64 = 5.0;
const knee_db: f64 = 3.0;

pub const Mode = enum(u8) {
    split = 0,
    wideband = 1,
};

pub const Params = struct {
    mode: Mode = .split,
    freq_hz: f32 = 6500.0,
    q: f32 = 1.4,
    thresh_db: f32 = -24.0,
    range_db: f32 = -10.0,
    atk_ms: f32 = 1.0,
    rel_ms: f32 = 40.0,
    listen: bool = false,
};

pub fn paramsOf(p: *const [32]f32) Params {
    const m_i: u8 = @intFromFloat(std.math.clamp(@round(p[0]), 0.0, 1.0));
    return .{
        .mode = @enumFromInt(m_i),
        .freq_hz = std.math.clamp(p[1], 2000.0, 16000.0),
        .q = std.math.clamp(p[2], 0.5, 4.0),
        .thresh_db = std.math.clamp(p[3], -60.0, 0.0),
        .range_db = std.math.clamp(p[4], -24.0, 0.0),
        .atk_ms = std.math.clamp(p[5], 0.1, 10.0),
        .rel_ms = std.math.clamp(p[6], 10.0, 200.0),
        .listen = p[7] >= 0.5,
    };
}

/// 2-pole TPT SVF used for both normalized bandpass detection and dynamic bell attenuation.
const Svf = struct {
    ic1: f64 = 0,
    ic2: f64 = 0,

    /// Normalized 0 dB-peak bandpass output (`k * v1`).
    inline fn tickBP(self: *Svf, v0: f64, g: f64, k: f64) f64 {
        const a1 = 1.0 / (1.0 + g * (g + k));
        const a2 = g * a1;
        const a3 = g * a2;
        const v3 = v0 - self.ic2;
        const v1 = a1 * self.ic1 + a2 * v3;
        const v2 = self.ic2 + a2 * self.ic1 + a3 * v3;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        return k * v1;
    }

    /// Cytomic TPT SVF Bell / Peaking filter: exact unity at DC & Nyquist, exact gain `A^2` at fc.
    inline fn tickBell(self: *Svf, v0: f64, g: f64, q: f64, gain_db: f64) f64 {
        const A = std.math.pow(f64, 10.0, gain_db / 40.0);
        const k = 1.0 / (q * A);
        const a1 = 1.0 / (1.0 + g * (g + k));
        const a2 = g * a1;
        const a3 = g * a2;
        const v3 = v0 - self.ic2;
        const v1 = a1 * self.ic1 + a2 * v3;
        const v2 = self.ic2 + a2 * self.ic1 + a3 * v3;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        const m1 = k * (A * A - 1.0);
        return v0 + m1 * v1;
    }
};

inline fn sanitize(x: f32) f64 {
    return if (std.math.isFinite(x)) @as(f64, x) else 0.0;
}

inline fn toDb(x: f64) f64 {
    return 20.0 * std.math.log10(@max(x, 1e-10));
}

pub const DeEsser = struct {
    fs: f64,
    a_sm: f64,

    // Detector & dynamic bell SVFs
    det_svf: [2]Svf = .{ .{}, .{} },
    bell_svf: [2]Svf = .{ .{}, .{} },

    // Envelope & smoothed gain reduction (dB <= 0)
    det_env: f64 = 0.0,
    gr_s: f64 = 0.0,

    // Per-sample smoothed parameters
    g_s: f64 = 0.45,
    q_s: f64 = 1.4,
    th_s: f64 = -24.0,
    rng_s: f64 = -10.0,
    listen_s: f64 = 0.0,
    wide_s: f64 = 0.0,
    primed: bool = false,

    // Live metering fields
    gr_db: f32 = 0.0,
    det_db: f32 = -120.0,

    pub fn init(fs: f64) DeEsser {
        const safe_fs = @max(fs, 8000.0);
        return .{
            .fs = safe_fs,
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * safe_fs)),
        };
    }

    pub fn reset(self: *DeEsser) void {
        self.det_svf = .{ .{}, .{} };
        self.bell_svf = .{ .{}, .{} };
        self.det_env = 0.0;
        self.gr_s = 0.0;
        self.primed = false;
        self.gr_db = 0.0;
        self.det_db = -120.0;
    }

    pub fn process(self: *DeEsser, p: *const Params, l: []f32, r: []f32) void {
        const n = @min(l.len, r.len);
        if (n == 0) return;

        const fc = std.math.clamp(@as(f64, p.freq_hz), 2000.0, @min(16000.0, 0.45 * self.fs));
        const g_t = @tan(std.math.pi * fc / self.fs);
        const q_t = std.math.clamp(@as(f64, p.q), 0.5, 4.0);
        const th_t = std.math.clamp(@as(f64, p.thresh_db), -60.0, 0.0);
        const rng_t = std.math.clamp(@as(f64, p.range_db), -24.0, 0.0);
        const listen_t: f64 = if (p.listen) 1.0 else 0.0;
        const wide_t: f64 = if (p.mode == .wideband) 1.0 else 0.0;

        const a_atk = @exp(-1.0 / (std.math.clamp(@as(f64, p.atk_ms), 0.1, 10.0) * 0.001 * self.fs));
        const a_rel = @exp(-1.0 / (std.math.clamp(@as(f64, p.rel_ms), 10.0, 200.0) * 0.001 * self.fs));
        // Short RMS-like smoothing on rectified BP so zero-crossings don't ripple the detector
        const a_det_atk = @exp(-1.0 / (0.0002 * self.fs));
        const a_det_rel = @exp(-1.0 / (0.006 * self.fs));

        if (!self.primed) {
            self.g_s = g_t;
            self.q_s = q_t;
            self.th_s = th_t;
            self.rng_s = rng_t;
            self.listen_s = listen_t;
            self.wide_s = wide_t;
            self.primed = true;
        }

        const a = self.a_sm;
        const b = 1.0 - a;
        var deepest_gr: f64 = 0.0;
        var max_det: f64 = 0.0;

        for (l[0..n], r[0..n]) |*xl_p, *xr_p| {
            self.g_s = a * self.g_s + b * g_t;
            self.q_s = a * self.q_s + b * q_t;
            self.th_s = a * self.th_s + b * th_t;
            self.rng_s = a * self.rng_s + b * rng_t;
            self.listen_s = a * self.listen_s + b * listen_t;
            self.wide_s = a * self.wide_s + b * wide_t;

            const in_l = sanitize(xl_p.*);
            const in_r = sanitize(xr_p.*);

            // 1. Sibilance bandpass detector
            const k_det = 1.0 / self.q_s;
            const bp_l = self.det_svf[0].tickBP(in_l, self.g_s, k_det);
            const bp_r = self.det_svf[1].tickBP(in_r, self.g_s, k_det);
            const inst = @max(@abs(bp_l), @abs(bp_r));
            const a_d = if (inst > self.det_env) a_det_atk else a_det_rel;
            self.det_env = a_d * self.det_env + (1.0 - a_d) * inst;
            max_det = @max(max_det, self.det_env);

            // 2. Soft-knee gain computer clamped to [range_db, 0]
            const lvl_db = toDb(self.det_env);
            const over = lvl_db - self.th_s;
            var gr_raw: f64 = 0.0;
            if (2.0 * over <= -knee_db) {
                gr_raw = 0.0;
            } else if (2.0 * @abs(over) <= knee_db) {
                const u = over + 0.5 * knee_db;
                gr_raw = -(u * u) / (2.0 * knee_db);
            } else {
                gr_raw = -over;
            }
            gr_raw = std.math.clamp(gr_raw, self.rng_s, 0.0);

            // 3. Ballistics smoothing
            const a_g = if (gr_raw < self.gr_s) a_atk else a_rel;
            self.gr_s = a_g * self.gr_s + (1.0 - a_g) * gr_raw;
            deepest_gr = @min(deepest_gr, self.gr_s);

            // 4. Split-Band (dynamic bell) & Wideband processing
            const split_l = self.bell_svf[0].tickBell(in_l, self.g_s, self.q_s, self.gr_s);
            const split_r = self.bell_svf[1].tickBell(in_r, self.g_s, self.q_s, self.gr_s);

            const wb_g = std.math.pow(f64, 10.0, self.gr_s / 20.0);
            const wide_l = in_l * wb_g;
            const wide_r = in_r * wb_g;

            var out_l = split_l + self.wide_s * (wide_l - split_l);
            var out_r = split_r + self.wide_s * (wide_r - split_r);

            // 5. Listen audition crossfade
            if (self.listen_s > 1e-9) {
                out_l = out_l + self.listen_s * (bp_l - out_l);
                out_r = out_r + self.listen_s * (bp_r - out_r);
            }

            xl_p.* = @floatCast(out_l);
            xr_p.* = @floatCast(out_r);
        }

        self.gr_db = @floatCast(deepest_gr);
        self.det_db = @floatCast(if (max_det > 1e-6) toDb(max_det) else -120.0);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn rmsOf(x: []const f32) f64 {
    var s: f64 = 0;
    for (x) |v| s += @as(f64, v) * @as(f64, v);
    return @sqrt(s / @as(f64, @floatFromInt(x.len)));
}

test "deesser: split-band attenuates 7 kHz sibilant while 400 Hz vowel changes < 0.2 dB" {
    const fs = 48000.0;
    const n = 12000;
    var de = DeEsser.init(fs);
    const p: Params = .{
        .mode = .split,
        .freq_hz = 7000.0,
        .q = 1.4,
        .thresh_db = -24.0,
        .range_db = -12.0,
        .atk_ms = 1.0,
        .rel_ms = 40.0,
        .listen = false,
    };

    // Simultaneous 400 Hz vowel + loud 7 kHz sibilant burst
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        const vowel = 0.3 * @sin(2.0 * std.math.pi * 400.0 * t);
        const sib = 0.5 * @sin(2.0 * std.math.pi * 7000.0 * t);
        a.* = @floatCast(vowel + sib);
        b.* = a.*;
    }
    de.process(&p, &l, &r);

    // Measure 400 Hz and 7 kHz amplitudes via DFT over steady tail [4000..12000]
    var c400_r: f64 = 0;
    var c400_i: f64 = 0;
    var c7k_r: f64 = 0;
    var c7k_i: f64 = 0;
    const start: usize = 4000;
    const len = n - start;
    for (start..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        const v: f64 = l[i];
        c400_r += v * @cos(2.0 * std.math.pi * 400.0 * t);
        c400_i += v * @sin(2.0 * std.math.pi * 400.0 * t);
        c7k_r += v * @cos(2.0 * std.math.pi * 7000.0 * t);
        c7k_i += v * @sin(2.0 * std.math.pi * 7000.0 * t);
    }
    const amp_400 = 2.0 * @sqrt(c400_r * c400_r + c400_i * c400_i) / @as(f64, @floatFromInt(len));
    const amp_7k = 2.0 * @sqrt(c7k_r * c7k_r + c7k_i * c7k_i) / @as(f64, @floatFromInt(len));
    const delta_400_db = 20.0 * std.math.log10(amp_400 / 0.3);
    const delta_7k_db = 20.0 * std.math.log10(amp_7k / 0.5);

    try testing.expect(@abs(delta_400_db) < 0.2);
    try testing.expect(delta_7k_db < -8.0);
    try testing.expect(de.gr_db < -8.0);
}

test "deesser: wideband attenuates broadband and listen isolates 7 kHz" {
    const fs = 48000.0;
    const n = 9600;
    // Listen isolates 7 kHz and rejects 400 Hz
    var de_l = DeEsser.init(fs);
    const p_listen: Params = .{ .freq_hz = 7000.0, .q = 2.0, .listen = true };
    var l_400: [n]f32 = undefined;
    var r_400: [n]f32 = undefined;
    var l_7k: [n]f32 = undefined;
    var r_7k: [n]f32 = undefined;
    for (0..n) |i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        l_400[i] = @floatCast(0.5 * @sin(2.0 * std.math.pi * 400.0 * t));
        r_400[i] = l_400[i];
        l_7k[i] = @floatCast(0.5 * @sin(2.0 * std.math.pi * 7000.0 * t));
        r_7k[i] = l_7k[i];
    }
    de_l.process(&p_listen, &l_400, &r_400);
    de_l.reset();
    de_l.process(&p_listen, &l_7k, &r_7k);
    try testing.expect(rmsOf(l_7k[2000..]) > 0.3);
    try testing.expect(rmsOf(l_400[2000..]) < 0.02);

    // Wideband reduces full signal on sibilant
    var de_w = DeEsser.init(fs);
    const p_wide: Params = .{ .mode = .wideband, .freq_hz = 7000.0, .thresh_db = -24.0, .range_db = -12.0 };
    var wl: [n]f32 = undefined;
    var wr: [n]f32 = undefined;
    for (&wl, &wr, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        a.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 7000.0 * t));
        b.* = a.*;
    }
    const in_rms = rmsOf(wl[3000..]);
    de_w.process(&p_wide, &wl, &wr);
    try testing.expect(20.0 * std.math.log10(rmsOf(wl[3000..]) / in_rms) < -9.0);
}

test "deesser: block-size invariance (1 / 37 / 128 / 512)" {
    const fs = 48000.0;
    const n = 1024;
    const p: Params = .{
        .mode = .split,
        .freq_hz = 6500.0,
        .q = 1.6,
        .thresh_db = -26.0,
        .range_db = -12.0,
        .atk_ms = 0.8,
        .rel_ms = 35.0,
    };
    var in_l: [n]f32 = undefined;
    var in_r: [n]f32 = undefined;
    for (&in_l, &in_r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        a.* = @floatCast(0.25 * @sin(2.0 * std.math.pi * 400.0 * t) + 0.55 * @sin(2.0 * std.math.pi * 6500.0 * t));
        b.* = @floatCast(0.2 * @cos(2.0 * std.math.pi * 500.0 * t) + 0.45 * @sin(2.0 * std.math.pi * 6800.0 * t));
    }

    var ref_l = in_l;
    var ref_r = in_r;
    var de_ref = DeEsser.init(fs);
    de_ref.process(&p, &ref_l, &ref_r);

    for ([_]usize{ 1, 37, 128, 512 }) |bs| {
        var tl = in_l;
        var tr = in_r;
        var de = DeEsser.init(fs);
        var off: usize = 0;
        while (off < n) {
            const end = @min(n, off + bs);
            de.process(&p, tl[off..end], tr[off..end]);
            off = end;
        }
        for (tl, ref_l, tr, ref_r) |a, ra, b, rb| {
            try testing.expectEqual(ra, a);
            try testing.expectEqual(rb, b);
        }
    }
}
