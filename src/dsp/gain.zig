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

/// Constant-power pan, −3 dB at centre: L = cos θ, R = sin θ, θ = (pan + 1)·π/4.
/// `pan` is −1 (hard left) .. 1 (hard right); out-of-range values are clamped.
pub fn panGain(pan: f32) [2]f32 {
    const p: f64 = std.math.clamp(pan, -1, 1);
    const th = (p + 1) * std.math.pi / 4;
    return .{ @floatCast(@cos(th)), @floatCast(@sin(th)) };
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

test "pan law is -3 dB constant power" {
    const c = panGain(0);
    try testing.expectApproxEqAbs(@as(f32, -3.0103), linToDb(c[0]), 1e-3);
    try testing.expectApproxEqAbs(c[0], c[1], 1e-7);
    var p: f32 = -1;
    while (p <= 1) : (p += 0.125) {
        const g = panGain(p);
        try testing.expectApproxEqAbs(@as(f32, 1), g[0] * g[0] + g[1] * g[1], 1e-6);
    }
    try testing.expectApproxEqAbs(@as(f32, 1), panGain(-1)[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0), panGain(-1)[1], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 1), panGain(1)[1], 1e-7);
}
