//! Stereo analysis (D79): phase correlation, stereo width, balance, and the point transforms the
//! goniometer / vectorscope draws (Lissajous dots, polar). Pure functions over sample windows;
//! the UI runs them on the latest samples from the analysis tap.
const std = @import("std");

pub const Stats = struct {
    /// Pearson correlation of L and R, −1 (out of phase) … +1 (mono). 0 when silent.
    correlation: f32 = 0,
    /// Side / mid RMS ratio as width: 0 = mono, 1 = as wide as it is deep (uncorrelated),
    /// > 1 = more side than mid (phasey).
    width: f32 = 0,
    /// Power balance −1 (all left) … +1 (all right).
    balance: f32 = 0,
    /// RMS of mid and side (linear).
    mid_rms: f32 = 0,
    side_rms: f32 = 0,
};

/// Statistics over one window of L/R samples.
pub fn stats(l: []const f32, r: []const f32) Stats {
    const n = @min(l.len, r.len);
    if (n == 0) return .{};
    var ll: f64 = 0;
    var rr: f64 = 0;
    var lr: f64 = 0;
    var mm: f64 = 0;
    var ss: f64 = 0;
    for (l[0..n], r[0..n]) |a, b| {
        ll += a * a;
        rr += b * b;
        lr += a * b;
        const m = (a + b) * 0.5;
        const s = (a - b) * 0.5;
        mm += m * m;
        ss += s * s;
    }
    var out: Stats = .{};
    const den = @sqrt(ll * rr);
    out.correlation = if (den > 1e-20) @floatCast(std.math.clamp(lr / den, -1, 1)) else 0;
    const nf: f64 = @floatFromInt(n);
    out.mid_rms = @floatCast(@sqrt(mm / nf));
    out.side_rms = @floatCast(@sqrt(ss / nf));
    out.width = if (mm > 1e-20) @floatCast(@sqrt(ss / mm)) else if (ss > 1e-20) 2 else 0;
    out.balance = if (ll + rr > 1e-20) @floatCast((rr - ll) / (ll + rr)) else 0;
    return out;
}

/// Exponential smoothing for meters that must not flicker (time constant in seconds,
/// `dt` = time since the last update).
pub fn smooth(prev: f32, next: f32, dt: f32, tau: f32) f32 {
    if (tau <= 0) return next;
    const a = 1 - @exp(-dt / tau);
    return prev + (next - prev) * a;
}

/// Goniometer (Lissajous) point: mid up, side across, rotated 45° from L/R axes, scaled so a
/// full-scale mono signal reaches the top edge (±1). x = side, y = mid.
pub fn lissajous(l: f32, r: f32) [2]f32 {
    const k = std.math.sqrt1_2;
    return .{ (r - l) * k, (l + r) * k };
}

/// Polar point (the "polar sample" style): the angle of the L/R vector folded into the upper
/// half-plane (mono at 12 o'clock, hard left/right at 9 / 3 o'clock, out-of-phase on the
/// horizon) and its length as radius (0..1 for full scale).
pub fn polar(l: f32, r: f32) [2]f32 {
    const p = lissajous(l, r);
    var x = p[0];
    var y = p[1];
    if (y < 0) { // fold: a sample and its negation are the same direction
        x = -x;
        y = -y;
    }
    const rad = @min(1.5, @sqrt(x * x + y * y));
    const ang = std.math.atan2(y, x); // 0..π
    return .{ @cos(ang) * rad, @sin(ang) * rad };
}

/// Auto-gain for the scope: scale so the window's peak magnitude fills ~90 % of the display.
pub fn scopeGain(l: []const f32, r: []const f32) f32 {
    var pk: f32 = 0;
    for (l, r) |a, b| {
        const p = lissajous(a, b);
        pk = @max(pk, @max(@abs(p[0]), @abs(p[1])));
    }
    return if (pk < 1e-6) 1 else std.math.clamp(0.9 / pk, 0.25, 64);
}

const testing = std.testing;

fn sine(buf: []f32, hz: f32, fs: f32, phase: f32, amp: f32) void {
    for (buf, 0..) |*x, i| x.* = amp * @sin(2 * std.math.pi * hz * @as(f32, @floatFromInt(i)) / fs + phase);
}

test "stereo: mono is +1 correlation, zero width, centred" {
    var l: [4800]f32 = undefined;
    sine(&l, 440, 48000, 0, 0.5);
    const s = stats(&l, &l);
    try testing.expectApproxEqAbs(@as(f32, 1), s.correlation, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), s.width, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), s.balance, 1e-5);
}

test "stereo: polarity-inverted channel is −1 correlation and all side" {
    var l: [4800]f32 = undefined;
    var r: [4800]f32 = undefined;
    sine(&l, 440, 48000, 0, 0.5);
    for (&r, l) |*y, x| y.* = -x;
    const s = stats(&l, &r);
    try testing.expectApproxEqAbs(@as(f32, -1), s.correlation, 1e-5);
    try testing.expect(s.width > 1.5);
}

test "stereo: 90° offset is ~0 correlation and width 1" {
    var l: [4800]f32 = undefined;
    var r: [4800]f32 = undefined;
    sine(&l, 500, 48000, 0, 0.5); // 4800 samples = 50 whole cycles
    sine(&r, 500, 48000, std.math.pi / 2.0, 0.5);
    const s = stats(&l, &r);
    try testing.expectApproxEqAbs(@as(f32, 0), s.correlation, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), s.width, 1e-3);
}

test "stereo: hard-left signal balances to −1, uncorrelated noise ~0" {
    var l: [4800]f32 = undefined;
    var r: [4800]f32 = @splat(0);
    sine(&l, 440, 48000, 0, 0.5);
    try testing.expectApproxEqAbs(@as(f32, -1), stats(&l, &r).balance, 1e-5);
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (&l, &r) |*a, *b| {
        a.* = rnd.float(f32) * 2 - 1;
        b.* = rnd.float(f32) * 2 - 1;
    }
    try testing.expect(@abs(stats(&l, &r).correlation) < 0.05);
}

test "stereo: goniometer maps mono up, left/right to the diagonals; polar folds" {
    const m = lissajous(0.5, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0), m[0], 1e-6);
    try testing.expect(m[1] > 0.7);
    const left = lissajous(1, 0);
    try testing.expect(left[0] < 0 and left[1] > 0);
    const neg = polar(-0.5, -0.5); // folded onto mono
    try testing.expectApproxEqAbs(@as(f32, 0), neg[0], 1e-5);
    try testing.expect(neg[1] > 0);
    try testing.expectApproxEqAbs(@as(f32, 1), scopeGain(&.{0.9}, &.{0.9}) * 0.9 * std.math.sqrt2 / 0.9, 0.01);
}

test "stereo: smoothing converges with the time constant" {
    var v: f32 = 0;
    for (0..300) |_| v = smooth(v, 1, 0.01, 0.3);
    try testing.expect(v > 0.99);
    try testing.expectEqual(@as(f32, 1), smooth(0, 1, 0.01, 0));
}
