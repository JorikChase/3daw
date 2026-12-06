//! Parameter smoothers for the audio thread (M2 WS-S): one-pole (exponential) and linear ramp.
//!
//! Time constants
//! - `OnePole.init(tau_ms, fs)`: coefficient a = exp(−1 / (τ·fs)). After a step the value has
//!   covered 1 − e^(−t/τ) of the distance: 63.2 % at τ, 95 % at 3τ, 99.3 % at 5τ, −120 dB
//!   (1e-6) at ≈13.8τ. `default_eq_tau_ms` (5 ms) is the EQ gain/coefficient default: a full
//!   step settles to 1 % in 23 ms, fast enough to feel immediate, slow enough to kill zipper
//!   noise on a 1 kHz bell swept by the mouse.
//! - `LinearRamp.init(ms, fs)`: reaches the target exactly after round(ms·fs) samples and then
//!   holds it bit-exact (no asymptotic tail), so a settled ramp leaves the signal untouched.
//!
//! EQ coefficients: `OnePoleN(5)` smooths a biquad's {b0,b1,b2,a1,a2} element-wise. Every
//! smoothed value is a convex combination of past targets, and the stable region of (a1,a2)
//! (the stability triangle |a2| < 1, |a1| < 1 + a2) is convex, so smoothing between stable
//! biquads never produces an unstable one (tested below). Gain is better smoothed in the linear
//! amplitude domain; frequency in log2 domain (see shaper.zig's cutoff smoother).
//!
//! Nothing here allocates, locks or makes syscalls.
const std = @import("std");

pub const default_eq_tau_ms: f64 = 5;

/// Coefficient for a one-pole with time constant `tau_ms` at sample rate `fs`. τ ≤ 0 → 0 (no smoothing).
pub fn onePoleCoef(tau_ms: f64, fs: f64) f64 {
    if (!(tau_ms > 0)) return 0;
    return @exp(-1000.0 / (tau_ms * fs));
}

/// y[n] = target + a·(y[n−1] − target). Scalar, f64 state.
pub const OnePole = struct {
    a: f64 = 0,
    value: f64 = 0,
    target: f64 = 0,

    pub fn init(tau_ms: f64, fs: f64, start: f64) OnePole {
        return .{ .a = onePoleCoef(tau_ms, fs), .value = start, .target = start };
    }

    pub fn setTime(s: *OnePole, tau_ms: f64, fs: f64) void {
        s.a = onePoleCoef(tau_ms, fs);
    }

    pub fn set(s: *OnePole, target: f64) void {
        s.target = target;
    }

    /// Jump to `v` with no glide.
    pub fn snap(s: *OnePole, v: f64) void {
        s.value = v;
        s.target = v;
    }

    pub inline fn next(s: *OnePole) f64 {
        s.value = s.target + s.a * (s.value - s.target);
        return s.value;
    }

    /// True once within `eps` of the target (callers may then skip per-sample work).
    pub fn settled(s: *const OnePole, eps: f64) bool {
        return @abs(s.value - s.target) <= eps;
    }
};

/// One-pole over `n` values with one shared time constant (e.g. biquad coefficients).
pub fn OnePoleN(comptime n: usize) type {
    return struct {
        const Self = @This();
        a: f64 = 0,
        value: [n]f64 = @splat(0),
        target: [n]f64 = @splat(0),

        pub fn init(tau_ms: f64, fs: f64, start: [n]f64) Self {
            return .{ .a = onePoleCoef(tau_ms, fs), .value = start, .target = start };
        }

        pub fn set(s: *Self, target: [n]f64) void {
            s.target = target;
        }

        pub fn snap(s: *Self, v: [n]f64) void {
            s.value = v;
            s.target = v;
        }

        pub inline fn next(s: *Self) *const [n]f64 {
            inline for (0..n) |i| s.value[i] = s.target[i] + s.a * (s.value[i] - s.target[i]);
            return &s.value;
        }

        pub fn settled(s: *const Self, eps: f64) bool {
            for (s.value, s.target) |v, t| if (@abs(v - t) > eps) return false;
            return true;
        }
    };
}

/// Linear ramp to the target over a fixed number of samples; exact at the end.
pub const LinearRamp = struct {
    len: u32 = 0,
    value: f64 = 0,
    target: f64 = 0,
    step: f64 = 0,
    remaining: u32 = 0,

    pub fn init(ms: f64, fs: f64, start: f64) LinearRamp {
        return .{ .len = samplesFor(ms, fs), .value = start, .target = start };
    }

    pub fn samplesFor(ms: f64, fs: f64) u32 {
        if (!(ms > 0)) return 0;
        return @intFromFloat(@max(1, @round(ms * fs / 1000.0)));
    }

    /// Start a new ramp from the current value (retargeting mid-ramp is continuous).
    pub fn set(r: *LinearRamp, target: f64) void {
        r.target = target;
        if (r.len == 0) {
            r.value = target;
            r.remaining = 0;
            return;
        }
        r.remaining = r.len;
        r.step = (target - r.value) / @as(f64, @floatFromInt(r.len));
    }

    pub fn snap(r: *LinearRamp, v: f64) void {
        r.value = v;
        r.target = v;
        r.remaining = 0;
    }

    pub inline fn next(r: *LinearRamp) f64 {
        if (r.remaining > 0) {
            r.remaining -= 1;
            r.value = if (r.remaining == 0) r.target else r.value + r.step;
        }
        return r.value;
    }

    pub fn active(r: *const LinearRamp) bool {
        return r.remaining > 0;
    }
};

const testing = std.testing;

test "one-pole reaches 1 - 1/e after tau" {
    const fs = 48_000.0;
    var s = OnePole.init(5, fs, 0);
    s.set(1);
    var v: f64 = 0;
    for (0..240) |_| v = s.next(); // 5 ms
    try testing.expectApproxEqAbs(1 - @exp(-1.0), v, 1e-9);
    for (0..240 * 13) |_| v = s.next();
    try testing.expect(s.settled(1e-6));
    var z = OnePole.init(0, fs, 0); // tau 0 = pass-through
    z.set(0.3);
    try testing.expectEqual(@as(f64, 0.3), z.next());
}

test "linear ramp is exact and retargets continuously" {
    var r = LinearRamp.init(1, 48_000, 0);
    try testing.expectEqual(@as(u32, 48), r.len);
    r.set(1);
    var prev: f64 = 0;
    for (0..48) |i| {
        const v = r.next();
        try testing.expect(v > prev);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(i + 1)) / 48.0, v, 1e-12);
        prev = v;
    }
    try testing.expectEqual(@as(f64, 1), r.value);
    try testing.expect(!r.active());
    try testing.expectEqual(@as(f64, 1), r.next());
    r.set(0);
    for (0..10) |_| _ = r.next();
    const mid = r.value;
    r.set(2); // retarget mid-ramp: no jump
    try testing.expect(@abs(r.next() - mid) < 0.1);
}

test "smoothed biquad coefficients stay stable" {
    const eq = @import("eq.zig");
    const fs = 48_000.0;
    // Extreme pair: high-Q bell at 30 Hz, low-pass near Nyquist with high Q.
    const c0 = eq.rbj(.bell, 30, 18, 12, fs);
    const c1 = eq.rbj(.lp2, 20_000, 0, 8, fs);
    var s = OnePoleN(5).init(default_eq_tau_ms, fs, .{ c0.b0, c0.b1, c0.b2, c0.a1, c0.a2 });
    s.set(.{ c1.b0, c1.b1, c1.b2, c1.a1, c1.a2 });
    for (0..48_000) |_| {
        const v = s.next();
        const a1 = v[3];
        const a2 = v[4];
        try testing.expect(@abs(a2) < 1 and @abs(a1) < 1 + a2);
    }
    try testing.expect(s.settled(1e-9));
}
