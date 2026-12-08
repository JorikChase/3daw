//! Fast scalar maths for DSP hot paths (docs/perf/2026-12.md). `std.math.pow` is a portable
//! software implementation (frexp/ldexp, ~10× the cost of libm's exp); these use the LLVM
//! intrinsics (libm `exp`/`log`), accurate to a few ulp for the positive bases DSP uses.
const std = @import("std");

/// b^e for b ≥ 0 (b = 0 → 0 for e > 0). Not for negative bases.
pub inline fn pow(comptime T: type, b: T, e: T) T {
    return @exp(e * @log(b));
}

/// 10^x.
pub inline fn pow10(comptime T: type, x: T) T {
    return @exp(x * @as(T, std.math.ln10));
}

test "fastm.pow matches std.math.pow" {
    const cases = [_][2]f64{ .{ 10, -7.5 }, .{ 10, 0 }, .{ 10, 1.2 }, .{ 2, 0.25 }, .{ 3000, 0.37 }, .{ 400, 0.9 }, .{ 0.3, 0.55 }, .{ 0, 1.6 } };
    for (cases) |c| {
        const want = std.math.pow(f64, c[0], c[1]);
        try std.testing.expectApproxEqRel(want, pow(f64, c[0], c[1]), 1e-14);
        try std.testing.expectApproxEqRel(@as(f32, @floatCast(want)), pow(f32, @floatCast(c[0]), @floatCast(c[1])), 2e-6);
    }
    try std.testing.expectApproxEqRel(std.math.pow(f64, 10, -3.3), pow10(f64, -3.3), 1e-14);
}
