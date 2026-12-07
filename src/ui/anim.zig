//! D65 animation clock for Alien Studio (the rest of 3DAW stays instant, D36).
//!
//! Motion has three jobs (docs/alien-studio/README.md §4): feedback (springy controls), growth
//! (new specimens appear where they come from) and life (backdrop bubbles, swirl, breathing).
//! The user picks On / Calm / Off; the default follows macOS "Reduce motion" (Off). A theme must
//! also allow motion (`look.aero.motion`). Headless views never set `now_ns`, so their clock
//! stays at 0 and renders are deterministic (screenshots, golden tests).
//!
//! Springs are (duration, bounce) as designers set them; k = (2π/duration)², ζ = 1 − bounce,
//! c = 2ζ√k (m = 1), evaluated in closed form so they are frame-rate independent and a retarget
//! keeps the current velocity.
const std = @import("std");

pub const Motion = enum {
    /// Feedback, growth and idle life.
    on,
    /// Feedback and growth; no idle life (backdrop still, no swirl).
    calm,
    /// Everything instant, like the rest of 3DAW.
    off,
    pub fn label(m: Motion) []const u8 {
        return switch (m) {
            .on => "Motion on",
            .calm => "Motion calm",
            .off => "Motion off",
        };
    }
    pub fn next(m: Motion) Motion {
        return switch (m) {
            .on => .calm,
            .calm => .off,
            .off => .on,
        };
    }
};

pub const Clock = struct {
    /// Host time of this frame (ns); 0 = no clock (headless): time stays at 0.
    now_ns: u64 = 0,
    start_ns: u64 = 0,
    /// Seconds since the clock started (this frame).
    t: f32 = 0,
    /// Seconds since the previous frame (clamped).
    dt: f32 = 0,
    /// The user's choice; null = follow the OS (Reduce motion → off, else on).
    user: ?Motion = null,
    /// macOS accessibilityDisplayShouldReduceMotion (the window layer refreshes it).
    os_reduce: bool = false,

    pub fn tick(c: *Clock, now_ns: u64) void {
        if (now_ns == 0) return;
        if (c.start_ns == 0) c.start_ns = now_ns;
        const prev = c.now_ns;
        c.now_ns = now_ns;
        const t: f32 = @floatCast(@as(f64, @floatFromInt(now_ns - c.start_ns)) / 1e9);
        c.dt = if (prev == 0) 0 else std.math.clamp(t - c.t, 0, 0.1);
        c.t = t;
    }

    pub fn motion(c: *const Clock) Motion {
        return c.user orelse if (c.os_reduce) .off else .on;
    }

    /// Time for idle life (backdrop, swirl, bubbles): frozen unless motion is On and the theme
    /// allows it. Frozen at a fixed phase so a still frame still looks alive.
    pub fn life(c: *const Clock, theme_allows: bool) f32 {
        return if (theme_allows and c.motion() == .on) c.t else 0;
    }

    /// Feedback/growth springs run (otherwise they jump to the target).
    pub fn springs(c: *const Clock, theme_allows: bool) bool {
        return theme_allows and c.motion() != .off and c.now_ns != 0;
    }
};

pub const SpringSpec = struct {
    duration: f32,
    bounce: f32,
    pub const snappy: SpringSpec = .{ .duration = 0.28, .bounce = 0.18 };
    pub const bouncy: SpringSpec = .{ .duration = 0.45, .bounce = 0.35 };
    pub const smooth: SpringSpec = .{ .duration = 0.35, .bounce = 0 };
    pub const jelly: SpringSpec = .{ .duration = 0.7, .bounce = 0.45 };

    pub fn stiffness(s: SpringSpec) f32 {
        const w = 2 * std.math.pi / s.duration;
        return w * w;
    }
    pub fn damping(s: SpringSpec) f32 {
        return 2 * (1 - s.bounce) * @sqrt(s.stiffness());
    }
};

/// A 1-D spring toward `target`, stepped in closed form over each frame's dt.
pub const Spring = struct {
    x: f32 = 0,
    v: f32 = 0,
    target: f32 = 0,
    init: bool = false,

    /// Advance by `dt`; `animate` false (motion off, headless) = jump to the target.
    pub fn step(s: *Spring, target: f32, dt: f32, spec: SpringSpec, animate: bool) f32 {
        if (!s.init or !animate) {
            s.* = .{ .x = target, .v = 0, .target = target, .init = true };
            return target;
        }
        s.target = target;
        const w0 = 2 * std.math.pi / spec.duration;
        const z = std.math.clamp(1 - spec.bounce, 0.05, 1);
        const x0 = s.x - target;
        const v0 = s.v;
        var x: f32 = undefined;
        var v: f32 = undefined;
        if (z < 0.999) {
            const wd = w0 * @sqrt(1 - z * z);
            const e = @exp(-z * w0 * dt);
            const a = x0;
            const b = (v0 + z * w0 * x0) / wd;
            const cs = @cos(wd * dt);
            const sn = @sin(wd * dt);
            x = e * (a * cs + b * sn);
            v = e * ((-z * w0) * (a * cs + b * sn) + (-a * wd * sn + b * wd * cs));
        } else {
            const e = @exp(-w0 * dt);
            const b = v0 + w0 * x0;
            x = e * (x0 + b * dt);
            v = e * (b - w0 * (x0 + b * dt));
        }
        s.x = target + x;
        s.v = v;
        if (@abs(x) < 1e-4 and @abs(v) < 1e-3) {
            s.x = target;
            s.v = 0;
        }
        return s.x;
    }
};

test "spring specs match the motion board (k, c)" {
    try std.testing.expectApproxEqAbs(@as(f32, 503.5), SpringSpec.snappy.stiffness(), 1);
    try std.testing.expectApproxEqAbs(@as(f32, 36.8), SpringSpec.snappy.damping(), 0.2);
    try std.testing.expectApproxEqAbs(@as(f32, 195.0), SpringSpec.bouncy.stiffness(), 1);
    try std.testing.expectApproxEqAbs(@as(f32, 35.9), SpringSpec.smooth.damping(), 0.2);
}

test "spring: overshoots with bounce, settles, jumps when not animating" {
    var s: Spring = .{};
    _ = s.step(0, 0, SpringSpec.bouncy, true);
    var maxv: f32 = 0;
    var t: f32 = 0;
    while (t < 1.5) : (t += 1.0 / 120.0) maxv = @max(maxv, s.step(1, 1.0 / 120.0, SpringSpec.bouncy, true));
    try std.testing.expect(maxv > 1.02); // overshoot
    try std.testing.expectApproxEqAbs(@as(f32, 1), s.x, 1e-3);
    var q: Spring = .{};
    _ = q.step(0, 0, SpringSpec.smooth, true);
    var over = false;
    t = 0;
    while (t < 1) : (t += 1.0 / 60.0) if (q.step(1, 1.0 / 60.0, SpringSpec.smooth, true) > 1.0005) {
        over = true;
    };
    try std.testing.expect(!over); // critically damped: no overshoot
    try std.testing.expectEqual(@as(f32, 5), q.step(5, 0.016, SpringSpec.smooth, false));
}

test "clock: headless stays at 0; reduce motion → off; theme must allow life" {
    var c: Clock = .{};
    c.tick(0);
    try std.testing.expectEqual(@as(f32, 0), c.t);
    c.tick(1_000_000_000);
    c.tick(1_500_000_000);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), c.t, 1e-6);
    try std.testing.expectEqual(@as(f32, 0.5), c.life(true));
    try std.testing.expectEqual(@as(f32, 0), c.life(false));
    c.os_reduce = true;
    try std.testing.expectEqual(Motion.off, c.motion());
    try std.testing.expectEqual(@as(f32, 0), c.life(true));
    c.user = .calm;
    try std.testing.expectEqual(@as(f32, 0), c.life(true));
    try std.testing.expect(c.springs(true));
}
