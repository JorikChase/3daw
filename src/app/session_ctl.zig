//! Session view (D75), app side: launching from MCP and the UI, session → arrangement capture,
//! recording into a slot. Launching is a transport action (not an undo step): it goes to the
//! engine, which starts clips on the song-time grid. Captures and recorded slot clips are
//! commands (`capture_session`, `add_session_clip`), so they undo and sync like any edit.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const mcp = @import("mcp");
const App = @import("app.zig").App;

const P = core.project;
const S = P.session;
const Id = core.Id;
const Tick = core.Tick;
const none = P.none;

const Open = struct { track: Id, clip: Id, pos: i64, lpos: i64 };

pub const SlotRec = struct {
    track: Id,
    scene: Id,
    /// Song tick where the slot clip starts (a grid line at or after the press).
    start: Tick,
    /// Where it ends (set by the second press: the next grid line); null = still recording.
    stop: ?Tick = null,
    /// `rec_off` sent: the take is on its way.
    ended: bool = false,
};

pub const State = struct {
    capture: bool = false,
    open: std.ArrayList(Open) = .empty,
    spans: std.ArrayList(S.cmd.Span) = .empty,
    rec: ?SlotRec = null,
    status: [engine.max_tracks]mcp.SessionTrack = undefined,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.open.deinit(gpa);
        s.spans.deinit(gpa);
    }
};

fn engineCmd(app: *App, c: engine.SessionCmd) !void {
    try app.engine.transport(.{ .session = c });
}

/// The next global quantisation line at or after `t` (song ticks).
fn nextLine(app: *const App, t: Tick) Tick {
    const p = &app.project;
    return S.quantStart(t, S.quantTicks(S.resolve(.global, p.launch_quant), p.beats_per_bar));
}

pub fn transport(app: *App, t: mcp.Transport) !void {
    const p = &app.project;
    switch (t) {
        .clip_launch => |l| {
            const slot = S.slotOf(p, l.clip) orelse return error.NotFound;
            const track = p.tracks.items[slot.track].id;
            if (app.sess.rec) |r| if (r.track == track and !l.release) try finishRecording(app);
            try engineCmd(app, .{ .launch = .{ .track = track, .clip = l.clip, .release = l.release } });
        },
        .track_stop => |track| {
            _ = p.trackIndex(track) orelse return error.NotFound;
            try engineCmd(app, .{ .launch = .{ .track = track, .clip = 0 } });
        },
        .scene_launch => |scene| {
            const si = S.sceneIndex(p, scene) orelse return error.NotFound;
            try engineCmd(app, .{ .scene = @intCast(si) });
        },
        .session_stop_all => try engineCmd(app, .stop_all),
        .back_to_arrangement => try engineCmd(app, .back_to_arrangement),
        .session_capture => |on| {
            if (!on and app.sess.capture) {
                const st = app.engine.snapshot();
                for (app.sess.open.items) |o| try closeSpan(app, o, st.playhead_sample);
                app.sess.open.clearRetainingCapacity();
                try flush(app);
            }
            app.sess.capture = on;
        },
        .slot_record => |r| try slotRecord(app, r.track, r.scene),
        else => unreachable,
    }
}

/// Start recording into (track, scene), or finish the recording running there.
pub fn slotRecord(app: *App, track: Id, scene: Id) !void {
    const p = &app.project;
    if (app.sess.rec) |r| {
        if (r.track == track and r.scene == scene) return finishRecording(app);
        return error.BadValue; // one slot at a time
    }
    const ti = p.trackIndex(track) orelse return error.NotFound;
    _ = S.sceneIndex(p, scene) orelse return error.NotFound;
    if (p.tracks.items[ti].role != .normal) return error.BadValue;
    if (S.slotClip(p, ti, scene) != null) return error.BadValue; // slot taken
    if (!p.tracks.items[ti].arm) _ = try app.applyCommand(.{ .set_track_arm = .{ .track = track, .on = true } });
    const st = app.engine.snapshot();
    const start = if (st.playing) nextLine(app, st.playhead) else st.playhead;
    if (!st.recording) try app.engine.transport(.record);
    app.sess.rec = .{ .track = track, .scene = scene, .start = start };
    app.say("Recording into the slot", .{});
}

fn finishRecording(app: *App) !void {
    const r = &(app.sess.rec orelse return);
    if (r.stop != null) return;
    const st = app.engine.snapshot();
    r.stop = @max(nextLine(app, st.playhead + 1), r.start + 1);
}

/// Every frame: capture spans, end a slot recording on its line.
pub fn poll(app: *App) void {
    var evs: [128]engine.SessEvent = undefined;
    while (true) {
        const n = app.engine.drainSession(&evs);
        for (evs[0..n]) |ev| onEvent(app, ev) catch |e| std.log.err("session capture: {t}", .{e});
        if (n < evs.len) break;
    }
    flush(app) catch |e| std.log.err("session capture not written: {t}", .{e});
    if (app.sess.rec) |*r| if (r.stop) |stop| if (!r.ended) {
        const st = app.engine.snapshot();
        if (!st.recording) {
            r.ended = true;
        } else if (st.playhead >= stop) {
            app.engine.transport(.rec_off) catch return;
            r.ended = true;
        }
    };
}

fn onEvent(app: *App, ev: engine.SessEvent) !void {
    if (!app.sess.capture) return;
    const s = &app.sess;
    var i: usize = 0;
    while (i < s.open.items.len) {
        if (s.open.items[i].track == ev.track) {
            try closeSpan(app, s.open.items[i], ev.pos);
            _ = s.open.swapRemove(i);
        } else i += 1;
    }
    if (ev.clip != 0) try s.open.append(app.gpa, .{ .track = ev.track, .clip = ev.clip, .pos = ev.pos, .lpos = ev.lpos });
}

fn closeSpan(app: *App, o: Open, end_pos: i64) !void {
    const p = &app.project;
    const sr = app.engine.sample_rate;
    const tk = struct {
        fn f(x: i64, bpm: f64, rate: f64) Tick {
            return core.time.sampleToTick(@floatFromInt(x), bpm, rate);
        }
    }.f;
    const start = tk(o.pos, p.tempo_bpm, sr);
    const len = tk(end_pos, p.tempo_bpm, sr) - start;
    if (len <= 0 or S.slotOf(p, o.clip) == null) return;
    try app.sess.spans.append(app.gpa, .{ .clip = o.clip, .start = start, .length = len, .phase = tk(o.lpos, p.tempo_bpm, sr) });
}

fn flush(app: *App) !void {
    const s = &app.sess;
    if (s.spans.items.len == 0) return;
    defer s.spans.clearRetainingCapacity();
    _ = try app.applyCommand(.{ .capture_session = .{ .spans = s.spans.items } });
    app.say("Captured {d} session clip(s) into the arrangement", .{s.spans.items.len});
}

/// A finished audio take on the recording slot's track → that slot's clip (the `add_clip` the
/// take made becomes `add_session_clip`, trimmed to the grid lines). False: not ours.
pub fn slotTake(app: *App, cmd: *P.Command) bool {
    const r = app.sess.rec orelse return false;
    if (cmd.* != .add_clip or cmd.add_clip.track != r.track) return false;
    const ac = cmd.add_clip;
    const p = &app.project;
    const m = p.findMedia(ac.media) orelse return false;
    const stop = r.stop orelse ac.start + ac.length;
    const len = @min(stop, ac.start + ac.length) - r.start;
    if (len <= 0 or r.start < ac.start) {
        app.sess.rec = null;
        return false; // too short: keep it as an arrangement clip
    }
    const frames: u64 = @intFromFloat(@round(core.time.tickToSample(r.start - ac.start, p.tempo_bpm, m.sample_rate)));
    cmd.* = .{ .add_session_clip = .{ .track = r.track, .scene = r.scene, .media = ac.media, .offset = frames, .length = len, .name = ac.name } };
    return true;
}

/// A finished MIDI take on the recording slot's track → that slot's clip with the notes that
/// fall inside it. True when handled.
pub fn slotMidiTake(app: *App, t: anytype) bool {
    const r = app.sess.rec orelse return false;
    if (t.track != r.track) return false;
    app.sess.rec = null;
    const stop = r.stop orelse t.end;
    const len = @min(stop, t.end) - r.start;
    if (len <= 0) return false;
    const group = 0x534c_4f54_0000_0000 | (app.project.revision & 0xffff_ffff); // "SLOT"
    const c = app.applyGrouped(.{ .add_session_clip = .{ .track = r.track, .scene = r.scene, .length = len, .name = core.Name.from("Recorded") } }, group, false) catch |e| {
        std.log.err("recorded slot clip not added: {t}", .{e});
        return false;
    };
    var notes: usize = 0;
    for (t.notes) |n| {
        const tick = n.tick + (t.start - r.start);
        if (tick < 0 or tick >= len) continue;
        _ = app.applyGrouped(.{ .add_note = .{ .clip = c.created, .tick = tick, .length = n.length, .key = n.key, .velocity = @max(n.velocity, 1.0 / 127.0) } }, group, false) catch continue;
        notes += 1;
    }
    app.syncEngine() catch {};
    launchRecorded(app, r.track, c.created);
    app.say("Recorded {d} note(s) into the slot", .{notes});
    return true;
}

/// The slot clip just recorded plays on (at its quantisation).
pub fn launchRecorded(app: *App, track: Id, clip: Id) void {
    app.sess.rec = null;
    app.syncEngine() catch {};
    engineCmd(app, .{ .launch = .{ .track = track, .clip = clip } }) catch {};
}

/// Per-track session state for MCP / the UI, from an engine snapshot.
pub fn status(app: *App, st: *const engine.Status, out: *mcp.Status) void {
    var n: usize = 0;
    var any = false;
    for (st.trackMeters()) |m| {
        const x = m.sess;
        any = any or x.override;
        if (!x.override and x.clip == 0 and x.queued == 0 and !x.queued_stop) continue;
        app.sess.status[n] = .{
            .track = m.id,
            .playing = if (x.clip != 0) x.clip else null,
            .queued = if (x.queued != 0) x.queued else null,
            .queued_stop = x.queued_stop,
            .phase = x.phase,
            .on_session = x.override,
        };
        n += 1;
    }
    out.session = app.sess.status[0..n];
    out.back_to_arrangement = any;
    out.session_capture = app.sess.capture;
    if (app.sess.rec) |r| out.slot_recording = .{ .track = r.track, .scene = r.scene };
}
