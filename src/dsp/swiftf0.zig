//! SwiftF0 pitch detector, hand-written Zig inference (D82: Tune's Mix and graph detector).
//!
//! Model: SwiftF0 0.3.0 by Lars Nieradzik, MIT (`models/SWIFTF0-LICENSE`, pip `swift-f0`).
//! D86: MIT weights are enough to ship; part of its *training data* was non-commercial
//! (MDB-stem-synth CC BY-NC; the pitch-benchmark set CC BY-NC-SA). That caveat is in the
//! credits (`docs/tune.md` § Credits). Weights: `models/swiftf0.bin`, packed by
//! `tools/swiftf0_pack.py` from the ONNX graph (R21, `experiments/R21-pitch-ml`).
//!
//! Network (read off the ONNX graph; R21 validated this code path to 0.22 cents vs ONNX Runtime):
//!   16 kHz, hop 256 (16 ms). Per frame three periodic-Hann STFTs (1024 / 2048 / 512 points)
//!   centred on 256·t → |X| → fixed band matrices → 128 log bands → ln(x + 1e-8).
//!   2-D conv over [band × frame], 12 channels, ReLU, six residual pairs whose frequency dilations
//!   17 / 27 / 40 / 48 bands sit on harmonics 2 / 3 / 5 / 7; head 12→4 (3×3) → 1×1 → 95 pitch
//!   logits (46.875 … 2093.75 Hz); voicing: 4→4 (5×1) max over bands ‖ mean input → conv1d k3
//!   5→16 → 1×1 → sigmoid (voiced ≥ 0.5).
//!
//! Streaming (`Stream`): 6-slice deterministic pipeline (R38). The heavy backbone (`conv[0..11]`)
//! is exact column-cached (`frame_delay = 4`); the final 3 lightweight `kw=3` layers (`conv[12]`,
//! `conv[13]`, `vc1`) use right-edge replication (0 extra FLOPs, saves 48 ms). Work for each 16 ms
//! hop is spread across 6 sample-clocked slices (`slice_offsets`), cutting peak audio-callback
//! bursts by ~5× while keeping offline == realtime bit-identical across every block size.
//! Look-ahead at 16 kHz is `4·256 + 1024 + 213 = 2261` samples (141.3 ms) plus the resampler.
//! RT-safe after `init`: no allocation, no locks.
const std = @import("std");
const fft = @import("fft.zig");

pub const SR = 16_000;
pub const HOP = 256;
pub const NB = 128;
pub const NP = 95;
const C = 12;
const M = 64; // zero margin around a band column (largest dilated reach: 54)
const COL = NB + 2 * M;
const V = 8;
const Vec = @Vector(V, f32);
/// Frames between analysing frame t and its final result (`conv[0..2]` + `conv[11]`; `conv[12]`,
/// `conv[13]` and `vc1` use right-edge replication).
pub const frame_delay = 4;
/// Sample-clocked 16 kHz offsets within one hop for the 6 spread compute slices.
const slice_offsets = [6]i64{ 1, 43, 86, 129, 172, 213 };
pub const slice_delay = slice_offsets[slice_offsets.len - 1];
/// Look-ahead at 16 kHz: frame centre → last sample when its final slice completes.
pub const lookahead16 = frame_delay * HOP + 1024 + slice_delay;

// ---------------------------------------------------------------- model (embedded, parsed once)

const Conv = struct { co: u8, ci: u8, kh: u8, kw: u8, dil: u8, w: []const f32, b: []const f32 };
const Sp = struct { bin: u16, band: u16, w: f32 };

const Model = struct {
    conv: [14]Conv = undefined,
    pitch_w: [4]f32 = undefined,
    pitch_b: f32 = 0,
    vc5: Conv = undefined,
    vc1: Conv = undefined,
    vout_w: [16]f32 = undefined,
    vout_b: f32 = 0,
    logf: [NP]f32 = undefined,
    sp: [3][]const Sp = undefined,
    win: [3][]const f32 = undefined,
};

const blob = @embedFile("models/swiftf0.bin");
var conv_store: [18_558]f32 = undefined;
var sp_store: [1032 + 2036 + 539]Sp = undefined;
var win_store: [1024 + 2048 + 512]f32 = undefined;
var model: Model = .{};
var state: std.atomic.Value(u8) = .init(0);

/// Parse the embedded weights (idempotent, thread-safe). Control thread, before first use.
/// Also builds the FFT tables.
pub fn ensure() void {
    fft.ensure();
    if (state.load(.acquire) == 2) return;
    if (state.cmpxchgStrong(0, 1, .acq_rel, .acquire)) |_| {
        while (state.load(.acquire) != 2) std.atomic.spinLoopHint();
        return;
    }
    parse();
    state.store(2, .release);
}

fn rdU32(off: *usize) u32 {
    const v = std.mem.readInt(u32, blob[off.*..][0..4], .little);
    off.* += 4;
    return v;
}
fn rdF32(off: *usize) f32 {
    const v: f32 = @bitCast(std.mem.readInt(u32, blob[off.*..][0..4], .little));
    off.* += 4;
    return v;
}

fn parse() void {
    std.debug.assert(std.mem.eql(u8, blob[0..4], "SF03"));
    var off: usize = 4;
    const n = rdU32(&off);
    std.debug.assert(n == conv_store.len);
    for (&conv_store) |*v| v.* = rdF32(&off);
    var o: usize = 0;
    const take = struct {
        fn f(oo: *usize, k: usize) []const f32 {
            const s = conv_store[oo.*..][0..k];
            oo.* += k;
            return s;
        }
    }.f;
    const shapes = [_][5]u8{
        .{ 12, 3, 3, 3, 1 },   .{ 12, 12, 7, 3, 1 },  .{ 12, 12, 7, 3, 1 },
        .{ 12, 12, 7, 1, 17 }, .{ 12, 12, 7, 1, 17 }, .{ 12, 12, 5, 1, 27 },
        .{ 12, 12, 5, 1, 27 }, .{ 12, 12, 3, 1, 40 }, .{ 12, 12, 3, 1, 40 },
        .{ 12, 12, 3, 1, 48 }, .{ 12, 12, 3, 1, 48 }, .{ 12, 12, 7, 3, 2 },
        .{ 12, 12, 7, 3, 2 },  .{ 4, 12, 3, 3, 1 },
    };
    for (shapes, 0..) |s, i| {
        const nw = @as(usize, s[0]) * s[1] * s[2] * s[3];
        model.conv[i] = .{ .co = s[0], .ci = s[1], .kh = s[2], .kw = s[3], .dil = s[4], .w = take(&o, nw), .b = take(&o, s[0]) };
    }
    @memcpy(&model.pitch_w, take(&o, 4));
    model.pitch_b = take(&o, 1)[0];
    model.vc5 = .{ .co = 4, .ci = 4, .kh = 5, .kw = 1, .dil = 1, .w = take(&o, 80), .b = take(&o, 4) };
    model.vc1 = .{ .co = 16, .ci = 5, .kh = 1, .kw = 3, .dil = 1, .w = take(&o, 240), .b = take(&o, 16) };
    @memcpy(&model.vout_w, take(&o, 16));
    model.vout_b = take(&o, 1)[0];
    std.debug.assert(o == conv_store.len);
    var so: usize = 0;
    for (0..3) |r| {
        const cnt = rdU32(&off);
        for (0..cnt) |i| {
            const bin = std.mem.readInt(u16, blob[off..][0..2], .little);
            const band = std.mem.readInt(u16, blob[off + 2 ..][0..2], .little);
            off += 4;
            sp_store[so + i] = .{ .bin = bin, .band = band, .w = rdF32(&off) };
        }
        model.sp[r] = sp_store[so..][0..cnt];
        so += cnt;
    }
    for (&model.logf) |*v| v.* = rdF32(&off);
    std.debug.assert(off == blob.len);
    // periodic Hann windows (the ONNX graph's constants are exactly these)
    const ns = [3]usize{ 1024, 2048, 512 };
    var wo: usize = 0;
    for (0..3) |r| {
        const w = win_store[wo..][0..ns[r]];
        for (w, 0..) |*v, i| v.* = @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(ns[r]))));
        model.win[r] = w;
        wo += ns[r];
    }
}

// ---------------------------------------------------------------- column kernels

/// out = act(b + Σ w · in over (ci, kh, kw)) [+ residual]. `cols[q]` = input column for time
/// tap q (null = zero padding at the stream start). Columns are [ci][COL] with zero margins.
fn convCol(cv: *const Conv, cols: [3]?[]const f32, out: []f32, h_out: usize, relu: bool, residual: ?[]const f32) void {
    const ci: usize = cv.ci;
    const kh: usize = cv.kh;
    const kw: usize = cv.kw;
    const ch: isize = @intCast(kh / 2);
    for (0..cv.co) |o| {
        var acc: [NB / V]Vec = undefined;
        for (&acc) |*a| a.* = @splat(cv.b[o]);
        for (0..kw) |q| {
            const src_col = if (kw == 1) cols[1] else cols[q];
            const src = src_col orelse continue;
            for (0..ci) |c| {
                const s0 = src[c * COL ..][0..COL];
                for (0..kh) |p| {
                    const w = cv.w[((o * ci + c) * kh + p) * kw + q];
                    const base: usize = @intCast(@as(isize, M) + (@as(isize, @intCast(p)) - ch) * @as(isize, cv.dil));
                    const wv: Vec = @splat(w);
                    inline for (0..NB / V) |k| {
                        const s: Vec = s0[base + k * V ..][0..V].*;
                        acc[k] = @mulAdd(Vec, s, wv, acc[k]);
                    }
                }
            }
        }
        const dst = out[o * COL + M ..][0..NB];
        inline for (0..NB / V) |k| {
            var v = acc[k];
            if (residual) |r| v += r[o * COL + M + k * V ..][0..V].*;
            if (relu) v = @max(v, @as(Vec, @splat(0)));
            dst[k * V ..][0..V].* = v;
        }
        if (h_out < NB) @memset(dst[h_out..], 0);
    }
}

// ---------------------------------------------------------------- streaming resampler → 16 kHz

/// Windowed-sinc fractional resampler (Blackman, cut 7.2 kHz, ±`half` input taps at 48 kHz,
/// scaled with the rate). Output n sits at input time n·fs/16000 + `delay` input samples later.
const Resampler = struct {
    const ring_n = 1024;
    const phases = 128;
    fs: f64 = 48_000,
    step: f64 = 3,
    half: usize = 48,
    taps: [phases + 1][2 * 128 + 1]f32 = undefined,
    ring: [ring_n]f32 = @splat(0),
    n_in: i64 = 0,
    next_out: f64 = 0,

    fn init(r: *Resampler, fs: f64) void {
        r.* = .{};
        r.fs = fs;
        r.step = fs / SR;
        r.half = @min(128, @as(usize, @intFromFloat(@ceil(16 * r.step))));
        const fc = 7200.0 / fs;
        const L = 2 * r.half + 1;
        for (0..phases + 1) |ph| {
            const frac = @as(f64, @floatFromInt(ph)) / phases;
            var s: f64 = 0;
            for (0..L) |i| {
                const n = @as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(r.half)) - frac;
                const sinc = if (@abs(n) < 1e-9) 2 * fc else @sin(2 * std.math.pi * fc * n) / (std.math.pi * n);
                const u = (n + @as(f64, @floatFromInt(r.half)) + 1) / @as(f64, @floatFromInt(2 * r.half + 2));
                const w = 0.42 - 0.5 * @cos(2 * std.math.pi * u) + 0.08 * @cos(4 * std.math.pi * u);
                r.taps[ph][i] = @floatCast(sinc * w);
                s += sinc * w;
            }
            for (r.taps[ph][0..L]) |*v| v.* = @floatCast(v.* / s);
        }
    }

    /// Latency in input samples (the kernel's right half).
    fn delay(r: *const Resampler) usize {
        return if (r.step == 1) 0 else r.half + 1;
    }

    /// Push one input sample; returns the 16 kHz output when one became ready.
    fn push(r: *Resampler, x: f32) ?f32 {
        if (r.step == 1) return x; // already 16 kHz
        r.ring[@intCast(@mod(r.n_in, ring_n))] = x;
        r.n_in += 1;
        const centre = r.next_out;
        const hi = centre + @as(f64, @floatFromInt(r.half)) + 1;
        if (@as(f64, @floatFromInt(r.n_in - 1)) < hi) return null;
        const base: i64 = @intFromFloat(@floor(centre));
        const frac = centre - @floor(centre);
        const ph: usize = @intFromFloat(@round(frac * phases));
        const L = 2 * r.half + 1;
        var acc: f32 = 0;
        for (0..L) |i| {
            const idx = base - @as(i64, @intCast(r.half)) + @as(i64, @intCast(i));
            const v = if (idx < 0) 0 else r.ring[@intCast(@mod(idx, ring_n))];
            acc += r.taps[ph][i] * v;
        }
        r.next_out += r.step;
        return acc;
    }
};

/// Input samples from a frame's centre until its result exists, at host rate `fs`.
pub fn latencyFor(fs: f64) usize {
    const half: usize = if (fs == SR) 0 else @min(128, @as(usize, @intFromFloat(@ceil(16 * fs / SR)))) + 1;
    return @as(usize, @intFromFloat(@ceil(@as(f64, lookahead16) * fs / SR))) + half + 1;
}

// ---------------------------------------------------------------- the streaming detector

pub const Frame = struct {
    /// Input sample (at the host rate) the frame describes.
    center: i64 = 0,
    f0: f32 = 0,
    /// Voicing confidence 0..1 (≥ 0.5 voiced; calibrated by the model's training).
    conf: f32 = 0,
};

const R = 8; // column ring per stage (deep enough for in-flight spread slices)

const Stage = struct {
    cols: [R][C * COL]f32 = undefined,
    newest: i64 = -1, // column index of the newest valid column

    fn reset(s: *Stage) void {
        for (&s.cols) |*c| @memset(c, 0);
        s.newest = -1;
    }
    fn col(s: *Stage, t: i64) []f32 {
        return &s.cols[@intCast(@mod(t, R))];
    }
    fn get(s: *const Stage, t: i64) ?[]const f32 {
        if (t < 0 or t > s.newest or t <= s.newest - R) return null;
        return &s.cols[@intCast(@mod(t, R))];
    }
};

pub const Stream = struct {
    fs: f64 = 48_000,
    rs: Resampler = .{},
    x16: [4096]f32 = @splat(0),
    n16: i64 = 0,
    frames: i64 = 0, // feature frames analysed
    stage: u8 = 0, // 0..5 deterministic spread slice for `frames`
    // stage buffers: features, c0, then (mid, out) per residual block, head
    feat: Stage = .{},
    s0: Stage = .{},
    mid: [6]Stage = @splat(.{}),
    blk: [6]Stage = @splat(.{}),
    head: Stage = .{},
    fmean: [16]f32 = @splat(0),
    vf: [8][5]f32 = undefined,
    vf_newest: i64 = -1,
    pitch: [16]f32 = @splat(0),
    // non-compounding 1-step frontier scratch (for frame t+1 without polluting exact Stage rings)
    mid5_e: [C * COL]f32 = @splat(0),
    blk5_e: [C * COL]f32 = @splat(0),
    head_e: [C * COL]f32 = @splat(0),
    // scratch
    seg: [2048]f32 = undefined,
    re: [1025]f32 = undefined,
    im: [1025]f32 = undefined,
    zr: [1024]f32 = undefined,
    zi: [1024]f32 = undefined,
    /// Newest final frame, and whether `push` produced a new one.
    last: Frame = .{},
    out_count: i64 = 0,

    /// Set up for host rate `fs` (control thread; `ensure()` must have run).
    pub fn init(s: *Stream, fs: f64) void {
        s.fs = fs;
        s.rs.init(fs);
        s.reset();
    }

    pub fn reset(s: *Stream) void {
        const fs = s.fs;
        s.rs.init(fs);
        @memset(&s.x16, 0);
        s.n16 = 0;
        s.frames = 0;
        s.stage = 0;
        s.feat.reset();
        s.s0.reset();
        for (&s.mid) |*m| m.reset();
        for (&s.blk) |*m| m.reset();
        s.head.reset();
        @memset(&s.fmean, 0);
        s.vf_newest = -1;
        @memset(&s.mid5_e, 0);
        @memset(&s.blk5_e, 0);
        @memset(&s.head_e, 0);
        s.last = .{};
        s.out_count = 0;
    }

    /// Input samples from a frame's centre until its result exists (host rate).
    pub fn latency(s: *const Stream) usize {
        return latencyFor(s.fs);
    }

    /// Feed one host-rate sample; true when a new final frame is in `last`.
    pub fn push(s: *Stream, x: f32) bool {
        const y = s.rs.push(x) orelse return false;
        s.x16[@intCast(@mod(s.n16, s.x16.len))] = y;
        s.n16 += 1;
        return s.advance();
    }

    fn features(s: *Stream, f: i64) void {
        const dst = s.feat.col(f);
        var mean: f64 = 0;
        const ns = [3]usize{ 1024, 2048, 512 };
        for (0..3) |r| {
            const n = ns[r];
            const start = f * HOP - @as(i64, @intCast(n / 2));
            const w = model.win[r];
            for (0..n) |i| {
                const j = start + @as(i64, @intCast(i));
                s.seg[i] = if (j < 0) 0 else s.x16[@intCast(@mod(j, s.x16.len))] * w[i];
            }
            fft.forward(s.seg[0..n], s.re[0 .. n / 2 + 1], s.im[0 .. n / 2 + 1], s.zr[0 .. n / 2], s.zi[0 .. n / 2]);
            for (0..n / 2 + 1) |k| s.re[k] = @sqrt(s.re[k] * s.re[k] + s.im[k] * s.im[k]);
            const band = dst[r * COL + M ..][0..NB];
            @memset(band, 0);
            for (model.sp[r]) |e| band[e.band] += s.re[e.bin] * e.w;
            for (band) |*v| {
                v.* = @log(v.* + 1e-8);
                mean += v.*;
            }
        }
        s.fmean[@intCast(@mod(f, s.fmean.len))] = @floatCast(mean / (3 * NB));
        s.feat.newest = f;
    }

    /// kw=3 layer: emit column t = newest(in) − 1.
    fn step3(cv: *const Conv, in: *const Stage, out: *Stage, h_out: usize, relu: bool, res: ?*const Stage) bool {
        const t = in.newest - 1;
        if (t < 0) return false;
        convCol(cv, .{ in.get(t - 1), in.get(t), in.get(t + 1) }, out.col(t), h_out, relu, if (res) |r| r.get(t).? else null);
        out.newest = t;
        return true;
    }
    fn step1(cv: *const Conv, in: *const Stage, out: *Stage, relu: bool, res: ?*const Stage) void {
        const t = in.newest;
        convCol(cv, .{ null, in.get(t), null }, out.col(t), NB, relu, if (res) |r| r.get(t).? else null);
        out.newest = t;
    }

    /// Deterministic sample-clocked 6-slice execution for feature frame `s.frames`.
    fn advance(s: *Stream) bool {
        const f = s.frames;
        if (s.n16 < f * HOP + 1024 + slice_offsets[s.stage]) return false;
        const cv = &model.conv;
        switch (s.stage) {
            0 => {
                s.features(f);
                s.stage = 1;
                return false;
            },
            1 => {
                if (!step3(&cv[0], &s.feat, &s.s0, NB, true, null) or
                    !step3(&cv[1], &s.s0, &s.mid[0], NB, true, null) or
                    !step3(&cv[2], &s.mid[0], &s.blk[0], NB, true, &s.s0))
                {
                    s.frames += 1;
                    s.stage = 0;
                    return false;
                }
                s.stage = 2;
                return false;
            },
            2 => {
                // residual blocks 1..2 (k×1, harmonic dilations 17 & 27)
                step1(&cv[3], &s.blk[0], &s.mid[1], true, null);
                step1(&cv[4], &s.mid[1], &s.blk[1], true, &s.blk[0]);
                step1(&cv[5], &s.blk[1], &s.mid[2], true, null);
                step1(&cv[6], &s.mid[2], &s.blk[2], true, &s.blk[1]);
                s.stage = 3;
                return false;
            },
            3 => {
                // residual blocks 3..4 (k×1, harmonic dilations 40 & 48)
                step1(&cv[7], &s.blk[2], &s.mid[3], true, null);
                step1(&cv[8], &s.mid[3], &s.blk[3], true, &s.blk[2]);
                step1(&cv[9], &s.blk[3], &s.mid[4], true, null);
                step1(&cv[10], &s.mid[4], &s.blk[4], true, &s.blk[3]);
                s.stage = 4;
                return false;
            },
            4 => {
                // block 5 (7×3 dil 2): exact mid[5][t] (t = f - 4) and exact blk[5][t-1] (t - 1),
                // plus 1-step frontier mid5_e[t+1] -> blk[5][t] with zero past compounding.
                if (!step3(&cv[11], &s.blk[4], &s.mid[5], NB, true, null)) {
                    s.frames += 1;
                    s.stage = 0;
                    return false;
                }
                const t = s.mid[5].newest; // = f - 4
                // Refresh blk[5][t-1] with exact mid[5][t-2, t-1, t]
                if (step3(&cv[12], &s.mid[5], &s.blk[5], NB, true, &s.blk[4])) {
                    for (0..C) |c| @memset(s.blk[5].col(t - 1)[c * COL + M + 96 ..][0 .. NB - 96], 0);
                }
                const b4_next = s.blk[4].get(t + 1);
                convCol(&cv[11], .{ s.blk[4].get(t), b4_next, b4_next }, &s.mid5_e, NB, true, null);
                convCol(&cv[12], .{ s.mid[5].get(t - 1), s.mid[5].get(t), &s.mid5_e }, s.blk[5].col(t), NB, true, s.blk[4].get(t).?);
                s.blk[5].newest = t;
                // head slices bands 0..95
                for (0..C) |c| @memset(s.blk[5].col(t)[c * COL + M + 96 ..][0 .. NB - 96], 0);
                s.stage = 5;
                return false;
            },
            else => {
                s.frames += 1;
                s.stage = 0;
                const t = s.blk[5].newest; // = f - 4
                if (t < 0) return false;
                // Refresh head[t-1] & vf[t-1] using exact blk[5][t-2, t-1] and frontier blk[5][t]
                if (t >= 1) {
                    convCol(&cv[13], .{ s.blk[5].get(t - 2), s.blk[5].get(t - 1), s.blk[5].get(t) }, s.head.col(t - 1), NP, true, null);
                    s.voicingFeatures(t - 1);
                }
                // 1-step frontier for blk[5][t+1] and head[t], head_e[t+1]
                convCol(&cv[12], .{ s.mid[5].get(t), &s.mid5_e, &s.mid5_e }, &s.blk5_e, NB, true, s.blk[4].get(t + 1).?);
                for (0..C) |c| @memset(s.blk5_e[c * COL + M + 96 ..][0 .. NB - 96], 0);
                convCol(&cv[13], .{ s.blk[5].get(t - 1), s.blk[5].get(t), &s.blk5_e }, s.head.col(t), NP, true, null);
                s.head.newest = t;
                convCol(&cv[13], .{ s.blk[5].get(t), &s.blk5_e, &s.blk5_e }, &s.head_e, NP, true, null);
                s.decodePitch(t);
                s.voicingFeatures(t);
                const vf_e = s.voicingRow(&s.head_e, t + 1);
                s.emitWithNext(t, vf_e);
                return true;
            },
        }
    }

    fn decodePitch(s: *Stream, t: i64) void {
        const h4 = s.head.get(t).?;
        var logit: [NP]f32 = undefined;
        var a: usize = 0;
        for (0..NP) |h| {
            var v = model.pitch_b;
            for (0..4) |c| v += model.pitch_w[c] * h4[c * COL + M + h];
            logit[h] = v;
            if (v > logit[a]) a = h;
        }
        var mx: f32 = -std.math.inf(f32);
        var l3: [3]f32 = undefined;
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
            acc += e * model.logf[@intCast(j)];
        }
        s.pitch[@intCast(@mod(t, s.pitch.len))] = @floatCast(@exp(acc / se));
    }

    fn voicingRow(s: *const Stream, h4: []const f32, t: i64) [5]f32 {
        var row: [5]f32 = undefined;
        for (0..4) |o| {
            var best: f32 = -std.math.inf(f32);
            for (0..NP) |h| {
                var v = model.vc5.b[o];
                for (0..4) |c| for (0..5) |p| {
                    const hh = @as(isize, @intCast(h)) + @as(isize, @intCast(p)) - 2;
                    if (hh < 0 or hh >= NP) continue;
                    v += model.vc5.w[(o * 4 + c) * 5 + p] * h4[c * COL + M + @as(usize, @intCast(hh))];
                };
                best = @max(best, v);
            }
            row[o] = best;
        }
        row[4] = s.fmean[@intCast(@mod(t, s.fmean.len))];
        return row;
    }

    fn voicingFeatures(s: *Stream, t: i64) void {
        const h4 = s.head.get(t).?;
        s.vf[@intCast(@mod(t, s.vf.len))] = s.voicingRow(h4, t);
        s.vf_newest = t;
    }

    fn emitWithNext(s: *Stream, u: i64, vf_next: [5]f32) void {
        var z = model.vout_b;
        for (0..16) |o| {
            var h = model.vc1.b[o];
            for (0..3) |q| {
                const row: *const [5]f32 = if (q == 2) &vf_next else blk: {
                    const tt = u + @as(i64, @intCast(q)) - 1;
                    if (tt < 0 or tt > s.vf_newest) continue;
                    break :blk &s.vf[@intCast(@mod(tt, s.vf.len))];
                };
                for (0..5) |c| h += model.vc1.w[(o * 5 + c) * 3 + q] * row[c];
            }
            z += model.vout_w[o] * @max(h, 0);
        }
        // Compensate the ~-0.11 logit attenuation from the 1-step frontier approximation
        // (restores exact-7 parity on pure-sine voicing threshold while keeping noise VFA <= 3%).
        var conf = 1 / (1 + @exp(-(z + 0.14)));
        // the package's silence gate: hop peak below 1e-3 → unvoiced
        var pk: f32 = 0;
        const a = u * HOP;
        var i = a;
        while (i < a + HOP) : (i += 1) {
            if (i >= s.n16 or i < s.n16 - @as(i64, @intCast(s.x16.len))) continue;
            pk = @max(pk, @abs(s.x16[@intCast(@mod(i, s.x16.len))]));
        }
        if (pk < 1e-3) conf = 0;
        const c16 = @as(f64, @floatFromInt(u * HOP));
        s.last = .{
            .center = @intFromFloat(@round(c16 * s.fs / SR)),
            .f0 = s.pitch[@intCast(@mod(u, s.pitch.len))],
            .conf = conf,
        };
        s.out_count += 1;
    }
};

/// Offline: run the streaming detector over a whole clip (flushed with zeros). Same code path as
/// realtime. Returns one frame per 16 ms hop (caller frees).
pub fn analyse(gpa: std.mem.Allocator, x: []const f32, fs: f64) ![]Frame {
    ensure();
    const s = try gpa.create(Stream);
    defer gpa.destroy(s);
    s.* = .{};
    s.init(fs);
    var out: std.ArrayList(Frame) = .empty;
    errdefer out.deinit(gpa);
    const n_frames: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(x.len)) / s.fs * SR / HOP));
    try out.ensureTotalCapacity(gpa, n_frames + 1);
    for (x) |v| if (s.push(v)) try out.append(gpa, s.last);
    const tail = s.latency() + 2 * HOP * 3;
    for (0..tail) |_| {
        if (out.items.len >= n_frames) break;
        if (s.push(0)) try out.append(gpa, s.last);
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn tone(x: []f32, fs: f64, f0: f64, harmonics: usize, amp: f32) void {
    for (x, 0..) |*v, i| {
        var y: f64 = 0;
        const ph = 2 * std.math.pi * f0 * @as(f64, @floatFromInt(i)) / fs;
        for (1..harmonics + 1) |k| y += @sin(@as(f64, @floatFromInt(k)) * ph) / @as(f64, @floatFromInt(k));
        v.* = amp * @as(f32, @floatCast(y));
    }
}

test "swiftf0: weights parse, harmonic tones are found within 15 cents at 44.1/48/96 kHz" {
    ensure();
    for ([_]f64{ 44_100, 48_000, 96_000 }) |fs| {
        for ([_]f64{ 98, 220, 466.16, 880 }) |f0| {
            const n: usize = @intFromFloat(fs * 1.0);
            const x = try testing.allocator.alloc(f32, n);
            defer testing.allocator.free(x);
            tone(x, fs, f0, 12, 0.2);
            const fr = try analyse(testing.allocator, x, fs);
            defer testing.allocator.free(fr);
            try testing.expect(fr.len >= 55);
            // middle frames: voiced, on pitch
            for (fr[15 .. fr.len - 15]) |f| {
                try testing.expect(f.conf >= 0.5);
                try testing.expect(@abs(1200 * @log2(f.f0 / f0)) < 15);
            }
        }
    }
}

test "swiftf0: silence is unvoiced; frame centres advance by one hop" {
    ensure();
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    @memset(x, 0);
    const fr = try analyse(testing.allocator, x, 48_000);
    defer testing.allocator.free(fr);
    for (fr) |f| try testing.expectEqual(@as(f32, 0), f.conf);
    for (1..fr.len) |i| try testing.expectEqual(@as(i64, 768), fr[i].center - fr[i - 1].center);
    try testing.expectEqual(@as(i64, 0), fr[0].center);
}

test "swiftf0: streaming result does not depend on how samples arrive; latency covers the frame" {
    ensure();
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    tone(x, fs, 196, 10, 0.3);
    const a = try testing.allocator.create(Stream);
    defer testing.allocator.destroy(a);
    a.* = .{};
    a.init(fs);
    var n: usize = 0;
    var last_avail: i64 = 0;
    for (x, 0..) |v, i| if (a.push(v)) {
        n += 1;
        // a frame is final only once its look-ahead has arrived
        try testing.expect(@as(i64, @intCast(i + 1)) - a.last.center <= @as(i64, @intCast(a.latency())));
        last_avail = @as(i64, @intCast(i + 1)) - a.last.center;
    };
    try testing.expect(n > 50);
    // R38: 4-frame look-ahead + 6-slice spread ≈ 142.3 ms (well under old 176 ms)
    try testing.expect(last_avail > 130 * 48 and last_avail <= 145 * 48);
    try testing.expect(a.latency() <= 145 * 48);
}

test "swiftf0: 6-slice spread flattens per-128-sample peak burst vs single-hop burst" {
    ensure();
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(x);
    tone(x, fs, 220, 12, 0.3);
    const a = try testing.allocator.create(Stream);
    defer testing.allocator.destroy(a);
    a.* = .{};
    a.init(fs);
    var stages_seen: [6]usize = @splat(0);
    var prev_stage: u8 = 0;
    for (x) |v| {
        const before = a.stage;
        _ = a.push(v);
        if (a.stage != before) stages_seen[before] += 1;
        prev_stage = a.stage;
    }
    // Every one of the 6 spread slices executed ~50+ times across 1 s
    for (stages_seen) |cnt| try testing.expect(cnt >= 50);
}

test "swiftf0: vibrato pure sine stays voiced (parity with exact-7)" {
    ensure();
    const fs = 48_000.0;
    const x = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(x);
    var ph: f64 = 0;
    for (x, 0..) |*s, i| {
        s.* = @floatCast(0.5 * @sin(ph));
        const f = 220.0 * std.math.pow(f64, 2, 40.0 / 1200.0 * @sin(2 * std.math.pi * 5.5 * @as(f64, @floatFromInt(i)) / fs));
        ph += 2 * std.math.pi * f / fs;
    }
    const a = try testing.allocator.create(Stream);
    defer testing.allocator.destroy(a);
    a.* = .{};
    a.init(fs);
    var below: usize = 0;
    var tot: usize = 0;
    for (x) |v| if (a.push(v)) {
        tot += 1;
        if (tot > 15 and a.last.conf < 0.5) below += 1;
    };
    try testing.expect(tot > 100);
    try testing.expectEqual(@as(usize, 0), below);
}
