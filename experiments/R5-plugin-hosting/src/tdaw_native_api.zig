//! SKETCH (R5) — the native 3DAW plugin API as a plugin author sees it (D11).
//! Not compiled into the experiment; `zig ast-check` only. See docs/research/R5-plugin-hosting.md §3.4.
//!
//! Proposal: a native 3DAW plugin is a CLAP binary (stable C ABI, MIT, already hosted natively by
//! our Zig CLAP host) built with this Zig SDK, plus 3DAW CLAP extensions:
//!   "com.3daw.mcp/1"      — the plugin declares MCP tools/resources; the host serves them (D13)
//!   "com.3daw.ui-tree/1"  — the plugin describes its UI as our widget tree; 3DAW draws it with
//!                           WebGPU (D9), so MCP can read and drive it like any other panel
//!   "com.3daw.crdt-state/1" — state as a keyed map instead of an opaque blob, so co-editing (D14)
//!                           merges per field instead of last-writer-wins on the whole plugin
//! In any other CLAP host the extensions are simply absent and the plugin still runs.
//! SPDX-License-Identifier: AGPL-3.0-or-later (SDK may be relicensed MIT later, see Open questions)
const std = @import("std");

// ------------------------------------------------------------------ what the author writes
pub const Example = struct {
    pub const descriptor: Descriptor = .{
        .id = "org.3daw.example.gain",
        .name = "Example Gain",
        .vendor = "3DAW",
        .version = "0.1.0",
        .features = &.{ .audio_effect, .utility },
    };

    pub const params = [_]Param{
        .{ .id = 1, .key = "gain", .name = "Gain", .min = -60, .max = 12, .default = 0, .unit = .db, .smoothing_ms = 5 },
        .{ .id = 2, .key = "phase", .name = "Invert", .kind = .toggle },
    };

    gain: f32 = 1.0,

    /// Main thread. Never on the audio thread.
    pub fn init(host: *Host) !Example {
        try host.mcp.registerTool(.{
            .name = "example_gain.match_loudness",
            .description = "Set gain so the clip's integrated LUFS hits a target",
            .input_schema = \\{"type":"object","properties":{"target_lufs":{"type":"number"}},"required":["target_lufs"]}
            ,
            .handler = matchLoudness, // runs on the UI thread (R8 rule), may queue param changes
        });
        return .{};
    }

    /// Audio thread. Sample-accurate events, no allocation, no locks, no syscalls.
    pub fn process(self: *Example, ctx: *const ProcessContext) Status {
        var ev = ctx.events();
        var frame: u32 = 0;
        while (frame < ctx.frames) {
            const until = ev.nextFrame() orelse ctx.frames;
            for (ctx.out, ctx.in) |o, i| for (frame..until) |f| {
                o[f] = i[f] * self.gain;
            };
            if (ev.next()) |e| switch (e) {
                .param => |p| if (p.id == 1) {
                    self.gain = std.math.pow(f32, 10, @as(f32, @floatCast(p.value)) / 20);
                },
                else => {},
            };
            frame = until;
        }
        return .@"continue";
    }

    pub fn latency(_: *const Example) u32 {
        return 0;
    }

    /// UI as data: 3DAW renders it (no native NSView), MCP sees every node by stable id.
    pub fn ui(_: *const Example, b: *UiBuilder) void {
        b.knob(.{ .id = "gain", .param = 1 });
        b.toggle(.{ .id = "phase", .param = 2 });
    }

    fn matchLoudness(ctx: *ToolContext, args: std.json.Value) ToolResult {
        _ = ctx;
        _ = args;
        return .{ .text = "ok" };
    }
};

// Export: generates clap_entry + the 3DAW extensions from the struct at comptime.
// pub const clap_entry = exportPlugin(Example);

// ------------------------------------------------------------------ SDK types (abridged)
pub const Feature = enum { audio_effect, instrument, note_effect, analyzer, utility };
pub const Descriptor = struct { id: []const u8, name: []const u8, vendor: []const u8, version: []const u8, features: []const Feature };
pub const Unit = enum { none, db, hz, ms, percent, semitones };
pub const Param = struct {
    id: u32, // stable forever: automation, CRDT and .als mapping key on it
    key: []const u8, // stable string id for MCP ("gain")
    name: []const u8,
    kind: enum { continuous, stepped, toggle, choice } = .continuous,
    min: f64 = 0,
    max: f64 = 1,
    default: f64 = 0,
    unit: Unit = .none,
    smoothing_ms: f32 = 0,
    modulatable: bool = true, // per-voice / per-note modulation (CLAP-style), feeds rack mod (D12)
};
pub const Status = enum { @"continue", continue_if_not_quiet, tail, sleep, @"error" };
pub const Event = union(enum) {
    param: struct { frame: u32, id: u32, value: f64 },
    param_mod: struct { frame: u32, id: u32, amount: f64, note_id: i32 },
    note_on: struct { frame: u32, key: u8, channel: u8, velocity: f32, note_id: i32 },
    note_off: struct { frame: u32, key: u8, channel: u8, velocity: f32, note_id: i32 },
    note_expression: struct { frame: u32, note_id: i32, kind: enum { tuning, pressure, brightness, pan, volume }, value: f64 },
    transport: struct { frame: u32, beat: f64, tempo: f64, playing: bool },
};
pub const EventIter = struct {
    pub fn nextFrame(_: *EventIter) ?u32 {
        return null;
    }
    pub fn next(_: *EventIter) ?Event {
        return null;
    }
};
pub const ProcessContext = struct {
    frames: u32,
    in: []const [*]const f32,
    out: []const [*]f32,
    steady_time: i64,
    pub fn events(_: *const ProcessContext) EventIter {
        return .{};
    }
};
pub const McpTool = struct {
    name: []const u8, // namespaced: "<plugin key>.<verb>"
    description: []const u8,
    input_schema: []const u8, // JSON Schema
    handler: *const fn (*ToolContext, std.json.Value) ToolResult,
};
pub const ToolContext = opaque {}; // gives: setParam (queued to audio), readState, host project read (scoped)
pub const ToolResult = struct { text: []const u8, is_error: bool = false };
pub const Host = struct {
    mcp: struct {
        pub fn registerTool(_: @This(), _: McpTool) !void {}
    } = .{},
    // latencyChanged(), requestRestart(), log(), threadCheck() — mirrors CLAP host extensions
};
pub const UiBuilder = struct {
    pub fn knob(_: *UiBuilder, _: struct { id: []const u8, param: u32 }) void {}
    pub fn toggle(_: *UiBuilder, _: struct { id: []const u8, param: u32 }) void {}
};
