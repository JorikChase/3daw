//! Peak / RMS meter math. RT-safe (no allocation); ballistics (decay, hold) belong to the UI.
const std = @import("std");

pub fn peak(x: []const f32) f32 {
    var m: f32 = 0;
    for (x) |v| m = @max(m, @abs(v));
    return m;
}

pub fn rms(x: []const f32) f32 {
    if (x.len == 0) return 0;
    var s: f64 = 0;
    for (x) |v| s += @as(f64, v) * v;
    return @floatCast(@sqrt(s / @as(f64, @floatFromInt(x.len))));
}

/// Accumulates peak and mean-square over any number of blocks until `reset`.
pub const Meter = struct {
    peak: f32 = 0,
    sum_sq: f64 = 0,
    n: u64 = 0,

    pub fn add(m: *Meter, x: []const f32) void {
        for (x) |v| {
            m.peak = @max(m.peak, @abs(v));
            m.sum_sq += @as(f64, v) * v;
        }
        m.n += x.len;
    }

    pub fn rmsValue(m: *const Meter) f32 {
        if (m.n == 0) return 0;
        return @floatCast(@sqrt(m.sum_sq / @as(f64, @floatFromInt(m.n))));
    }

    pub fn reset(m: *Meter) void {
        m.* = .{};
    }
};

const testing = std.testing;

test "peak and rms of a sine" {
    var x: [4800]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = 0.5 * @as(f32, @floatCast(@sin(2 * std.math.pi * 100 * @as(f64, @floatFromInt(i)) / 48000)));
    try testing.expectApproxEqAbs(@as(f32, 0.5), peak(&x), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5 / std.math.sqrt2), rms(&x), 1e-4);
    var m: Meter = .{};
    m.add(x[0..1000]);
    m.add(x[1000..]);
    try testing.expectApproxEqAbs(rms(&x), m.rmsValue(), 1e-6);
    try testing.expectEqual(peak(&x), m.peak);
}
