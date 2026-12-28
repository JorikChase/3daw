//! Waveform + spectral summaries for D49 clip view modes (owned by WS-D, exported by io).
//!
//! Pure Zig, std only, no GPU. One `Summary` per media, computed once at import/record time.
//!
//! Level 0: one slice per `hop` (256) frames. Per slice, from a 2048-point Hann FFT centred on the
//! slice (zero-padded at the edges) and the slice's own samples (channels mixed to mono):
//!   peak, RMS                    linear 0..1 → u8
//!   spectral centroid            magnitude-weighted over 30 Hz–16 kHz, as a log-Hz position → u8
//!   low / mid / high             < 250 Hz, 250 Hz–4 kHz, > 4 kHz; peak × √(band energy share), so
//!                                the three partition the peak → u8
//!   spectrum                     64 log-frequency bins 30 Hz–16 kHz, −80..0 dBFS → u8
//! Level k merges pairs of level k−1 slices (max peak/bands, power-mean RMS, energy-weighted
//! centroid, mean spectrum) until one slice is left, so a renderer can read ≈1 slice per pixel.
//!
//! Packed layout (what the UI uploads to the GPU as-is):
//!   words[2i]      = peak | rms << 8 | centroid << 16
//!   words[2i+1]    = low  | mid << 8 | high << 16
//!   spectrum[16i+w] = bins 4w..4w+3, little-endian bytes
const std = @import("std");

pub const hop: u32 = 256;
pub const nfft: usize = 2048;
pub const bins: usize = 64;
pub const f_lo: f32 = 30;
pub const f_hi: f32 = 16_000;
pub const band_lo_hz: f32 = 250;
pub const band_hi_hz: f32 = 4000;
pub const max_levels = 32;

pub const Level = struct {
    len: u32,
    words: []u32, // 2 per slice
    spectrum: []u32, // 16 per slice
};

pub const Slice = struct {
    peak: u8 = 0,
    rms: u8 = 0,
    centroid: u8 = 0,
    low: u8 = 0,
    mid: u8 = 0,
    high: u8 = 0,
    spectrum: [bins]u8 = @splat(0),
};

pub const Summary = struct {
    sample_rate: f64,
    hop: u32 = hop,
    frames: u64,
    levels: []Level,

    pub fn deinit(s: *Summary, gpa: std.mem.Allocator) void {
        for (s.levels) |l| {
            gpa.free(l.words);
            gpa.free(l.spectrum);
        }
        gpa.free(s.levels);
        s.* = undefined;
    }

    /// Decoded slice `i` of level `k`.
    pub fn get(s: *const Summary, k: usize, i: usize) Slice {
        const l = s.levels[k];
        var o: Slice = .{};
        const w0 = l.words[i * 2];
        const w1 = l.words[i * 2 + 1];
        o.peak = @truncate(w0);
        o.rms = @truncate(w0 >> 8);
        o.centroid = @truncate(w0 >> 16);
        o.low = @truncate(w1);
        o.mid = @truncate(w1 >> 8);
        o.high = @truncate(w1 >> 16);
        for (0..16) |w| std.mem.writeInt(u32, o.spectrum[w * 4 ..][0..4], l.spectrum[i * 16 + w], .little);
        return o;
    }

    /// Bytes held (what a GPU upload costs).
    pub fn bytes(s: *const Summary) usize {
        var n: usize = 0;
        for (s.levels) |l| n += (l.words.len + l.spectrum.len) * 4;
        return n;
    }

    /// Coarsest level whose slices still cover ≤ `frames_per_px` frames (for drawing).
    pub fn levelFor(s: *const Summary, frames_per_px: f64) usize {
        var k: usize = 0;
        var span: f64 = @floatFromInt(s.hop);
        while (k + 1 < s.levels.len and span * 2 <= frames_per_px) : (k += 1) span *= 2;
        return k;
    }
};

/// Position of a frequency on the log axis f_lo..f_hi, 0..1 (the centroid and ramp axis).
pub fn logPos(f: f32) f32 {
    return std.math.clamp((@log(f) - @log(f_lo)) / (@log(f_hi) - @log(f_lo)), 0, 1);
}

pub const Options = struct {
    /// Worker threads for level 0 (1 = calling thread only).
    threads: u32 = 1,
    /// `channels` are a piece cut out of longer audio: carry the sound on past the edges for the
    /// spectrum, so a cut does not show as a click.
    cut: bool = false,
};

/// Builds the summary. `channels` are deinterleaved and equally long; they are mixed to mono.
pub fn build(gpa: std.mem.Allocator, channels: []const []const f32, sample_rate: f64, opts: Options) !Summary {
    const frames: usize = if (channels.len == 0) 0 else channels[0].len;
    const mono = try gpa.alloc(f32, frames);
    defer gpa.free(mono);
    @memset(mono, 0);
    if (channels.len > 0) {
        const g: f32 = 1.0 / @as(f32, @floatFromInt(channels.len));
        for (channels) |ch| for (mono, ch[0..frames]) |*m, x| {
            m.* += x * g;
        };
    }
    const n0: usize = @max(1, (frames + hop - 1) / hop);
    const l0 = try gpa.alloc(Slice, n0);
    defer gpa.free(l0);

    const fft = try gpa.create(Fft);
    defer gpa.destroy(fft);
    fft.* = Fft.init();
    const ctx: Ctx = .{ .fft = fft, .x = mono, .sr = @floatCast(sample_rate), .out = l0, .cut = opts.cut };
    const nt: usize = @max(1, @min(opts.threads, 32, n0 / 64 + 1));
    if (nt == 1) {
        ctx.run(0, n0);
    } else {
        var th: [32]?std.Thread = @splat(null);
        const per = (n0 + nt - 1) / nt;
        for (1..nt) |t| th[t] = std.Thread.spawn(.{}, Ctx.run, .{ ctx, @min(n0, t * per), @min(n0, (t + 1) * per) }) catch null;
        ctx.run(0, @min(n0, per));
        for (1..nt) |t| if (th[t]) |h| h.join() else ctx.run(@min(n0, t * per), @min(n0, (t + 1) * per));
    }

    // pyramid
    var count: usize = 1;
    var n = n0;
    while (n > 1) : (count += 1) n = (n + 1) / 2;
    const levels = try gpa.alloc(Level, count);
    var made: usize = 0;
    errdefer {
        for (levels[0..made]) |l| {
            gpa.free(l.words);
            gpa.free(l.spectrum);
        }
        gpa.free(levels);
    }
    var cur = l0;
    var scratch = try gpa.alloc(Slice, (n0 + 1) / 2);
    defer gpa.free(scratch);
    var tmp = try gpa.alloc(Slice, (n0 + 1) / 2);
    defer gpa.free(tmp);
    while (made < count) {
        levels[made] = try pack(gpa, cur);
        made += 1;
        if (cur.len == 1) break;
        const next = scratch[0 .. (cur.len + 1) / 2];
        for (next, 0..) |*o, k| o.* = merge(cur[k * 2], if (k * 2 + 1 < cur.len) cur[k * 2 + 1] else null);
        cur = next;
        std.mem.swap([]Slice, &scratch, &tmp);
    }
    return .{ .sample_rate = sample_rate, .frames = frames, .levels = levels[0..made] };
}

fn pack(gpa: std.mem.Allocator, s: []const Slice) !Level {
    const words = try gpa.alloc(u32, s.len * 2);
    errdefer gpa.free(words);
    const spec = try gpa.alloc(u32, s.len * 16);
    for (s, 0..) |v, i| {
        words[i * 2] = @as(u32, v.peak) | (@as(u32, v.rms) << 8) | (@as(u32, v.centroid) << 16);
        words[i * 2 + 1] = @as(u32, v.low) | (@as(u32, v.mid) << 8) | (@as(u32, v.high) << 16);
        for (0..16) |w| spec[i * 16 + w] = std.mem.readInt(u32, v.spectrum[w * 4 ..][0..4], .little);
    }
    return .{ .len = @intCast(s.len), .words = words, .spectrum = spec };
}

fn q8(x: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(x * 255.0), 0, 255));
}

fn merge(a: Slice, b_opt: ?Slice) Slice {
    const b = b_opt orelse return a;
    const pm = struct {
        fn f(x: u8, y: u8) u8 {
            const xf: f32 = @floatFromInt(x);
            const yf: f32 = @floatFromInt(y);
            return @intFromFloat(@round(@sqrt((xf * xf + yf * yf) / 2)));
        }
    };
    const ea = @as(f32, @floatFromInt(a.rms)) * @as(f32, @floatFromInt(a.rms)) + 1;
    const eb = @as(f32, @floatFromInt(b.rms)) * @as(f32, @floatFromInt(b.rms)) + 1;
    var o: Slice = .{
        .peak = @max(a.peak, b.peak),
        .rms = pm.f(a.rms, b.rms),
        .centroid = @intFromFloat(@round((@as(f32, @floatFromInt(a.centroid)) * ea + @as(f32, @floatFromInt(b.centroid)) * eb) / (ea + eb))),
        .low = @max(a.low, b.low),
        .mid = @max(a.mid, b.mid),
        .high = @max(a.high, b.high),
    };
    for (0..bins) |j| o.spectrum[j] = @intCast((@as(u16, a.spectrum[j]) + b.spectrum[j] + 1) / 2);
    return o;
}

const Fft = struct {
    cos_t: [nfft / 2]f32,
    sin_t: [nfft / 2]f32,
    rev: [nfft]u16,
    win: [nfft]f32,

    fn init() Fft {
        var f: Fft = undefined;
        for (0..nfft / 2) |i| {
            const a = -2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, nfft);
            f.cos_t[i] = @cos(a);
            f.sin_t[i] = @sin(a);
        }
        const nb = std.math.log2_int(usize, nfft);
        for (0..nfft) |i| f.rev[i] = @intCast(@bitReverse(@as(u16, @intCast(i))) >> @intCast(16 - nb));
        for (0..nfft) |i| f.win[i] = 0.5 - 0.5 * @cos(2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, nfft));
        return f;
    }

    fn run(f: *const Fft, re: *[nfft]f32, im: *[nfft]f32) void {
        for (0..nfft) |i| {
            const j = f.rev[i];
            if (j > i) {
                std.mem.swap(f32, &re[i], &re[j]);
                std.mem.swap(f32, &im[i], &im[j]);
            }
        }
        var size: usize = 2;
        while (size <= nfft) : (size *= 2) {
            const half = size / 2;
            const step = nfft / size;
            var start: usize = 0;
            while (start < nfft) : (start += size) {
                for (0..half) |k| {
                    const wr = f.cos_t[k * step];
                    const wi = f.sin_t[k * step];
                    const a = start + k;
                    const b = a + half;
                    const tr = re[b] * wr - im[b] * wi;
                    const ti = re[b] * wi + im[b] * wr;
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
            }
        }
    }
};

const Ctx = struct {
    fft: *const Fft,
    x: []const f32,
    sr: f32,
    out: []Slice,
    cut: bool = false,

    fn past(c: Ctx, p: isize) f32 {
        const len: isize = @intCast(c.x.len);
        if (!c.cut or len < 2 * nfft) return 0;
        // turned about the edge sample: value and slope go on without a step
        return if (p < 0) 2 * c.x[0] - c.x[@intCast(-p)] else 2 * c.x[@intCast(len - 1)] - c.x[@intCast(2 * (len - 1) - p)];
    }

    fn run(c: Ctx, from: usize, to: usize) void {
        var re: [nfft]f32 = undefined;
        var im: [nfft]f32 = undefined;
        var pw: [nfft / 2]f32 = undefined;
        var edge: [bins + 1]f32 = undefined;
        for (0..bins + 1) |j| edge[j] = f_lo * std.math.pow(f32, f_hi / f_lo, @as(f32, @floatFromInt(j)) / @as(f32, bins)) * @as(f32, nfft) / c.sr;
        const norm = 4.0 / @as(f32, nfft); // full-scale sine → magnitude 1 under a Hann window
        const len = c.x.len;
        for (from..to) |i| {
            const s = &c.out[i];
            const h0 = i * hop;
            var peak: f32 = 0;
            var e: f32 = 0;
            var cnt: f32 = 0;
            var k: usize = h0;
            while (k < @min(len, h0 + hop)) : (k += 1) {
                peak = @max(peak, @abs(c.x[k]));
                e += c.x[k] * c.x[k];
                cnt += 1;
            }
            const rms = if (cnt > 0) @sqrt(e / cnt) else 0;
            const centre: isize = @intCast(h0 + hop / 2);
            const start: isize = centre - @as(isize, nfft / 2);
            for (0..nfft) |j| {
                const p = start + @as(isize, @intCast(j));
                re[j] = if (p >= 0 and p < len) c.x[@intCast(p)] * c.fft.win[j] else c.past(p) * c.fft.win[j];
                im[j] = 0;
            }
            c.fft.run(&re, &im);
            var p_lo: f32 = 0;
            var p_mid: f32 = 0;
            var p_hi: f32 = 0;
            var cw: f32 = 0;
            var cm: f32 = 0;
            for (1..nfft / 2) |b| {
                const p = (re[b] * re[b] + im[b] * im[b]) * norm * norm;
                pw[b] = p;
                const f = @as(f32, @floatFromInt(b)) * c.sr / @as(f32, nfft);
                if (f < band_lo_hz) p_lo += p else if (f < band_hi_hz) p_mid += p else p_hi += p;
                if (f >= f_lo and f <= f_hi) {
                    const m = @sqrt(p);
                    cw += m * f;
                    cm += m;
                }
            }
            pw[0] = pw[1];
            const ptot = p_lo + p_mid + p_hi + 1e-20;
            s.* = .{
                .peak = q8(peak),
                .rms = q8(rms),
                .centroid = q8(if (cm > 1e-9) logPos(cw / cm) else 0),
                .low = q8(peak * @sqrt(p_lo / ptot)),
                .mid = q8(peak * @sqrt(p_mid / ptot)),
                .high = q8(peak * @sqrt(p_hi / ptot)),
            };
            for (0..bins) |j| {
                const a = edge[j];
                const b = edge[j + 1];
                var acc: f32 = 0;
                var nb: f32 = 0;
                var bi: usize = @intFromFloat(@ceil(a));
                while (@as(f32, @floatFromInt(bi)) < b and bi < nfft / 2) : (bi += 1) {
                    acc += pw[bi];
                    nb += 1;
                }
                if (nb == 0) { // band narrower than one FFT bin: interpolate
                    const cp = (a + b) / 2;
                    const k0: usize = @min(nfft / 2 - 2, @as(usize, @intFromFloat(@floor(cp))));
                    const fr = cp - @as(f32, @floatFromInt(k0));
                    acc = pw[@max(1, k0)] * (1 - fr) + pw[k0 + 1] * fr;
                    nb = 1;
                }
                s.spectrum[j] = q8((10.0 * @log10(acc / nb + 1e-12) + 80.0) / 80.0);
            }
        }
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn sine(gpa: std.mem.Allocator, hz: f32, amp: f32, frames: usize, sr: f32) ![]f32 {
    const x = try gpa.alloc(f32, frames);
    for (x, 0..) |*v, i| v.* = amp * @sin(2 * std.math.pi * hz * @as(f32, @floatFromInt(i)) / sr);
    return x;
}

fn argmaxBin(s: Slice) usize {
    var m: usize = 0;
    for (s.spectrum, 0..) |v, j| if (v > s.spectrum[m]) {
        m = j;
    };
    return m;
}

test "1 kHz sine: peak, rms, centroid, mid band, spectrum bin" {
    const x = try sine(testing.allocator, 1000, 1.0, 48_000, 48_000);
    defer testing.allocator.free(x);
    var s = try build(testing.allocator, &.{x}, 48_000, .{});
    defer s.deinit(testing.allocator);
    const v = s.get(0, 50);
    try testing.expect(v.peak >= 253);
    try testing.expect(@abs(@as(i32, v.rms) - 180) <= 2); // 0.707
    try testing.expect(@abs(@as(f32, @floatFromInt(v.centroid)) - logPos(1000) * 255) <= 3);
    try testing.expect(v.mid > 250 and v.low < 20 and v.high < 20);
    const expect_bin: usize = @intFromFloat(@floor(logPos(1000) * bins));
    try testing.expect(@abs(@as(i64, @intCast(argmaxBin(v))) - @as(i64, @intCast(expect_bin))) <= 1);
    try testing.expect(v.spectrum[argmaxBin(v)] > 240); // ≈ 0 dBFS
}

test "80 Hz → low band; 8 kHz → high band; centroid ordering" {
    const a = try sine(testing.allocator, 80, 0.5, 24_000, 48_000);
    defer testing.allocator.free(a);
    const b = try sine(testing.allocator, 8000, 0.5, 24_000, 48_000);
    defer testing.allocator.free(b);
    var sa = try build(testing.allocator, &.{a}, 48_000, .{});
    defer sa.deinit(testing.allocator);
    var sb = try build(testing.allocator, &.{b}, 48_000, .{});
    defer sb.deinit(testing.allocator);
    const va = sa.get(0, 40);
    const vb = sb.get(0, 40);
    try testing.expect(va.low > va.mid and va.low > va.high);
    try testing.expect(vb.high > vb.mid and vb.high > vb.low);
    try testing.expect(va.centroid + 100 < vb.centroid);
}

test "silence and empty input" {
    const z = [_]f32{0} ** 1000;
    var s = try build(testing.allocator, &.{&z}, 44_100, .{});
    defer s.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), s.get(0, 1).peak);
    try testing.expectEqual(@as(u8, 0), s.get(0, 1).spectrum[10]);
    var e = try build(testing.allocator, &.{}, 48_000, .{});
    defer e.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), e.levels.len);
    try testing.expectEqual(@as(u32, 1), e.levels[0].len);
}

test "mip pyramid: halves to one slice, keeps max peak; stereo mixdown; threads agree" {
    const gpa = testing.allocator;
    const n = 100_000;
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);
    @memset(l, 0);
    @memset(r, 0);
    l[77_777] = 1.0; // one click, left only → 0.5 after mixdown
    var s = try build(gpa, &.{ l, r }, 48_000, .{});
    defer s.deinit(gpa);
    try testing.expectEqual(@as(u32, (n + hop - 1) / hop), s.levels[0].len);
    for (1..s.levels.len) |k| try testing.expectEqual((s.levels[k - 1].len + 1) / 2, s.levels[k].len);
    try testing.expectEqual(@as(u32, 1), s.levels[s.levels.len - 1].len);
    try testing.expectEqual(@as(u8, 128), s.get(s.levels.len - 1, 0).peak);
    var p = try build(gpa, &.{ l, r }, 48_000, .{ .threads = 4 });
    defer p.deinit(gpa);
    try testing.expectEqualSlices(u32, s.levels[0].words, p.levels[0].words);
    try testing.expectEqualSlices(u32, s.levels[0].spectrum, p.levels[0].spectrum);
    try testing.expectEqual(@as(usize, 0), s.levelFor(100));
    try testing.expectEqual(@as(usize, 2), s.levelFor(1024));
}

test "summary: a piece cut out of a tone has no click at its edges" {
    const gpa = std.testing.allocator;
    const x = try gpa.alloc(f32, 1 << 15);
    defer gpa.free(x);
    for (x, 0..) |*o, i| o.* = 0.6 * @sin(@as(f32, @floatFromInt(i)) * 0.0144 + 1.1);
    var plain = try build(gpa, &.{x}, 48_000, .{});
    defer plain.deinit(gpa);
    var cut = try build(gpa, &.{x}, 48_000, .{ .cut = true });
    defer cut.deinit(gpa);
    const n = cut.levels[0].words.len / 2;
    for ([_]usize{ 0, n - 1 }) |i| {
        const mid = cut.get(0, n / 2);
        try std.testing.expect(plain.get(0, i).high > mid.high + 2);
        try std.testing.expect(cut.get(0, i).high <= mid.high + 1);
    }
    // inside, nothing changes
    try std.testing.expectEqualSlices(u32, plain.levels[0].words[16 .. n * 2 - 16], cut.levels[0].words[16 .. n * 2 - 16]);
}
