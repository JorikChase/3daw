//! Session view (D75), desktop side: MCP's session transport mapped onto the shared core
//! (src/appcore/session.zig: launching, capture, recording into a slot) and the per-track
//! session status MCP reports.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const mcp = @import("mcp");
const appcore = @import("appcore");
const App = @import("app.zig").App;

const S = appcore.session;

/// Status buffer for `mcp.Status.session` (kept here: MCP-only).
var status_buf: [engine.max_tracks]mcp.SessionTrack = undefined;

pub fn transport(app: *App, t: mcp.Transport) !void {
    const c = &app.core;
    switch (t) {
        .clip_launch => |l| try S.launch(c, l.clip, l.release),
        .track_stop => |track| try S.stopTrack(c, track),
        .scene_launch => |scene| try S.sceneLaunch(c, scene),
        .session_stop_all => try S.cmd(c, .stop_all),
        .back_to_arrangement => try S.cmd(c, .back_to_arrangement),
        .session_capture => |on| try S.setCapture(c, on),
        .slot_record => |r| try S.slotRecord(c, r.track, r.scene),
        else => unreachable,
    }
}

/// Per-track session state for MCP, from an engine snapshot.
pub fn status(app: *App, st: *const engine.Status, out: *mcp.Status) void {
    var n: usize = 0;
    var any = false;
    for (st.trackMeters()) |m| {
        const x = m.sess;
        any = any or x.override;
        if (!x.override and x.clip == 0 and x.queued == 0 and !x.queued_stop) continue;
        status_buf[n] = .{
            .track = m.id,
            .playing = if (x.clip != 0) x.clip else null,
            .queued = if (x.queued != 0) x.queued else null,
            .queued_stop = x.queued_stop,
            .phase = x.phase,
            .on_session = x.override,
        };
        n += 1;
    }
    out.session = status_buf[0..n];
    out.back_to_arrangement = any;
    out.session_capture = app.core.sess.capture;
    if (app.core.sess.first()) |r| out.slot_recording = .{ .track = r.track, .scene = r.scene };
}
