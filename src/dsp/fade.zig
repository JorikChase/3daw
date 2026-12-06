//! Clip fades (M2 WS-S): gain at a clip-relative position for `core.project.FadeShape`.
//!
//! Curves for a fade-in at normalised position x ∈ [0, 1] (0 = fade start, 1 = fade end):
//!   linear       g = x                      (in + out of a crossfade sum to 1: correlated material)
//!   equal_power  g = sin(x·π/2)             (in² + out² = 1: uncorrelated material, −3 dB at middle)
//!   s_curve      g = ½ − ½·cos(x·π)         (raised cosine; zero slope at both ends, sums to 1)
//! A fade-out uses the same curve mirrored: g_out(x) = g_in(1 − x), x running from the fade-out
//! start to the clip end. When fade-in and fade-out overlap, the gains multiply.
//! Positions are ticks (exact, integer) or samples; nothing allocates.
const std = @import("std");
const core = @import("core");
const time = core.time;
const FadeShape = core.project.FadeShape;
const Tick = core.Tick;

/// Fade-in curve at x ∈ [0, 1] (clamped).
pub fn curve(shape: FadeShape, x_in: f64) f64 {
    const x = std.math.clamp(x_in, 0, 1);
    return switch (shape) {
        .linear => x,
        .equal_power => @sin(x * std.math.pi / 2),
        .s_curve => 0.5 - 0.5 * @cos(x * std.math.pi),
    };
}

/// Gain at clip-relative position `pos` (any unit, as long as all arguments share it).
pub fn gainAt(shape: FadeShape, pos: f64, length: f64, fade_in: f64, fade_out: f64) f64 {
    if (pos < 0 or pos >= length) return 0;
    var g: f64 = 1;
    if (fade_in > 0 and pos < fade_in) g *= curve(shape, pos / fade_in);
    const out_start = length - fade_out;
    if (fade_out > 0 and pos > out_start) g *= curve(shape, (length - pos) / fade_out);
    return g;
}

/// Gain at a clip-relative tick (exact integer inputs from `core.Clip`).
pub fn gainAtTick(clip: *const core.Clip, rel: Tick) f32 {
    return @floatCast(gainAt(clip.fade_shape, @floatFromInt(rel), @floatFromInt(clip.length), @floatFromInt(clip.fade_in), @floatFromInt(clip.fade_out)));
}

/// A clip's fades converted to samples once per block (or once per tempo change).
pub const Fades = struct {
    shape: FadeShape = .linear,
    length: f64 = 0,
    fade_in: f64 = 0,
    fade_out: f64 = 0,

    pub fn fromClip(clip: *const core.Clip, bpm: f64, fs: f64) Fades {
        return .{
            .shape = clip.fade_shape,
            .length = time.tickToSample(clip.length, bpm, fs),
            .fade_in = time.tickToSample(clip.fade_in, bpm, fs),
            .fade_out = time.tickToSample(clip.fade_out, bpm, fs),
        };
    }

    pub inline fn gain(f: *const Fades, pos: f64) f64 {
        return gainAt(f.shape, pos, f.length, f.fade_in, f.fade_out);
    }

    /// True when no sample of [start, start + n) is inside a fade (callers can skip `apply`).
    pub fn flat(f: *const Fades, start: f64, n: usize) bool {
        const end = start + @as(f64, @floatFromInt(n));
        return start >= f.fade_in and end <= f.length - f.fade_out;
    }

    /// Multiply a stereo block whose first sample sits at clip-relative sample `start`.
    pub fn apply(f: *const Fades, left: []f32, right: []f32, start: f64) void {
        if (f.flat(start, left.len)) return;
        for (left, right, 0..) |*l, *r, k| {
            const g = f.gain(start + @as(f64, @floatFromInt(k)));
            l.* = @floatCast(l.* * g);
            r.* = @floatCast(r.* * g);
        }
    }
};

const testing = std.testing;

test "fade curves: endpoints, monotonic, crossfade sums" {
    for ([_]FadeShape{ .linear, .equal_power, .s_curve }) |s| {
        try testing.expectEqual(@as(f64, 0), curve(s, 0));
        try testing.expectApproxEqAbs(@as(f64, 1), curve(s, 1), 1e-15);
        var prev: f64 = -1;
        var i: usize = 0;
        while (i <= 1000) : (i += 1) {
            const x = @as(f64, @floatFromInt(i)) / 1000;
            const a = curve(s, x);
            const b = curve(s, 1 - x); // the matching fade-out
            try testing.expect(a >= prev);
            prev = a;
            switch (s) {
                .linear, .s_curve => try testing.expectApproxEqAbs(@as(f64, 1), a + b, 1e-15),
                .equal_power => try testing.expectApproxEqAbs(@as(f64, 1), a * a + b * b, 1e-15),
            }
        }
    }
    try testing.expectApproxEqAbs(@as(f64, -3.0103), 20 * std.math.log10(curve(.equal_power, 0.5)), 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.25), curve(.s_curve, 1.0 / 3.0), 1e-15);
}

test "clip gain at ticks: in, body, out, overlap" {
    const q = time.ticks_per_quarter;
    var clip: core.Clip = .{ .id = 1, .media = 1, .start = 0, .length = 8 * q, .fade_in = 2 * q, .fade_out = 4 * q, .fade_shape = .linear };
    try testing.expectEqual(@as(f32, 0), gainAtTick(&clip, 0));
    try testing.expectEqual(@as(f32, 0.5), gainAtTick(&clip, q));
    try testing.expectEqual(@as(f32, 1), gainAtTick(&clip, 3 * q));
    try testing.expectEqual(@as(f32, 1), gainAtTick(&clip, 4 * q));
    try testing.expectEqual(@as(f32, 0.5), gainAtTick(&clip, 6 * q));
    try testing.expectEqual(@as(f32, 0), gainAtTick(&clip, 8 * q));
    clip.fade_in = 6 * q; // overlaps the fade-out: gains multiply
    try testing.expectApproxEqAbs(@as(f32, (5.0 / 6.0) * 0.75), gainAtTick(&clip, 5 * q), 1e-7);
}

test "Fades golden: rendered block == analytic reference (all shapes)" {
    const fs = 48_000.0;
    const bpm = 120.0;
    const q = time.ticks_per_quarter;
    for ([_]FadeShape{ .linear, .equal_power, .s_curve }) |s| {
        const clip: core.Clip = .{ .id = 1, .media = 1, .start = 0, .length = 4 * q, .fade_in = q / 2, .fade_out = q, .fade_shape = s };
        const f = Fades.fromClip(&clip, bpm, fs); // 96000 samples, in 12000, out 24000
        try testing.expectEqual(@as(f64, 12_000), f.fade_in);
        var l: [96_000]f32 = undefined;
        var r: [96_000]f32 = undefined;
        @memset(&l, 0.5);
        @memset(&r, -0.25);
        var pos: usize = 0;
        while (pos < l.len) : (pos += 512) { // engine-style blocks
            const e = @min(pos + 512, l.len);
            f.apply(l[pos..e], r[pos..e], @floatFromInt(pos));
        }
        var peak: f64 = 0;
        for (l, r, 0..) |a, b, n| {
            const x: f64 = @floatFromInt(n);
            // independent reference: closed forms per region
            const gi: f64 = if (n < 12_000) switch (s) {
                .linear => x / 12_000,
                .equal_power => @sin(x / 12_000 * std.math.pi / 2),
                .s_curve => (1 - @cos(x / 12_000 * std.math.pi)) / 2,
            } else 1;
            const y = (96_000 - x) / 24_000;
            const go: f64 = if (n > 72_000) switch (s) {
                .linear => y,
                .equal_power => @cos((1 - y) * std.math.pi / 2),
                .s_curve => (1 - @cos(y * std.math.pi)) / 2,
            } else 1;
            peak = @max(peak, @abs(a - 0.5 * gi * go), @abs(b + 0.25 * gi * go));
        }
        try testing.expect(20 * std.math.log10(peak + 1e-300) <= -120);
    }
}
