//! MP3 export: an MPEG-1 Layer III CBR encoder, written clean room from the format's public
//! description (ISO/IEC 11172-3). No third-party code. 32 / 44.1 / 48 kHz, mono, stereo or
//! joint stereo (per-frame mid/side), 32–320 kbps, an ID3v2.4 tag with the title.
//!
//!   filterbank   the 32-band polyphase analysis with our own 512-tap prototype (a Kaiser
//!                windowed sinc, β = 10.8, cutoff 1.144·π/64, picked by reconstruction through
//!                the macOS decoder: 54.6 dB on a sweep), frequency inversion, the MDCT
//!                (36 points with the long, start and stop windows, or three 12-point short
//!                windows), and the alias-reduction butterflies the decoder undoes.
//!   block switching  an attack (a jump in high-passed energy between 64-sample blocks) in a
//!                granule's window makes it short; its neighbours get start / stop windows.
//!   psychoacoustics  per scalefactor band (and short window): the band energy spread over
//!                the Bark scale (steeper downward than upward), a signal-to-mask offset, and
//!                the absolute threshold of hearing as a floor. Above the lowpass (by bitrate)
//!                nothing is coded.
//!   quantisation the inner loop finds the global gain whose Huffman bits fit the budget; the
//!                outer loop amplifies (scalefactors) the bands whose noise is over the allowed
//!                distortion and keeps the best result. Spare bits go to the bit reservoir
//!                (main_data_begin, up to 511 bytes back) for hard granules.
//!   bitstream    side info, scalefactors, big values in three regions (two with window
//!                switching) with the cheapest table per region, count1 quadruples.
const std = @import("std");
const tab = @import("mp3_tab.zig");

pub const Options = struct {
    kbps: u16 = 320,
    /// ID3v2 title (TIT2); empty: no title frame.
    title: []const u8 = "",
    /// Joint stereo: mid/side for frames where the channels are alike. Off: plain stereo.
    joint: bool = true,
    /// Lowpass in Hz; 0 = by bitrate.
    lowpass: f32 = 0,
    /// Block switching (short windows on attacks).
    short_blocks: bool = true,
};

pub const bitrates = [15]u16{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 };

pub fn supportedRate(r: u32) bool {
    return r == 44_100 or r == 48_000 or r == 32_000;
}

/// The MP3 rate a render at `r` goes to: the rate itself when MPEG-1 has it, else 44.1 kHz for
/// the 44.1 family (88.2, 176.4, 22.05 …) and 48 kHz for everything else.
pub fn rateFor(r: u32) u32 {
    if (supportedRate(r)) return r;
    if (r % 11_025 == 0) return 44_100;
    return 48_000;
}

fn kbpsIndex(k: u16) ?u4 {
    for (bitrates, 0..) |b, i| if (i > 0 and b == k) return @intCast(i);
    return null;
}

/// Encoder delay in samples: the MDCT overlap (576) and the polyphase analysis + synthesis
/// (481). A decoder may trim part of it.
pub const delay = 576 + 481;

/// The bitrate's default lowpass (Hz).
pub fn defaultLowpass(kbps: u16, channels: usize) f32 {
    const k: f32 = @as(f32, @floatFromInt(kbps)) * @as(f32, if (channels == 1) 2 else 1);
    if (k >= 320) return 20_500;
    if (k >= 256) return 20_000;
    if (k >= 224) return 19_500;
    if (k >= 192) return 19_000;
    if (k >= 160) return 17_500;
    if (k >= 128) return 16_500;
    if (k >= 96) return 15_000;
    return 11_000;
}

// ---------------------------------------------------------------- filterbank

const BlockType = enum(u2) { normal = 0, start = 1, short = 2, stop = 3 };

const Fb = struct {
    /// Analysis window C[i] = h[i]·(−1)^⌊i/64⌋ (the standard's layout).
    c: [512]f32,
    /// Matrixing cos((2i+1)(k−16)π/64).
    m: [32][64]f32,
    /// Long MDCT per block type: window × cos(π/72 (2i+19)(2k+1)) × 1/9.
    mdct: [4][18][36]f32,
    /// Short MDCT: window × cos(π/24 (2i+7)(2k+1)) × 1/3.
    mdct_s: [6][12]f32,
    cs: [8]f32,
    ca: [8]f32,

    fn bessel0(x: f64) f64 {
        var s: f64 = 1;
        var t: f64 = 1;
        var k: f64 = 1;
        while (k < 64) : (k += 1) {
            t *= (x / (2 * k)) * (x / (2 * k));
            s += t;
        }
        return s;
    }

    /// The prototype lowpass: Kaiser β = 10.8, cutoff 1.144·π/64, scaled so analysis + the
    /// standard synthesis (D = 32·C) has unit gain. Both picked by encoding a sweep and decoding
    /// it with the system decoder (tools/mp3lab): the standard's window is not ours, so the
    /// match is measured, ≈ 55 dB; β = 9 / 10 / 12 / 13 give 33 / 41 / 37 / <35 dB.
    pub const beta: f64 = 10.8;
    pub const cutoff: f64 = 1.144;

    /// The long-block window of block type `bt` at i (0..35).
    fn window(bt: BlockType, i: usize) f64 {
        const pi: f64 = std.math.pi;
        const fi: f64 = @floatFromInt(i);
        const long = @sin(pi / 36 * (fi + 0.5));
        return switch (bt) {
            .normal, .short => long,
            .start => if (i < 18) long else if (i < 24) 1 else if (i < 30) @sin(pi / 12 * (fi - 18 + 0.5)) else 0,
            .stop => if (i < 6) 0 else if (i < 12) @sin(pi / 12 * (fi - 6 + 0.5)) else if (i < 18) 1 else long,
        };
    }

    fn init(fb: *Fb) void {
        const pi: f64 = std.math.pi;
        const wc = cutoff * pi / 64;
        const ib = bessel0(beta);
        for (0..512) |n| {
            const mm: f64 = @as(f64, @floatFromInt(n)) - 256;
            const sinc = if (mm == 0) wc / pi else @sin(wc * mm) / (pi * mm);
            const r = mm / 256;
            const kw = bessel0(beta * @sqrt(@max(0, 1 - r * r))) / ib;
            const h = if (n == 0) 0 else 2 * sinc * kw;
            fb.c[n] = @floatCast(if ((n / 64) % 2 == 1) -h else h);
        }
        for (0..32) |i| for (0..64) |k| {
            const a: f64 = @as(f64, @floatFromInt(2 * i + 1)) * (@as(f64, @floatFromInt(k)) - 16) * pi / 64;
            fb.m[i][k] = @floatCast(@cos(a));
        };
        for (0..4) |bt| for (0..18) |k| for (0..36) |i| {
            const a = pi / 72 * @as(f64, @floatFromInt((2 * i + 19) * (2 * k + 1)));
            fb.mdct[bt][k][i] = @floatCast(window(@enumFromInt(bt), i) * @cos(a) / 9);
        };
        for (0..6) |k| for (0..12) |i| {
            const w = @sin(pi / 12 * (@as(f64, @floatFromInt(i)) + 0.5));
            const a = pi / 24 * @as(f64, @floatFromInt((2 * i + 7) * (2 * k + 1)));
            fb.mdct_s[k][i] = @floatCast(w * @cos(a) / 3);
        };
        const ci = [8]f64{ -0.6, -0.535, -0.33, -0.185, -0.095, -0.041, -0.0142, -0.0037 };
        for (ci, 0..) |c, i| {
            const sq = @sqrt(1 + c * c);
            fb.cs[i] = @floatCast(1 / sq);
            fb.ca[i] = @floatCast(c / sq);
        }
    }
};

const max_ix = 8191 + 15;
const pow_off = 360;

const Quant = struct {
    pow43: [max_ix + 1]f32,
    /// 2^(−3e/16) at [e + pow_off]
    ipow: [720]f32,
    /// 2^(e/4) at [e + pow_off]
    pow: [720]f32,

    fn init(q: *Quant) void {
        for (&q.pow43, 0..) |*v, i| v.* = @floatCast(std.math.pow(f64, @floatFromInt(i), 4.0 / 3.0));
        for (0..720) |i| {
            const e: f64 = @as(f64, @floatFromInt(i)) - pow_off;
            q.ipow[i] = @floatCast(std.math.pow(f64, 2, -3 * e / 16));
            q.pow[i] = @floatCast(std.math.pow(f64, 2, e / 4));
        }
    }
};

// ---------------------------------------------------------------- bands

/// One quantisation band in bitstream order: lines [a, b) (coded up to `bc`, the lowpass),
/// its scalefactor group (0: none, 1: slen1, 2: slen2) and its short window.
const Band = struct { a: u16, b: u16, bc: u16, grp: u8, win: u8 };

const Layout = struct {
    n: usize,
    band: [39]Band,
    bark: [39]f32,
    ath: [39]f32,

    /// Long blocks: the 22 scalefactor bands (band 21 has no scalefactor).
    fn long(l: *Layout, sfb: *const [23]u16, cut: usize) void {
        l.n = 22;
        for (0..22) |b| {
            const a = sfb[b];
            const e = sfb[b + 1];
            l.band[b] = .{ .a = a, .b = e, .bc = @intCast(std.math.clamp(cut, a, e)), .grp = if (b < 11) 1 else if (b < 21) 2 else 0, .win = 0 };
        }
    }

    /// Short blocks: 13 bands × 3 windows, in bitstream order (band, window, line).
    fn short(l: *Layout, sfb: *const [14]u16, cut: usize) void {
        l.n = 39;
        const cut_s = (cut + 2) / 3;
        for (0..13) |b| {
            const s0 = sfb[b];
            const w_ = sfb[b + 1] - s0;
            for (0..3) |w| {
                const a: u16 = @intCast(3 * s0 + w * w_);
                const coded: u16 = @intCast(std.math.clamp(cut_s, s0, s0 + w_) - s0);
                l.band[b * 3 + w] = .{ .a = a, .b = a + w_, .bc = a + coded, .grp = if (b < 6) 1 else if (b < 12) 2 else 0, .win = @intCast(w) };
            }
        }
    }

    /// Bark of each band's centre and the absolute threshold (energy) per band. `line_hz`:
    /// the width of one line; `fs_e`: a full-scale sine's energy in one coefficient.
    fn hearing(l: *Layout, line_hz: f32, freq_of: *const fn (b: Band, k: usize) usize, fs_e: f32) void {
        for (l.band[0..l.n], 0..) |b, i| {
            var mn: f32 = std.math.inf(f32);
            for (b.a..b.b) |k| mn = @min(mn, athDb((@as(f32, @floatFromInt(freq_of(b, k))) + 0.5) * line_hz));
            l.ath[i] = fs_e * std.math.pow(f32, 10, (mn - 96) / 10) * @as(f32, @floatFromInt(b.b - b.a));
            const fc = @as(f32, @floatFromInt(freq_of(b, b.a) + freq_of(b, b.b - 1) + 1)) / 2 * line_hz;
            l.bark[i] = 13 * std.math.atan(0.00076 * fc) + 3.5 * std.math.atan((fc / 7500) * (fc / 7500));
        }
    }
};

fn freqLong(_: Band, k: usize) usize {
    return k;
}
fn freqShort(b: Band, k: usize) usize {
    // band b covers lines [s0, s0 + width) of its window: a = 3·s0 + win·width
    const w_ = b.b - b.a;
    const s0 = (b.a - b.win * w_) / 3;
    return s0 + (k - b.a);
}

// ---------------------------------------------------------------- bit writer

const BitW = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    acc: u64 = 0,
    n: u6 = 0,

    fn put(w: *BitW, v: u32, bits: u6) !void {
        if (bits == 0) return;
        w.acc = (w.acc << bits) | (v & ((@as(u64, 1) << bits) - 1));
        w.n += bits;
        while (w.n >= 8) {
            w.n -= 8;
            try w.out.append(w.gpa, @truncate(w.acc >> w.n));
        }
        w.acc &= (@as(u64, 1) << w.n) - 1;
    }
    /// Pad with zero bits to a byte.
    fn flush(w: *BitW) !void {
        if (w.n > 0) try w.put(0, @intCast(8 - @as(u32, w.n)));
    }
    fn bitPos(w: *const BitW) usize {
        return w.out.items.len * 8 + w.n;
    }
};

// ---------------------------------------------------------------- per granule / channel

const Gi = struct {
    part2_3: u32 = 0,
    part2: u32 = 0,
    big_values: u32 = 0,
    count1: u32 = 0,
    global_gain: u32 = 210,
    sfc: u32 = 0,
    block_type: BlockType = .normal,
    table: [3]u32 = .{ 0, 0, 0 },
    r0: u32 = 0,
    r1: u32 = 0,
    c1table: u32 = 1,
    sfscale: u32 = 0,
    sf: [39]u8 = @splat(0),
    ix: [576]u16 = @splat(0),

    fn switching(gi: *const Gi) bool {
        return gi.block_type != .normal;
    }
};

const lin16 = [8]u8{ 1, 2, 3, 4, 6, 8, 10, 13 };
const lin24 = [8]u8{ 4, 5, 6, 7, 8, 9, 11, 13 };

fn linbitsOf(ti: u32) u8 {
    if (ti >= 24) return lin24[ti - 24];
    if (ti >= 16) return lin16[ti - 16];
    return 0;
}

const Huff = struct {
    const Pick = struct { t: u32, bits: u32 };

    /// The cheapest table for the big-value pairs in [a, b) and its bits (signs and linbits
    /// included).
    fn region(ix: []const u16, a: usize, b: usize) Pick {
        if (b <= a) return .{ .t = 0, .bits = 0 };
        var mx: u16 = 0;
        for (ix[a..b]) |v| mx = @max(mx, v);
        if (mx == 0) return .{ .t = 0, .bits = 0 };
        var best: Pick = .{ .t = 0, .bits = std.math.maxInt(u32) };
        if (mx < 16) {
            // the smallest table group that holds `mx`, and the next one
            const groups = [_][]const u8{ &.{1}, &.{ 2, 3 }, &.{ 5, 6 }, &.{ 7, 8, 9 }, &.{ 10, 11, 12 }, &.{ 13, 15 } };
            var tried: u32 = 0;
            for (groups) |g| {
                const t0 = tab.big[g[0]] orelse continue;
                if (mx >= t0.xlen) continue;
                for (g) |ti| {
                    const t = tab.big[ti] orelse continue;
                    const bits = plain(t, ix[a..b]);
                    if (bits < best.bits) best = .{ .t = ti, .bits = bits };
                }
                tried += 1;
                if (tried == 2) break;
            }
        }
        // escape tables: the smallest linbits that holds `mx` in each family
        if (mx >= 8) {
            inline for (.{ .{ 16, lin16 }, .{ 24, lin24 } }) |fam| {
                if (tab.big[fam[0]]) |t| {
                    for (fam[1], 0..) |lb, k| {
                        if (@as(u32, mx) <= 15 + (@as(u32, 1) << @intCast(lb)) - 1) {
                            const bits = escaped(t, ix[a..b], lb);
                            if (bits < best.bits) best = .{ .t = fam[0] + @as(u32, @intCast(k)), .bits = bits };
                            break;
                        }
                    }
                }
            }
        }
        return best;
    }

    fn plain(t: tab.Table, v: []const u16) u32 {
        var bits: u32 = 0;
        var i: usize = 0;
        while (i + 1 < v.len) : (i += 2) {
            bits += t.lens[@as(usize, v[i]) * t.xlen + v[i + 1]];
            bits += @intFromBool(v[i] != 0);
            bits += @intFromBool(v[i + 1] != 0);
        }
        return bits;
    }

    fn escaped(t: tab.Table, v: []const u16, lb: u8) u32 {
        var bits: u32 = 0;
        var i: usize = 0;
        while (i + 1 < v.len) : (i += 2) {
            const x = @min(v[i], 15);
            const y = @min(v[i + 1], 15);
            bits += t.lens[@as(usize, x) * 16 + y];
            if (x == 15) bits += lb;
            if (y == 15) bits += lb;
            bits += @intFromBool(x != 0);
            bits += @intFromBool(y != 0);
        }
        return bits;
    }

    fn count1(v: []const u16) Pick {
        var a: u32 = 0;
        var b: u32 = 0;
        var nz: u32 = 0;
        var i: usize = 0;
        while (i + 3 < v.len) : (i += 4) {
            const q = @as(usize, v[i]) * 8 + @as(usize, v[i + 1]) * 4 + @as(usize, v[i + 2]) * 2 + v[i + 3];
            if (tab.count1_a) |ta| a += ta.lens[q];
            b += 4;
            nz += @as(u32, v[i]) + v[i + 1] + v[i + 2] + v[i + 3];
        }
        if (tab.count1_a != null and a < b) return .{ .t = 0, .bits = a + nz };
        return .{ .t = 1, .bits = b + nz };
    }
};

/// Big values and count1 bounds of quantised values `ix`: [0, 2·big) pairs, then `count1` quads.
fn bounds(ix: *const [576]u16) struct { big: u32, count1: u32 } {
    var i: usize = 576;
    while (i >= 2 and ix[i - 1] == 0 and ix[i - 2] == 0) i -= 2;
    const rz = i;
    while (i >= 4 and ix[i - 1] <= 1 and ix[i - 2] <= 1 and ix[i - 3] <= 1 and ix[i - 4] <= 1) i -= 4;
    return .{ .big = @intCast(i / 2), .count1 = @intCast((rz - i) / 4) };
}

// ---------------------------------------------------------------- encoder

const Chan = struct {
    x: [512]f32 = @splat(0),
    prev: [18][32]f32 = @splat(@splat(0)),
};

pub const Stats = struct {
    frames: usize = 0,
    ms_frames: usize = 0,
    short_granules: usize = 0,
    stuffing_bytes: usize = 0,
    /// Granule-channels whose noise stayed over the allowed distortion in some band.
    over_granules: usize = 0,
    granules: usize = 0,
};

const Thr = [39]f32;

const Enc = struct {
    gpa: std.mem.Allocator,
    fb: Fb,
    q: Quant,
    nch: usize,
    sfi: u2,
    rate: u32,
    kbps: u16,
    br_idx: u4,
    joint: bool,
    /// Coefficients at and above this line (of 576) are not coded.
    cutoff: usize,
    lay_long: Layout = undefined,
    lay_short: Layout = undefined,
    chans: [2]Chan = .{ .{}, .{} },
    pe_avg: f32 = 0,
    stats: Stats = .{},

    fn init(e: *Enc) void {
        e.fb.init();
        e.q.init();
        const fs: f32 = @floatFromInt(e.rate);
        e.lay_long.long(&tab.sfb_long[e.sfi], e.cutoff);
        e.lay_long.hearing(fs / 2 / 576, &freqLong, fs_energy);
        e.lay_short.short(&tab.sfb_short[e.sfi], e.cutoff);
        e.lay_short.hearing(fs / 2 / 192, &freqShort, fs_energy_short);
    }

    fn layout(e: *const Enc, bt: BlockType) *const Layout {
        return if (bt == .short) &e.lay_short else &e.lay_long;
    }

    /// Polyphase analysis of 576 samples of channel `c` (`in` padded with zeros at the end),
    /// then the MDCT over this and the previous granule for block type `bt`: `xr` gets 576
    /// coefficients (short blocks: in bitstream order).
    fn hybrid(e: *Enc, c: usize, in: []const f32, bt: BlockType, xr: *[576]f32) void {
        const ch = &e.chans[c];
        var cur: [18][32]f32 = undefined;
        for (0..18) |t| {
            std.mem.copyBackwards(f32, ch.x[32..], ch.x[0..480]);
            for (0..32) |i| {
                const k = t * 32 + i;
                ch.x[31 - i] = if (k < in.len) in[k] else 0;
            }
            var y: [64]f32 = undefined;
            for (0..64) |k| {
                var s: f32 = 0;
                inline for (0..8) |j| s += e.fb.c[k + 64 * j] * ch.x[k + 64 * j];
                y[k] = s;
            }
            for (0..32) |i| {
                var s: f32 = 0;
                for (0..64) |k| s += e.fb.m[i][k] * y[k];
                // frequency inversion: odd subbands, odd time slots
                cur[t][i] = if (i & 1 == 1 and t & 1 == 1) -s else s;
            }
        }
        if (bt == .short) {
            const sfb = &tab.sfb_short[e.sfi];
            var xs: [3][192]f32 = undefined;
            for (0..32) |sb| {
                var z: [36]f32 = undefined;
                for (0..18) |t| {
                    z[t] = ch.prev[t][sb];
                    z[18 + t] = cur[t][sb];
                }
                for (0..3) |w| for (0..6) |k| {
                    var s: f32 = 0;
                    for (0..12) |i| s += e.fb.mdct_s[k][i] * z[6 + 6 * w + i];
                    xs[w][6 * sb + k] = s;
                };
            }
            var p: usize = 0;
            for (0..13) |b| for (0..3) |w| for (sfb[b]..sfb[b + 1]) |f| {
                xr[p] = xs[w][f];
                p += 1;
            };
        } else {
            const m = &e.fb.mdct[@intFromEnum(bt)];
            for (0..32) |sb| {
                var z: [36]f32 = undefined;
                for (0..18) |t| {
                    z[t] = ch.prev[t][sb];
                    z[18 + t] = cur[t][sb];
                }
                for (0..18) |k| {
                    var s: f32 = 0;
                    for (0..36) |i| s += m[k][i] * z[i];
                    xr[18 * sb + k] = s;
                }
            }
            // alias reduction (the decoder's butterflies, inverted)
            for (1..32) |sb| for (0..8) |k| {
                const a = xr[18 * sb - 1 - k];
                const b = xr[18 * sb + k];
                xr[18 * sb - 1 - k] = a * e.fb.cs[k] + b * e.fb.ca[k];
                xr[18 * sb + k] = b * e.fb.cs[k] - a * e.fb.ca[k];
            };
        }
        ch.prev = cur;
    }

    /// Allowed distortion per band; returns the perceptual entropy estimate (bits).
    fn psy(e: *Enc, bt: BlockType, xr: *const [576]f32, thr: *Thr) f32 {
        const L = e.layout(bt);
        var en: [39]f32 = undefined;
        for (L.band[0..L.n], 0..) |b, i| {
            var s: f32 = 0;
            for (xr[b.a..b.bc]) |v| s += v * v;
            en[i] = s;
        }
        var pe: f32 = 0;
        for (L.band[0..L.n], 0..) |b, i| {
            if (b.bc == b.a) {
                thr[i] = std.math.inf(f32);
                continue;
            }
            var m: f32 = 0;
            for (L.band[0..L.n], 0..) |bj, j| {
                if (bj.win != b.win) continue;
                const dz = L.bark[i] - L.bark[j];
                // upward masking (masker below) falls 12 dB/Bark, downward 27 dB/Bark
                const att = if (dz >= 0) 12 * dz else -27 * dz;
                if (att > 60) continue;
                m += en[j] * std.math.pow(f32, 10, -att / 10);
            }
            // only the coded part of a band counts towards its floor
            const frac = @as(f32, @floatFromInt(b.bc - b.a)) / @as(f32, @floatFromInt(b.b - b.a));
            thr[i] = @max(m * smr, L.ath[i] * frac);
            const w: f32 = @floatFromInt(b.bc - b.a);
            if (en[i] > thr[i] and thr[i] > 0) pe += w * @log2(1 + en[i] / thr[i]) * 0.5;
        }
        return pe;
    }

    const smr: f32 = 0.025; // −16 dB

    fn quantize(e: *Enc, L: *const Layout, xr34: *const [576]f32, gi: *Gi) bool {
        const ss: u5 = if (gi.sfscale == 1) 2 else 1;
        @memset(&gi.ix, 0);
        for (L.band[0..L.n], 0..) |b, i| {
            const sfv: i32 = @as(i32, gi.sf[i]) << ss;
            const ex: i32 = @as(i32, @intCast(gi.global_gain)) - 210 - sfv;
            const mul = e.q.ipow[@intCast(ex + pow_off)];
            for (b.a..b.bc) |k| {
                const v = xr34[k] * mul + 0.4054;
                if (v > max_ix) return false;
                gi.ix[k] = @intFromFloat(v);
            }
        }
        return true;
    }

    /// Scalefactor bits; sets `sfc`. Null: the scalefactors do not fit any slen pair.
    fn part2Bits(L: *const Layout, gi: *Gi) ?u32 {
        var m: [2]u8 = .{ 0, 0 };
        var cnt: [2]u32 = .{ 0, 0 };
        for (L.band[0..L.n], 0..) |b, i| if (b.grp > 0) {
            m[b.grp - 1] = @max(m[b.grp - 1], gi.sf[i]);
            cnt[b.grp - 1] += 1;
        };
        var best: ?u32 = null;
        for (tab.slen, 0..) |sl, i| {
            if (m[0] >= (@as(u32, 1) << @intCast(sl[0])) or m[1] >= (@as(u32, 1) << @intCast(sl[1]))) continue;
            const bits = cnt[0] * sl[0] + cnt[1] * sl[1];
            if (best == null or bits < best.?) {
                best = bits;
                gi.sfc = @intCast(i);
            }
        }
        return best;
    }

    /// Huffman bits with the region split heuristic (or `exhaustive`: the best split); sets
    /// big_values, count1, tables, regions.
    fn huffBits(e: *Enc, gi: *Gi, exhaustive: bool) u32 {
        const bd = bounds(&gi.ix);
        gi.big_values = bd.big;
        gi.count1 = bd.count1;
        const bv = bd.big * 2;
        const c1 = Huff.count1(gi.ix[bv .. bv + 4 * bd.count1]);
        gi.c1table = c1.t;
        gi.table = .{ 0, 0, 0 };
        gi.r0 = 0;
        gi.r1 = 0;
        if (bv == 0) return c1.bits;
        if (gi.switching()) {
            // window switching: region0 = the first 36 lines, region1 the rest
            const h0 = Huff.region(&gi.ix, 0, @min(bv, 36));
            const h1 = Huff.region(&gi.ix, @min(bv, 36), bv);
            gi.table = .{ h0.t, h1.t, 0 };
            return h0.bits +| h1.bits +| c1.bits;
        }
        const sfb = &tab.sfb_long[e.sfi];
        var best: u32 = std.math.maxInt(u32);
        var r0_lo: u32 = 0;
        var r0_hi: u32 = 15;
        var r1_lo: u32 = 0;
        var r1_hi: u32 = 7;
        if (!exhaustive) {
            // region0 ≈ the first third of the big values, region1 the next third
            var a: u32 = 0;
            while (a < 15 and sfb[a + 1] < bv / 3) a += 1;
            var b2: u32 = a + 1;
            while (b2 < 21 and sfb[b2 + 1] < bv * 2 / 3) b2 += 1;
            r0_lo = a;
            r0_hi = a;
            r1_lo = @min(7, b2 - a - 1);
            r1_hi = r1_lo;
        }
        var r0 = r0_lo;
        while (r0 <= r0_hi) : (r0 += 1) {
            const s1 = @min(bv, sfb[r0 + 1]);
            const h0 = Huff.region(&gi.ix, 0, s1);
            if (h0.bits >= best) {
                if (s1 >= bv) break;
                continue;
            }
            var r1 = r1_lo;
            while (r1 <= r1_hi and r0 + r1 + 2 <= 22) : (r1 += 1) {
                const s2 = @min(bv, sfb[r0 + r1 + 2]);
                const h1 = Huff.region(&gi.ix, s1, s2);
                const h2 = Huff.region(&gi.ix, s2, bv);
                const tot = h0.bits +| h1.bits +| h2.bits;
                if (tot < best) {
                    best = tot;
                    gi.table = .{ h0.t, h1.t, h2.t };
                    gi.r0 = r0;
                    gi.r1 = r1;
                }
                if (s2 >= bv) break;
            }
            if (s1 >= bv) break;
        }
        return best +| c1.bits;
    }

    /// Total bits (part2 + part3) at the current gain and scalefactors; null if unrepresentable.
    fn bitsAt(e: *Enc, L: *const Layout, xr34: *const [576]f32, gi: *Gi) ?u32 {
        if (!e.quantize(L, xr34, gi)) return null;
        const p2 = part2Bits(L, gi) orelse return null;
        gi.part2 = p2;
        return p2 +| e.huffBits(gi, false);
    }

    /// Inner loop: the smallest global gain whose bits fit `max_bits`, searched from `from`.
    fn inner(e: *Enc, L: *const Layout, xr34: *const [576]f32, gi: *Gi, max_bits: u32, from: u32) void {
        gi.global_gain = from;
        const fits = struct {
            fn f(en: *Enc, l: *const Layout, x: *const [576]f32, g: *Gi, mb: u32) bool {
                const b = en.bitsAt(l, x, g);
                return b != null and b.? <= mb;
            }
        }.f;
        if (!fits(e, L, xr34, gi, max_bits)) {
            var lo = gi.global_gain;
            var step: u32 = 1;
            while (true) {
                const g = @min(255, lo + step);
                gi.global_gain = g;
                if (fits(e, L, xr34, gi, max_bits) or g == 255) break;
                lo = g;
                step *= 2;
            }
            var hi = gi.global_gain;
            while (hi - lo > 1) {
                const mid = (lo + hi) / 2;
                gi.global_gain = mid;
                if (fits(e, L, xr34, gi, max_bits)) hi = mid else lo = mid;
            }
            gi.global_gain = hi;
            return;
        }
        while (gi.global_gain > 0) {
            gi.global_gain -= 1;
            if (!fits(e, L, xr34, gi, max_bits)) {
                gi.global_gain += 1;
                return;
            }
        }
    }

    const Noise = struct { over: u32, over_db: f32, max_db: f32 };

    fn noise(e: *Enc, L: *const Layout, xr: *const [576]f32, gi: *const Gi, thr: *const Thr, out: *[39]f32) Noise {
        const ss: u5 = if (gi.sfscale == 1) 2 else 1;
        var n: Noise = .{ .over = 0, .over_db = 0, .max_db = -200 };
        for (L.band[0..L.n], 0..) |b, i| {
            const sfv: i32 = @as(i32, gi.sf[i]) << ss;
            const ex: i32 = @as(i32, @intCast(gi.global_gain)) - 210 - sfv;
            const step = e.q.pow[@intCast(ex + pow_off)];
            var s: f32 = 0;
            for (b.a..b.bc) |k| {
                const d = @abs(xr[k]) - e.q.pow43[gi.ix[k]] * step;
                s += d * d;
            }
            out[i] = s;
            if (!std.math.isFinite(thr[i])) continue;
            const db = 10 * std.math.log10((s + 1e-30) / thr[i]);
            n.max_db = @max(n.max_db, db);
            if (db > 0) {
                n.over += 1;
                n.over_db += db;
            }
        }
        return n;
    }

    fn better(a: Noise, b: Noise) bool {
        if (a.over_db != b.over_db) return a.over_db < b.over_db;
        return a.max_db < b.max_db;
    }

    /// Quantise one granule-channel within `max_bits` (part2 + part3). `spend`: the budget is
    /// to be used (the reservoir would overflow), so no bit saving.
    fn granule(e: *Enc, bt: BlockType, xr: *const [576]f32, thr: *const Thr, gi: *Gi, max_bits_in: u32, spend: bool) void {
        const L = e.layout(bt);
        const max_bits = @min(max_bits_in, 4095);
        var xr34: [576]f32 = @splat(0);
        var any = false;
        for (L.band[0..L.n]) |b| for (b.a..b.bc) |k| {
            xr34[k] = std.math.pow(f32, @abs(xr[k]), 0.75);
            if (xr34[k] > 1e-12) any = true;
        };
        gi.* = .{ .block_type = bt };
        e.stats.granules += 1;
        if (!any) {
            gi.global_gain = 0;
            _ = e.bitsAt(L, &xr34, gi);
            gi.part2_3 = gi.part2 + e.huffBits(gi, true);
            return;
        }
        // a starting gain from the peak (max ix ≈ 8000)
        var peak: f32 = 0;
        for (xr34) |v| peak = @max(peak, v);
        var g0: i32 = @intFromFloat(@ceil(210 + 16.0 / 3.0 * @log2(peak / 8000)));
        g0 = std.math.clamp(g0, 0, 255);
        e.inner(L, &xr34, gi, max_bits, @intCast(g0));
        var best = gi.*;
        var nb: [39]f32 = undefined;
        var bn = e.noise(L, xr, gi, thr, &nb);
        var it: u32 = 0;
        while (it < 40 and bn.over > 0) : (it += 1) {
            // amplify the bands over their threshold
            var amp = false;
            for (L.band[0..L.n], 0..) |b, i| {
                if (b.grp == 0 or !std.math.isFinite(thr[i]) or nb[i] <= thr[i]) continue;
                const lim: u8 = if (b.grp == 1) 15 else 7;
                if (gi.sf[i] < lim) {
                    gi.sf[i] += 1;
                    amp = true;
                }
            }
            if (!amp) break;
            e.inner(L, &xr34, gi, max_bits, gi.global_gain);
            const n2 = e.noise(L, xr, gi, thr, &nb);
            if (better(n2, bn)) {
                bn = n2;
                best = gi.*;
            }
            if (n2.over == 0) break;
        }
        gi.* = best;
        if (bn.over == 0 and !spend) {
            // bit saving: the coarsest gain that keeps every band under its threshold
            while (gi.global_gain < 255) {
                var t = gi.*;
                t.global_gain += 1;
                if (e.bitsAt(L, &xr34, &t) == null) break;
                if (e.noise(L, xr, &t, thr, &nb).over > 0) break;
                gi.* = t;
            }
        } else if (bn.over > 0) e.stats.over_granules += 1;
        _ = e.quantize(L, &xr34, gi);
        gi.part2 = part2Bits(L, gi).?;
        gi.part2_3 = gi.part2 + e.huffBits(gi, true);
    }

    fn writeMain(e: *Enc, w: *BitW, gi: *const Gi, xr: *const [576]f32) !void {
        const start = w.bitPos();
        const L = e.layout(gi.block_type);
        const sl = tab.slen[gi.sfc];
        for (L.band[0..L.n], 0..) |b, i| if (b.grp > 0) try w.put(gi.sf[i], @intCast(sl[b.grp - 1]));
        const bv = gi.big_values * 2;
        var s1: usize = undefined;
        var s2: usize = undefined;
        if (gi.switching()) {
            s1 = @min(bv, 36);
            s2 = bv;
        } else {
            const sfb = &tab.sfb_long[e.sfi];
            s1 = @min(bv, sfb[gi.r0 + 1]);
            s2 = @min(bv, sfb[@min(22, gi.r0 + gi.r1 + 2)]);
        }
        var i: usize = 0;
        while (i < bv) : (i += 2) {
            const ti = if (i < s1) gi.table[0] else if (i < s2) gi.table[1] else gi.table[2];
            if (ti == 0) continue;
            const t = tab.big[ti].?;
            const lb = linbitsOf(ti);
            const x = gi.ix[i];
            const y = gi.ix[i + 1];
            const xc = if (lb > 0) @min(x, 15) else x;
            const yc = if (lb > 0) @min(y, 15) else y;
            const idx = @as(usize, xc) * t.xlen + yc;
            try w.put(t.codes[idx], @intCast(t.lens[idx]));
            if (lb > 0 and xc == 15) try w.put(x - 15, @intCast(lb));
            if (x != 0) try w.put(@intFromBool(xr[i] < 0), 1);
            if (lb > 0 and yc == 15) try w.put(y - 15, @intCast(lb));
            if (y != 0) try w.put(@intFromBool(xr[i + 1] < 0), 1);
        }
        const t1 = if (gi.c1table == 0) tab.count1_a.? else tab.count1_b;
        for (0..gi.count1) |qi| {
            const k = bv + 4 * qi;
            const q = @as(usize, gi.ix[k]) * 8 + @as(usize, gi.ix[k + 1]) * 4 + @as(usize, gi.ix[k + 2]) * 2 + gi.ix[k + 3];
            try w.put(t1.codes[q], @intCast(t1.lens[q]));
            for (0..4) |j| if (gi.ix[k + j] != 0) try w.put(@intFromBool(xr[k + j] < 0), 1);
        }
        std.debug.assert(w.bitPos() - start == gi.part2_3);
    }

    fn writeSide(sw: *BitW, g: *const Gi) !void {
        try sw.put(g.part2_3, 12);
        try sw.put(g.big_values, 9);
        try sw.put(g.global_gain, 8);
        try sw.put(g.sfc, 4);
        if (g.switching()) {
            try sw.put(1, 1);
            try sw.put(@intFromEnum(g.block_type), 2);
            try sw.put(0, 1); // mixed block
            try sw.put(g.table[0], 5);
            try sw.put(g.table[1], 5);
            for (0..3) |_| try sw.put(0, 3); // subblock gain
        } else {
            try sw.put(0, 1);
            for (g.table) |t| try sw.put(t, 5);
            try sw.put(g.r0, 4);
            try sw.put(g.r1, 3);
        }
        try sw.put(0, 1); // preflag
        try sw.put(g.sfscale, 1);
        try sw.put(g.c1table, 1);
    }
};

/// Granules whose window holds an attack: the high-passed energy of a 64-sample block jumps
/// over 10× the loudest of the eight before it (and is audible at all).
fn attacks(gpa: std.mem.Allocator, chans: []const []const f32, granules: usize) ![]bool {
    const blk = 64;
    const n = chans[0].len;
    const nb = (n + blk - 1) / blk;
    const en = try gpa.alloc(f32, nb);
    defer gpa.free(en);
    @memset(en, 0);
    for (chans) |x| {
        var prev: f32 = 0;
        for (x, 0..) |v, i| {
            const h = v - prev;
            prev = v;
            en[i / blk] += h * h;
        }
    }
    const hit = try gpa.alloc(bool, nb);
    defer gpa.free(hit);
    for (0..nb) |j| {
        var mx: f32 = 0;
        for (j -| 8..j) |k| mx = @max(mx, en[k]);
        hit[j] = en[j] > 10 * mx and en[j] > 1e-4;
    }
    const out = try gpa.alloc(bool, granules);
    for (out, 0..) |*o, g| {
        // the window of granule g spans input [(g−1)·576 − 225, (g+1)·576 − 225); an attack in
        // all but its first third pre-echoes
        const lo: i64 = @as(i64, @intCast(g)) * 576 - 576 - 225 + 384;
        const hi: i64 = @as(i64, @intCast(g)) * 576 + 576 - 225 - 64;
        o.* = false;
        var s = @max(0, lo);
        while (s < hi and s < n) : (s += blk) {
            if (hit[@intCast(@divFloor(s, blk))]) o.* = true;
        }
    }
    return out;
}

/// Block types from the attack flags: short where wanted, start before, stop after.
fn blockTypes(gpa: std.mem.Allocator, want: []const bool) ![]BlockType {
    const bt = try gpa.alloc(BlockType, want.len);
    for (bt, 0..) |*t, g| {
        const next = g + 1 < want.len and want[g + 1];
        const prev_short = g > 0 and bt[g - 1] == .short;
        t.* = if (want[g] or (prev_short and next)) .short else if (prev_short) .stop else if (next) .start else .normal;
    }
    return bt;
}

fn athDb(f_hz: f32) f32 {
    const f = @max(f_hz, 20) / 1000;
    return 3.64 * std.math.pow(f32, f, -0.8) - 6.5 * @exp(-0.6 * (f - 3.3) * (f - 3.3)) + 1e-3 * f * f * f * f;
}

/// The energy of a full-scale sine's peak coefficient (measured: long ≈ 1.0, short ≈ 1/3):
/// the absolute threshold (dB SPL) maps onto the coefficients with full scale at 96 dB.
const fs_energy: f32 = 1.0;
const fs_energy_short: f32 = 1.0 / 3.0;

/// ID3v2.4 tag with TIT2 (title, when given) and TSSE (the encoder). Owned bytes.
pub fn id3(gpa: std.mem.Allocator, title: []const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    const Frame = struct {
        fn add(a: std.mem.Allocator, out: *std.ArrayList(u8), id: *const [4]u8, text: []const u8) !void {
            try out.appendSlice(a, id);
            try out.appendSlice(a, &syncsafe(@intCast(text.len + 1)));
            try out.appendSlice(a, &.{ 0, 0, 3 }); // flags, UTF-8
            try out.appendSlice(a, text);
        }
    };
    if (title.len > 0) try Frame.add(gpa, &body, "TIT2", title[0..@min(title.len, 1024)]);
    try Frame.add(gpa, &body, "TSSE", "3DAW");
    const out = try gpa.alloc(u8, 10 + body.items.len);
    @memcpy(out[0..5], "ID3\x04\x00");
    out[5] = 0;
    @memcpy(out[6..10], &syncsafe(@intCast(body.items.len)));
    @memcpy(out[10..], body.items);
    return out;
}

fn syncsafe(v: u32) [4]u8 {
    return .{ @intCast((v >> 21) & 0x7f), @intCast((v >> 14) & 0x7f), @intCast((v >> 7) & 0x7f), @intCast(v & 0x7f) };
}

pub const Error = error{ UnsupportedRate, UnsupportedBitrate, BadChannels, OutOfMemory };

/// Encode `chans` (1 or 2 channels of equal length, nominal ±1) at `rate` (32/44.1/48 kHz) to
/// an MP3 file (ID3v2 tag + CBR frames). Owned bytes.
pub fn encode(gpa: std.mem.Allocator, chans: []const []const f32, rate: u32, opts: Options) Error![]u8 {
    return encodeStats(gpa, chans, rate, opts, null);
}

pub fn encodeStats(gpa: std.mem.Allocator, chans: []const []const f32, rate: u32, opts: Options, stats: ?*Stats) Error![]u8 {
    if (chans.len < 1 or chans.len > 2) return error.BadChannels;
    const sfi: u2 = switch (rate) {
        44_100 => 0,
        48_000 => 1,
        32_000 => 2,
        else => return error.UnsupportedRate,
    };
    const br_idx = kbpsIndex(opts.kbps) orelse return error.UnsupportedBitrate;
    const nch = chans.len;
    const n = chans[0].len;
    if (nch == 2 and chans[1].len != n) return error.BadChannels;

    const e = try gpa.create(Enc);
    defer gpa.destroy(e);
    const lp = if (opts.lowpass > 0) opts.lowpass else defaultLowpass(opts.kbps, nch);
    e.* = .{ .gpa = gpa, .fb = undefined, .q = undefined, .nch = nch, .sfi = sfi, .rate = rate, .kbps = opts.kbps, .br_idx = br_idx, .joint = opts.joint and nch == 2, .cutoff = @min(576, @as(usize, @intFromFloat(@ceil(lp / (@as(f32, @floatFromInt(rate)) / 2) * 576)))) };
    e.init();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const tag = try id3(gpa, opts.title);
    defer gpa.free(tag);
    try out.appendSlice(gpa, tag);

    const side_len: u32 = if (nch == 2) 32 else 17;
    const granules = ((n + delay + 575) / 576 + 1) / 2 * 2;
    const nframes = granules / 2;
    const want = try attacks(gpa, chans, granules);
    defer gpa.free(want);
    if (!opts.short_blocks) @memset(want, false);
    const types = try blockTypes(gpa, want);
    defer gpa.free(types);

    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(gpa);
    try md.ensureTotalCapacity(gpa, nframes * 1500);
    const FrameHdr = struct { hdr: [4]u8, side: [32]u8, slot: u32 };
    var frames: std.ArrayList(FrameHdr) = .empty;
    defer frames.deinit(gpa);
    try frames.ensureTotalCapacity(gpa, nframes);

    var slots_total: usize = 0; // main-data slot bytes before this frame
    const K: u64 = 144_000 * @as(u64, opts.kbps);
    const base_len: u32 = @intCast(K / rate);

    var xr: [2][2][576]f32 = undefined;
    var gis: [2][2]Gi = undefined;
    var thr: [2][2]Thr = undefined;
    var pe: [2][2]f32 = undefined;

    for (0..nframes) |fi| {
        const flen: u32 = @intCast((K * (fi + 1)) / rate - (K * fi) / rate);
        const pad: u1 = @intFromBool(flen > base_len);
        const slot = flen - 4 - side_len;
        for (0..2) |gr| {
            const g = fi * 2 + gr;
            if (types[g] == .short) e.stats.short_granules += 1;
            for (0..nch) |c| {
                const at = g * 576;
                const src = chans[c];
                const seg = if (at < n) src[at..@min(n, at + 576)] else src[0..0];
                e.hybrid(c, seg, types[g], &xr[gr][c]);
                pe[gr][c] = e.psy(types[g], &xr[gr][c], &thr[gr][c]);
            }
        }
        // mid/side for the frame when the channels are alike
        var ms = false;
        if (e.joint) {
            var el: f64 = 0;
            var er: f64 = 0;
            var es: f64 = 0;
            for (0..2) |gr| for (0..576) |k| {
                const l = xr[gr][0][k];
                const r = xr[gr][1][k];
                el += l * l;
                er += r * r;
                es += (l - r) * (l - r) * 0.5;
            };
            const em = el + er - es;
            ms = em > 0 and es < 0.3 * em and @min(el, er) > 0.05 * @max(el, er);
            if (ms) {
                for (0..2) |gr| {
                    for (0..576) |k| {
                        const l = xr[gr][0][k];
                        const r = xr[gr][1][k];
                        xr[gr][0][k] = (l + r) * std.math.sqrt1_2;
                        xr[gr][1][k] = (l - r) * std.math.sqrt1_2;
                    }
                    for (0..39) |b| {
                        const t = @min(thr[gr][0][b], thr[gr][1][b]);
                        thr[gr][0][b] = t;
                        thr[gr][1][b] = t;
                    }
                }
                e.stats.ms_frames += 1;
            }
        }
        // the reservoir: main data may start up to 511 bytes back
        var begin: usize = slots_total - md.items.len;
        if (begin > 511) {
            const stuff = begin - 511;
            try md.appendNTimes(gpa, 0, stuff);
            e.stats.stuffing_bytes += stuff;
            begin = 511;
        }
        var res_bits: i64 = @intCast(begin * 8);
        const mean_gr: i64 = @intCast(slot * 4);
        for (0..2) |gr| {
            var pe_gr: f32 = 0;
            for (0..nch) |c| pe_gr += pe[gr][c];
            if (e.pe_avg == 0) e.pe_avg = @max(pe_gr, 1);
            // draw from the reservoir for hard granules; spend it when it would overflow
            const ratio = pe_gr / e.pe_avg;
            var draw: i64 = @intFromFloat(@as(f32, @floatFromInt(res_bits)) * std.math.clamp((ratio - 0.8) * 0.6, 0, 0.8));
            if (types[fi * 2 + gr] == .short) draw = @max(draw, @divTrunc(res_bits * 3, 4));
            const left: i64 = mean_gr * (2 - @as(i64, @intCast(gr)));
            const cap: i64 = 511 * 8;
            const spend = res_bits + left > cap;
            if (spend) draw = @max(draw, res_bits + left - cap);
            draw = @min(draw, res_bits);
            e.pe_avg = 0.95 * e.pe_avg + 0.05 * @max(pe_gr, 1);
            var budget: i64 = mean_gr + draw;
            var used_gr: i64 = 0;
            for (0..nch) |c| {
                const share: f32 = if (nch == 1) 1 else std.math.clamp((pe[gr][c] + 50) / (pe_gr + 100), 0.2, 0.8);
                const mine: i64 = if (c + 1 == nch) budget else @intFromFloat(@as(f32, @floatFromInt(budget)) * share);
                e.granule(types[fi * 2 + gr], &xr[gr][c], &thr[gr][c], &gis[gr][c], @intCast(@max(0, mine)), spend);
                budget -= gis[gr][c].part2_3;
                used_gr += gis[gr][c].part2_3;
            }
            res_bits += mean_gr - used_gr;
            std.debug.assert(res_bits >= 0);
        }
        // main data
        var w: BitW = .{ .out = &md, .gpa = gpa };
        for (0..2) |gr| for (0..nch) |c| try e.writeMain(&w, &gis[gr][c], &xr[gr][c]);
        try w.flush();
        // header + side info
        var fh: FrameHdr = .{ .hdr = undefined, .side = @splat(0), .slot = slot };
        const mode: u8 = if (nch == 1) 3 else if (e.joint) 1 else 0;
        const mext: u8 = if (ms) 2 else 0;
        fh.hdr = .{ 0xFF, 0xFB, (@as(u8, br_idx) << 4) | (@as(u8, sfi) << 2) | (@as(u8, pad) << 1), (mode << 6) | (mext << 4) | 0x04 };
        var side: std.ArrayList(u8) = .empty;
        defer side.deinit(gpa);
        var sw: BitW = .{ .out = &side, .gpa = gpa };
        try sw.put(@intCast(begin), 9);
        try sw.put(0, if (nch == 2) 3 else 5); // private bits
        for (0..nch) |_| try sw.put(0, 4); // scfsi
        for (0..2) |gr| for (0..nch) |c| try Enc.writeSide(&sw, &gis[gr][c]);
        try sw.flush();
        std.debug.assert(side.items.len == side_len);
        @memcpy(fh.side[0..side_len], side.items);
        try frames.append(gpa, fh);
        slots_total += slot;
        std.debug.assert(md.items.len <= slots_total);
    }
    try md.appendNTimes(gpa, 0, slots_total - md.items.len);
    try out.ensureUnusedCapacity(gpa, slots_total + nframes * (4 + side_len));
    var off: usize = 0;
    for (frames.items) |f| {
        out.appendSliceAssumeCapacity(&f.hdr);
        out.appendSliceAssumeCapacity(f.side[0..side_len]);
        out.appendSliceAssumeCapacity(md.items[off .. off + f.slot]);
        off += f.slot;
    }
    e.stats.frames = frames.items.len;
    if (stats) |s| s.* = e.stats;
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A float model of the decoder's hybrid synthesis (alias butterflies, IMDCT with the block
/// type's windows, overlap, frequency inversion, polyphase synthesis with D = 32·C), for
/// checking the analysis.
const Synth = struct {
    v: [1024]f32 = @splat(0),
    overlap: [32][18]f32 = @splat(@splat(0)),

    fn granule(s: *Synth, fb: *const Fb, sfi: u2, bt: BlockType, xr_in: *const [576]f32, out: *[576]f32) void {
        var xr = xr_in.*;
        var sbs: [18][32]f32 = undefined;
        if (bt == .short) {
            // bitstream order → per window, line
            var xs: [3][192]f32 = undefined;
            const sfb = &tab.sfb_short[sfi];
            var p: usize = 0;
            for (0..13) |b| for (0..3) |w| for (sfb[b]..sfb[b + 1]) |f| {
                xs[w][f] = xr[p];
                p += 1;
            };
            for (0..32) |sb| {
                var z: [36]f32 = @splat(0);
                for (0..3) |w| for (0..12) |i| {
                    var acc: f64 = 0;
                    for (0..6) |k| acc += xs[w][6 * sb + k] * @cos(std.math.pi / 24.0 * @as(f64, @floatFromInt((2 * i + 7) * (2 * k + 1))));
                    z[6 + 6 * w + i] += @floatCast(acc * @sin(std.math.pi / 12.0 * (@as(f64, @floatFromInt(i)) + 0.5)));
                };
                s.add(sb, &z, &sbs);
            }
        } else {
            for (1..32) |sb| for (0..8) |k| {
                const bu = xr[18 * sb - 1 - k];
                const bd = xr[18 * sb + k];
                xr[18 * sb - 1 - k] = bu * fb.cs[k] - bd * fb.ca[k];
                xr[18 * sb + k] = bd * fb.cs[k] + bu * fb.ca[k];
            };
            for (0..32) |sb| {
                var z: [36]f32 = undefined;
                for (0..36) |i| {
                    var acc: f64 = 0;
                    for (0..18) |k| acc += xr[18 * sb + k] * @cos(std.math.pi / 72.0 * @as(f64, @floatFromInt((2 * i + 19) * (2 * k + 1))));
                    z[i] = @floatCast(acc * Fb.window(bt, i));
                }
                s.add(sb, &z, &sbs);
            }
        }
        for (0..18) |t| {
            std.mem.copyBackwards(f32, s.v[64..], s.v[0..960]);
            for (0..64) |i| {
                var acc: f32 = 0;
                for (0..32) |k| acc += @floatCast(@cos(@as(f64, @floatFromInt((16 + i) * (2 * k + 1))) * std.math.pi / 64.0) * sbs[t][k]);
                s.v[i] = acc;
            }
            for (0..32) |j| {
                var acc: f32 = 0;
                for (0..8) |i| {
                    acc += s.v[128 * i + j] * 32 * fb.c[64 * i + j];
                    acc += s.v[128 * i + 96 + j] * 32 * fb.c[64 * i + 32 + j];
                }
                out[t * 32 + j] = acc;
            }
        }
    }

    fn add(s: *Synth, sb: usize, z: *const [36]f32, sbs: *[18][32]f32) void {
        for (0..18) |t| {
            var o = z[t] + s.overlap[sb][t];
            if (sb & 1 == 1 and t & 1 == 1) o = -o;
            sbs[t][sb] = o;
            s.overlap[sb][t] = z[18 + t];
        }
    }
};

fn testEnc(gpa: std.mem.Allocator) !*Enc {
    const e = try gpa.create(Enc);
    e.* = .{ .gpa = gpa, .fb = undefined, .q = undefined, .nch = 1, .sfi = 1, .rate = 48_000, .kbps = 320, .br_idx = 14, .joint = false, .cutoff = 576 };
    e.init();
    return e;
}

test "hybrid filterbank reconstructs through the decoder model (long, start, short, stop)" {
    const gpa = testing.allocator;
    const e = try testEnc(gpa);
    defer gpa.destroy(e);
    const n = 576 * 14;
    const x = try gpa.alloc(f32, n);
    defer gpa.free(x);
    var prng = std.Random.DefaultPrng.init(7);
    for (x) |*v| v.* = prng.random().float(f32) - 0.5;
    const y = try gpa.alloc(f32, n);
    defer gpa.free(y);
    var syn: Synth = .{};
    const seq = [14]BlockType{ .normal, .normal, .start, .short, .short, .stop, .normal, .start, .short, .stop, .start, .short, .stop, .normal };
    for (0..14) |g| {
        var xr: [576]f32 = undefined;
        e.hybrid(0, x[g * 576 .. g * 576 + 576], seq[g], &xr);
        syn.granule(&e.fb, 1, seq[g], &xr, y[g * 576 ..][0..576]);
    }
    var sig: f64 = 0;
    var err: f64 = 0;
    for (delay + 100..n - 100) |i| {
        const d = y[i] - x[i - delay];
        sig += x[i - delay] * x[i - delay];
        err += d * d;
    }
    // the prototype filter is ours, not the standard's: ≈ 56 dB is its own limit
    try testing.expect(10 * std.math.log10(sig / err) > 50);
}

test "block types: short on attacks, start before, stop after" {
    const gpa = testing.allocator;
    const want = [_]bool{ false, false, true, false, false, true, true, false, false, true, false, true, false };
    const bt = try blockTypes(gpa, &want);
    defer gpa.free(bt);
    const S = BlockType;
    try testing.expectEqualSlices(S, &.{ .normal, .start, .short, .stop, .start, .short, .short, .stop, .start, .short, .short, .short, .stop }, bt);
}

test "attack detection finds a click after silence" {
    const gpa = testing.allocator;
    var x: [576 * 10]f32 = @splat(0);
    for (0..200) |i| x[576 * 5 + 100 + i] = if (i % 2 == 0) 0.5 else -0.5;
    const a = try attacks(gpa, &.{&x}, 12);
    defer gpa.free(a);
    var any = false;
    for (a, 0..) |v, g| {
        if (v) any = true;
        if (v) try testing.expect(g >= 5 and g <= 7);
    }
    try testing.expect(any);
}

test "id3 tag and frame headers" {
    const gpa = testing.allocator;
    const t = try id3(gpa, "Song");
    defer gpa.free(t);
    try testing.expectEqualStrings("ID3\x04", t[0..4]);
    try testing.expectEqualStrings("TIT2", t[10..14]);
    var x: [48_000]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = 0.3 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
    const bytes = try encode(gpa, &.{ &x, &x }, 48_000, .{ .kbps = 192, .title = "Song" });
    defer gpa.free(bytes);
    // frames: sync, MPEG-1 Layer III, no CRC, 192 kbps at 48 kHz = 576 bytes each
    var at = t.len;
    var frames: usize = 0;
    while (at + 4 <= bytes.len) : (frames += 1) {
        try testing.expectEqual(@as(u8, 0xFF), bytes[at]);
        try testing.expectEqual(@as(u8, 0xFB), bytes[at + 1]);
        try testing.expectEqual(@as(u8, 11), bytes[at + 2] >> 4);
        try testing.expectEqual(@as(u8, 1), (bytes[at + 2] >> 2) & 3);
        at += 576;
    }
    try testing.expectEqual(bytes.len, at);
    try testing.expectEqual((48_000 + delay + 1151) / 1152, frames);
}

test "44.1 kHz padding keeps the bitrate exact" {
    const gpa = testing.allocator;
    var x: [44_100]f32 = @splat(0);
    var st: Stats = .{};
    const bytes = try encodeStats(gpa, &.{&x}, 44_100, .{ .kbps = 128 }, &st);
    defer gpa.free(bytes);
    const tag = try id3(gpa, "");
    defer gpa.free(tag);
    const expect = (144_000 * 128 * st.frames) / 44_100;
    try testing.expectEqual(expect, bytes.len - tag.len);
    try testing.expectError(error.UnsupportedRate, encode(gpa, &.{&x}, 96_000, .{}));
    try testing.expectError(error.UnsupportedBitrate, encode(gpa, &.{&x}, 44_100, .{ .kbps = 100 }));
    try testing.expectEqual(@as(u32, 48_000), rateFor(96_000));
    try testing.expectEqual(@as(u32, 44_100), rateFor(88_200));
}
