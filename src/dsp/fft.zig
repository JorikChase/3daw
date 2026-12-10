//! Real FFT for the stretcher (M4). Radix-2, iterative, split re/im arrays, sizes 2^4 .. 2^15
//! (real length). Tables are built once for the largest size (`ensure`, control thread) and read
//! with a stride for smaller sizes. No allocation; every call is RT-safe after `ensure`.
//!
//! Real transform of length N via one complex FFT of length N/2 (standard even/odd packing).
//! Forward output: bins 0 .. N/2 (N/2 + 1 complex values), unscaled.
//! Inverse input: the same N/2 + 1 bins; output is scaled by 1/N, so inverse(forward(x)) == x.
const std = @import("std");

pub const max_n = 32768; // real length (hq: 32768 for the lowest band's window)
const max_m = max_n / 2; // complex length

var cos_m: [max_m / 2]f32 = undefined; // e^{-2πi k / max_m}
var sin_m: [max_m / 2]f32 = undefined;
var cos_n: [max_n / 2 + 1]f32 = undefined; // e^{-2πi k / max_n}
var sin_n: [max_n / 2 + 1]f32 = undefined;
var state: std.atomic.Value(u8) = .init(0);

/// Build the tables (idempotent, thread-safe). Call off the audio thread before first use.
pub fn ensure() void {
    if (state.load(.acquire) == 2) return;
    if (state.cmpxchgStrong(0, 1, .acq_rel, .acquire)) |_| {
        while (state.load(.acquire) != 2) std.atomic.spinLoopHint();
        return;
    }
    for (0..max_m / 2) |k| {
        const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, max_m);
        cos_m[k] = @floatCast(@cos(a));
        sin_m[k] = @floatCast(@sin(a));
    }
    for (0..max_n / 2 + 1) |k| {
        const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, max_n);
        cos_n[k] = @floatCast(@cos(a));
        sin_n[k] = @floatCast(@sin(a));
    }
    state.store(2, .release);
}

/// In-place complex FFT of length m (power of two ≤ max_m). `inverse` uses e^{+...}, unscaled.
pub fn complexFft(re: []f32, im: []f32, inv: bool) void {
    const m = re.len;
    std.debug.assert(m == im.len and std.math.isPowerOfTwo(m) and m <= max_m);
    std.debug.assert(state.raw == 2);
    const bits = std.math.log2_int(usize, m);
    // bit reversal
    for (0..m) |i| {
        const j = @bitReverse(@as(u32, @intCast(i))) >> @intCast(32 - @as(u32, bits));
        if (j > i) {
            std.mem.swap(f32, &re[i], &re[j]);
            std.mem.swap(f32, &im[i], &im[j]);
        }
    }
    const sgn: f32 = if (inv) -1 else 1;
    var size: usize = 2;
    while (size <= m) : (size *= 2) {
        const half = size / 2;
        const step = max_m / size;
        var start: usize = 0;
        while (start < m) : (start += size) {
            for (0..half) |k| {
                const wr = cos_m[k * step];
                const wi = sgn * sin_m[k * step];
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

/// Forward real FFT. `x` (len n) is consumed as scratch. Writes n/2+1 bins to xr/xi.
/// `zr`/`zi` are scratch of len ≥ n/2.
pub fn forward(x: []const f32, xr: []f32, xi: []f32, zr: []f32, zi: []f32) void {
    const n = x.len;
    const m = n / 2;
    std.debug.assert(n <= max_n and xr.len >= m + 1 and xi.len >= m + 1);
    for (0..m) |i| {
        zr[i] = x[2 * i];
        zi[i] = x[2 * i + 1];
    }
    complexFft(zr[0..m], zi[0..m], false);
    const step = max_n / n;
    for (0..m + 1) |k| {
        const k1 = k % m;
        const k2 = (m - k) % m;
        // Fe = (Z[k] + conj Z[m-k]) / 2 ; Fo = (Z[k] - conj Z[m-k]) / (2i)
        const ar = zr[k1];
        const ai = zi[k1];
        const br = zr[k2];
        const bi = -zi[k2];
        const fer = 0.5 * (ar + br);
        const fei = 0.5 * (ai + bi);
        const dr = 0.5 * (ar - br);
        const di = 0.5 * (ai - bi);
        // (dr + i di) / i = di - i dr
        const for_ = di;
        const foi = -dr;
        const wr = cos_n[k * step];
        const wi = sin_n[k * step];
        xr[k] = fer + (wr * for_ - wi * foi);
        xi[k] = fei + (wr * foi + wi * for_);
    }
}

/// Inverse real FFT from n/2+1 bins (xr/xi, not modified) to `x` (len n), scaled by 1/n.
pub fn inverse(xr: []const f32, xi: []const f32, x: []f32, zr: []f32, zi: []f32) void {
    const n = x.len;
    const m = n / 2;
    const step = max_n / n;
    for (0..m) |k| {
        const ar = xr[k];
        const ai = xi[k];
        const br = xr[m - k];
        const bi = -xi[m - k];
        const fer = 0.5 * (ar + br);
        const fei = 0.5 * (ai + bi);
        const dr = 0.5 * (ar - br);
        const di = 0.5 * (ai - bi);
        // Fo = d * W^{-k}, W^{-k} = (cos, -sin) of the forward table
        const wr = cos_n[k * step];
        const wi = -sin_n[k * step];
        const for_ = dr * wr - di * wi;
        const foi = dr * wi + di * wr;
        // Z = Fe + i Fo
        zr[k] = fer - foi;
        zi[k] = fei + for_;
    }
    complexFft(zr[0..m], zi[0..m], true);
    const s = 1.0 / @as(f32, @floatFromInt(m));
    for (0..m) |i| {
        x[2 * i] = zr[i] * s;
        x[2 * i + 1] = zi[i] * s;
    }
}

const testing = std.testing;

test "real fft matches a naive DFT and round-trips" {
    ensure();
    const n = 64;
    var x: [n]f32 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    for (&x) |*v| v.* = prng.random().float(f32) * 2 - 1;
    const orig = x;
    var xr: [n / 2 + 1]f32 = undefined;
    var xi: [n / 2 + 1]f32 = undefined;
    var zr: [n / 2]f32 = undefined;
    var zi: [n / 2]f32 = undefined;
    forward(&x, &xr, &xi, &zr, &zi);
    for (0..n / 2 + 1) |k| {
        var sr: f64 = 0;
        var si: f64 = 0;
        for (orig, 0..) |v, t| {
            const a = -2.0 * std.math.pi * @as(f64, @floatFromInt(k * t)) / n;
            sr += v * @cos(a);
            si += v * @sin(a);
        }
        try testing.expectApproxEqAbs(sr, xr[k], 1e-4);
        try testing.expectApproxEqAbs(si, xi[k], 1e-4);
    }
    var y: [n]f32 = undefined;
    inverse(&xr, &xi, &y, &zr, &zi);
    for (orig, y) |a, b| try testing.expectApproxEqAbs(a, b, 1e-5);
}

test "large sizes round-trip" {
    ensure();
    inline for (.{ 1024, 4096, 8192 }) |n| {
        const x = try testing.allocator.alloc(f32, n);
        defer testing.allocator.free(x);
        const y = try testing.allocator.alloc(f32, n);
        defer testing.allocator.free(y);
        var xr: [n / 2 + 1]f32 = undefined;
        var xi: [n / 2 + 1]f32 = undefined;
        var zr: [n / 2]f32 = undefined;
        var zi: [n / 2]f32 = undefined;
        for (x, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) + 0.3 * @cos(@as(f32, @floatFromInt(i)) * 1.7);
        const c = try testing.allocator.dupe(f32, x);
        defer testing.allocator.free(c);
        forward(x, &xr, &xi, &zr, &zi);
        inverse(&xr, &xi, y, &zr, &zi);
        for (c, y) |a, b| try testing.expectApproxEqAbs(a, b, 1e-4);
    }
}
