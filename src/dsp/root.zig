//! src/dsp — 3DAW DSP building blocks for M1 (WS-A): R7's zero-latency EQ, gain/pan law,
//! dB helpers, meter math. Nothing here allocates in a process path.
const std = @import("std");
pub const core = @import("core");

pub const eq = @import("eq.zig");
pub const gain = @import("gain.zig");
pub const meter = @import("meter.zig");

pub const Eq = eq.Eq;
pub const TrackEq = eq.TrackEq;
pub const panGain = gain.panGain;
pub const dbToLin = gain.dbToLin;
pub const linToDb = gain.linToDb;

test {
    _ = eq;
    _ = gain;
    _ = meter;
}
