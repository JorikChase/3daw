//! Loudness Assistant: Integrated LUFS & True-Peak Target Gain Calculator.
//!
//! Standalone DSP module (`@import("std")` only) providing:
//! - Industry delivery loudness presets (`streaming`, `apple`, `club`, `broadcast`, `custom`).
//! - Instant gain / ceiling / limiter-drive recommendation from live `dsp.loudness` measurements
//!   with a crisp 1-line human summary.
//! - Offline ITU-R BS.1770-4 K-weighted integrated loudness, 3 s short-term max, EBU Tech 3342
//!   loudness range (LRA), and 4× oversampled polyphase true-peak analyzer (`measure` and
//!   `measureAndRecommend`) for offline renders and clip analysis.
const std = @import("std");

pub const Preset = enum {
    /// Spotify / YouTube / Tidal (-14.0 LUFS, -1.0 dBTP).
    streaming,
    /// Apple Music Sound Check (-16.0 LUFS, -1.0 dBTP).
    apple,
    /// Club / DJ Master (-9.0 LUFS, -0.5 dBTP).
    club,
    /// EBU R128 Broadcast (-23.0 LUFS, -1.0 dBTP).
    broadcast,
    /// User-defined LUFS and true-peak ceiling.
    custom,

    pub fn defaultTarget(p: Preset) Target {
        return switch (p) {
            .streaming => .{ .preset = .streaming, .lufs = -14.0, .ceiling_dbtp = -1.0 },
            .apple => .{ .preset = .apple, .lufs = -16.0, .ceiling_dbtp = -1.0 },
            .club => .{ .preset = .club, .lufs = -9.0, .ceiling_dbtp = -0.5 },
            .broadcast => .{ .preset = .broadcast, .lufs = -23.0, .ceiling_dbtp = -1.0 },
            .custom => .{ .preset = .custom, .lufs = -14.0, .ceiling_dbtp = -1.0 },
        };
    }

    pub fn label(p: Preset) []const u8 {
        return switch (p) {
            .streaming => "Streaming (-14 LUFS)",
            .apple => "Apple Music (-16 LUFS)",
            .club => "Club / DJ (-9 LUFS)",
            .broadcast => "Broadcast EBU R128 (-23 LUFS)",
            .custom => "Custom",
        };
    }
};

pub const Target = struct {
    preset: Preset = .streaming,
    lufs: f32 = -14.0,
    ceiling_dbtp: f32 = -1.0,

    pub fn fromPreset(p: Preset) Target {
        return p.defaultTarget();
    }

    pub fn custom(lufs: f32, ceiling_dbtp: f32) Target {
        return .{
            .preset = .custom,
            .lufs = lufs,
            .ceiling_dbtp = ceiling_dbtp,
        };
    }
};

pub const Measurement = struct {
    /// Gated integrated loudness in LUFS (-inf for silence).
    integrated_lufs: f32 = -std.math.inf(f32),
    /// Maximum true peak across channels in dBTP (-inf for silence).
    true_peak_dbtp: f32 = -std.math.inf(f32),
    /// Maximum 3 s short-term loudness in LUFS (-inf if < 3 s or silent).
    short_term_max: f32 = -std.math.inf(f32),
    /// Loudness range (LRA, EBU Tech 3342) in LU.
    lra: f32 = 0.0,
};

pub const Recommendation = struct {
    measurement: Measurement = .{},
    target: Target = .{},
    /// Exact gain (dB) to reach `target.lufs`.
    gain_db: f32 = 0.0,
    /// Peak-safe gain (dB) clamped so `true_peak_dbtp + safe_gain_db <= target.ceiling_dbtp`.
    safe_gain_db: f32 = 0.0,
    /// Limiter gain reduction (dB >= 0) needed to reach `target.lufs` without exceeding `ceiling_dbtp`.
    limiter_drive_needed_db: f32 = 0.0,
    /// Integrated LUFS achieved if applying `safe_gain_db` without a limiter.
    projected_safe_lufs: f32 = -std.math.inf(f32),
    /// True when the signal is silent or below the -70 LUFS absolute gate.
    is_silent: bool = false,
    summary_buf: [128]u8 = @splat(0),
    summary_len: usize = 0,

    pub fn summary(self: *const Recommendation) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
};

/// Compute target loudness gain, ceiling-clamped safe gain, limiter drive needed,
/// and a concise 1-line human summary from measured loudness readings.
pub fn recommend(m: Measurement, target: Target) Recommendation {
    var rec: Recommendation = .{
        .measurement = m,
        .target = target,
    };

    if (!std.math.isFinite(m.integrated_lufs) or m.integrated_lufs <= -70.0 or !std.math.isFinite(m.true_peak_dbtp)) {
        rec.is_silent = true;
        rec.gain_db = 0.0;
        rec.safe_gain_db = 0.0;
        rec.limiter_drive_needed_db = 0.0;
        rec.projected_safe_lufs = -std.math.inf(f32);
        const msg = std.fmt.bufPrint(&rec.summary_buf, "No signal (below -70.0 LUFS gate)", .{}) catch "";
        rec.summary_len = msg.len;
        return rec;
    }

    const raw_gain = target.lufs - m.integrated_lufs;
    const max_safe_gain = target.ceiling_dbtp - m.true_peak_dbtp;
    const safe_gain = @min(raw_gain, max_safe_gain);
    const limiter_drive = @max(@as(f32, 0.0), raw_gain - safe_gain);

    rec.gain_db = raw_gain;
    rec.safe_gain_db = safe_gain;
    rec.limiter_drive_needed_db = limiter_drive;
    rec.projected_safe_lufs = m.integrated_lufs + safe_gain;
    rec.is_silent = false;

    const disp_gain = if (@abs(raw_gain) < 0.05) @as(f32, 0.0) else raw_gain;
    const sign: []const u8 = if (disp_gain >= 0.0) "+" else "";
    const msg = if (limiter_drive < 0.05)
        std.fmt.bufPrint(
            &rec.summary_buf,
            "{s}{d:.1} dB -> {d:.1} LUFS (0.0 dB limiting)",
            .{ sign, disp_gain, target.lufs },
        ) catch ""
    else
        std.fmt.bufPrint(
            &rec.summary_buf,
            "{s}{d:.1} dB -> {d:.1} LUFS (+{d:.1} dB limiter ceiling)",
            .{ sign, disp_gain, target.lufs, limiter_drive },
        ) catch "";
    rec.summary_len = msg.len;

    return rec;
}

/// Offline measurement + recommendation on mono (`r == null`) or stereo PCM buffers.
pub fn measureAndRecommend(l: []const f32, r: ?[]const f32, sr: f64, target: Target) Recommendation {
    const m = measure(l, r, sr);
    return recommend(m, target);
}

/// Offline ITU-R BS.1770-4 K-weighted integrated loudness, 3 s short-term max, LRA,
/// and 4× oversampled true peak measurement.
pub fn measure(l: []const f32, r: ?[]const f32, sr: f64) Measurement {
    if (sr <= 0.0 or !std.math.isFinite(sr)) return .{};
    const n: usize = if (r) |rb| @min(l.len, rb.len) else l.len;
    if (n == 0) return .{};
    const nch: usize = if (r != null) 2 else 1;

    var meter = OfflineMeter.init(sr, nch);
    const chunk: usize = 1024;
    var off: usize = 0;
    while (off < n) {
        const len = @min(chunk, n - off);
        if (r) |rb| {
            meter.processStereo(l[off .. off + len], rb[off .. off + len]);
        } else {
            meter.processMono(l[off .. off + len]);
        }
        off += len;
    }

    const tp_lin = if (nch == 2) @max(meter.tp[0].max, meter.tp[1].max) else meter.tp[0].max;
    return .{
        .integrated_lufs = meter.integrated(),
        .true_peak_dbtp = linToDb(tp_lin),
        .short_term_max = meter.max_short_term,
        .lra = meter.lra(),
    };
}

// ============================================================================
// Standalone ITU-R BS.1770-4 K-Weighting + 4x Polyphase True Peak Engine
// ============================================================================

const Biquad = struct {
    b0: f64 = 1.0,
    b1: f64 = 0.0,
    b2: f64 = 0.0,
    a1: f64 = 0.0,
    a2: f64 = 0.0,
    x1: f64 = 0.0,
    x2: f64 = 0.0,
    y1: f64 = 0.0,
    y2: f64 = 0.0,

    inline fn run(q: *Biquad, x: f64) f64 {
        const y = q.b0 * x + q.b1 * q.x1 + q.b2 * q.x2 - q.a1 * q.y1 - q.a2 * q.y2;
        q.x2 = q.x1;
        q.x1 = x;
        q.y2 = q.y1;
        q.y1 = y;
        return y;
    }
};

fn kWeighting(fs: f64) [2]Biquad {
    var pre: Biquad = .{};
    {
        const f0 = 1681.974450955533;
        const G = 3.999843853973347;
        const Q = 0.7071752369554196;
        const K = @tan(std.math.pi * f0 / fs);
        const Vh = std.math.pow(f64, 10.0, G / 20.0);
        const Vb = std.math.pow(f64, Vh, 0.4996667741545416);
        const a0 = 1.0 + K / Q + K * K;
        pre.b0 = (Vh + Vb * K / Q + K * K) / a0;
        pre.b1 = 2.0 * (K * K - Vh) / a0;
        pre.b2 = (Vh - Vb * K / Q + K * K) / a0;
        pre.a1 = 2.0 * (K * K - 1.0) / a0;
        pre.a2 = (1.0 - K / Q + K * K) / a0;
    }
    var rlb: Biquad = .{};
    {
        const f0 = 38.13547087602444;
        const Q = 0.5003270373238773;
        const K = @tan(std.math.pi * f0 / fs);
        const a0 = 1.0 + K / Q + K * K;
        rlb.b0 = 1.0;
        rlb.b1 = -2.0;
        rlb.b2 = 1.0;
        rlb.a1 = 2.0 * (K * K - 1.0) / a0;
        rlb.a2 = (1.0 - K / Q + K * K) / a0;
    }
    return .{ pre, rlb };
}

const tp_taps = 48;
const tp_phase = tp_taps / 4;
const tp_coef: [4][tp_phase]f32 = blk: {
    @setEvalBranchQuota(100000);
    var c: [4][tp_phase]f32 = undefined;
    var h: [tp_taps]f64 = undefined;
    const n = @as(f64, tp_taps);
    for (0..tp_taps) |i| {
        const x = @as(f64, @floatFromInt(i)) - (n - 1.0) / 2.0;
        const t = x / 4.0;
        const sinc = if (@abs(t) < 1e-12) 1.0 else @sin(std.math.pi * t) / (std.math.pi * t);
        const w = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / (n - 1.0);
        const win = 0.35875 - 0.48829 * @cos(w) + 0.14128 * @cos(2.0 * w) - 0.01168 * @cos(3.0 * w);
        h[i] = sinc * win;
    }
    for (0..4) |p| {
        var sum: f64 = 0.0;
        for (0..tp_phase) |k| sum += h[k * 4 + p];
        for (0..tp_phase) |k| c[p][k] = @floatCast(h[k * 4 + p] / sum);
    }
    break :blk c;
};

const TruePeak = struct {
    hist: [tp_phase]f32 = @splat(0.0),
    pos: usize = 0,
    max: f32 = 0.0,

    inline fn put(t: *TruePeak, x: f32) void {
        const s = if (std.math.isFinite(x)) x else 0.0;
        t.hist[t.pos] = s;
        t.pos = (t.pos + 1) % tp_phase;
        for (tp_coef) |ph| {
            var acc: f32 = 0.0;
            for (0..tp_phase) |k| {
                acc += ph[k] * t.hist[(t.pos + tp_phase - 1 - k) % tp_phase];
            }
            t.max = @max(t.max, @abs(acc));
        }
        t.max = @max(t.max, @abs(s));
    }
};

const hist_lo: f64 = -70.0;
const hist_hi: f64 = 10.0;
const hist_bins = 800; // 0.1 LU resolution

fn binOf(lufs: f64) ?usize {
    if (!(lufs >= hist_lo)) return null;
    const i: usize = @intFromFloat(@floor((@min(lufs, hist_hi - 0.0001) - hist_lo) * 10.0));
    return @min(i, hist_bins - 1);
}

fn binLufs(i: usize) f64 {
    return hist_lo + (@as(f64, @floatFromInt(i)) + 0.5) / 10.0;
}

fn lufsEnergy(lufs: f64) f64 {
    return std.math.pow(f64, 10.0, (lufs + 0.691) / 10.0);
}

fn energyToLufs(e: f64) f64 {
    if (e <= 0.0) return -std.math.inf(f64);
    return -0.691 + 10.0 * std.math.log10(e);
}

fn linToDb(x: f32) f32 {
    if (x <= 0.0 or !std.math.isFinite(x)) return -std.math.inf(f32);
    return 20.0 * std.math.log10(x);
}

const Hist = struct {
    n: [hist_bins]u32 = @splat(0),

    fn add(h: *Hist, lufs: f64) void {
        if (binOf(lufs)) |i| h.n[i] +|= 1;
    }

    fn gatedMean(h: *const Hist, gate: f64) f64 {
        var sum: f64 = 0.0;
        var cnt: f64 = 0.0;
        for (h.n, 0..) |c, i| {
            if (c == 0 or binLufs(i) < gate) continue;
            sum += @as(f64, @floatFromInt(c)) * lufsEnergy(binLufs(i));
            cnt += @floatFromInt(c);
        }
        return if (cnt == 0.0) -std.math.inf(f64) else energyToLufs(sum / cnt);
    }

    fn quantile(h: *const Hist, gate: f64, q: f64) f64 {
        var total: u64 = 0;
        for (h.n, 0..) |c, i| {
            if (binLufs(i) >= gate) total += c;
        }
        if (total == 0) return -std.math.inf(f64);
        const want: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(total - 1)) * q));
        var seen: u64 = 0;
        for (h.n, 0..) |c, i| {
            if (binLufs(i) >= gate) {
                if (seen + c > want) return binLufs(i);
                seen += c;
            }
        }
        return binLufs(hist_bins - 1);
    }
};

const OfflineMeter = struct {
    channels: usize,
    k: [2][2]Biquad,
    tp: [2]TruePeak = @splat(.{}),
    hop: usize,
    in_hop: usize = 0,
    acc: [2]f64 = @splat(0.0),
    hops: [30]f64 = @splat(0.0),
    hop_n: usize = 0,
    hop_pos: usize = 0,
    blocks: Hist = .{},
    shorts: Hist = .{},
    max_short_term: f32 = -std.math.inf(f32),

    fn init(fs: f64, channels: usize) OfflineMeter {
        const kw = kWeighting(fs);
        return .{
            .channels = @min(2, @max(1, channels)),
            .k = .{ kw, kw },
            .hop = @max(1, @as(usize, @intFromFloat(@round(fs * 0.1)))),
        };
    }

    fn processStereo(m: *OfflineMeter, l: []const f32, r: []const f32) void {
        for (l, r) |xl, xr| {
            m.tp[0].put(xl);
            m.tp[1].put(xr);
            const yl = m.k[0][1].run(m.k[0][0].run(if (std.math.isFinite(xl)) @floatCast(xl) else 0.0));
            const yr = m.k[1][1].run(m.k[1][0].run(if (std.math.isFinite(xr)) @floatCast(xr) else 0.0));
            m.acc[0] += yl * yl;
            m.acc[1] += yr * yr;
            m.in_hop += 1;
            if (m.in_hop == m.hop) m.endHop();
        }
    }

    fn processMono(m: *OfflineMeter, l: []const f32) void {
        for (l) |xl| {
            m.tp[0].put(xl);
            const yl = m.k[0][1].run(m.k[0][0].run(if (std.math.isFinite(xl)) @floatCast(xl) else 0.0));
            m.acc[0] += yl * yl;
            m.in_hop += 1;
            if (m.in_hop == m.hop) m.endHop();
        }
    }

    fn endHop(m: *OfflineMeter) void {
        var ms: f64 = 0.0;
        const hop_f: f64 = @floatFromInt(m.hop);
        for (0..m.channels) |c| {
            ms += m.acc[c] / hop_f;
            m.acc[c] = 0.0;
        }
        m.in_hop = 0;
        m.hops[m.hop_pos] = ms;
        m.hop_pos = (m.hop_pos + 1) % m.hops.len;
        m.hop_n += 1;

        if (m.hop_n >= 4) {
            const mom = energyToLufs(m.meanLast(4));
            m.blocks.add(mom);
        }
        if (m.hop_n >= 30) {
            const st = energyToLufs(m.meanLast(30));
            m.shorts.add(st);
            const st_f: f32 = @floatCast(st);
            m.max_short_term = @max(m.max_short_term, st_f);
        }
    }

    fn meanLast(m: *const OfflineMeter, count: usize) f64 {
        var sum: f64 = 0.0;
        for (0..count) |j| {
            sum += m.hops[(m.hop_pos + m.hops.len - 1 - j) % m.hops.len];
        }
        return sum / @as(f64, @floatFromInt(count));
    }

    fn integrated(m: *const OfflineMeter) f32 {
        const abs_mean = m.blocks.gatedMean(hist_lo);
        if (!std.math.isFinite(abs_mean)) return -std.math.inf(f32);
        return @floatCast(m.blocks.gatedMean(abs_mean - 10.0));
    }

    fn lra(m: *const OfflineMeter) f32 {
        const abs_mean = m.shorts.gatedMean(hist_lo);
        if (!std.math.isFinite(abs_mean)) return 0.0;
        const gate = abs_mean - 20.0;
        const lo = m.shorts.quantile(gate, 0.10);
        const hi = m.shorts.quantile(gate, 0.95);
        return if (std.math.isFinite(lo) and std.math.isFinite(hi)) @floatCast(hi - lo) else 0.0;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;

test "loudness_assist: K-weighted LUFS on -18 dBFS 1 kHz stereo sine reads -18.0 LUFS" {
    const gpa = testing.allocator;
    const sr: f64 = 48000.0;
    const n: usize = 48000 * 4; // 4 seconds
    const amp: f32 = std.math.pow(f32, 10.0, -18.0 / 20.0);

    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);

    for (0..n) |i| {
        const v: f32 = amp * @as(f32, @floatCast(@sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / sr)));
        l[i] = v;
        r[i] = v;
    }

    const m = measure(l, r, sr);
    try testing.expectApproxEqAbs(@as(f32, -18.0), m.integrated_lufs, 0.2);
    try testing.expectApproxEqAbs(@as(f32, -18.0), m.true_peak_dbtp, 0.2);
    try testing.expectApproxEqAbs(@as(f32, -18.0), m.short_term_max, 0.2);

    // Streaming recommendation (-14.0 LUFS, -1.0 dBTP): +4.0 dB gain, plenty of headroom -> 0.0 dB limiting
    const rec = measureAndRecommend(l, r, sr, Target.fromPreset(.streaming));
    try testing.expect(!rec.is_silent);
    try testing.expectApproxEqAbs(@as(f32, 4.0), rec.gain_db, 0.2);
    try testing.expectApproxEqAbs(@as(f32, 4.0), rec.safe_gain_db, 0.2);
    try testing.expectApproxEqAbs(@as(f32, 0.0), rec.limiter_drive_needed_db, 0.01);
    try testing.expect(std.mem.indexOf(u8, rec.summary(), "0.0 dB limiting") != null);
}

test "loudness_assist: streaming and club recommendations with ceiling clamping" {
    // Clean headroom case: streaming target (-14 LUFS, -1 dBTP)
    const clean = recommend(.{
        .integrated_lufs = -16.4,
        .true_peak_dbtp = -4.2,
        .short_term_max = -14.0,
        .lra = 6.5,
    }, Target.fromPreset(.streaming));
    try testing.expect(!clean.is_silent);
    try testing.expectApproxEqAbs(@as(f32, 2.4), clean.gain_db, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 2.4), clean.safe_gain_db, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), clean.limiter_drive_needed_db, 0.001);
    try testing.expectEqualStrings("+2.4 dB -> -14.0 LUFS (0.0 dB limiting)", clean.summary());

    // Ceiling-clamped case: club target (-9 LUFS, -0.5 dBTP)
    const club = recommend(.{
        .integrated_lufs = -13.2,
        .true_peak_dbtp = -2.9,
        .short_term_max = -11.0,
        .lra = 5.0,
    }, Target.fromPreset(.club));
    try testing.expect(!club.is_silent);
    try testing.expectApproxEqAbs(@as(f32, 4.2), club.gain_db, 0.001);
    // Max safe gain = -0.5 - (-2.9) = +2.4 dB
    try testing.expectApproxEqAbs(@as(f32, 2.4), club.safe_gain_db, 0.001);
    // Limiter drive = 4.2 - 2.4 = 1.8 dB
    try testing.expectApproxEqAbs(@as(f32, 1.8), club.limiter_drive_needed_db, 0.001);
    try testing.expect(club.measurement.true_peak_dbtp + club.safe_gain_db <= club.target.ceiling_dbtp + 0.001);
    try testing.expectEqualStrings("+4.2 dB -> -9.0 LUFS (+1.8 dB limiter ceiling)", club.summary());

    // Broadcast attenuation case: (-23 LUFS, -1 dBTP) on a -14 LUFS master -> -9.0 dB gain, 0 limiting
    const bcast = recommend(.{
        .integrated_lufs = -14.0,
        .true_peak_dbtp = -1.0,
        .short_term_max = -12.0,
        .lra = 4.0,
    }, Target.fromPreset(.broadcast));
    try testing.expectApproxEqAbs(@as(f32, -9.0), bcast.gain_db, 0.001);
    try testing.expectApproxEqAbs(@as(f32, -9.0), bcast.safe_gain_db, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.0), bcast.limiter_drive_needed_db, 0.001);
    try testing.expectEqualStrings("-9.0 dB -> -23.0 LUFS (0.0 dB limiting)", bcast.summary());

    // Apple Music & custom targets
    const apple_t = Target.fromPreset(.apple);
    try testing.expectEqual(@as(f32, -16.0), apple_t.lufs);
    try testing.expectEqual(@as(f32, -1.0), apple_t.ceiling_dbtp);
    const custom_t = Target.custom(-11.5, -0.3);
    try testing.expectEqual(Preset.custom, custom_t.preset);
    try testing.expectEqual(@as(f32, -11.5), custom_t.lufs);
    try testing.expectEqual(@as(f32, -0.3), custom_t.ceiling_dbtp);
}

test "loudness_assist: silence guard returns zero gain safely" {
    const gpa = testing.allocator;
    const zeros = try gpa.alloc(f32, 48000 * 2);
    defer gpa.free(zeros);
    @memset(zeros, 0.0);

    const rec = measureAndRecommend(zeros, zeros, 48000.0, Target.fromPreset(.streaming));
    try testing.expect(rec.is_silent);
    try testing.expectEqual(@as(f32, 0.0), rec.gain_db);
    try testing.expectEqual(@as(f32, 0.0), rec.safe_gain_db);
    try testing.expectEqual(@as(f32, 0.0), rec.limiter_drive_needed_db);
    try testing.expect(!std.math.isFinite(rec.measurement.integrated_lufs));
    try testing.expect(rec.summary().len > 0);
}
