//! M5 saturator (D16): drive → waveshaper → output, 4× oversampled so the shaper's harmonics
//! above the base Nyquist are filtered instead of folding back as aliases.
//!
//! Oversampler: linear-phase FIR, 129 taps at 4× (Kaiser β = 8, cutoff at the base Nyquist,
//! transition ≈ 20–28 kHz at 48 kHz), polyphase both ways. Up and down each delay 16 base samples,
//! so the device reports `latency` = 32 and the dry path for `mix` is delayed to match.
//! Curves: soft (tanh), hard (clip at ±1), tube (asymmetric tanh, DC-blocked), fold (sine folder).
const std = @import("std");
const fastm = @import("fastm.zig");

pub const Curve = enum(u8) { soft, hard, tube, fold };

pub const Params = struct {
    drive_db: f32 = 6,
    curve: Curve = .soft,
    output_db: f32 = 0,
    mix: f32 = 1,
    /// Asymmetric DC bias before the waveshaper (−0.5..+0.5; DC-blocked after).
    bias: f32 = 0,
    /// Automatic output gain compensation as drive increases.
    auto_gain: bool = false,
    /// Tests compare against no oversampling; devices always oversample.
    oversample: bool = true,
};

pub const os = 4;
pub const taps = 129;
const half = (taps - 1) / 2; // 64 at 4×
pub const latency = 2 * half / os; // 32 base samples
const per_phase = (taps + os - 1) / os; // 33
/// decimator history: the filter window for 4n plus the 3 newer 4× samples
const zlen = taps + os - 1;
const smooth_ms: f64 = 5;

fn bessel0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    var k: f64 = 1;
    while (k < 40) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
    }
    return sum;
}

/// h[k], k ∈ 0..taps, unity DC gain at the 4× rate.
pub const fir: [taps]f32 = blk: {
    @setEvalBranchQuota(1_000_000);
    var h: [taps]f64 = undefined;
    const beta = 8.0;
    const fc = 0.5 / @as(f64, os); // base Nyquist, normalised to the 4× rate
    var sum: f64 = 0;
    for (0..taps) |k| {
        const n = @as(f64, @floatFromInt(k)) - half;
        const sinc = if (n == 0) 2 * fc else @sin(2 * std.math.pi * fc * n) / (std.math.pi * n);
        const r = n / half;
        h[k] = sinc * bessel0(beta * @sqrt(@max(0, 1 - r * r))) / bessel0(beta);
        sum += h[k];
    }
    var o: [taps]f32 = undefined;
    for (0..taps) |k| o[k] = @floatCast(h[k] / sum);
    break :blk o;
};

// ---- perf pass (docs/perf/2026-12.md): SIMD oversampler + vector waveshaper

const V8 = @Vector(8, f32);
const V4 = @Vector(4, f32);
/// Polyphase phases padded to a multiple of 8: phase[q][j] = h[q + 4j] (0 past the filter).
const pp = 40;
const phase: [os][pp]f32 = blk: {
    var t: [os][pp]f32 = @splat(@splat(0));
    for (0..os) |q| for (0..per_phase) |j| {
        if (q + os * j < taps) t[q][j] = fir[q + os * j];
    };
    break :blk t;
};
/// Decimator taps aligned with the history window: dec[i] = h[i − 3] (zw[k + 3] · h[k]), padded.
const dlen = 136;
const dec: [dlen]f32 = blk: {
    var t: [dlen]f32 = @splat(0);
    for (0..taps) |k| t[k + os - 1] = fir[k];
    break :blk t;
};

inline fn dot(comptime n: usize, a: *const [n]f32, b: *const [n]f32) f32 {
    var acc: V8 = @splat(0);
    comptime var i = 0;
    inline while (i < n) : (i += 8) acc += @as(V8, a[i..][0..8].*) * @as(V8, b[i..][0..8].*);
    return @reduce(.Add, acc);
}

/// e^x per lane, Cephes expf polynomial on [−ln2/2, ln2/2] + exponent bits (≈ 1 ulp).
inline fn expV(x_in: V4) V4 {
    const x = @min(@max(x_in, @as(V4, @splat(-87.0))), @as(V4, @splat(88.0)));
    const n = @round(x * @as(V4, @splat(1.44269504088896341)));
    var r = x - n * @as(V4, @splat(0.693359375));
    r -= n * @as(V4, @splat(-2.12194440e-4));
    const r2 = r * r;
    var y: V4 = @splat(1.9875691500e-4);
    y = y * r + @as(V4, @splat(1.3981999507e-3));
    y = y * r + @as(V4, @splat(8.3334519073e-3));
    y = y * r + @as(V4, @splat(4.1665795894e-2));
    y = y * r + @as(V4, @splat(1.6666665459e-1));
    y = y * r + @as(V4, @splat(5.0000001201e-1));
    y = y * r2 + r + @as(V4, @splat(1.0));
    const ni: @Vector(4, i32) = @intFromFloat(n);
    const bits: @Vector(4, i32) = (ni + @as(@Vector(4, i32), @splat(127))) << @splat(23);
    return y * @as(V4, @bitCast(bits));
}

/// tanh per lane (Cephes tanhf: odd polynomial below 0.625, 1 − 2/(e^{2|x|} + 1) above; ≈ 2 ulp).
pub inline fn tanhV(x: V4) V4 {
    const a = @abs(x);
    const z = x * x;
    var p: V4 = @splat(-5.70498872745e-3);
    p = p * z + @as(V4, @splat(2.06390887954e-2));
    p = p * z + @as(V4, @splat(-5.37397155531e-2));
    p = p * z + @as(V4, @splat(1.33314422036e-1));
    p = p * z + @as(V4, @splat(-3.33332819422e-1));
    const small = p * z * x + x;
    const e = expV(@min(a, @as(V4, @splat(10.0))) * @as(V4, @splat(2.0)));
    const big_abs = @as(V4, @splat(1.0)) - @as(V4, @splat(2.0)) / (e + @as(V4, @splat(1.0)));
    const big = @select(f32, x < @as(V4, @splat(0.0)), -big_abs, big_abs);
    return @select(f32, a < @as(V4, @splat(0.625)), small, big);
}

/// `shape` on 4 lanes in f32 (the oversampled path).
inline fn shapeV(c: Curve, x: V4) V4 {
    return switch (c) {
        .soft => tanhV(x),
        .hard => @min(@max(x, @as(V4, @splat(-1.0))), @as(V4, @splat(1.0))),
        .tube => tanhV(x + @as(V4, @splat(0.3)) * x * x / (@as(V4, @splat(1.0)) + @abs(x))),
        .fold => @sin(@as(V4, @splat(0.5 * std.math.pi)) * x),
    };
}

pub inline fn shape(c: Curve, x: f64) f64 {
    return switch (c) {
        .soft => std.math.tanh(x),
        .hard => std.math.clamp(x, -1, 1),
        .tube => std.math.tanh(x + 0.3 * x * x / (1 + @abs(x))),
        .fold => @sin(0.5 * std.math.pi * x),
    };
}

/// 1st-order antiderivative F1(x) for discontinuous / high-harmonic curves (.hard, .fold)
/// inside the 4× oversampled loop (pushes alias rejection +20–28 dB higher).
inline fn hardF1(x: f64) f64 {
    const a = @abs(x);
    return if (a <= 1.0) 0.5 * x * x else a - 0.5;
}

inline fn foldF1(x: f64) f64 {
    return -(2.0 / std.math.pi) * @cos(0.5 * std.math.pi * x);
}

inline fn adaaStep(comptime c: Curve, x: f64, prev_x: *f64, prev_f1: *f64) f64 {
    const f1 = switch (c) {
        .hard => hardF1(x),
        .fold => foldF1(x),
        else => unreachable,
    };
    const dx = x - prev_x.*;
    const y = if (@abs(dx) > 1e-4) (f1 - prev_f1.*) / dx else shape(c, 0.5 * (x + prev_x.*));
    prev_x.* = x;
    prev_f1.* = f1;
    return y;
}

/// One channel.
const Chan = struct {
    /// base-rate input history (newest at `ip`), doubled so a window is contiguous, plus
    /// zero padding so an 8-wide read of `pp` never leaves the array
    xin: [per_phase + pp]f32 = @splat(0),
    ip: usize = 0,
    /// 4×-rate shaped history for the decimator, doubled, plus padding for `dlen`
    z: [zlen + dlen]f32 = @splat(0),
    zp: usize = 0,
    dry: [latency + 1]f32 = @splat(0),
    dp: usize = 0,
    adaa_x: f64 = 0,
    adaa_f1: f64 = 0,
    adaa_curve: u8 = 255,
    dc_x: f64 = 0,
    dc_y: f64 = 0,
};

pub const Saturator = struct {
    fs: f64,
    ch: [2]Chan = .{ .{}, .{} },
    drive: f64 = 1,
    out: f64 = 1,
    mx: f64 = 1,
    bias: f64 = 0,
    a_sm: f64,
    a_dc: f64,
    primed: bool = false,

    pub fn init(fs: f64) Saturator {
        return .{ .fs = fs, .a_sm = @exp(-1.0 / (smooth_ms * 0.001 * fs)), .a_dc = @exp(-2 * std.math.pi * 8.0 / fs) };
    }

    fn dbl(db: f64) f64 {
        return fastm.pow(f64, 10, db / 20);
    }

    pub fn process(s: *Saturator, p: *const Params, l: []f32, r: []f32) void {
        const dt = dbl(p.drive_db);
        const auto_comp: f64 = if (p.auto_gain) 1.0 / @sqrt(@max(dt, 1.0)) else 1.0;
        const ot = dbl(p.output_db) * auto_comp;
        const bt = std.math.clamp(@as(f64, p.bias), -0.5, 0.5);
        if (!s.primed) {
            s.drive = dt;
            s.out = ot;
            s.mx = p.mix;
            s.bias = bt;
            s.primed = true;
        }
        for (l, r) |*x, *y| {
            s.drive = s.a_sm * s.drive + (1 - s.a_sm) * dt;
            s.out = s.a_sm * s.out + (1 - s.a_sm) * ot;
            s.mx = s.a_sm * s.mx + (1 - s.a_sm) * p.mix;
            s.bias = s.a_sm * s.bias + (1 - s.a_sm) * bt;
            x.* = s.tick(&s.ch[0], p, x.*);
            y.* = s.tick(&s.ch[1], p, y.*);
        }
    }

    inline fn tick(s: *Saturator, c: *Chan, p: *const Params, x: f32) f32 {
        var wet: f64 = undefined;
        var dry: f64 = x;
        if (p.oversample) {
            // push the input
            c.ip = if (c.ip == 0) per_phase - 1 else c.ip - 1;
            c.xin[c.ip] = x;
            c.xin[c.ip + per_phase] = x;
            const w = c.xin[c.ip..][0..pp]; // w[j] = x[n − j] (j < 33; the rest × 0)
            // 4 shaped samples at 4×: u[4n + q] = 4·Σ_j h[q + 4j]·x[n − j] (8-wide dot products)
            var u: V4 = undefined;
            inline for (0..os) |q| u[q] = dot(pp, &phase[q], w);
            const scaled = u * @as(V4, @splat(@as(f32, @floatCast(s.drive * os)))) + @as(V4, @splat(@as(f32, @floatCast(s.bias))));
            var v: V4 = undefined;
            if (p.curve == .hard or p.curve == .fold) {
                const cid: u8 = @intFromEnum(p.curve);
                if (c.adaa_curve != cid) {
                    c.adaa_curve = cid;
                    c.adaa_x = 0;
                    c.adaa_f1 = if (p.curve == .hard) hardF1(0) else foldF1(0);
                }
                if (p.curve == .hard) {
                    inline for (0..os) |q| v[q] = @floatCast(adaaStep(.hard, scaled[q], &c.adaa_x, &c.adaa_f1));
                } else {
                    inline for (0..os) |q| v[q] = @floatCast(adaaStep(.fold, scaled[q], &c.adaa_x, &c.adaa_f1));
                }
            } else {
                v = shapeV(p.curve, scaled);
            }
            inline for (0..os) |q| {
                c.zp = if (c.zp == 0) zlen - 1 else c.zp - 1;
                c.z[c.zp] = v[q];
                c.z[c.zp + zlen] = v[q];
            }
            // decimate: output aligned with the 4× sample 4n (zw[0] = u[4n + 3], zw[3] = u[4n])
            wet = dot(dlen, &dec, c.z[c.zp..][0..dlen]);
            // dry delayed by the same latency
            c.dry[c.dp] = x;
            c.dp = if (c.dp == latency) 0 else c.dp + 1;
            dry = c.dry[c.dp];
        } else wet = shape(p.curve, s.drive * @as(f64, x) + s.bias);
        if (p.curve == .tube or p.curve == .fold or @abs(s.bias) > 1e-5) {
            // DC blocker (asymmetric curves / wavefolder / bias add sub-Hz DC offset)
            const yv = wet - c.dc_x + s.a_dc * c.dc_y;
            c.dc_x = wet;
            c.dc_y = yv;
            wet = yv;
        }
        return @floatCast(dry + s.mx * (wet * s.out - dry));
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const fft = @import("fft.zig");

/// Harmonic-to-alias ratio (dB) of `x` for a tone at bin `k0` (Hann window, n = x.len). Aliases
/// are counted below `audible` bins (20 kHz): the FIR transition (20–28 kHz) is allowed to fold
/// into 20–24 kHz, as in any half-band-style oversampler.
fn aliasRejection(x: []const f32, k0: usize, audible: usize) f64 {
    var buf: [8192]f32 = undefined;
    var xr: [4097]f32 = undefined;
    var xi: [4097]f32 = undefined;
    var zr: [4096]f32 = undefined;
    var zi: [4096]f32 = undefined;
    const n = x.len;
    for (x, 0..) |v, i| buf[i] = v * @as(f32, @floatCast(0.5 - 0.5 * @cos(2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)))));
    fft.forward(buf[0..n], &xr, &xi, &zr, &zi);
    var harm: f64 = 0;
    var alias: f64 = 0;
    for (1..n / 2) |k| {
        const e = @as(f64, xr[k]) * xr[k] + @as(f64, xi[k]) * xi[k];
        // near a harmonic?
        var near = false;
        var h: usize = k0;
        while (h < n / 2 + 4) : (h += k0) {
            if (k + 4 >= h and k <= h + 4) near = true;
        }
        if (near) harm += e else if (k < audible) alias += e;
    }
    return 10 * std.math.log10(harm / @max(alias, 1e-30));
}

test "saturator: oversampling rejects aliases (measured), latency exact, mix 0 = delayed dry" {
    fft.ensure();
    const fs = 48000.0;
    const n = 8192;
    const k0 = 851; // ≈ 4986 Hz: its harmonics above 24 kHz fold onto non-harmonic bins
    // [curve][1×, 4×]
    var res: [2][2]f64 = undefined;
    for ([_]Curve{ .soft, .hard }, 0..) |cv, ci| for ([_]bool{ false, true }, 0..) |ovs, oi| {
        var s = Saturator.init(fs);
        const p: Params = .{ .drive_db = 12, .curve = cv, .oversample = ovs };
        var l: [n + 256]f32 = undefined;
        var r: [n + 256]f32 = undefined;
        for (&l, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * @as(f64, k0) * @as(f64, @floatFromInt(i)) / n));
        r = l;
        s.process(&p, &l, &r);
        res[ci][oi] = aliasRejection(l[256..][0..n], k0, 20000 * n / 48000);
    };
    std.debug.print("saturator alias rejection (+12 dB drive, 4986 Hz, harmonics : aliases below 20 kHz): soft 1× {d:.1} dB → 4× {d:.1} dB; hard 1× {d:.1} dB → 4× {d:.1} dB\n", .{ res[0][0], res[0][1], res[1][0], res[1][1] });
    try testing.expect(res[0][1] > res[0][0] + 25);
    try testing.expect(res[0][1] > 60);
    try testing.expect(res[1][1] > res[1][0] + 10); // a hard clip's 1/k harmonics alias even at 4×
    // latency: a small impulse through soft (≈ linear at low level) comes out 32 later
    var s = Saturator.init(fs);
    const p: Params = .{ .drive_db = 0, .curve = .soft };
    var l: [128]f32 = @splat(0);
    var r: [128]f32 = @splat(0);
    l[10] = 0.001;
    s.process(&p, &l, &r);
    var bi: usize = 0;
    for (l, 0..) |v, i| if (@abs(v) > @abs(l[bi])) {
        bi = i;
    };
    try testing.expectEqual(@as(usize, 10 + latency), bi);
    try testing.expectApproxEqAbs(@as(f32, 0.001), l[bi], 5e-5); // a band-limited impulse
    var s2 = Saturator.init(fs);
    const p2: Params = .{ .drive_db = 24, .curve = .fold, .mix = 0 };
    var a: [100]f32 = @splat(0);
    var b: [100]f32 = @splat(0);
    a[5] = 0.7;
    s2.process(&p2, &a, &b);
    try testing.expectEqual(@as(f32, 0.7), a[5 + latency]);
}

test "saturator: vector tanh matches std.math.tanh within 3e-7" {
    var worst: f32 = 0;
    var x: f32 = -12;
    while (x < 12) : (x += 0.00137) {
        const v = tanhV(@splat(x));
        worst = @max(worst, @abs(v[0] - @as(f32, @floatCast(std.math.tanh(@as(f64, x))))));
    }
    try testing.expect(worst < 3e-7);
}

test "saturator: curves are odd/bounded as designed" {
    try testing.expectApproxEqAbs(@as(f64, 1), shape(.hard, 3), 0);
    try testing.expectApproxEqAbs(-shape(.soft, 0.4), shape(.soft, -0.4), 1e-12);
    try testing.expect(shape(.tube, 0.5) != -shape(.tube, -0.5)); // asymmetric → even harmonics
    try testing.expectApproxEqAbs(@as(f64, 1), shape(.fold, 1), 1e-12);
    try testing.expect(shape(.fold, 2) < 0.01); // folds back
}
