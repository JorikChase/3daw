//! R26 A/B harness (docs/research/R26-warp.md, docs/tests/r26-warp/).
//!
//! Opt-in: `TDAW_R26_OUT=<dir> zig build test-dsp -Doptimize=ReleaseFast` writes `results.json`
//! and WAVs (`TDAW_R26_ALLWAV=1` writes every case, not just 0.5× and 2×).
//!
//! Every test signal is synthesized from parameter tracks, so the *ideal* stretch is known: the
//! same synthesis with every track read at source time τ = t / ratio (envelopes, vibrato, vowel
//! changes and drum hit times scale; frequencies and each drum hit's own waveform do not). The
//! stretchers are scored against that reference:
//!
//!  - spectral convergence ‖|Y| − |R|‖ / ‖R‖ on a 2048/512 Hann STFT (lower is better);
//!  - partial-frequency error in cents and partial-level error in dB: every resolvable partial
//!    (no neighbour within 15 Hz, within 40 dB of the strongest) is located by a parabolic peak
//!    on a 16384-point Hann spectrum at three points of the output, against the known frequency;
//!  - f0 error in cents for the voice (frame-wise harmonic peaks against the known f0 track);
//!  - transients (drums, mix): pre-echo (energy in [−30, −3] ms vs [0, 30] ms of the 2nd
//!    difference), 10→90 % rise time, onset timing error vs the reference, and temporal spread
//!    (energy-weighted std. dev. in [−25, +50] ms) minus the reference's.
const std = @import("std");
const core = @import("core");
const stretch = @import("stretch.zig");
const fft = @import("fft.zig");

const sr = 48_000.0;
const dur = 2.5; // source seconds
const ratios = [_]f64{ 0.5, 0.8, 1.25, 2.0 };

pub const Mode = enum { complex, complex_pro, beats, hq };

const Partial = struct { f: f64, a: f64 };

const Sig = struct {
    name: []const u8,
    partials: []const Partial = &.{},
    onsets: []const f64 = &.{}, // source seconds
    voice: bool = false,
};

// ---------------------------------------------------------------- synthesis

fn envAR(tau: f64, a: f64, r: f64) f64 {
    var e: f64 = 1;
    if (tau < a) e = 0.5 - 0.5 * @cos(std.math.pi * tau / a);
    if (tau > dur - r) e *= 0.5 - 0.5 * @cos(std.math.pi * @max(dur - tau, 0) / r);
    return if (tau < 0 or tau > dur) 0 else e;
}

const pad_notes = [_]f64{ 130.81, 164.81, 196.00, 261.63 };
const pad_lfo = [_]f64{ 0.31, 0.43, 0.37, 0.53 };
const pad_h = 16;

fn padAmp(k: usize, f: f64) f64 {
    const kf: f64 = @floatFromInt(k);
    return std.math.pow(f64, kf, -1.3) * @exp(-f / 4000);
}

fn pad(gpa: std.mem.Allocator, ratio: f64) ![]f32 {
    const n: usize = @intFromFloat(@round(dur * sr * ratio));
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const tau = t / ratio;
        var acc: f64 = 0;
        for (pad_notes, pad_lfo, 0..) |f0, lr, ni| {
            const am = 0.75 + 0.25 * @sin(2 * std.math.pi * lr * tau + @as(f64, @floatFromInt(ni)));
            for (1..pad_h + 1) |k| {
                const f = f0 * @as(f64, @floatFromInt(k));
                acc += am * padAmp(k, f) * @sin(2 * std.math.pi * f * t + 0.7 * @as(f64, @floatFromInt(k * 3 + ni)));
            }
        }
        v.* = @floatCast(0.09 * envAR(tau, 0.25, 0.25) * acc);
    }
    return x;
}

fn padPartials(gpa: std.mem.Allocator) ![]Partial {
    var out: std.ArrayList(Partial) = .empty;
    for (pad_notes) |f0| for (1..pad_h + 1) |k| {
        const f = f0 * @as(f64, @floatFromInt(k));
        try out.append(gpa, .{ .f = f, .a = 0.875 * padAmp(k, f) });
    };
    return out.toOwnedSlice(gpa);
}

const tet19_steps = [_]i32{ -19, 0, 6, 11, 16 };
const tet19_root = 146.83;
const tet19_h = 12;

fn tet19(gpa: std.mem.Allocator, ratio: f64) ![]f32 {
    const n: usize = @intFromFloat(@round(dur * sr * ratio));
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const tau = t / ratio;
        var acc: f64 = 0;
        for (tet19_steps, 0..) |st, ni| {
            const f0 = tet19_root * std.math.pow(f64, 2, @as(f64, @floatFromInt(st)) / 19);
            for (1..tet19_h + 1) |k| {
                const f = f0 * @as(f64, @floatFromInt(k));
                acc += @sin(2 * std.math.pi * f * t + 1.3 * @as(f64, @floatFromInt(k + 5 * ni))) / @as(f64, @floatFromInt(k));
            }
        }
        v.* = @floatCast(0.06 * envAR(tau, 0.2, 0.25) * acc);
    }
    return x;
}

fn tet19Partials(gpa: std.mem.Allocator) ![]Partial {
    var out: std.ArrayList(Partial) = .empty;
    for (tet19_steps) |st| {
        const f0 = tet19_root * std.math.pow(f64, 2, @as(f64, @floatFromInt(st)) / 19);
        for (1..tet19_h + 1) |k| try out.append(gpa, .{ .f = f0 * @as(f64, @floatFromInt(k)), .a = 1 / @as(f64, @floatFromInt(k)) });
    }
    return out.toOwnedSlice(gpa);
}

const Hit = enum { kick, snare, hat };
const grid = 0.25; // 8th notes at 120 bpm
const n_hits = 10;

fn hitAt(m: usize) struct { t: f64, kinds: [2]?Hit } {
    const t = 0.05 + grid * @as(f64, @floatFromInt(m));
    return .{ .t = t, .kinds = .{ if (m % 4 == 0) .kick else if (m % 4 == 2) .snare else null, .hat } };
}

fn drumOnsets(gpa: std.mem.Allocator) ![]f64 {
    const o = try gpa.alloc(f64, n_hits);
    for (o, 0..) |*v, m| v.* = hitAt(m).t;
    return o;
}

/// One drum hit's waveform at local time u (seconds since its onset); `noise` is its own
/// deterministic noise (len ≥ 0.4 s).
fn hitSample(kind: Hit, u: f64, noise: []const f32, j: usize) f64 {
    const nz: f64 = noise[j];
    const nz1: f64 = if (j > 0) noise[j - 1] else 0;
    const nz2: f64 = if (j > 1) noise[j - 2] else 0;
    return switch (kind) {
        .kick => 0.8 * @exp(-u / 0.2) * @sin(2 * std.math.pi * (48 * u + 100 * 0.035 * (1 - @exp(-u / 0.035)))) + 0.3 * nz * @exp(-u / 0.002),
        .snare => 0.35 * @exp(-u / 0.06) * @sin(2 * std.math.pi * 185 * u) + 0.5 * (nz - nz1) * @exp(-u / 0.09),
        .hat => 0.25 * (nz - 2 * nz1 + nz2) * @exp(-u / 0.03),
    };
}

fn drums(gpa: std.mem.Allocator, ratio: f64) ![]f32 {
    const n: usize = @intFromFloat(@round(dur * sr * ratio));
    const x = try gpa.alloc(f32, n);
    @memset(x, 0);
    const nl: usize = @intFromFloat(0.6 * sr);
    const noise = try gpa.alloc(f32, nl);
    defer gpa.free(noise);
    for (0..n_hits) |m| {
        const h = hitAt(m);
        for (h.kinds, 0..) |kk, ki| if (kk) |kind| {
            var prng = std.Random.DefaultPrng.init(1000 + m * 7 + ki);
            for (noise) |*q| q.* = prng.random().float(f32) * 2 - 1;
            const start: usize = @intFromFloat(@round(h.t * ratio * sr));
            for (0..nl) |j| {
                if (start + j >= n) break;
                const u = @as(f64, @floatFromInt(j)) / sr;
                x[start + j] += @floatCast(hitSample(kind, u, noise, j));
            }
        };
    }
    // fade the end like the others so the reference and the source both end silent
    for (x, 0..) |*v, i| v.* *= @floatCast(envAR(@as(f64, @floatFromInt(i)) / sr / ratio, 0.0001, 0.05));
    return x;
}

const Vowel = [3]f64;
const vowels = [_]Vowel{ .{ 800, 1150, 2900 }, .{ 270, 2300, 3000 }, .{ 300, 870, 2250 } };
const voice_notes = [_]f64{ 196.0, 220.0, 174.61 };
const voice_h = 48;

fn voiceSeg(tau: f64) struct { i: usize, w: f64 } {
    // three 0.833 s notes; 60 ms glide / 200 ms vowel morph into the next
    const seg: f64 = dur / 3.0;
    const i: usize = @min(2, @as(usize, @intFromFloat(@max(tau, 0) / seg)));
    return .{ .i = i, .w = tau - @as(f64, @floatFromInt(i)) * seg };
}

fn voiceF0(tau: f64) f64 {
    const s = voiceSeg(tau);
    var base = voice_notes[s.i];
    if (s.i > 0 and s.w < 0.06) {
        const a = 0.5 - 0.5 * @cos(std.math.pi * s.w / 0.06);
        base = std.math.exp(std.math.log(f64, std.math.e, voice_notes[s.i - 1]) * (1 - a) + std.math.log(f64, std.math.e, base) * a);
    }
    const depth = 35 * std.math.clamp((tau - 0.3) / 0.3, 0, 1);
    return base * std.math.pow(f64, 2, depth * @sin(2 * std.math.pi * 5.5 * tau) / 1200);
}

fn voiceAmp(tau: f64, f: f64) f64 {
    const s = voiceSeg(tau);
    var v = vowels[s.i];
    if (s.i > 0 and s.w < 0.2) {
        const a = s.w / 0.2;
        for (&v, vowels[s.i - 1]) |*q, p| q.* = p * (1 - a) + q.* * a;
    }
    const bw = [3]f64{ 80, 100, 130 };
    const g = [3]f64{ 1, 0.6, 0.35 };
    var acc: f64 = 0.02;
    for (v, bw, g) |ff, b, gg| acc += gg / (1 + ((f - ff) / b) * ((f - ff) / b));
    return acc / @sqrt(f / 100);
}

fn voice(gpa: std.mem.Allocator, ratio: f64) ![]f32 {
    const n: usize = @intFromFloat(@round(dur * sr * ratio));
    const x = try gpa.alloc(f32, n);
    var ph: [voice_h]f64 = @splat(0);
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const tau = t / ratio;
        const f0 = voiceF0(tau);
        var acc: f64 = 0;
        for (&ph, 1..) |*p, k| {
            const f = f0 * @as(f64, @floatFromInt(k));
            if (f < 8000) acc += voiceAmp(tau, f) * @sin(p.*);
            p.* += 2 * std.math.pi * f / sr;
            if (p.* > 2 * std.math.pi) p.* -= 2 * std.math.pi;
        }
        v.* = @floatCast(0.12 * envAR(tau, 0.05, 0.15) * acc);
    }
    return x;
}

fn mix(gpa: std.mem.Allocator, ratio: f64) ![]f32 {
    const a = try pad(gpa, ratio);
    const b = try drums(gpa, ratio);
    defer gpa.free(b);
    for (a, b) |*p, q| p.* = 0.7 * p.* + q;
    return a;
}

fn gen(name: []const u8, gpa: std.mem.Allocator, ratio: f64) ![]f32 {
    if (std.mem.eql(u8, name, "pad")) return pad(gpa, ratio);
    if (std.mem.eql(u8, name, "tet19")) return tet19(gpa, ratio);
    if (std.mem.eql(u8, name, "drums")) return drums(gpa, ratio);
    if (std.mem.eql(u8, name, "voice")) return voice(gpa, ratio);
    return mix(gpa, ratio);
}

// ---------------------------------------------------------------- stretchers

/// `hq` settings for the A/B; `TDAW_R26_HQ=long_n,split,beta,hi_n` overrides (parameter sweeps).
var hq_cfg: struct { p: stretch.HqParams = .{}, beta: f32 = 1, rise_db: f32 = 6 } = .{};

fn hqFromEnv() void {
    const e = std.mem.span(std.c.getenv("TDAW_R26_HQ") orelse return);
    var it = std.mem.splitScalar(u8, e, ',');
    if (it.next()) |v| hq_cfg.p.long_n = std.fmt.parseInt(u16, v, 10) catch hq_cfg.p.long_n;
    if (it.next()) |v| hq_cfg.p.split = std.fmt.parseFloat(f32, v) catch hq_cfg.p.split;
    if (it.next()) |v| hq_cfg.beta = std.fmt.parseFloat(f32, v) catch hq_cfg.beta;
    if (it.next()) |v| hq_cfg.p.hi_n = std.fmt.parseInt(u16, v, 10) catch hq_cfg.p.hi_n;
    if (it.next()) |v| hq_cfg.p.hpss = std.mem.eql(u8, v, "1");
    if (it.next()) |v| hq_cfg.p.lo_anchor = std.mem.eql(u8, v, "1");
    if (it.next()) |v| hq_cfg.rise_db = std.fmt.parseFloat(f32, v) catch hq_cfg.rise_db;
}

const Run = struct { y: []f32, ns: u64, pre_ns: u64 = 0 };

pub fn runMode(gpa: std.mem.Allocator, mode: Mode, x: []const f32, ratio: f64) !Run {
    stretch.ensure();
    const len: usize = @intFromFloat(@round(@as(f64, @floatFromInt(x.len)) * ratio));
    const y = try gpa.alloc(f32, len);
    const yr = try gpa.alloc(f32, len);
    defer gpa.free(yr);
    const on = try stretch.detectOnsets(gpa, x, x, sr);
    defer gpa.free(on);
    var s: stretch.Source = .{ .ch = .{ x, x }, .mono = true, .onsets = on, .map = .{ .t = &.{ 0, @as(f64, @floatFromInt(x.len)) * ratio }, .s = &.{ 0, @floatFromInt(x.len) } }, .origin = 0 };
    const block = 512;
    var t0 = core.rt.clockNs(8);
    var pre_ns: u64 = 0;
    switch (mode) {
        .complex, .complex_pro => {
            s.pv = .{ .n = 4096, .overlap = if (mode == .complex) 4 else 8, .transients = true };
            const v = try gpa.create(stretch.Pv);
            defer gpa.destroy(v);
            v.init();
            t0 = core.rt.clockNs(8);
            var o: usize = 0;
            while (o < len) : (o += block) {
                const m = @min(block, len - o);
                v.render(&s, 1, @intCast(o), y[o..][0..m], yr[o..][0..m]);
            }
        },
        .beats => {
            s.algo = .beats;
            stretch.renderStateless(&s, 0, y, yr);
        },
        .hq => {
            s.algo = .hq;
            s.hq = hq_cfg.p;
            var hp: ?stretch.Hpss = if (s.hq.hpss) try stretch.hpss(gpa, x, x, true, 2048, 17, 17, hq_cfg.beta) else null;
            defer if (hp) |*q| q.deinit(gpa);
            if (hp) |*q| q.source(&s);
            const lo_on = try stretch.lowOnsets(gpa, x, x, sr, on, s.hq.split, hq_cfg.rise_db);
            defer gpa.free(lo_on);
            s.lo_onsets = lo_on;
            pre_ns = core.rt.clockNs(8) - t0;
            const h = try gpa.create(stretch.Hq);
            defer gpa.destroy(h);
            h.init();
            t0 = core.rt.clockNs(8);
            var o: usize = 0;
            while (o < len) : (o += block) {
                const m = @min(block, len - o);
                h.render(&s, 1, @intCast(o), y[o..][0..m], yr[o..][0..m]);
            }
        },
    }
    return .{ .y = y, .ns = core.rt.clockNs(8) - t0, .pre_ns = pre_ns };
}

// ---------------------------------------------------------------- metrics

const Spec = struct {
    n: usize,
    win: []f32,
    buf: []f32,
    re: []f32,
    im: []f32,
    zr: []f32,
    zi: []f32,

    fn init(gpa: std.mem.Allocator, n: usize) !Spec {
        const s: Spec = .{ .n = n, .win = try gpa.alloc(f32, n), .buf = try gpa.alloc(f32, n), .re = try gpa.alloc(f32, n / 2 + 1), .im = try gpa.alloc(f32, n / 2 + 1), .zr = try gpa.alloc(f32, n / 2), .zi = try gpa.alloc(f32, n / 2) };
        for (s.win, 0..) |*w, i| w.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n))));
        return s;
    }
    fn deinit(s: Spec, gpa: std.mem.Allocator) void {
        gpa.free(s.win);
        gpa.free(s.buf);
        gpa.free(s.re);
        gpa.free(s.im);
        gpa.free(s.zr);
        gpa.free(s.zi);
    }
    /// Magnitudes of the frame centred on `c` into `mag` (n/2+1).
    fn frame(s: Spec, x: []const f32, c: i64, mag: []f32) void {
        for (0..s.n) |i| {
            const idx = c - @as(i64, @intCast(s.n / 2)) + @as(i64, @intCast(i));
            s.buf[i] = if (idx >= 0 and idx < x.len) x[@intCast(idx)] * s.win[i] else 0;
        }
        fft.forward(s.buf, s.re, s.im, s.zr, s.zi);
        for (mag, s.re, s.im) |*m, a, b| m.* = @sqrt(a * a + b * b);
    }
};

fn spectralConvergence(gpa: std.mem.Allocator, y: []const f32, r: []const f32) !f64 {
    const sp = try Spec.init(gpa, 2048);
    defer sp.deinit(gpa);
    const my = try gpa.alloc(f32, 1025);
    defer gpa.free(my);
    const mr = try gpa.alloc(f32, 1025);
    defer gpa.free(mr);
    var num: f64 = 0;
    var den: f64 = 0;
    var c: usize = 2048;
    const len = @min(y.len, r.len);
    while (c + 2048 < len) : (c += 512) {
        sp.frame(y, @intCast(c), my);
        sp.frame(r, @intCast(c), mr);
        for (my, mr) |a, b| {
            num += (a - b) * (a - b);
            den += b * b;
        }
    }
    return @sqrt(num / @max(den, 1e-30));
}

/// Parabolic peak (on dB) of `mag` within ±2 bins of `b0`; null if the maximum sits on the edge.
fn peak(mag: []const f32, b0: f64) ?struct { bin: f64, amp: f64 } {
    const c: usize = @intFromFloat(@round(b0));
    if (c < 3 or c + 3 >= mag.len) return null;
    var best = c - 2;
    for (c - 2..c + 3) |b| if (mag[b] > mag[best]) {
        best = b;
    };
    if (best == c - 2 or best == c + 2) return null;
    const a = 20 * std.math.log10(@as(f64, mag[best - 1]) + 1e-20);
    const b = 20 * std.math.log10(@as(f64, mag[best]) + 1e-20);
    const g = 20 * std.math.log10(@as(f64, mag[best + 1]) + 1e-20);
    const d = 0.5 * (a - g) / (a - 2 * b + g);
    return .{ .bin = @as(f64, @floatFromInt(best)) + d, .amp = std.math.pow(f64, 10, (b - 0.25 * (a - g) * d) / 20) };
}

const PartialStats = struct { cents_mean: f64 = 0, cents_max: f64 = 0, level_db: f64 = 0, missed: usize = 0, count: usize = 0 };

fn partialStats(gpa: std.mem.Allocator, y: []const f32, r: []const f32, ps: []const Partial) !PartialStats {
    const n = 16384;
    const sp = try Spec.init(gpa, n);
    defer sp.deinit(gpa);
    const my = try gpa.alloc(f32, n / 2 + 1);
    defer gpa.free(my);
    const mr = try gpa.alloc(f32, n / 2 + 1);
    defer gpa.free(mr);
    var amax: f64 = 0;
    for (ps) |p| amax = @max(amax, p.a);
    var st: PartialStats = .{};
    var wsum: f64 = 0;
    for ([_]f64{ 0.35, 0.5, 0.65 }) |pos| {
        const c: i64 = @intFromFloat(pos * @as(f64, @floatFromInt(y.len)));
        sp.frame(y, c, my);
        sp.frame(r, c, mr);
        for (ps, 0..) |p, i| {
            if (p.a < 0.01 * amax or p.f > 20_000) continue;
            var near = false;
            for (ps, 0..) |q, j| if (j != i and @abs(q.f - p.f) < 15) {
                near = true;
            };
            if (near) continue;
            const b0 = p.f * n / sr;
            const pr = peak(mr, b0) orelse continue; // not measurable even in the reference
            st.count += 1;
            const py = peak(my, b0) orelse {
                st.missed += 1;
                continue;
            };
            const cents = @abs(1200 * std.math.log2(py.bin / b0));
            st.cents_mean += p.a * cents;
            st.level_db += p.a * @abs(20 * std.math.log10(py.amp / pr.amp));
            wsum += p.a;
            st.cents_max = @max(st.cents_max, cents);
        }
    }
    if (wsum > 0) {
        st.cents_mean /= wsum;
        st.level_db /= wsum;
    }
    return st;
}

/// Mean |cents| of the voice's f0 (harmonics 1–3) against the known track, over 4096-point
/// frames with hop 1024 away from the ends.
fn f0Error(gpa: std.mem.Allocator, y: []const f32, ratio: f64) !f64 {
    const n = 4096;
    const sp = try Spec.init(gpa, n);
    defer sp.deinit(gpa);
    const m = try gpa.alloc(f32, n / 2 + 1);
    defer gpa.free(m);
    var acc: f64 = 0;
    var cnt: f64 = 0;
    var c: usize = @intFromFloat(0.2 * sr * ratio);
    const end: usize = y.len - @as(usize, @intFromFloat(0.2 * sr * ratio));
    while (c < end) : (c += 1024) {
        // truth: mean f0 over the window
        var ft: f64 = 0;
        var j: usize = 0;
        while (j < n) : (j += 64) ft += voiceF0((@as(f64, @floatFromInt(c + j)) - n / 2) / sr / ratio);
        ft /= n / 64;
        sp.frame(y, @intCast(c), m);
        var num: f64 = 0;
        var den: f64 = 0;
        for (1..4) |k| {
            const b0 = ft * @as(f64, @floatFromInt(k)) * n / sr;
            // widest search that still excludes the neighbours: ±6 % of the harmonic
            const lo: usize = @intFromFloat(@floor(b0 * 0.94));
            const hi: usize = @intFromFloat(@ceil(b0 * 1.06));
            var best = lo;
            for (lo..hi + 1) |b| if (m[b] > m[best]) {
                best = b;
            };
            if (best == lo or best == hi) continue;
            const pk = peak(m, @floatFromInt(best)) orelse continue;
            num += pk.amp * pk.bin / @as(f64, @floatFromInt(k));
            den += pk.amp;
        }
        if (den == 0) continue;
        const fe = num / den * sr / n;
        acc += @abs(1200 * std.math.log2(fe / ft));
        cnt += 1;
    }
    return if (cnt > 0) acc / cnt else 0;
}

const Trans = struct { pre_db: f64, pre_lf_db: f64, rise_ms: f64, t10: f64, spread_ms: f64 };

fn transient(y: []const f32, o: usize) Trans {
    const ms = sr / 1000;
    const w = @as(usize, @intFromFloat(30 * ms));
    var pre: f64 = 0;
    var post: f64 = 0;
    const hp = struct {
        fn at(x: []const f32, i: usize) f64 {
            if (i < 2 or i >= x.len) return 0;
            return @as(f64, x[i]) - 2 * @as(f64, x[i - 1]) + x[i - 2];
        }
    }.at;
    for (o - w..o - @as(usize, @intFromFloat(3 * ms))) |i| pre += hp(y, i) * hp(y, i);
    for (o..o + w) |i| post += hp(y, i) * hp(y, i);
    // the same on the plain signal (dominated by the kick's low body)
    var pre_lf: f64 = 0;
    var post_lf: f64 = 0;
    for (o - w..o - @as(usize, @intFromFloat(3 * ms))) |i| pre_lf += @as(f64, y[i]) * y[i];
    for (o..o + w) |i| post_lf += @as(f64, y[i]) * y[i];
    // envelope: running max of |hp| over 24 samples
    const a = o - @as(usize, @intFromFloat(20 * ms));
    const b = o + @as(usize, @intFromFloat(20 * ms));
    var pk: f64 = 0;
    for (a..b) |i| pk = @max(pk, @abs(hp(y, i)));
    var t10: f64 = 0;
    var t90: f64 = 0;
    var i = a;
    while (i < b) : (i += 1) {
        var e: f64 = 0;
        for (i..i + 24) |q| e = @max(e, @abs(hp(y, q)));
        if (t10 == 0 and e >= 0.1 * pk) t10 = @floatFromInt(i);
        if (t10 != 0 and e >= 0.9 * pk) {
            t90 = @floatFromInt(i);
            break;
        }
    }
    var e0: f64 = 0;
    var e1: f64 = 0;
    var e2: f64 = 0;
    for (o - @as(usize, @intFromFloat(25 * ms))..o + @as(usize, @intFromFloat(50 * ms))) |q| {
        const e = hp(y, q) * hp(y, q);
        const tq: f64 = @floatFromInt(q);
        e0 += e;
        e1 += e * tq;
        e2 += e * tq * tq;
    }
    const mean = e1 / @max(e0, 1e-30);
    const varr = @max(e2 / @max(e0, 1e-30) - mean * mean, 0);
    return .{ .pre_db = 10 * std.math.log10(pre / @max(post, 1e-30) + 1e-12), .pre_lf_db = 10 * std.math.log10(pre_lf / @max(post_lf, 1e-30) + 1e-12), .rise_ms = (t90 - t10) / ms, .t10 = t10, .spread_ms = @sqrt(varr) / ms };
}

const TransStats = struct { pre_db: f64 = 0, pre_ref_db: f64 = 0, pre_lf_db: f64 = 0, pre_lf_ref_db: f64 = 0, rise_ms: f64 = 0, rise_ref_ms: f64 = 0, timing_ms: f64 = 0, spread_excess_ms: f64 = 0 };

fn transStats(y: []const f32, r: []const f32, onsets: []const f64, ratio: f64) TransStats {
    var st: TransStats = .{};
    var n: f64 = 0;
    for (onsets[1..]) |ot| { // skip the first hit (clip start)
        const o: usize = @intFromFloat(@round(ot * ratio * sr));
        if (o + 3000 > y.len) continue;
        const a = transient(y, o);
        const b = transient(r, o);
        st.pre_db += a.pre_db;
        st.pre_ref_db += b.pre_db;
        st.pre_lf_db += a.pre_lf_db;
        st.pre_lf_ref_db += b.pre_lf_db;
        st.rise_ms += a.rise_ms;
        st.rise_ref_ms += b.rise_ms;
        st.timing_ms += @abs(a.t10 - b.t10) / (sr / 1000);
        st.spread_excess_ms += a.spread_ms - b.spread_ms;
        n += 1;
    }
    inline for (std.meta.fields(TransStats)) |f| @field(st, f.name) /= n;
    return st;
}

// ---------------------------------------------------------------- output

fn wav16(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, x: []const f32) !void {
    const data = try gpa.alloc(u8, 44 + 2 * x.len);
    defer gpa.free(data);
    const le = std.mem.writeInt;
    @memcpy(data[0..4], "RIFF");
    le(u32, data[4..8], @intCast(36 + 2 * x.len), .little);
    @memcpy(data[8..16], "WAVEfmt ");
    le(u32, data[16..20], 16, .little);
    le(u16, data[20..22], 1, .little);
    le(u16, data[22..24], 1, .little);
    le(u32, data[24..28], 48_000, .little);
    le(u32, data[28..32], 96_000, .little);
    le(u16, data[32..34], 2, .little);
    le(u16, data[34..36], 16, .little);
    @memcpy(data[36..40], "data");
    le(u32, data[40..44], @intCast(2 * x.len), .little);
    for (x, 0..) |v, i| {
        const q: i16 = @intFromFloat(@round(std.math.clamp(v, -1, 1) * 32767));
        le(i16, data[44 + 2 * i ..][0..2], q, .little);
    }
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
}

const Out = struct {
    buf: []u8,
    len: usize = 0,
    fn print(o: *Out, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.bufPrint(o.buf[o.len..], fmt, args);
        o.len += s.len;
    }
};

test "R26 A/B: current Complex / Complex Pro / Beats vs hq (opt-in: TDAW_R26_OUT=<dir>)" {
    const out_dir = std.mem.span(std.c.getenv("TDAW_R26_OUT") orelse return error.SkipZigTest);
    const all_wav = std.c.getenv("TDAW_R26_ALLWAV") != null;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, out_dir, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "audio");
    stretch.ensure();
    hqFromEnv();
    const only_hq = std.c.getenv("TDAW_R26_ONLY_HQ") != null;

    const pp = try padPartials(gpa);
    defer gpa.free(pp);
    const tp = try tet19Partials(gpa);
    defer gpa.free(tp);
    const don = try drumOnsets(gpa);
    defer gpa.free(don);
    const sigs = [_]Sig{
        .{ .name = "pad", .partials = pp },
        .{ .name = "tet19", .partials = tp },
        .{ .name = "drums", .onsets = don },
        .{ .name = "voice", .voice = true },
        .{ .name = "mix", .partials = pp, .onsets = don },
    };
    var js: Out = .{ .buf = try gpa.alloc(u8, 1 << 20) };
    defer gpa.free(js.buf);
    try js.print("{{\n  \"sample_rate\": 48000,\n  \"source_seconds\": {d},\n  \"cases\": [\n", .{dur});
    var first = true;
    var nb: [128]u8 = undefined;
    for (sigs) |sg| {
        const x = try gen(sg.name, gpa, 1);
        defer gpa.free(x);
        try wav16(gpa, io, dir, try std.fmt.bufPrint(&nb, "audio/{s}-source.wav", .{sg.name}), x);
        for (ratios) |ratio| {
            const ref = try gen(sg.name, gpa, ratio);
            defer gpa.free(ref);
            const wav_this = all_wav or ratio == 0.5 or ratio == 2.0;
            if (wav_this) try wav16(gpa, io, dir, try std.fmt.bufPrint(&nb, "audio/{s}-x{d}-ideal.wav", .{ sg.name, ratio }), ref);
            const ref_ps = if (sg.partials.len > 0) try partialStats(gpa, ref, ref, sg.partials) else PartialStats{};
            const ref_f0 = if (sg.voice) try f0Error(gpa, ref, ratio) else 0;
            for (std.enums.values(Mode)) |mode| {
                if (only_hq and mode != .hq) continue;
                const run = try runMode(gpa, mode, x, ratio);
                defer gpa.free(run.y);
                const sc = try spectralConvergence(gpa, run.y, ref);
                const out_s = @as(f64, @floatFromInt(run.y.len)) / sr;
                const cpu = @as(f64, @floatFromInt(run.ns)) / 1e9 / out_s * 100;
                if (wav_this and (mode == .complex_pro or mode == .hq or (mode == .beats and sg.onsets.len > 0)))
                    try wav16(gpa, io, dir, try std.fmt.bufPrint(&nb, "audio/{s}-x{d}-{s}.wav", .{ sg.name, ratio, @tagName(mode) }), run.y);
                if (!first) try js.print(",\n", .{});
                first = false;
                try js.print("    {{\"signal\": \"{s}\", \"ratio\": {d}, \"mode\": \"{s}\", \"spectral_convergence\": {d:.4}, \"sc_db\": {d:.2}, \"cpu_pct_one_core\": {d:.3}, \"offline_prep_ms\": {d:.1}", .{ sg.name, ratio, @tagName(mode), sc, 20 * std.math.log10(sc), cpu, @as(f64, @floatFromInt(run.pre_ns)) / 1e6 });
                if (sg.partials.len > 0) {
                    const ps = try partialStats(gpa, run.y, ref, sg.partials);
                    try js.print(", \"partials\": {{\"count\": {d}, \"missed\": {d}, \"cents_mean\": {d:.3}, \"cents_max\": {d:.2}, \"level_err_db\": {d:.2}, \"ref_cents_mean\": {d:.3}}}", .{ ps.count, ps.missed, ps.cents_mean, ps.cents_max, ps.level_db, ref_ps.cents_mean });
                }
                if (sg.voice) try js.print(", \"f0_err_cents\": {d:.2}, \"f0_ref_err_cents\": {d:.2}", .{ try f0Error(gpa, run.y, ratio), ref_f0 });
                if (sg.onsets.len > 0) {
                    const ts = transStats(run.y, ref, sg.onsets, ratio);
                    try js.print(", \"transients\": {{\"pre_echo_db\": {d:.1}, \"pre_echo_ref_db\": {d:.1}, \"pre_echo_lf_db\": {d:.1}, \"pre_echo_lf_ref_db\": {d:.1}, \"rise_ms\": {d:.2}, \"rise_ref_ms\": {d:.2}, \"timing_err_ms\": {d:.2}, \"spread_excess_ms\": {d:.2}}}", .{ ts.pre_db, ts.pre_ref_db, ts.pre_lf_db, ts.pre_lf_ref_db, ts.rise_ms, ts.rise_ref_ms, ts.timing_ms, ts.spread_excess_ms });
                }
                try js.print("}}", .{});
                std.debug.print("[r26] {s} x{d} {s}: sc {d:.3} cpu {d:.2}%\n", .{ sg.name, ratio, @tagName(mode), sc, cpu });
            }
        }
    }
    try js.print("\n  ]\n}}\n", .{});
    try dir.writeFile(io, .{ .sub_path = "results.json", .data = js.buf[0..js.len] });
}
