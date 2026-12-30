//! EQ v2 analyzer (D61, R15 §7.1). Two halves:
//!
//!  - `Ring`: the audio thread writes mono samples (pre or post EQ, or another track for the
//!    collision view) into a single-producer ring. Lock-free and wait-free for the writer: plain
//!    stores, then one release store of the running write count. Writing only happens while a
//!    reader has asked recently (`watch`), so an unwatched EQ costs nothing here.
//!  - `Spectrum`: the reader (UI or MCP thread) copies the newest `n_fft` samples (seqlock-style:
//!    it re-checks the write count and drops a torn copy), windows, FFTs, and folds the bins into
//!    log-spaced columns with ballistics (instant rise, speed-dependent fall), tilt, peak hold and
//!    freeze. The FFT never runs on the audio thread.
const std = @import("std");
const core = @import("core");
const lin = @import("eq_lin.zig");

pub const ring_len = 1 << 15;
pub const n_fft = 8192;
pub const max_cols = 512;
pub const f_lo: f32 = 10;
pub const f_hi: f32 = 30_000;

pub const Ring = struct {
    buf: [ring_len]f32 = @splat(0),
    /// Samples written so far (release-stored after the samples).
    w: core.rt.Atomic(u64) = .init(0),
    /// Reader's request: keep writing until the writer's own count passes this (0 = idle).
    watch: core.rt.Atomic(u64) = .init(0),

    /// Audio thread. `x` and `y` are summed to mono (pass the same slice twice for mono).
    pub fn write(r: *Ring, x: []const f32, y: []const f32) void {
        const w = r.w.load(.monotonic);
        if (w >= r.watch.load(.monotonic)) return;
        var i: u64 = w;
        for (x, y) |a, b| {
            r.buf[@intCast(i & (ring_len - 1))] = 0.5 * (a + b);
            i += 1;
        }
        r.w.store(i, .release);
    }

    /// Reader: keep the writer going for `samples` more samples.
    pub fn keepAlive(r: *Ring, samples: u64) void {
        r.watch.store(r.w.load(.monotonic) + samples, .monotonic);
    }

    /// Reader: copy the newest out.len samples. False when there are not enough yet or the
    /// copy was torn by the writer.
    pub fn latest(r: *const Ring, out: []f32) bool {
        const w1 = r.w.load(.acquire);
        if (w1 < out.len) return false;
        const start = w1 - out.len;
        for (out, 0..) |*o, i| o.* = r.buf[@intCast((start + i) & (ring_len - 1))];
        const w2 = r.w.load(.acquire);
        return w2 - start <= ring_len;
    }
};

pub const Speed = enum { very_slow, slow, medium, fast, very_fast };

pub fn fallDbPerSec(s: Speed) f32 {
    return switch (s) {
        .very_slow => 6,
        .slow => 12,
        .medium => 24,
        .fast => 48,
        .very_fast => 96,
    };
}

pub const Settings = struct {
    speed: Speed = .medium,
    /// dB/oct around 1 kHz.
    tilt: f32 = 4.5,
    freeze: bool = false,
};

/// Frequency at the left edge of column c of `cols`.
pub fn colFreq(c: f32, cols: usize) f32 {
    return f_lo * std.math.pow(f32, f_hi / f_lo, c / @as(f32, @floatFromInt(cols)));
}

/// Geometric centre frequency of column `c` of `cols`.
pub fn colCenterFreq(c: usize, cols: usize) f32 {
    const cf: f32 = @floatFromInt(c);
    return @sqrt(colFreq(cf, cols) * colFreq(cf + 1, cols));
}

pub const floor_db: f32 = -150;
/// D175: smooth decay rate of hover peak-hold once the pointer leaves or resumes moving (dB/s).
pub const hold_decay_db_per_sec: f32 = 36;
/// D176: maximum number of top hot resonance / low-mid mud peaks reported per snapshot.
pub const max_hot_peaks: usize = 6;

pub const HotPeak = struct {
    col: u16 = 0,
    freq_hz: f32 = 0,
    db: f32 = floor_db,
    /// Prominence / resonance score in 0..1.
    score: f32 = 0,
    /// True when detected as broad low-mid mud build-up (150–450 Hz).
    mud: bool = false,
    suggested_q: f32 = 6.0,
    suggested_gain_db: f32 = -4.5,
};

pub const Spectrum = struct {
    cols: usize = 256,
    db: [max_cols]f32 = @splat(floor_db),
    peak: [max_cols]f32 = @splat(floor_db),
    /// D175: hover stillness max-hold contour (accumulates while `hold_active`, decays smoothly after).
    hold_db: [max_cols]f32 = @splat(floor_db),
    hold_active: bool = false,
    /// D176: per-bin resonance & low-mid mud prominence score (0..1) and temporal persistence.
    resonance: [max_cols]f32 = @splat(0),
    res_persist: [max_cols]f32 = @splat(0),
    hot_peaks: [max_hot_peaks]HotPeak = @splat(.{}),
    n_hot_peaks: usize = 0,
    valid: bool = false,

    pub fn clearPeaks(s: *Spectrum) void {
        s.peak = @splat(floor_db);
        s.hold_db = @splat(floor_db);
        s.hold_active = false;
    }

    /// D175: update hover peak-hold accumulation (`active = true`) or smooth decay (`active = false`).
    pub fn updateHold(s: *Spectrum, active: bool, dt: f32) void {
        const n = @min(s.cols, max_cols);
        if (active) {
            if (!s.hold_active) {
                @memcpy(s.hold_db[0..n], s.db[0..n]);
                s.hold_active = true;
            } else {
                for (s.hold_db[0..n], s.db[0..n]) |*h, d| h.* = @max(h.*, d);
            }
        } else {
            s.hold_active = false;
            const decay = hold_decay_db_per_sec * @max(dt, 0);
            for (s.hold_db[0..n], s.db[0..n]) |*h, d| h.* = @max(d, h.* - decay);
        }
    }

    /// True while hover max-hold is active or still visibly decaying back toward the live spectrum.
    pub fn holdVisible(s: *const Spectrum) bool {
        if (s.hold_active) return true;
        const n = @min(s.cols, max_cols);
        for (s.hold_db[0..n], s.db[0..n]) |h, d| if (h > d + 0.5) return true;
        return false;
    }

    /// Analyse the newest window of `ring`. `dt` = seconds since the last update. Returns false
    /// when there was nothing new to read (the display keeps falling).
    pub fn update(s: *Spectrum, sc: *Scratch, ring: *const Ring, fs: f64, dt: f32, set: Settings) bool {
        if (set.freeze) return true;
        const fall = fallDbPerSec(set.speed) * dt;
        const n = @min(s.cols, max_cols);
        if (!ring.latest(&sc.x)) {
            for (s.db[0..n]) |*v| v.* = @max(floor_db, v.* - fall);
            s.updateHold(s.hold_active, dt);
            computeResonance(s.db[0..n], n, dt, s.res_persist[0..n], s.resonance[0..n]);
            s.n_hot_peaks = detectHotPeaks(s.db[0..n], s.resonance[0..n], n, &s.hot_peaks);
            return false;
        }
        var raw: [max_cols]f32 = undefined;
        analyse(sc, fs, n, set.tilt, &raw);
        for (s.db[0..n], s.peak[0..n], raw[0..n]) |*d, *p, v| {
            d.* = if (!s.valid) v else @max(v, d.* - fall);
            p.* = @max(p.*, d.*);
        }
        s.valid = true;
        s.updateHold(s.hold_active, dt);
        computeResonance(s.db[0..n], n, dt, s.res_persist[0..n], s.resonance[0..n]);
        s.n_hot_peaks = detectHotPeaks(s.db[0..n], s.resonance[0..n], n, &s.hot_peaks);
        return true;
    }
};

/// FFT scratch (reader side, ~200 KiB): keep one per thread that analyses.
pub const Scratch = struct {
    x: [n_fft]f32 = @splat(0),
    re: [n_fft]f32 = undefined,
    im: [n_fft]f32 = undefined,
    fft: ?lin.Fft(f32) = null,
    win: [n_fft]f32 = undefined,

    pub fn init(sc: *Scratch, gpa: std.mem.Allocator) !void {
        sc.fft = try lin.Fft(f32).init(gpa, n_fft);
        for (&sc.win, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / n_fft));
    }

    pub fn deinit(sc: *Scratch, gpa: std.mem.Allocator) void {
        if (sc.fft) |*f| f.deinit(gpa);
        sc.fft = null;
    }
};

/// Spectrum of `sc.x` into `cols` log columns (dB, a full-scale sine reads 0 dB), tilted.
pub fn analyse(sc: *Scratch, fs: f64, cols: usize, tilt: f32, out: []f32) void {
    for (&sc.re, &sc.im, sc.x, sc.win) |*re, *im, x, w| {
        re.* = x * w;
        im.* = 0;
    }
    sc.fft.?.run(&sc.re, &sc.im, false);
    const norm: f32 = 4.0 / @as(f32, n_fft);
    const bin_hz: f32 = @floatCast(fs / n_fft);
    const nb = n_fft / 2;
    const mags = sc.x[0..nb]; // reuse the input buffer for |X|² (dB later)
    for (mags, 0..) |*m, k| m.* = (sc.re[k] * sc.re[k] + sc.im[k] * sc.im[k]) * norm * norm;
    for (0..cols) |c| {
        const fa = colFreq(@floatFromInt(c), cols);
        const fb = colFreq(@as(f32, @floatFromInt(c)) + 1, cols);
        const ka = fa / bin_hz;
        const kb = fb / bin_hz;
        var p: f32 = 0;
        if (kb - ka < 1) {
            // less than a bin per column: interpolate at the column centre
            const kc = 0.5 * (ka + kb);
            const k0: usize = @intFromFloat(@floor(kc));
            if (k0 + 1 < nb) {
                const t = kc - @floor(kc);
                p = mags[k0] + (mags[k0 + 1] - mags[k0]) * t;
            }
        } else {
            var k: usize = @intFromFloat(@ceil(ka));
            const ke: usize = @min(nb - 1, @as(usize, @intFromFloat(@floor(kb))));
            while (k <= ke) : (k += 1) p = @max(p, mags[k]);
        }
        const fc = @sqrt(fa * fb);
        const db = 10 * std.math.log10(@max(p, 1e-16)) + tilt * std.math.log2(fc / 1000);
        out[c] = if (fc > fs / 2) floor_db else @max(floor_db, db);
    }
}

/// Collision strength 0..1 per column between this track (`a`) and another (`b`): both loud in
/// the same region, within 18 dB of each other and within 40 dB of the louder spectrum's top.
pub fn collisions(a: []const f32, b: []const f32, out: []f32) void {
    var top: f32 = floor_db;
    for (a, b) |x, y| top = @max(top, @max(x, y));
    for (a, b, out) |x, y, *o| {
        const lo = @min(x, y);
        const level = std.math.clamp((lo - (top - 40)) / 30, 0, 1);
        const close = std.math.clamp(1 - @abs(x - y) / 18, 0, 1);
        o.* = level * close;
    }
}

/// D176: per-bin resonance & low-mid mud prominence score (0..1) with temporal persistence.
/// Combines:
///  1. narrow persistent peaks protruding sharply above a local log-frequency smoothed envelope,
///  2. broad low-mid mud build-up (150–450 Hz) protruding above the flanking reference spectrum.
pub fn computeResonance(db: []const f32, cols: usize, dt: f32, persist: []f32, out: []f32) void {
    const n = @min(cols, @min(max_cols, @min(db.len, @min(persist.len, out.len))));
    if (n < 8) {
        @memset(out[0..n], 0);
        return;
    }
    const rise_a: f32 = if (dt > 0) 1 - @exp(-dt / 0.14) else 0.25;
    const fall_a: f32 = if (dt > 0) 1 - @exp(-dt / 0.35) else 0.15;
    var top_db: f32 = floor_db;
    for (db[0..n]) |v| top_db = @max(top_db, v);
    if (top_db < -90) {
        for (persist[0..n], out[0..n]) |*p, *o| {
            p.* *= (1 - fall_a);
            if (p.* < 1e-4) p.* = 0;
            o.* = p.*;
        }
        return;
    }
    const clamp_floor = top_db - 60;
    var psum: [max_cols + 1]f32 = undefined;
    psum[0] = 0;
    var anchor_sum: f32 = 0;
    var anchor_cnt: usize = 0;
    for (0..n) |c| {
        const v = @max(db[c], clamp_floor);
        psum[c + 1] = psum[c] + v;
        const fc = colCenterFreq(c, n);
        if ((fc >= 60 and fc <= 135) or (fc >= 500 and fc <= 4000)) {
            anchor_sum += v;
            anchor_cnt += 1;
        }
    }
    const anchor_db: f32 = if (anchor_cnt > 0) anchor_sum / @as(f32, @floatFromInt(anchor_cnt)) else top_db - 24;
    const w_out: usize = std.math.clamp(n / 16, 4, 24);
    const w_in: usize = @min(w_out - 2, std.math.clamp(n / 90, 1, 4));
    for (0..n) |c| {
        const lo_o = c -| w_out;
        const hi_o = @min(n, c + w_out + 1);
        const lo_i = c -| w_in;
        const hi_i = @min(n, c + w_in + 1);
        const cnt_o = hi_o - lo_o;
        const cnt_i = hi_i - lo_i;
        const local_env: f32 = if (cnt_o > cnt_i)
            ((psum[hi_o] - psum[lo_o]) - (psum[hi_i] - psum[lo_i])) / @as(f32, @floatFromInt(cnt_o - cnt_i))
        else
            @max(db[c], clamp_floor);
        const prom_db = db[c] - local_env;
        const level_gate = std.math.clamp((db[c] - (top_db - 42)) / 18, 0, 1);
        const inst_narrow = std.math.clamp((prom_db - 5.5) / 10.0, 0, 1) * level_gate;

        const fc = colCenterFreq(c, n);
        const mud_w: f32 = if (fc >= 150 and fc <= 450)
            1
        else if (fc > 120 and fc < 150)
            (fc - 120) / 30
        else if (fc > 450 and fc < 520)
            (520 - fc) / 70
        else
            0;
        const inst_mud: f32 = if (mud_w > 0)
            std.math.clamp((db[c] - anchor_db - 4.5) / 9.0, 0, 1) * level_gate * mud_w * 0.92
        else
            0;
        const inst = @max(inst_narrow, inst_mud);
        const a = if (inst > persist[c]) rise_a else fall_a;
        persist[c] = std.math.clamp(persist[c] + a * (inst - persist[c]), 0, 1);
        if (persist[c] < 1e-4) persist[c] = 0;
        out[c] = persist[c];
    }
}

/// D176: extract up to `max_hot_peaks` non-overlapping hot resonance / low-mid mud peaks,
/// sorted by descending prominence score.
pub fn detectHotPeaks(db: []const f32, resonance: []const f32, cols: usize, out: *[max_hot_peaks]HotPeak) usize {
    const n = @min(cols, @min(max_cols, @min(db.len, resonance.len)));
    if (n < 8) return 0;
    const min_score: f32 = 0.32;
    const min_sep: usize = @max(3, n / 32);
    var used: [max_cols]bool = @splat(false);
    var count: usize = 0;
    while (count < max_hot_peaks) {
        var best_c: ?usize = null;
        var best_s: f32 = min_score;
        for (1..n - 1) |c| {
            if (used[c]) continue;
            const sc = resonance[c];
            if (sc < best_s) continue;
            if (sc < resonance[c - 1] or sc < resonance[c + 1]) continue;
            const fc = colCenterFreq(c, n);
            if (fc < 25 or fc > 18_000) continue;
            best_s = sc;
            best_c = c;
        }
        const c = best_c orelse break;
        const fc = colCenterFreq(c, n);
        // Estimate width around the peak to distinguish broad low-mid mud from narrow ringing.
        const lo = c -| 4;
        const hi = @min(n, c + 5);
        var wide_bins: usize = 0;
        for (lo..hi) |j| if (db[j] >= db[c] - 3.0) {
            wide_bins += 1;
        };
        const is_mud = fc >= 145 and fc <= 460 and wide_bins >= 5;
        const sug_q: f32 = if (is_mud) 1.6 else 6.5;
        const sug_gain: f32 = if (is_mud) -3.5 else -@round((3.0 + 3.0 * best_s) * 2.0) / 2.0;
        out[count] = .{
            .col = @intCast(c),
            .freq_hz = fc,
            .db = db[c],
            .score = best_s,
            .mud = is_mud,
            .suggested_q = sug_q,
            .suggested_gain_db = sug_gain,
        };
        count += 1;
        const u_lo = c -| min_sep;
        const u_hi = @min(n, c + min_sep + 1);
        for (u_lo..u_hi) |j| used[j] = true;
    }
    return count;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "analyzer: a -6 dBFS 1 kHz sine reads -6 dB at its column (no tilt), torn reads rejected" {
    const gpa = testing.allocator;
    const ring = try gpa.create(Ring);
    defer gpa.destroy(ring);
    ring.* = .{};
    var sc: Scratch = .{};
    try sc.init(gpa);
    defer sc.deinit(gpa);
    ring.keepAlive(1 << 20);
    var buf: [1000]f32 = undefined;
    var t: usize = 0;
    for (0..20) |_| {
        for (&buf) |*v| {
            v.* = @floatCast(0.5 * @sin(2 * std.math.pi * (171.0 * 48000.0 / 8192.0) * @as(f64, @floatFromInt(t)) / 48000)); // bin-centred (no Hann scalloping)
            t += 1;
        }
        ring.write(&buf, &buf);
    }
    var s: Spectrum = .{ .cols = 400 };
    try testing.expect(s.update(&sc, ring, 48000, 0.016, .{ .tilt = 0 }));
    var best: usize = 0;
    for (s.db[0..400], 0..) |v, c| if (v > s.db[best]) {
        best = c;
    };
    const fc = @sqrt(colFreq(@floatFromInt(best), 400) * colFreq(@as(f32, @floatFromInt(best)) + 1, 400));
    try testing.expect(fc > 970 and fc < 1030);
    try testing.expectApproxEqAbs(@as(f32, -6.02), s.db[best], 0.6);
    // far away it is ~-100 dB or lower
    try testing.expect(s.db[20] < -90);
    // freeze keeps the frame; speed lets it fall
    const before = s.db[best];
    try testing.expect(s.update(&sc, ring, 48000, 1, .{ .tilt = 0, .freeze = true }));
    try testing.expectEqual(before, s.db[best]);
    // a reader that asks for more than exists fails cleanly
    const fresh = try gpa.create(Ring);
    defer gpa.destroy(fresh);
    fresh.* = .{};
    var tmp: [16]f32 = undefined;
    try testing.expect(!fresh.latest(&tmp));
    // unwatched ring does not write
    fresh.write(&buf, &buf);
    try testing.expectEqual(@as(u64, 0), fresh.w.load(.monotonic));
}

test "collisions: overlap only where both are loud and close" {
    const a = [_]f32{ -20, -20, -100, -20 };
    const b = [_]f32{ -22, -100, -20, -60 };
    var o: [4]f32 = undefined;
    collisions(&a, &b, &o);
    try testing.expect(o[0] > 0.5);
    try testing.expectEqual(@as(f32, 0), o[1]);
    try testing.expectEqual(@as(f32, 0), o[2]);
    try testing.expectEqual(@as(f32, 0), o[3]);
}

test "D175 hover peak-hold: accumulates max while active and decays smoothly on release" {
    var s: Spectrum = .{ .cols = 64 };
    for (0..64) |c| s.db[c] = -40;
    s.db[20] = -12;
    s.valid = true;

    // Activate hold: seeds from current live spectrum
    s.updateHold(true, 0.016);
    try testing.expect(s.hold_active);
    try testing.expect(s.holdVisible());
    try testing.expectApproxEqAbs(@as(f32, -12), s.hold_db[20], 1e-4);

    // Higher peak arrives at another bin; original bin drops -> both maxima are retained
    s.db[20] = -36;
    s.db[35] = -6;
    s.updateHold(true, 0.016);
    try testing.expectApproxEqAbs(@as(f32, -12), s.hold_db[20], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -6), s.hold_db[35], 1e-4);

    // Release hover: hold_active clears and contour decays smoothly toward live db
    s.db[35] = -40;
    s.updateHold(false, 0.25); // 36 dB/s * 0.25 s = 9 dB drop
    try testing.expect(!s.hold_active);
    try testing.expectApproxEqAbs(@as(f32, -21), s.hold_db[20], 0.1);
    try testing.expectApproxEqAbs(@as(f32, -15), s.hold_db[35], 0.1);
    try testing.expect(s.holdVisible());

    // After sufficient time it returns cleanly to the live floor
    s.updateHold(false, 2.0);
    try testing.expectApproxEqAbs(@as(f32, -36), s.hold_db[20], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -40), s.hold_db[35], 1e-4);
    try testing.expect(!s.holdVisible());
}

test "D176 resonance prominence: flags resonant sine + noise and broad low-mid mud, ignores transient spike" {
    const gpa = testing.allocator;
    const ring = try gpa.create(Ring);
    defer gpa.destroy(ring);
    ring.* = .{};
    var sc: Scratch = .{};
    try sc.init(gpa);
    defer sc.deinit(gpa);
    ring.keepAlive(1 << 22);

    // Synthesize broadband noise + a persistent 2.4 kHz resonance
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    var buf: [2048]f32 = undefined;
    var t: usize = 0;
    var s: Spectrum = .{ .cols = 256 };

    // Feed 18 frames (~0.54 s) so temporal persistence builds on the resonant sine
    for (0..18) |_| {
        for (&buf) |*v| {
            const noise = (rng.float(f32) - 0.5) * 0.04;
            const sine: f32 = @floatCast(0.28 * @sin(2 * std.math.pi * 2400.0 * @as(f64, @floatFromInt(t)) / 48000.0));
            v.* = noise + sine;
            t += 1;
        }
        ring.write(&buf, &buf);
        _ = s.update(&sc, ring, 48000, 0.03, .{ .tilt = 0 });
    }
    try testing.expect(s.n_hot_peaks >= 1);
    const top = s.hot_peaks[0];
    try testing.expect(top.freq_hz > 2200 and top.freq_hz < 2600);
    try testing.expect(top.score > 0.65);
    try testing.expect(!top.mud);
    try testing.expect(top.suggested_q >= 5.0);
    try testing.expect(top.suggested_gain_db <= -3.0);
    // Far-away broadband noise bin stays cool
    var noise_col: usize = 0;
    for (0..256) |c| {
        const fc = colCenterFreq(c, 256);
        if (fc > 590 and fc < 620) {
            noise_col = c;
            break;
        }
    }
    try testing.expect(s.resonance[noise_col] < 0.25);

    // Single brief transient frame must not false-trigger a high score immediately
    var persist: [256]f32 = @splat(0);
    var out: [256]f32 = @splat(0);
    var fake_db: [256]f32 = @splat(-30);
    fake_db[140] = -10;
    computeResonance(&fake_db, 256, 0.016, &persist, &out);
    try testing.expect(out[140] < 0.2);

    // Broad low-mid mud hump (200-380 Hz) over a flat -30 dB baseline triggers mud detection
    var mud_db: [256]f32 = @splat(-30);
    for (0..256) |c| {
        const fc = colCenterFreq(c, 256);
        if (fc >= 180 and fc <= 380) {
            const dist = @abs(@log(fc / 260.0));
            mud_db[c] = -30 + 13.0 * @exp(-dist * dist * 6.0);
        }
    }
    var mud_p: [256]f32 = @splat(0);
    var mud_r: [256]f32 = @splat(0);
    for (0..20) |_| computeResonance(&mud_db, 256, 0.03, &mud_p, &mud_r);
    var peaks: [max_hot_peaks]HotPeak = @splat(.{});
    const np = detectHotPeaks(&mud_db, &mud_r, 256, &peaks);
    try testing.expect(np >= 1);
    try testing.expect(peaks[0].mud);
    try testing.expect(peaks[0].freq_hz >= 180 and peaks[0].freq_hz <= 380);
    try testing.expect(peaks[0].suggested_q <= 2.5);
}
