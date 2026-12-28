//! src/engine — 3DAW realtime engine (WS-A, M1). See engine.zig for the thread model and
//! docs/m1/WS-A.md for how to run and what is measured.
const std = @import("std");
pub const core = @import("core");

pub const engine = @import("engine.zig");
pub const graph = @import("graph.zig");
pub const render = @import("render.zig");
pub const record = @import("record.zig");
pub const src = @import("src.zig");

pub const Engine = engine.Engine;
pub const Config = engine.Config;
pub const TransportCmd = engine.TransportCmd;
pub const Status = engine.Status;
pub const TrackMeter = engine.TrackMeter;
/// D75 Session view
pub const SessionCmd = engine.SessionCmd;
pub const SessEvent = engine.SessEvent;
pub const SessMeter = engine.SessMeter;
pub const Timed = engine.Timed;
pub const max_tracks = engine.max_tracks;
pub const Range = engine.Range;
pub const RenderStats = engine.RenderStats;
pub const Take = engine.Take;
/// Live waveform blocks while recording.
pub const LivePeak = engine.LivePeak;
pub const Graph = graph.Graph;
pub const renderToBuffers = engine.renderToBuffers;
pub const renderOfflineTo = engine.renderOfflineTo;
pub const renderToBuffersProgress = engine.renderToBuffersProgress;
pub const renderOfflineToProgress = engine.renderOfflineToProgress;
pub const Progress = engine.Progress;
pub const Preview = engine.Preview;
pub const Offline = engine.Offline;
pub const PluginLoader = graph.PluginLoader;
pub const plugins = graph.plugins;
pub const automation = @import("automation.zig");
/// docs/export.md: mixdown, stems, freeze and bounce renders (`export` is a keyword).
pub const export_ = @import("export.zig");
pub const heard = @import("heard.zig"); // D192: waveforms after the tools
pub const midi = graph.midi;
pub const coremidi = @import("coremidi.zig");
/// Live MIDI input for this OS (CoreMIDI / ALSA sequencer), docs/ports/README.md.
pub const midi_in = @import("midi_in.zig");
/// Settings ▸ Audio: devices, buffer, channels, compensation, test tone (R25).
pub const io_setup = engine.io_setup;
/// D139: Ableton Link (the SDK wrapper) and its audio-thread half.
pub const link = @import("link");
pub const LinkSync = engine.LinkSync;

test {
    _ = graph;
    _ = render;
    _ = record;
    _ = src;
    _ = automation;
    _ = export_;
    _ = heard;
    _ = @import("export_tests.zig");
    _ = graph.sched;
    _ = midi;
    _ = coremidi;
    _ = engine;
    _ = @import("tests.zig");
    _ = @import("fx_tests.zig"); // M5 FX
    _ = @import("eq2_tests.zig"); // EQ v2
    _ = @import("inst_tests.zig");
    _ = @import("station_tests.zig"); // D194 // native instruments
    _ = @import("specimen_seed_tests.zig"); // D125 seeded per-note randomness
    _ = @import("keep.zig"); // dropouts: audio kept in physical memory
    _ = @import("metronome.zig"); // Live workflow: the click
    _ = engine.io_setup;
    _ = @import("link_tests.zig"); // D139
}
