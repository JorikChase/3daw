//! src/dsp — 3DAW DSP building blocks for M1 (WS-A): R7's zero-latency EQ, gain/pan law,
//! dB helpers, meter math. Nothing here allocates in a process path.
const std = @import("std");
pub const core = @import("core");

pub const eq = @import("eq.zig");
pub const gain = @import("gain.zig");
pub const fastm = @import("fastm.zig"); // perf pass: libm pow/exp for hot paths
pub const meter = @import("meter.zig");
pub const shaper = @import("shaper.zig");
pub const fade = @import("fade.zig");
pub const smooth = @import("smooth.zig");
pub const fft = @import("fft.zig");
pub const stretch = @import("stretch.zig");
pub const pyin = @import("pyin.zig");
pub const tune = @import("tune.zig");
pub const swiftf0 = @import("swiftf0.zig");
pub const calib = @import("calib.zig");
pub const segment = @import("segment.zig");
// ---- M5 FX
pub const dyn = @import("dyn.zig");
pub const delay = @import("delay.zig");
pub const sat = @import("sat.zig");
pub const xover = @import("xover.zig");
// ---- Wave 3 SOTA Native FX, MIDI FX & Assist (R37 §3)
pub const utility = @import("utility.zig");
pub const modfx = @import("modfx.zig");
pub const autofilter = @import("autofilter.zig");
pub const deesser = @import("deesser.zig");
pub const gate_trans = @import("gate_trans.zig");
pub const lofi = @import("lofi.zig");
pub const shimmer = @import("shimmer.zig");
pub const midifx = @import("midifx.zig");
pub const tempo_detect = @import("tempo_detect.zig");
pub const loudness_assist = @import("loudness_assist.zig");
// ---- Reverb
pub const reverb = @import("reverb.zig");
// ---- EQ v2
pub const analyzer = @import("analyzer.zig");
pub const loudness = @import("loudness.zig");
pub const stereo = @import("stereo.zig");
pub const analysis = @import("analysis.zig");
pub const inst = @import("inst.zig"); // native instruments (docs/instruments.md)

pub const Eq = eq.Eq;
pub const TrackEq = eq.TrackEq;
pub const panGain = gain.panGain;
pub const dbToLin = gain.dbToLin;
pub const linToDb = gain.linToDb;
pub const Shaper = shaper.Shaper;
pub const evalShape = shaper.evalShape;
pub const cycleLength = shaper.cycleLength;
pub const Fades = fade.Fades;

test {
    _ = fastm;
    _ = loudness;
    _ = stereo;
    _ = analysis;
    _ = inst;
    _ = eq;
    _ = gain;
    _ = meter;
    _ = shaper;
    _ = fade;
    _ = smooth;
    _ = fft;
    _ = stretch;
    _ = stretch.beats;
    _ = @import("stretch_r26.zig"); // R26 A/B (opt-in)
    _ = pyin;
    _ = tune;
    _ = swiftf0;
    _ = calib;
    _ = segment;
    _ = dyn;
    _ = delay;
    _ = sat;
    _ = xover;
    _ = utility;
    _ = modfx;
    _ = autofilter;
    _ = deesser;
    _ = gate_trans;
    _ = lofi;
    _ = shimmer;
    _ = midifx;
    _ = tempo_detect;
    _ = loudness_assist;
    _ = reverb;
    _ = analyzer;
    _ = @import("fx_bench.zig");
    _ = @import("sonic_test.zig");
}
