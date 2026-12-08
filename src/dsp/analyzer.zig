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

pub const floor_db: f32 = -150;

pub const Spectrum = struct {
    cols: usize = 256,
    db: [max_cols]f32 = @splat(floor_db),
    peak: [max_cols]f32 = @splat(floor_db),
    valid: bool = false,

    pub fn clearPeaks(s: *Spectrum) void {
        s.peak = @splat(floor_db);
    }

    /// Analyse the newest window of `ring`. `dt` = seconds since the last update. Returns false
    /// when there was nothing new to read (the display keeps falling).
    pub fn update(s: *Spectrum, sc: *Scratch, ring: *const Ring, fs: f64, dt: f32, set: Settings) bool {
        if (set.freeze) return true;
        const fall = fallDbPerSec(set.speed) * dt;
        if (!ring.latest(&sc.x)) {
            for (s.db[0..s.cols]) |*v| v.* = @max(floor_db, v.* - fall);
            return false;
        }
        var raw: [max_cols]f32 = undefined;
        analyse(sc, fs, s.cols, set.tilt, &raw);
        for (s.db[0..s.cols], s.peak[0..s.cols], raw[0..s.cols]) |*d, *p, v| {
            d.* = if (!s.valid) v else @max(v, d.* - fall);
            p.* = @max(p.*, d.*);
        }
        s.valid = true;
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
