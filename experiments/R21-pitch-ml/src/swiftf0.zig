//! SwiftF0 inference, hand-written in Zig for R21 (no runtime, no allocation per frame).
//!
//! Model: SwiftF0 0.3.0 by Lars Nieradzik (MIT, pip `swift-f0`, arXiv 2508.18440). Weights are
//! read from `models/dl_swiftf0/swiftf0.f32`, written by `tools/export_swiftf0.py` from the
//! package's ONNX graph. The network layout below was read off that graph:
//!
//!   16 kHz input, hop 256 (16 ms). Three Hann-windowed STFTs per frame, all centred on 256·t:
//!   1024 / 2048 / 512 points → magnitude → fixed 0/1-averaging band matrix → 128 log-spaced
//!   bands → log(x + 1e-8). Stack = [3 ch × 128 bands × T frames].
//!   2-D conv net, H = frequency band, W = time frame, 12 channels, ReLU, residual pairs:
//!     c0  3→12  (3,3)
//!     r1  12→12 (7,3) ×2                        (local spectral shape)
//!     r2  12→12 (7,1) dil 17 ×2                 (17 bands ≈ 1 octave: 2nd harmonic)
//!     r3  12→12 (5,1) dil 27 ×2                 (≈ log2 3 octaves: 3rd harmonic)
//!     r4  12→12 (3,1) dil 40 ×2                 (≈ 5th harmonic)
//!     r5  12→12 (3,1) dil 48 ×2                 (≈ 7th harmonic)
//!     r6  12→12 (7,3) dil (2,1) ×2
//!   head: bands 0..95, conv 12→4 (3,3) → ReLU → 1×1 conv 4→1 = 95 pitch logits
//!         (46.875 … 2093.75 Hz, log spaced); pitch = exp(softmax-weighted log f over the
//!         arg-max and its two neighbours).
//!   voicing: conv 4→4 (5,1) on the head → max over bands (4) ‖ mean of the input stack (1)
//!         → conv1d 5→16 k3 → ReLU → 1×1 16→1 → sigmoid. Voiced when ≥ 0.5.
//!
//! Time context: six layers have a time kernel of 3 (±1 frame each) and the voicing conv1d one
//! more, so frame t needs frames t−7 … t+7; plus half the 2048 window. Full look-ahead is
//! therefore 7·256 + 1024 = 2816 samples at 16 kHz = 176 ms. `lookahead` below truncates it:
//! input frames later than t + k are replaced by a copy of frame t + k ("the future looks like
//! the newest frame we have"), so the result exists 1024 + 256·k samples (16 kHz) after the
//! frame centre.
const std = @import("std");
const fft = @import("dsp").fft;

pub const SR = 16_000;
pub const HOP = 256;
pub const NB = 128; // bands
pub const NP = 95; // pitch bins
const C = 12;
const M = 64; // zero margin around every band column (≥ largest dilated reach, 54)
const COL = NB + 2 * M;

pub const Sp = struct { bin: u16, band: u16, w: f32 };

pub const Precision = enum { f32, f16_weights, int8_weights };

const Conv = struct {
    co: usize,
    ci: usize,
    kh: usize,
    kw: usize,
    dil: usize,
    w: []f32, // [co][ci][kh][kw]
    b: []f32,
};

pub const Model = struct {
    win: [3][]f32, // 1024, 2048, 512
    band: [3][]f32, // [nbins][128]
    conv: [14]Conv, // c0, r1a r1b, r2a r2b, r3a r3b, r4a r4b, r5a r5b, r6a r6b, head(12→4 3x3)
    pitch_w: [4]f32,
    pitch_b: f32,
    vc5: Conv, // 4→4 (5,1)
    vc1: Conv, // conv1d 5→16 k3 (stored as kh=1, kw=3)
    vout_w: [16]f32,
    vout_b: f32,
    logf: [NP]f32,
    /// Non-zeros of the band matrices (bin, band, weight): ~1–2k entries each.
    sp: [3][]const Sp,

    pub fn load(gpa: std.mem.Allocator, data: []const f32) !Model {
        var off: usize = 0;
        const take = struct {
            fn f(d: []const f32, o: *usize, n: usize, g: std.mem.Allocator) ![]f32 {
                const s = try g.dupe(f32, d[o.* .. o.* + n]);
                o.* += n;
                return s;
            }
        }.f;
        var m: Model = undefined;
        m.win[0] = try take(data, &off, 1024, gpa);
        m.win[1] = try take(data, &off, 2048, gpa);
        m.win[2] = try take(data, &off, 512, gpa);
        m.band[0] = try take(data, &off, 513 * NB, gpa);
        m.band[1] = try take(data, &off, 1025 * NB, gpa);
        m.band[2] = try take(data, &off, 257 * NB, gpa);
        const shapes = [_][5]usize{
            .{ 12, 3, 3, 3, 1 },  .{ 12, 12, 7, 3, 1 },  .{ 12, 12, 7, 3, 1 },
            .{ 12, 12, 7, 1, 17 }, .{ 12, 12, 7, 1, 17 }, .{ 12, 12, 5, 1, 27 },
            .{ 12, 12, 5, 1, 27 }, .{ 12, 12, 3, 1, 40 }, .{ 12, 12, 3, 1, 40 },
            .{ 12, 12, 3, 1, 48 }, .{ 12, 12, 3, 1, 48 }, .{ 12, 12, 7, 3, 2 },
            .{ 12, 12, 7, 3, 2 },  .{ 4, 12, 3, 3, 1 },
        };
        for (shapes, 0..) |s, i| {
            m.conv[i] = .{ .co = s[0], .ci = s[1], .kh = s[2], .kw = s[3], .dil = s[4], .w = undefined, .b = undefined };
            m.conv[i].w = try take(data, &off, s[0] * s[1] * s[2] * s[3], gpa);
            m.conv[i].b = try take(data, &off, s[0], gpa);
        }
        // export order after v413/v414: v425 (pitch 1x1), v426, v417 (4→4 5x1), v418, v430, v431, v434, v435
        @memcpy(&m.pitch_w, data[off .. off + 4]);
        off += 4;
        m.pitch_b = data[off];
        off += 1;
        m.vc5 = .{ .co = 4, .ci = 4, .kh = 5, .kw = 1, .dil = 1, .w = try take(data, &off, 4 * 4 * 5, gpa), .b = try take(data, &off, 4, gpa) };
        m.vc1 = .{ .co = 16, .ci = 5, .kh = 1, .kw = 3, .dil = 1, .w = try take(data, &off, 16 * 5 * 3, gpa), .b = try take(data, &off, 16, gpa) };
        @memcpy(&m.vout_w, data[off .. off + 16]);
        off += 16;
        m.vout_b = data[off];
        off += 1;
        @memcpy(&m.logf, data[off .. off + NP]);
        off += NP;
        off += NP; // freqs (unused: logf carries them)
        const nbins = [3]usize{ 513, 1025, 257 };
        for (0..3) |r| {
            var l: std.ArrayList(Sp) = .empty;
            for (0..nbins[r]) |k| for (0..NB) |j| {
                const w = m.band[r][k * NB + j];
                if (w != 0) try l.append(gpa, .{ .bin = @intCast(k), .band = @intCast(j), .w = w });
            };
            m.sp[r] = l.items;
        }
        std.debug.assert(off == data.len);
        return m;
    }

    /// Quantise every conv weight in place (fake quantisation: values snapped to the grid,
    /// arithmetic stays f32). int8: symmetric, one scale per output channel.
    pub fn quantise(m: *Model, p: Precision) void {
        if (p == .f32) return;
        const all = [_]*Conv{ &m.conv[0], &m.conv[1], &m.conv[2], &m.conv[3], &m.conv[4], &m.conv[5], &m.conv[6], &m.conv[7], &m.conv[8], &m.conv[9], &m.conv[10], &m.conv[11], &m.conv[12], &m.conv[13], &m.vc5, &m.vc1 };
        for (all) |cv| {
            const per = cv.w.len / cv.co;
            for (0..cv.co) |o| {
                const w = cv.w[o * per ..][0..per];
                switch (p) {
                    .f16_weights => for (w) |*v| {
                        v.* = @floatCast(@as(f16, @floatCast(v.*)));
                    },
                    .int8_weights => {
                        var mx: f32 = 0;
                        for (w) |v| mx = @max(mx, @abs(v));
                        const s = if (mx > 0) mx / 127 else 1;
                        for (w) |*v| v.* = @round(v.* / s) * s;
                    },
                    .f32 => {},
                }
            }
        }
    }
};

/// Feature frames: [T][3][128] log band magnitudes from 16 kHz audio (batch, zero padded).
pub fn features(gpa: std.mem.Allocator, m: *const Model, x: []const f32) ![]f32 {
    const T = @max(1, x.len / HOP);
    const out = try gpa.alloc(f32, T * 3 * NB);
    var seg: [2048]f32 = undefined;
    var re: [1025]f32 = undefined;
    var im: [1025]f32 = undefined;
    var zr: [1024]f32 = undefined;
    var zi: [1024]f32 = undefined;
    var mag: [1025]f32 = undefined;
    const ns = [3]usize{ 1024, 2048, 512 };
    for (0..T) |t| {
        for (0..3) |r| {
            const n = ns[r];
            const start = @as(i64, @intCast(t * HOP)) - @as(i64, @intCast(n / 2));
            for (0..n) |i| {
                const j = start + @as(i64, @intCast(i));
                seg[i] = if (j >= 0 and j < x.len) x[@intCast(j)] * m.win[r][i] else 0;
            }
            fft.forward(seg[0..n], re[0 .. n / 2 + 1], im[0 .. n / 2 + 1], zr[0 .. n / 2], zi[0 .. n / 2]);
            for (0..n / 2 + 1) |k| mag[k] = @sqrt(re[k] * re[k] + im[k] * im[k]);
            const dst = out[(t * 3 + r) * NB ..][0..NB];
            @memset(dst, 0);
            for (m.sp[r]) |e| dst[e.band] += mag[e.bin] * e.w;
            for (dst) |*d| d.* = @log(d.* + 1e-8);
        }
    }
    return out;
}

const V = 8;
const Vec = @Vector(V, f32);

/// One conv layer over a whole sequence of columns (H axis vectorised).
/// in: [T][ci][COL] with zero margins; out: [T][co][COL]. Time padding = zeros (as in ONNX).
fn convLayer(cv: *const Conv, in: []const f32, out: []f32, T: usize, h_out: usize, h_off: isize, relu: bool, residual: ?[]const f32) void {
    const ci = cv.ci;
    const co = cv.co;
    const kh = cv.kh;
    const kw = cv.kw;
    const ch: isize = @intCast(kh / 2);
    for (0..T) |t| {
        for (0..co) |o| {
            const dst = out[(t * co + o) * COL + M ..][0..NB];
            var acc: [NB / V]Vec = undefined;
            for (&acc) |*a| a.* = @splat(cv.b[o]);
            for (0..kw) |q| {
                const tt = @as(isize, @intCast(t)) + @as(isize, @intCast(q)) - @as(isize, @intCast(kw / 2));
                if (tt < 0 or tt >= T) continue;
                for (0..ci) |c| {
                    const src = in[(@as(usize, @intCast(tt)) * ci + c) * COL ..][0..COL];
                    for (0..kh) |p| {
                        const w = cv.w[((o * ci + c) * kh + p) * kw + q];
                        const sh: isize = (@as(isize, @intCast(p)) - ch) * @as(isize, @intCast(cv.dil)) + h_off;
                        const base: usize = @intCast(@as(isize, M) + sh);
                        const wv: Vec = @splat(w);
                        inline for (0..NB / V) |k| {
                            const s: Vec = src[base + k * V ..][0..V].*;
                            acc[k] = @mulAdd(Vec, s, wv, acc[k]);
                        }
                    }
                }
            }
            inline for (0..NB / V) |k| {
                var v = acc[k];
                if (residual) |r| v += r[(t * co + o) * COL + M + k * V ..][0..V].*;
                if (relu) v = @max(v, @as(Vec, @splat(0)));
                dst[k * V ..][0..V].* = v;
            }
            // rows ≥ h_out must stay zero (they are padding for the next layer)
            if (h_out < NB) @memset(dst[h_out..], 0);
        }
    }
}

pub const Out = struct { pitch: []f32, conf: []f32 };

pub const Net = struct {
    gpa: std.mem.Allocator,
    a: []f32,
    b: []f32,
    c: []f32,
    in: []f32,
    cap: usize,

    pub fn init(gpa: std.mem.Allocator, cap: usize) !Net {
        const n = cap * C * COL;
        const n_ = try gpa.alloc(f32, n);
        const b = try gpa.alloc(f32, n);
        const c = try gpa.alloc(f32, n);
        const in = try gpa.alloc(f32, cap * 3 * COL);
        @memset(n_, 0);
        @memset(b, 0);
        @memset(c, 0);
        @memset(in, 0);
        return .{ .gpa = gpa, .a = n_, .b = b, .c = c, .in = in, .cap = cap };
    }

    /// Run the net on feature frames [T][3][128]; writes pitch/conf for every frame.
    pub fn run(net: *Net, m: *const Model, feat: []const f32, T: usize, pitch: []f32, conf: []f32) void {
        std.debug.assert(T <= net.cap);
        for (0..T) |t| for (0..3) |r| {
            @memcpy(net.in[(t * 3 + r) * COL + M ..][0..NB], feat[(t * 3 + r) * NB ..][0..NB]);
        };
        // c0
        convLayer(&m.conv[0], net.in, net.a, T, NB, 0, true, null);
        // residual pairs: x = relu(x + conv(relu(conv(x))))
        var x = net.a;
        var y = net.b;
        var z = net.c;
        var li: usize = 1;
        while (li < 13) : (li += 2) {
            convLayer(&m.conv[li], x, y, T, NB, 0, true, null);
            convLayer(&m.conv[li + 1], y, z, T, NB, 0, true, x);
            const tmp = x;
            x = z;
            z = tmp;
        }
        // head: bands 0..95 of x; conv 12→4 (3,3) with H pads (1 before, 0 after) → 95 rows.
        // out row h uses input rows h-1, h, h+1 → same as centred kernel; rows ≥ 96 must be 0.
        for (0..T) |t| for (0..C) |c| @memset(x[(t * C + c) * COL + M + 96 ..][0 .. NB - 96], 0);
        convLayer(&m.conv[13], x, y, T, NP, 0, true, null); // y: [T][4][COL], rows < 95 valid
        // pitch logits + voicing features
        var vfeat: [5]f32 = undefined;
        _ = &vfeat;
        const vf = z; // reuse: [T][5]
        for (0..T) |t| {
            const h4 = y[t * 4 * COL ..][0 .. 4 * COL];
            var logit: [NP]f32 = undefined;
            for (0..NP) |h| {
                var s = m.pitch_b;
                for (0..4) |c| s += m.pitch_w[c] * h4[c * COL + M + h];
                logit[h] = s;
            }
            var a: usize = 0;
            for (0..NP) |h| if (logit[h] > logit[a]) {
                a = h;
            };
            var l3: [3]f32 = undefined;
            var mx: f32 = -std.math.inf(f32);
            for (0..3) |q| {
                const j = @as(isize, @intCast(a)) + @as(isize, @intCast(q)) - 1;
                l3[q] = if (j < 0 or j >= NP) -std.math.inf(f32) else logit[@intCast(j)];
                mx = @max(mx, l3[q]);
            }
            var se: f64 = 0;
            var acc: f64 = 0;
            for (0..3) |q| {
                const e = @exp(@as(f64, l3[q] - mx));
                se += e;
                const j = std.math.clamp(@as(isize, @intCast(a)) + @as(isize, @intCast(q)) - 1, 0, NP - 1);
                acc += e * m.logf[@intCast(j)];
            }
            pitch[t] = @floatCast(@exp(acc / se));
            // voicing branch: conv 4→4 (5,1) pad 2 on the 95 rows, max over rows
            for (0..4) |o| {
                var best: f32 = -std.math.inf(f32);
                for (0..NP) |h| {
                    var s = m.vc5.b[o];
                    for (0..4) |c| for (0..5) |p| {
                        const hh = @as(isize, @intCast(h)) + @as(isize, @intCast(p)) - 2;
                        if (hh < 0 or hh >= NP) continue;
                        s += m.vc5.w[(o * 4 + c) * 5 + p] * h4[c * COL + M + @as(usize, @intCast(hh))];
                    };
                    best = @max(best, s);
                }
                vf[t * 5 + o] = best;
            }
            var mean: f64 = 0;
            for (feat[t * 3 * NB ..][0 .. 3 * NB]) |v| mean += v;
            vf[t * 5 + 4] = @floatCast(mean / (3 * NB));
        }
        for (0..T) |t| {
            var s = m.vout_b;
            for (0..16) |o| {
                var h = m.vc1.b[o];
                for (0..5) |c| for (0..3) |q| {
                    const tt = @as(isize, @intCast(t)) + @as(isize, @intCast(q)) - 1;
                    if (tt < 0 or tt >= T) continue;
                    h += m.vc1.w[(o * 5 + c) * 3 + q] * vf[@as(usize, @intCast(tt)) * 5 + c];
                };
                s += m.vout_w[o] * @max(h, 0);
            }
            conf[t] = 1 / (1 + @exp(-s));
        }
    }
};

/// Whole-signal run (full look-ahead), plus the package's silence gate (hop peak < 1e-3 → 0).
pub fn detect(gpa: std.mem.Allocator, m: *const Model, x16: []const f32) !Out {
    return detectOpt(gpa, m, x16, true);
}
pub fn detectOpt(gpa: std.mem.Allocator, m: *const Model, x16: []const f32, do_gate: bool) !Out {
    const feat = try features(gpa, m, x16);
    defer gpa.free(feat);
    const T = feat.len / (3 * NB);
    var net = try Net.init(gpa, T);
    const o: Out = .{ .pitch = try gpa.alloc(f32, T), .conf = try gpa.alloc(f32, T) };
    net.run(m, feat, T, o.pitch, o.conf);
    if (do_gate) gate(x16, o.conf);
    return o;
}

fn gate(x16: []const f32, conf: []f32) void {
    for (conf, 0..) |*c, t| {
        var pk: f32 = 0;
        const a = t * HOP;
        const b = @min(x16.len, a + HOP);
        if (a < b) for (x16[a..b]) |v| {
            pk = @max(pk, @abs(v));
        };
        if (pk < 1e-3) c.* = 0;
    }
}

/// Truncated look-ahead: frame t sees input frames up to t + k only (later ones = copy of t+k).
pub fn detectLookahead(gpa: std.mem.Allocator, m: *const Model, x16: []const f32, k: usize) !Out {
    const feat = try features(gpa, m, x16);
    defer gpa.free(feat);
    const T = feat.len / (3 * NB);
    const L = 8; // left context ≥ 7
    const R = 7;
    const W = L + 1 + R;
    var net = try Net.init(gpa, W);
    const win = try gpa.alloc(f32, W * 3 * NB);
    var p: [W]f32 = undefined;
    var c: [W]f32 = undefined;
    const o: Out = .{ .pitch = try gpa.alloc(f32, T), .conf = try gpa.alloc(f32, T) };
    for (0..T) |t| {
        for (0..W) |i| {
            var src = @as(isize, @intCast(t)) + @as(isize, @intCast(i)) - L;
            src = @min(src, @as(isize, @intCast(t + k)));
            src = @min(src, @as(isize, @intCast(T - 1)));
            const d = win[i * 3 * NB ..][0 .. 3 * NB];
            if (src < 0) @memset(d, @log(@as(f32, 1e-8))) else @memcpy(d, feat[@as(usize, @intCast(src)) * 3 * NB ..][0 .. 3 * NB]);
        }
        net.run(m, win, W, &p, &c);
        o.pitch[t] = p[L];
        o.conf[t] = c[L];
    }
    gate(x16, o.conf);
    return o;
}

/// 48 kHz → 16 kHz: windowed-sinc low-pass (cut 7.2 kHz, 97 taps, Blackman) and keep every 3rd.
/// Group delay 48 samples at 48 kHz (1 ms).
pub fn decimate3(gpa: std.mem.Allocator, x: []const f32) ![]f32 {
    const N = 97;
    var h: [N]f64 = undefined;
    var s: f64 = 0;
    const fc = 7200.0 / 48000.0;
    for (0..N) |i| {
        const n = @as(f64, @floatFromInt(i)) - (N - 1) / 2.0;
        const sinc = if (n == 0) 2 * fc else @sin(2 * std.math.pi * fc * n) / (std.math.pi * n);
        const w = 0.42 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / (N - 1)) + 0.08 * @cos(4 * std.math.pi * @as(f64, @floatFromInt(i)) / (N - 1));
        h[i] = sinc * w;
        s += h[i];
    }
    for (&h) |*v| v.* /= s;
    const n_out = x.len / 3;
    const y = try gpa.alloc(f32, n_out);
    for (0..n_out) |j| {
        // output j is aligned with input 3j (delay compensated: centre tap at 3j)
        var acc: f64 = 0;
        for (0..N) |i| {
            const idx = @as(isize, @intCast(3 * j)) + @as(isize, @intCast(i)) - (N - 1) / 2;
            if (idx >= 0 and idx < x.len) acc += h[i] * x[@intCast(idx)];
        }
        y[j] = @floatCast(acc);
    }
    return y;
}
