//! Gate / Transient Shaper (R37 §3 Priority 4):
//!   - Hysteresis Noise Gate: opens above `thresh_db`, holds for `hold_ms`, closes below
//!     `thresh_db - hysteresis_db` smoothly down to `floor_db` (zero chatter), with internal
//!     sidechain HPF.
//!   - SPL-Style Differential Envelope Transient Shaper: level-independent log-domain differential
//!     envelopes (`fast 1 ms - med 15 ms` for attack punch; `slow 160 ms - med 25 ms` for decay
//!     sustain shaping).
//!
//! Zero heap allocations, zero latency, per-sample smoothed controls, block-size invariant,
//! NaN/Inf hardened.
//!
//! Parameter Table (`Device.fx[0..11]`):
//!   0: mode          (0=Gate, 1=Transient, 2=Both, def 2)
//!   1: thresh_db     (-80..0 dB, def -40)
//!   2: hysteresis_db (0..12 dB, def 4)
//!   3: floor_db      (-80..0 dB, def -60)
//!   4: atk_ms        (0.1..50 ms, def 1.0)
//!   5: hold_ms       (0..500 ms, def 30.0)
//!   6: rel_ms        (5..1000 ms, def 120.0)
//!   7: sc_hpf_hz     (20..500 Hz, def 20.0)
//!   8: trans_attack  (-1..+1, def 0)
//!   9: trans_sustain (-1..+1, def 0)
//!  10: mix           (0..1, def 1.0)
const std = @import("std");

pub const latency: u32 = 0;

const smooth_ms: f64 = 5.0;

pub const Mode = enum(u8) {
    gate = 0,
    transient = 1,
    both = 2,
};

pub const Params = struct {
    mode: Mode = .both,
    thresh_db: f32 = -40.0,
    hysteresis_db: f32 = 4.0,
    floor_db: f32 = -60.0,
    atk_ms: f32 = 1.0,
    hold_ms: f32 = 30.0,
    rel_ms: f32 = 120.0,
    sc_hpf_hz: f32 = 20.0,
    trans_attack: f32 = 0.0,
    trans_sustain: f32 = 0.0,
    mix: f32 = 1.0,
};

pub fn paramsOf(p: *const [32]f32) Params {
    const m_i: u8 = @intFromFloat(std.math.clamp(@round(p[0]), 0.0, 2.0));
    return .{
        .mode = @enumFromInt(m_i),
        .thresh_db = std.math.clamp(p[1], -80.0, 0.0),
        .hysteresis_db = std.math.clamp(p[2], 0.0, 12.0),
        .floor_db = std.math.clamp(p[3], -80.0, 0.0),
        .atk_ms = std.math.clamp(p[4], 0.1, 50.0),
        .hold_ms = std.math.clamp(p[5], 0.0, 500.0),
        .rel_ms = std.math.clamp(p[6], 5.0, 1000.0),
        .sc_hpf_hz = std.math.clamp(p[7], 20.0, 500.0),
        .trans_attack = std.math.clamp(p[8], -1.0, 1.0),
        .trans_sustain = std.math.clamp(p[9], -1.0, 1.0),
        .mix = std.math.clamp(p[10], 0.0, 1.0),
    };
}

/// 2-pole TPT SVF (Butterworth) for sidechain HPF.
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

inline fn toDb(x: f64) f64 {
    return 20.0 * std.math.log10(@max(x, 1e-6)); // floor -120 dB
}

inline fn fromDb(db: f64) f64 {
    return std.math.pow(f64, 10.0, db / 20.0);
}

pub const GateTrans = struct {
    fs: f64,
    a_sm: f64,

    // Sidechain HPF
    sc_hp: [2]Svf = .{ .{}, .{} },

    // Gate detector & state machine
    gate_det: f64 = 0.0,
    gate_is_open: bool = false,
    hold_rem: u32 = 0,
    gate_gain: f64 = 1.0,

    // Transient shaper differential envelopes (linear amplitude peak followers -> log dB diff)
    env_fast: f64 = 1e-6,
    env_med: f64 = 1e-6,
    env_slow: f64 = 1e-6,
    trans_db_s: f64 = 0.0,

    // Fixed time constants for detector & transient shaper
    a_gdet_atk: f64,
    a_gdet_rel: f64,
    a_fast_atk: f64,
    a_fast_rel: f64,
    a_med_atk: f64,
    a_med_rel: f64,
    a_slow_atk: f64,
    a_slow_rel: f64,
    a_tr_sm: f64,

    // Per-sample smoothed parameters
    th_s: f64 = -40.0,
    hyst_s: f64 = 4.0,
    floor_g_s: f64 = 0.001,
    sc_g_s: f64 = 0.0,
    ta_s: f64 = 0.0,
    ts_s: f64 = 0.0,
    mix_s: f64 = 1.0,
    primed: bool = false,

    // Live metering fields
    gr_db: f32 = 0.0,
    gate_open: bool = false,
    trans_db: f32 = 0.0,

    pub fn init(fs: f64) GateTrans {
        const safe_fs = @max(fs, 8000.0);
        return .{
            .fs = safe_fs,
            .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * safe_fs)),
            .a_gdet_atk = @exp(-1.0 / (0.00015 * safe_fs)),
            .a_gdet_rel = @exp(-1.0 / (0.015 * safe_fs)),
            // Fast 1 ms attack / 15 ms release
            .a_fast_atk = @exp(-1.0 / (0.001 * safe_fs)),
            .a_fast_rel = @exp(-1.0 / (0.015 * safe_fs)),
            // Medium 15 ms attack / 30 ms release
            .a_med_atk = @exp(-1.0 / (0.015 * safe_fs)),
            .a_med_rel = @exp(-1.0 / (0.030 * safe_fs)),
            // Slow 15 ms attack / 180 ms release
            .a_slow_atk = @exp(-1.0 / (0.015 * safe_fs)),
            .a_slow_rel = @exp(-1.0 / (0.180 * safe_fs)),
            .a_tr_sm = @exp(-1.0 / (0.0005 * safe_fs)),
        };
    }

    pub fn reset(self: *GateTrans) void {
        self.sc_hp = .{ .{}, .{} };
        self.gate_det = 0.0;
        self.gate_is_open = false;
        self.hold_rem = 0;
        self.gate_gain = 1.0;
        self.env_fast = 1e-6;
        self.env_med = 1e-6;
        self.env_slow = 1e-6;
        self.trans_db_s = 0.0;
        self.primed = false;
        self.gr_db = 0.0;
        self.gate_open = false;
        self.trans_db = 0.0;
    }

    pub fn process(self: *GateTrans, p: *const Params, l: []f32, r: []f32) void {
        const n = @min(l.len, r.len);
        if (n == 0) return;

        const th_t = std.math.clamp(@as(f64, p.thresh_db), -80.0, 0.0);
        const hyst_t = std.math.clamp(@as(f64, p.hysteresis_db), 0.0, 12.0);
        const floor_db_c = std.math.clamp(@as(f64, p.floor_db), -80.0, 0.0);
        const floor_g_t: f64 = if (floor_db_c <= -79.5) 0.0 else fromDb(floor_db_c);
        const sc_hz = std.math.clamp(@as(f64, p.sc_hpf_hz), 20.0, @min(500.0, 0.45 * self.fs));
        const sc_g_t = @tan(std.math.pi * sc_hz / self.fs);
        const use_sc_hp = p.sc_hpf_hz > 20.5;
        const ta_t = std.math.clamp(@as(f64, p.trans_attack), -1.0, 1.0);
        const ts_t = std.math.clamp(@as(f64, p.trans_sustain), -1.0, 1.0);
        const mix_t = std.math.clamp(@as(f64, p.mix), 0.0, 1.0);

        const a_gate_atk = @exp(-1.0 / (std.math.clamp(@as(f64, p.atk_ms), 0.1, 50.0) * 0.001 * self.fs));
        const a_gate_rel = @exp(-1.0 / (std.math.clamp(@as(f64, p.rel_ms), 5.0, 1000.0) * 0.001 * self.fs));
        const hold_smp: u32 = @intFromFloat(@round(std.math.clamp(@as(f64, p.hold_ms), 0.0, 500.0) * 0.001 * self.fs));

        const use_gate = (p.mode == .gate or p.mode == .both);
        const use_trans = (p.mode == .transient or p.mode == .both);

        if (!self.primed) {
            self.th_s = th_t;
            self.hyst_s = hyst_t;
            self.floor_g_s = floor_g_t;
            self.sc_g_s = sc_g_t;
            self.ta_s = ta_t;
            self.ts_s = ts_t;
            self.mix_s = mix_t;
            self.sc_hp[0].setG(sc_g_t);
            self.sc_hp[1].setG(sc_g_t);
            self.gate_gain = if (use_gate) floor_g_t else 1.0;
            self.primed = true;
        }

        const a = self.a_sm;
        const b = 1.0 - a;
        var last_tot_db: f64 = 0.0;
        var peak_trans_db: f64 = 0.0;

        for (l[0..n], r[0..n]) |*xl_p, *xr_p| {
            self.th_s = a * self.th_s + b * th_t;
            self.hyst_s = a * self.hyst_s + b * hyst_t;
            self.floor_g_s = a * self.floor_g_s + b * floor_g_t;
            self.sc_g_s = a * self.sc_g_s + b * sc_g_t;
            self.ta_s = a * self.ta_s + b * ta_t;
            self.ts_s = a * self.ts_s + b * ts_t;
            self.mix_s = a * self.mix_s + b * mix_t;

            const in_l = sanitize(xl_p.*);
            const in_r = sanitize(xr_p.*);

            // Sidechain HPF (always ticked for smooth automation)
            self.sc_hp[0].setG(self.sc_g_s);
            self.sc_hp[1].setG(self.sc_g_s);
            const hpl = self.sc_hp[0].tickHP(in_l);
            const hpr = self.sc_hp[1].tickHP(in_r);
            const kl = if (use_sc_hp) hpl else in_l;
            const kr = if (use_sc_hp) hpr else in_r;

            const inst = @max(@abs(kl), @abs(kr));

            // ---- 1. Hysteresis Noise Gate
            const a_gd = if (inst > self.gate_det) self.a_gdet_atk else self.a_gdet_rel;
            self.gate_det = a_gd * self.gate_det + (1.0 - a_gd) * inst;
            const gdet_db = toDb(self.gate_det);

            if (self.gate_is_open) {
                if (gdet_db >= self.th_s - self.hyst_s) {
                    self.hold_rem = hold_smp;
                } else if (self.hold_rem > 0) {
                    self.hold_rem -= 1;
                } else {
                    self.gate_is_open = false;
                }
            } else {
                if (gdet_db >= self.th_s) {
                    self.gate_is_open = true;
                    self.hold_rem = hold_smp;
                }
            }

            const gate_target = if (self.gate_is_open) 1.0 else self.floor_g_s;
            const a_g = if (gate_target > self.gate_gain) a_gate_atk else a_gate_rel;
            self.gate_gain = a_g * self.gate_gain + (1.0 - a_g) * gate_target;

            // ---- 2. SPL-style Differential Envelope Transient Shaper (linear followers -> dB diff)
            const inst_full = @max(@abs(in_l), @abs(in_r));

            const af = if (inst_full > self.env_fast) self.a_fast_atk else self.a_fast_rel;
            self.env_fast = af * self.env_fast + (1.0 - af) * inst_full;

            const am = if (inst_full > self.env_med) self.a_med_atk else self.a_med_rel;
            self.env_med = am * self.env_med + (1.0 - am) * inst_full;

            const as_c = if (inst_full > self.env_slow) self.a_slow_atk else self.a_slow_rel;
            self.env_slow = as_c * self.env_slow + (1.0 - as_c) * inst_full;

            const fast_db = toDb(self.env_fast);
            const med_db = toDb(self.env_med);
            const slow_db = toDb(self.env_slow);

            // Attack differential: positive during sharp rise (fast > med)
            const d_atk = @max(0.0, fast_db - med_db);
            // Sustain differential: positive during decay tail (slow > med)
            const d_sus = @max(0.0, slow_db - med_db);

            // Only engage transient shaping when signal is above noise floor (-75 dB)
            const active_w = std.math.clamp((fast_db + 75.0) / 15.0, 0.0, 1.0);
            const atk_env = std.math.tanh(d_atk / 9.0) * active_w;
            const sus_env = std.math.tanh(d_sus / 8.0) * active_w;

            const raw_tr_db = std.math.clamp(self.ta_s * 15.0 * atk_env + self.ts_s * 24.0 * sus_env, -30.0, 24.0);
            self.trans_db_s = self.a_tr_sm * self.trans_db_s + (1.0 - self.a_tr_sm) * raw_tr_db;
            if (@abs(self.trans_db_s) > @abs(peak_trans_db)) peak_trans_db = self.trans_db_s;

            // ---- 3. Combine & Mix
            var total_g: f64 = 1.0;
            if (use_gate) total_g *= self.gate_gain;
            if (use_trans) total_g *= fromDb(self.trans_db_s);
            last_tot_db = toDb(total_g);

            const eff_g = 1.0 + self.mix_s * (total_g - 1.0);
            xl_p.* = @floatCast(in_l * eff_g);
            xr_p.* = @floatCast(in_r * eff_g);
        }

        self.gr_db = @floatCast(last_tot_db);
        self.gate_open = self.gate_is_open;
        self.trans_db = @floatCast(peak_trans_db);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn peakOf(x: []const f32) f32 {
    var pk: f32 = 0;
    for (x) |v| pk = @max(pk, @abs(v));
    return pk;
}

fn rmsOf(x: []const f32) f64 {
    var s: f64 = 0;
    for (x) |v| s += @as(f64, v) * @as(f64, v);
    return @sqrt(s / @as(f64, @floatFromInt(x.len)));
}

test "gate: silences noise below threshold and opens cleanly on hit without hysteresis chatter" {
    const fs = 48000.0;
    var gt = GateTrans.init(fs);
    const p: Params = .{
        .mode = .gate,
        .thresh_db = -24.0,
        .hysteresis_db = 6.0,
        .floor_db = -60.0,
        .atk_ms = 0.5,
        .hold_ms = 20.0,
        .rel_ms = 40.0,
    };

    // 1. Quiet noise (-40 dB) should be attenuated to floor (-60 dB -> total -100 dB)
    var q_l: [4800]f32 = undefined;
    var q_r: [4800]f32 = undefined;
    for (&q_l, &q_r, 0..) |*a, *b, i| {
        a.* = @floatCast(0.01 * @sin(2.0 * std.math.pi * 400.0 * @as(f64, @floatFromInt(i)) / fs));
        b.* = a.*;
    }
    gt.process(&p, &q_l, &q_r);
    try testing.expect(!gt.gate_open);
    try testing.expect(peakOf(q_l[1000..]) < 1e-4);

    // 2. Loud hit (-6 dB) opens the gate cleanly
    var h_l: [2400]f32 = undefined;
    var h_r: [2400]f32 = undefined;
    for (&h_l, &h_r, 0..) |*a, *b, i| {
        a.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 400.0 * @as(f64, @floatFromInt(i)) / fs));
        b.* = a.*;
    }
    gt.process(&p, &h_l, &h_r);
    try testing.expect(gt.gate_open);
    try testing.expect(peakOf(h_l[1200..]) > 0.48);

    // 3. Signal drops to -27 dB (3 dB below thresh, still 3 dB ABOVE thresh - hyst = -30 dB):
    // Gate MUST stay open with zero chatter!
    var mid_l: [4800]f32 = undefined;
    var mid_r: [4800]f32 = undefined;
    for (&mid_l, &mid_r, 0..) |*a, *b, i| {
        a.* = @floatCast(0.045 * @sin(2.0 * std.math.pi * 400.0 * @as(f64, @floatFromInt(i)) / fs));
        b.* = a.*;
    }
    gt.process(&p, &mid_l, &mid_r);
    try testing.expect(gt.gate_open);
    try testing.expect(peakOf(mid_l[3000..]) > 0.04);
}

test "transient: attack boost increases drum peak while sustain cut shortens tail" {
    const fs = 48000.0;
    const n = 14400; // 300 ms

    // Synthetic decaying drum hit starting at sample 2400
    var dry_l: [n]f32 = @splat(0.0);
    for (2400..n) |i| {
        const t = @as(f64, @floatFromInt(i - 2400)) / fs;
        const env = @exp(-t * 14.0);
        dry_l[i] = @floatCast(0.35 * env * @sin(2.0 * std.math.pi * 160.0 * t));
    }
    const dry_pk = peakOf(dry_l[2400..2900]);
    const dry_tail = rmsOf(dry_l[4800..11000]);

    // Attack boost (+1.0) increases initial drum peak
    var atk_l = dry_l;
    var atk_r = dry_l;
    var gt_atk = GateTrans.init(fs);
    const p_atk: Params = .{ .mode = .transient, .trans_attack = 1.0, .trans_sustain = 0.0 };
    gt_atk.process(&p_atk, &atk_l, &atk_r);
    const boost_pk = peakOf(atk_l[2400..2900]);
    try testing.expect(boost_pk > dry_pk * 1.4);

    // Sustain cut (-1.0) shortens tail while keeping initial peak close to dry
    var sus_l = dry_l;
    var sus_r = dry_l;
    var gt_sus = GateTrans.init(fs);
    const p_sus: Params = .{ .mode = .transient, .trans_attack = 0.0, .trans_sustain = -1.0 };
    gt_sus.process(&p_sus, &sus_l, &sus_r);
    const cut_tail = rmsOf(sus_l[4800..11000]);
    const cut_pk = peakOf(sus_l[2400..2900]);
    try testing.expect(cut_tail < dry_tail * 0.5);
    try testing.expectApproxEqAbs(dry_pk, cut_pk, 0.06);
}

test "gate_trans: block-size invariance (1 / 37 / 128 / 512)" {
    const fs = 48000.0;
    const n = 2048;
    const p: Params = .{
        .mode = .both,
        .thresh_db = -30.0,
        .hysteresis_db = 4.0,
        .floor_db = -50.0,
        .atk_ms = 2.0,
        .hold_ms = 15.0,
        .rel_ms = 80.0,
        .sc_hpf_hz = 100.0,
        .trans_attack = 0.6,
        .trans_sustain = -0.5,
        .mix = 0.9,
    };
    var in_l: [n]f32 = undefined;
    var in_r: [n]f32 = undefined;
    for (&in_l, &in_r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / fs;
        const env: f64 = if (i < 300) 0.005 else @exp(-@as(f64, @floatFromInt(i - 300)) / (0.04 * fs));
        a.* = @floatCast(0.5 * env * @sin(2.0 * std.math.pi * 220.0 * t));
        b.* = @floatCast(0.45 * env * @cos(2.0 * std.math.pi * 260.0 * t));
    }

    var ref_l = in_l;
    var ref_r = in_r;
    var gt_ref = GateTrans.init(fs);
    gt_ref.process(&p, &ref_l, &ref_r);

    for ([_]usize{ 1, 37, 128, 512 }) |bs| {
        var tl = in_l;
        var tr = in_r;
        var gt = GateTrans.init(fs);
        var off: usize = 0;
        while (off < n) {
            const end = @min(n, off + bs);
            gt.process(&p, tl[off..end], tr[off..end]);
            off = end;
        }
        for (tl, ref_l, tr, ref_r) |a, ra, b, rb| {
            try testing.expectEqual(ra, a);
            try testing.expectEqual(rb, b);
        }
    }
}
