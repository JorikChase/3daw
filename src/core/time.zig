//! Musical time. Positions are integer ticks (R10: 705 600 per quarter note, divisible by every
//! common tuplet and by 44.1k/48k/96k sample grids at 60–240 BPM for exact conversions).
const std = @import("std");

pub const Tick = i64;
pub const ticks_per_quarter: Tick = 705_600;

pub fn quarters(q: f64) Tick {
    return @intFromFloat(@round(q * @as(f64, @floatFromInt(ticks_per_quarter))));
}

pub fn bars(n: f64, beats_per_bar: u8) Tick {
    return quarters(n * @as(f64, @floatFromInt(beats_per_bar)));
}

/// Sample position (fractional) of a tick at a constant tempo. M1 has one tempo per project.
pub fn tickToSample(t: Tick, bpm: f64, sample_rate: f64) f64 {
    const q = @as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(ticks_per_quarter));
    return q * 60.0 / bpm * sample_rate;
}

pub fn sampleToTick(s: f64, bpm: f64, sample_rate: f64) Tick {
    const q = s / sample_rate * bpm / 60.0;
    return quarters(q);
}

/// Bars.beats.sixteenths, 1-based, for display ("17.1.1").
pub const Bbs = struct { bar: i64, beat: i64, six: i64 };

pub fn toBbs(t: Tick, beats_per_bar: u8) Bbs {
    const six_ticks = @divTrunc(ticks_per_quarter, 4);
    const bar_ticks = ticks_per_quarter * beats_per_bar;
    const tt = @max(t, 0);
    return .{
        .bar = @divTrunc(tt, bar_ticks) + 1,
        .beat = @divTrunc(@mod(tt, bar_ticks), ticks_per_quarter) + 1,
        .six = @divTrunc(@mod(tt, ticks_per_quarter), six_ticks) + 1,
    };
}

test "tick <-> sample round trip" {
    const s = tickToSample(quarters(4), 120, 48_000);
    try std.testing.expectApproxEqAbs(@as(f64, 96_000), s, 1e-9);
    try std.testing.expectEqual(quarters(4), sampleToTick(s, 120, 48_000));
}

test "bbs" {
    const b = toBbs(bars(16, 4) + quarters(1.25), 4);
    try std.testing.expectEqual(Bbs{ .bar = 17, .beat = 2, .six = 2 }, b);
}
