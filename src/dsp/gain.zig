//! Gain, pan law and dB helpers.
const std = @import("std");
const fastm = @import("fastm.zig");

/// dB → linear amplitude. Anything at or below `silence_db` is exactly 0.
pub const silence_db: f32 = -150;

pub fn dbToLin(db: f32) f32 {
    if (db <= silence_db) return 0;
    return fastm.pow(f32, 10, db / 20);
}

/// Linear amplitude → dB. 0 (or below `dbToLin(silence_db)`) returns `silence_db`.
pub fn linToDb(x: f32) f32 {
    const a = @abs(x);
    if (!(a > 3.1622776e-8)) return silence_db; // also catches NaN
    return 20 * std.math.log10(a);
}

/// Constant-power pan with unity at centre (Live's law, D100 render parity): L = √2·cos θ,
/// R = √2·sin θ, θ = (pan + 1)·π/4 — 0 dB on both sides at centre, +3 dB on the near side and
/// silence on the far side at hard pan. Measured black-box on Live 12.2.7 (2026-12-11, its own
/// renders of a stereo clip at pans ±0.25/±0.5/±1, matched to 4 decimals; docs/tests/render-parity).
/// `pan` is −1 (hard left) .. 1 (hard right); out-of-range values are clamped.
pub fn panGain(pan: f32) [2]f32 {
    const p: f64 = std.math.clamp(pan, -1, 1);
    const th = (p + 1) * std.math.pi / 4;
    return .{ @floatCast(std.math.sqrt2 * @cos(th)), @floatCast(std.math.sqrt2 * @sin(th)) };
}

const testing = std.testing;

test "db <-> lin" {
    try testing.expectApproxEqAbs(@as(f32, 1), dbToLin(0), 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0.5011872), dbToLin(-6), 1e-6);
    try testing.expectEqual(@as(f32, 0), dbToLin(-150));
    try testing.expectApproxEqAbs(@as(f32, -6), linToDb(dbToLin(-6)), 1e-5);
    try testing.expectEqual(silence_db, linToDb(0));
    try testing.expectEqual(silence_db, linToDb(std.math.nan(f32)));
}

test "pan law: constant power, unity at centre (Live's law)" {
    const c = panGain(0);
    try testing.expectApproxEqAbs(@as(f32, 1), c[0], 1e-6);
    try testing.expectApproxEqAbs(c[0], c[1], 1e-7);
    var p: f32 = -1;
    while (p <= 1) : (p += 0.125) {
        const g = panGain(p);
        try testing.expectApproxEqAbs(@as(f32, 2), g[0] * g[0] + g[1] * g[1], 2e-6);
    }
    try testing.expectApproxEqAbs(@as(f32, std.math.sqrt2), panGain(-1)[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), panGain(-1)[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, std.math.sqrt2), panGain(1)[1], 1e-6);
    // the values measured from Live's own renders (near side, far side)
    try testing.expectApproxEqAbs(@as(f32, 1.30656), panGain(-0.5)[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.54120), panGain(-0.5)[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.17588), panGain(-0.25)[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.78569), panGain(-0.25)[1], 1e-4);
}
