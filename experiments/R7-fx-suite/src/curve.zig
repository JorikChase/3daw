//! Shaper curve: a looping breakpoint curve in beats. The same type backs a shaper
//! *lane* on the timeline and a shaper *device* in a rack (D17) — only the clock
//! source differs (clip/track beat position vs. transport beat position).
const std = @import("std");

pub const Point = struct {
    x: f64, // beats, 0 <= x < length
    y: f64, // 0..1, meaning set by the target (gain, pan, cutoff, read position)
    tension: f64 = 0, // shape of the segment that *starts* here, -1..1 (0 = linear)
};

/// Exponential segment shape; tension 0 is linear, +/- bends up/down. Symmetric,
/// monotonic, hits (0,0) and (1,1) exactly.
pub inline fn shape(t: f64, tension: f64) f64 {
    if (@abs(tension) < 1e-6) return t;
    const k = tension * 6.0;
    return (@exp(k * t) - 1.0) / (@exp(k) - 1.0);
}

pub const Curve = struct {
    points: []const Point, // sorted by x, at least 1
    length: f64, // loop length in beats

    pub fn eval(self: Curve, x_in: f64) f64 {
        const p = self.points;
        const len = self.length;
        const x = @mod(x_in, len);
        if (p.len == 1) return p[0].y;
        if (x < p[0].x) {
            const last = p[p.len - 1];
            const xl = last.x - len;
            return last.y + (p[0].y - last.y) * shape((x - xl) / (p[0].x - xl), last.tension);
        }
        for (p, 0..) |a, i| {
            const x1, const y1 = if (i + 1 < p.len) .{ p[i + 1].x, p[i + 1].y } else .{ p[0].x + len, p[0].y };
            if (x < x1) return a.y + (y1 - a.y) * shape((x - a.x) / (x1 - a.x), a.tension);
        }
        unreachable;
    }
};

test "shape endpoints and linearity" {
    try std.testing.expectApproxEqAbs(0.0, shape(0, 0.7), 1e-12);
    try std.testing.expectApproxEqAbs(1.0, shape(1, -0.7), 1e-12);
    try std.testing.expectEqual(0.25, shape(0.25, 0));
}

test "curve loops" {
    const c = Curve{ .points = &.{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 } }, .length = 2 };
    try std.testing.expectApproxEqAbs(0.5, c.eval(0.5), 1e-12);
    try std.testing.expectApproxEqAbs(0.5, c.eval(1.5), 1e-12);
    try std.testing.expectApproxEqAbs(0.5, c.eval(4.5), 1e-12);
}
