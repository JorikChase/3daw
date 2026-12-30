//! 3DAW core: shared types every module builds on. Frozen interface for M1 workstreams;
//! changes go through the integrator (docs/M1_PLAN.md).
pub const time = @import("time.zig");
pub const rt = @import("rt.zig");
pub const project = @import("project.zig");
pub const fx = project.fx;
/// D194: the Synth Station's parameters.
pub const station = project.station;
pub const genome = @import("genome.zig");
/// Live-style arrangement edits composed of Commands (docs/live-workflow.md).
pub const arrange = @import("arrange.zig");
/// D121 track reordering and group tracks as in Live.
pub const tracks = @import("tracks.zig");
/// D111 render dialog options (⌘R).
pub const render_opts = @import("render_opts.zig");
/// The collab document schema (R6), shared by collab and the history (R27).
pub const schema = @import("schema.zig");
/// R27: the project history (op DAG, persistence, tiers).
pub const history = @import("history/root.zig");

pub const Tick = time.Tick;
pub const Id = project.Id;
pub const MediaId = project.MediaId;
pub const Name = project.Name;
pub const Project = project.Project;
pub const Track = project.Track;
pub const Clip = project.Clip;
pub const Device = project.Device;
pub const EqBand = project.EqBand;
pub const Command = project.Command;
pub const History = project.History;
pub const ViewMode = project.ViewMode;
pub const ParamAddr = project.ParamAddr;
pub const AutoLane = project.AutoLane;
pub const AutoPoint = project.AutoPoint;
pub const Modulator = project.Modulator;
pub const Route = project.Route;
pub const MidiClip = project.MidiClip;
pub const Note = project.Note;
pub const Block = project.Block;
pub const blocks = project.blocks;
pub const FxClip = project.FxClip;
pub const fx_layer = project.fx_layer;
pub const curves = project.curves;
pub const TrackKind = project.TrackKind;

test {
    _ = time;
    _ = rt;
    _ = project;
    _ = fx;
    _ = station;
    _ = station.waves;
    _ = project.station_curves;
    _ = project.auto_takes;
    _ = project.session;
    _ = project.blocks;
    _ = project.fx_layer;
    _ = arrange;
    _ = tracks;
    _ = render_opts;
    _ = schema;
    _ = history;
    _ = genome;
}
