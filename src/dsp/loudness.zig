//! Loudness metering (D79): ITU-R BS.1770-4 / EBU R128 — K-weighting, momentary (400 ms),
//! short-term (3 s), gated integrated loudness, loudness range (EBU Tech 3342) and true peak
//! (4× oversampled). Real-time safe: fixed state, no allocation. Integrated loudness and LRA use
//! 0.1 LU histograms (as libebur128's histogram mode), so a session of any length costs the
//! same memory and the result is exact to the bin width.
const std = @import("std");

pub const max_channels = 2;

/// One biquad, direct form I, f64 state (K-weighting runs at the input rate).
const Biquad = struct {
    b0: f64 = 1,
    b1: f64 = 0,
    b2: f64 = 0,
    a1: f64 = 0,
    a2: f64 = 0,
    x1: f64 = 0,
    x2: f64 = 0,
    y1: f64 = 0,
    y2: f64 = 0,
    fn run(q: *Biquad, x: f64) f64 {
        const y = q.b0 * x + q.b1 * q.x1 + q.b2 * q.x2 - q.a1 * q.y1 - q.a2 * q.y2;
        q.x2 = q.x1;
        q.x1 = x;
        q.y2 = q.y1;
        q.y1 = y;
        return y;
    }
    fn clear(q: *Biquad) void {
        q.x1 = 0;
        q.x2 = 0;
        q.y1 = 0;
        q.y2 = 0;
    }
};

/// The BS.1770 K-weighting pair (high-shelf pre-filter + RLB high-pass) for any sample rate
/// (bilinear designs with the standard's analogue parameters, as in libebur128).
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
        rlb.b0 = 1;
        rlb.b1 = -2;
        rlb.b2 = 1;
        rlb.a1 = 2.0 * (K * K - 1.0) / a0;
        rlb.a2 = (1.0 - K / Q + K * K) / a0;
    }
    return .{ pre, rlb };
}

// ------------------------------------------------------------------ true peak (4× polyphase)

pub const tp_taps = 48; // 12 per phase
const tp_phase = tp_taps / 4;
/// Windowed-sinc low-pass at the input Nyquist for 4× interpolation (Blackman–Harris window),
/// split into 4 phases; phase 0 is the original sample.
const tp_coef: [4][tp_phase]f32 = blk: {
    @setEvalBranchQuota(100000);
    var c: [4][tp_phase]f32 = undefined;
    var h: [tp_taps]f64 = undefined;
    const n = @as(f64, tp_taps);
    for (0..tp_taps) |i| {
        const x = @as(f64, @floatFromInt(i)) - (n - 1) / 2.0;
        const t = x / 4.0; // in input samples
        const sinc = if (@abs(t) < 1e-12) 1.0 else @sin(std.math.pi * t) / (std.math.pi * t);
        const w = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / (n - 1);
        const win = 0.35875 - 0.48829 * @cos(w) + 0.14128 * @cos(2 * w) - 0.01168 * @cos(3 * w);
        h[i] = sinc * win;
    }
    for (0..4) |p| {
        var sum: f64 = 0;
        for (0..tp_phase) |k| sum += h[k * 4 + p];
        for (0..tp_phase) |k| c[p][k] = @floatCast(h[k * 4 + p] / sum);
    }
    break :blk c;
};

const TruePeak = struct {
    hist: [tp_phase]f32 = @splat(0),
    pos: usize = 0,
    max: f32 = 0,
    fn put(t: *TruePeak, x: f32) void {
        t.hist[t.pos] = x;
        t.pos = (t.pos + 1) % tp_phase;
        for (tp_coef) |ph| {
            var acc: f32 = 0;
            for (0..tp_phase) |k| acc += ph[k] * t.hist[(t.pos + tp_phase - 1 - k) % tp_phase];
            t.max = @max(t.max, @abs(acc));
        }
        t.max = @max(t.max, @abs(x));
    }
};

// ------------------------------------------------------------------ histograms (0.1 LU bins)

const hist_lo: f64 = -70.0; // absolute gate
const hist_hi: f64 = 10.0;
const hist_bins = 800; // 0.1 LU

fn binOf(lufs: f64) ?usize {
    if (!(lufs >= hist_lo)) return null; // below the absolute gate (or NaN / -inf)
    const i: usize = @intFromFloat(@floor((@min(lufs, hist_hi - 0.0001) - hist_lo) * 10.0));
    return @min(i, hist_bins - 1);
}
fn binLufs(i: usize) f64 {
    return hist_lo + (@as(f64, @floatFromInt(i)) + 0.5) / 10.0;
}
fn energy(lufs: f64) f64 {
    return std.math.pow(f64, 10.0, (lufs + 0.691) / 10.0);
}
fn lufsOf(e: f64) f64 {
    if (e <= 0) return -std.math.inf(f64);
    return -0.691 + 10.0 * std.math.log10(e);
}

const Hist = struct {
    n: [hist_bins]u32 = @splat(0),
    fn add(h: *Hist, lufs: f64) void {
        if (binOf(lufs)) |i| h.n[i] +|= 1;
    }
    /// Energy-mean loudness of the bins at or above `gate` (LUFS); -inf when empty.
    fn gatedMean(h: *const Hist, gate: f64) f64 {
        var sum: f64 = 0;
        var cnt: f64 = 0;
        for (h.n, 0..) |c, i| {
            if (c == 0 or binLufs(i) < gate) continue;
            sum += @as(f64, @floatFromInt(c)) * energy(binLufs(i));
            cnt += @floatFromInt(c);
        }
        return if (cnt == 0) -std.math.inf(f64) else lufsOf(sum / cnt);
    }
    /// The `q` quantile (0..1) of the bins at or above `gate`.
    fn quantile(h: *const Hist, gate: f64, q: f64) f64 {
        var total: u64 = 0;
        for (h.n, 0..) |c, i| if (binLufs(i) >= gate) {
            total += c;
        };
        if (total == 0) return -std.math.inf(f64);
        const want: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(total - 1)) * q));
        var seen: u64 = 0;
        for (h.n, 0..) |c, i| if (binLufs(i) >= gate) {
            if (seen + c > want) return binLufs(i);
            seen += c;
        };
        return binLufs(hist_bins - 1);
    }
};

// ------------------------------------------------------------------ the meter

pub const Readout = struct {
    /// LUFS; -inf before enough audio.
    momentary: f32 = -std.math.inf(f32),
    short_term: f32 = -std.math.inf(f32),
    integrated: f32 = -std.math.inf(f32),
    /// LU (EBU Tech 3342).
    range: f32 = 0,
    /// dBTP per channel (max since reset).
    true_peak: [max_channels]f32 = @splat(-std.math.inf(f32)),
    /// Max momentary / short-term since reset.
    max_momentary: f32 = -std.math.inf(f32),
    max_short_term: f32 = -std.math.inf(f32),
};

pub const Meter = struct {
    channels: usize = 2,
    k: [max_channels][2]Biquad = undefined,
    tp: [max_channels]TruePeak = @splat(.{}),
    /// samples per 100 ms hop
    hop: usize = 4800,
    in_hop: usize = 0,
    /// K-weighted energy (sum of squares) of the current hop, per channel
    acc: [max_channels]f64 = @splat(0),
    /// the last 30 hops' mean squares summed over channels (3 s ring)
    hops: [30]f64 = @splat(0),
    hop_n: usize = 0,
    hop_pos: usize = 0,
    blocks: Hist = .{},
    shorts: Hist = .{},
    out: Readout = .{},

    pub fn init(fs: f32, channels: usize) Meter {
        var m: Meter = .{ .channels = @min(max_channels, @max(1, channels)) };
        m.setRate(fs);
        return m;
    }
    pub fn setRate(m: *Meter, fs: f32) void {
        const kw = kWeighting(fs);
        for (&m.k) |*c| c.* = kw;
        m.hop = @max(1, @as(usize, @intFromFloat(@round(fs * 0.1))));
        m.reset();
    }
    /// Clears integrated loudness, range, maxima and true peaks (keeps the filters' rate).
    pub fn reset(m: *Meter) void {
        for (&m.k) |*c| for (c) |*q| q.clear();
        m.tp = @splat(.{});
        m.in_hop = 0;
        m.acc = @splat(0);
        m.hops = @splat(0);
        m.hop_n = 0;
        m.hop_pos = 0;
        m.blocks = .{};
        m.shorts = .{};
        m.out = .{};
    }

    /// Feeds one block of channel buffers (same length). RT-safe.
    pub fn process(m: *Meter, chans: []const []const f32) void {
        const nch = @min(m.channels, chans.len);
        if (nch == 0) return;
        const n = chans[0].len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            for (0..nch) |c| {
                const x = chans[c][i];
                m.tp[c].put(x);
                const y = m.k[c][1].run(m.k[c][0].run(x));
                m.acc[c] += y * y;
            }
            m.in_hop += 1;
            if (m.in_hop == m.hop) m.endHop(nch);
        }
        for (0..nch) |c| m.out.true_peak[c] = db(m.tp[c].max);
    }

    fn endHop(m: *Meter, nch: usize) void {
        var ms: f64 = 0;
        for (0..nch) |c| {
            ms += m.acc[c] / @as(f64, @floatFromInt(m.hop)); // G = 1 for L/R (BS.1770)
            m.acc[c] = 0;
        }
        m.in_hop = 0;
        m.hops[m.hop_pos] = ms;
        m.hop_pos = (m.hop_pos + 1) % m.hops.len;
        m.hop_n += 1;
        if (m.hop_n >= 4) { // 400 ms block, 75 % overlap
            const l = lufsOf(m.meanLast(4));
            m.out.momentary = @floatCast(l);
            m.out.max_momentary = @max(m.out.max_momentary, m.out.momentary);
            m.blocks.add(l);
            const abs_mean = m.blocks.gatedMean(hist_lo);
            m.out.integrated = @floatCast(m.blocks.gatedMean(abs_mean - 10.0));
        }
        if (m.hop_n >= 30) { // 3 s short-term, updated every 100 ms
            const s = lufsOf(m.meanLast(30));
            m.out.short_term = @floatCast(s);
            m.out.max_short_term = @max(m.out.max_short_term, m.out.short_term);
            m.shorts.add(s);
            const abs_mean = m.shorts.gatedMean(hist_lo);
            const gate = abs_mean - 20.0;
            const lo = m.shorts.quantile(gate, 0.10);
            const hi = m.shorts.quantile(gate, 0.95);
            m.out.range = if (std.math.isFinite(lo) and std.math.isFinite(hi)) @floatCast(hi - lo) else 0;
        }
    }

    fn meanLast(m: *const Meter, k: usize) f64 {
        var s: f64 = 0;
        for (0..k) |j| s += m.hops[(m.hop_pos + m.hops.len - 1 - j) % m.hops.len];
        return s / @as(f64, @floatFromInt(k));
    }
};

pub fn db(x: f32) f32 {
    if (x <= 0) return -std.math.inf(f32);
    return 20 * std.math.log10(x);
}

// ------------------------------------------------------------------ tests (EBU Tech 3341/3342 style)

const testing = std.testing;

fn feedSine(m: *Meter, fs: f32, hz: f32, dbfs: f32, seconds: f32, phase: *f32) void {
    const a = std.math.pow(f32, 10, dbfs / 20);
    var l: [480]f32 = undefined;
    var r: [480]f32 = undefined;
    var left = @as(usize, @intFromFloat(fs * seconds));
    while (left > 0) {
        const n = @min(left, l.len);
        for (0..n) |i| {
            const v = a * @sin(phase.*);
            l[i] = v;
            r[i] = v;
            phase.* += 2 * std.math.pi * hz / fs;
            if (phase.* > 2 * std.math.pi) phase.* -= 2 * std.math.pi;
        }
        m.process(&.{ l[0..n], r[0..n] });
        left -= n;
    }
}

test "loudness: stereo 1 kHz sine at -23 dBFS reads -23 LUFS (M, S, I)" {
    const fs: f32 = 48000;
    var m = Meter.init(fs, 2);
    var ph: f32 = 0;
    feedSine(&m, fs, 1000, -23, 20, &ph);
    try testing.expectApproxEqAbs(@as(f32, -23), m.out.momentary, 0.1);
    try testing.expectApproxEqAbs(@as(f32, -23), m.out.short_term, 0.1);
    try testing.expectApproxEqAbs(@as(f32, -23), m.out.integrated, 0.1);
}

test "loudness: same at 44.1 kHz (K-weighting designed per rate)" {
    const fs: f32 = 44100;
    var m = Meter.init(fs, 2);
    var ph: f32 = 0;
    feedSine(&m, fs, 1000, -23, 20, &ph);
    try testing.expectApproxEqAbs(@as(f32, -23), m.out.integrated, 0.1);
}

test "loudness: relative gate drops quiet passages (-36/-23/-36 dBFS → -23 LUFS)" {
    const fs: f32 = 48000;
    var m = Meter.init(fs, 2);
    var ph: f32 = 0;
    feedSine(&m, fs, 1000, -36, 10, &ph);
    feedSine(&m, fs, 1000, -23, 60, &ph);
    feedSine(&m, fs, 1000, -36, 10, &ph);
    try testing.expectApproxEqAbs(@as(f32, -23), m.out.integrated, 0.1);
}

test "loudness: absolute gate ignores silence (-72 dBFS, then -26 dBFS → -26 LUFS)" {
    const fs: f32 = 48000;
    var m = Meter.init(fs, 2);
    var ph: f32 = 0;
    feedSine(&m, fs, 1000, -72, 10, &ph);
    feedSine(&m, fs, 1000, -26, 20, &ph);
    feedSine(&m, fs, 1000, -72, 10, &ph);
    try testing.expectApproxEqAbs(@as(f32, -26), m.out.integrated, 0.1);
}

test "loudness range: 20 s at -20 then 20 s at -30 dBFS → LRA 10 LU" {
    const fs: f32 = 48000;
    var m = Meter.init(fs, 2);
    var ph: f32 = 0;
    feedSine(&m, fs, 1000, -20, 20, &ph);
    feedSine(&m, fs, 1000, -30, 20, &ph);
    try testing.expectApproxEqAbs(@as(f32, 10), m.out.range, 1);
}

test "true peak sees the inter-sample peak a sample meter misses" {
    const fs: f32 = 48000;
    var m = Meter.init(fs, 2);
    // fs/4 sine at 45° phase: samples hit ±0.707, the waveform peaks at 1.0 (0 dBTP)
    var l: [4800]f32 = undefined;
    for (&l, 0..) |*x, i| x.* = @sin(std.math.pi / 2.0 * @as(f32, @floatFromInt(i)) + std.math.pi / 4.0);
    m.process(&.{ &l, &l });
    var sp: f32 = 0;
    for (l) |x| sp = @max(sp, @abs(x));
    try testing.expectApproxEqAbs(@as(f32, -3.01), db(sp), 0.05);
    try testing.expectApproxEqAbs(@as(f32, 0), m.out.true_peak[0], 0.3);
}

test "loudness: reset clears integrated and peaks" {
    const fs: f32 = 48000;
    var m = Meter.init(fs, 2);
    var ph: f32 = 0;
    feedSine(&m, fs, 1000, -23, 2, &ph);
    m.reset();
    try testing.expect(!std.math.isFinite(m.out.integrated));
    try testing.expect(!std.math.isFinite(m.out.true_peak[0]));
}
