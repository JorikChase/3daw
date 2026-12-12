//! src/mcp — 3DAW's built-in MCP server (D13, D43; ported from experiments/R8-mcp-testing).
//!
//! App wiring (see docs/m1/WS-C.md):
//!   var mailbox: mcp.Mailbox = .{};
//!   const srv = try mcp.Server.start(gpa, io, &mailbox, .{ .tokens_json = tokens });
//!   var disc = try mcp.Discovery.create(io, null, srv.port);
//!   // every frame on the UI thread, after OS input, before animation/layout:
//!   _ = mcp.service(&mailbox, io, mcp.Host.of(App, &app), .{});
//!   // on exit: srv.stop(); disc.remove(io);
const std = @import("std");
pub const core = @import("core");

pub const codec = @import("codec.zig");
pub const host = @import("host.zig");
pub const server = @import("server.zig");
pub const discovery = @import("discovery.zig");
pub const client = @import("client.zig");
pub const bridge = @import("bridge.zig");

pub const Host = host.Host;
pub const Transport = host.Transport;
pub const Range = host.Range;
pub const ExportFormat = host.ExportFormat;
pub const ExportOpts = host.ExportOpts;
pub const TrackRender = host.TrackRender;
pub const Status = host.Status;
pub const AudioStatus = host.AudioStatus;
pub const AppStatus = host.AppStatus;
pub const Meter = host.Meter;
pub const SessionTrack = host.SessionTrack;
pub const ClickTarget = host.ClickTarget;
pub const ClickResult = host.ClickResult;
pub const KeyEvent = host.KeyEvent;
pub const WheelEvent = host.WheelEvent;
pub const CollabRequest = host.CollabRequest;
pub const Mods = host.Mods;
pub const Request = host.Request;
pub const Job = host.Job;
pub const Mailbox = host.Mailbox;
pub const Budget = host.Budget;
pub const service = host.service;
pub const completeLong = host.completeLong;
pub const completeLongJson = host.completeLongJson;
pub const JobStatus = host.JobStatus;
pub const DragRequest = host.DragRequest;
pub const max_drag_via = host.max_drag_via;
pub const PanelRequest = host.PanelRequest;
pub const InstRequest = host.InstRequest;
pub const ThemeRequest = host.ThemeRequest;
pub const LiveRequest = host.LiveRequest;
pub const HistoryRequest = host.HistoryRequest;
pub const MidiEvent = host.MidiEvent;
pub const AreaRequest = host.AreaRequest;
pub const RecordMode = host.RecordMode;
pub const EqRequest = host.EqRequest;
pub const TuneRequest = host.TuneRequest;
pub const DragResult = host.DragResult;

pub const Server = server.Server;
pub const Config = server.Config;
pub const Discovery = discovery.Discovery;
pub const writeProjectJson = codec.writeProjectJson;

/// `3daw mcp` subcommand: stdio bridge to a running instance.
pub const runStdioBridge = bridge.runStdio;

test {
    _ = codec;
    _ = host;
    _ = server;
    _ = discovery;
    _ = client;
    _ = bridge;
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(bridge);
    std.testing.refAllDecls(server);
    std.testing.refAllDecls(Server);
}
