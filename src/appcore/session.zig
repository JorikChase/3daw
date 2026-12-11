//! Session view (D75), shared app side: launching from MCP and the UI, session → arrangement
//! capture, recording into a slot. Launching is a transport action (not an undo step): it goes to
//! the engine, which starts clips on the song-time grid (quantised, sample-accurate). Captures
//! and recorded slot clips are commands (`capture_session`, `add_session_clip`), so they undo and
//! sync like any edit. (Desktop: src/app/session_ctl.zig maps MCP onto this and reports status.)
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const Core = @import("core.zig").Core;

const P = core.project;
const S = P.session;
const Id = core.Id;
const Tick = core.Tick;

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
    /// Slots being recorded into (Live's Session Record records every armed track at once).
    recs: [16]SlotRec = undefined,
    n_rec: u8 = 0,

    pub fn first(s: *const State) ?SlotRec {
        return if (s.n_rec > 0) s.recs[0] else null;
    }
    pub fn recFor(s: *State, track: Id) ?*SlotRec {
        for (s.recs[0..s.n_rec]) |*r| if (r.track == track) return r;
        return null;
    }
    pub fn dropRec(s: *State, track: Id) void {
        for (s.recs[0..s.n_rec], 0..) |r, i| if (r.track == track) {
            s.recs[i] = s.recs[s.n_rec - 1];
            s.n_rec -= 1;
            return;
        };
    }

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.open.deinit(gpa);
        s.spans.deinit(gpa);
    }

    pub fn reset(s: *State, gpa: std.mem.Allocator) void {
        s.deinit(gpa);
        s.* = .{};
    }
};

pub fn cmd(c: *Core, x: engine.SessionCmd) !void {
    try c.eng.transport(.{ .session = x });
}

/// The next global quantisation line at or after `t` (song ticks).
fn nextLine(c: *const Core, t: Tick) Tick {
    const p = c.project;
    return S.quantStart(t, S.quantTicks(S.resolve(.global, p.launch_quant), p.beats_per_bar));
}

pub fn launch(c: *Core, clip: Id, release: bool) !void {
    const p = c.project;
    const slot = S.slotOf(p, clip) orelse return error.NotFound;
    const track = p.tracks.items[slot.track].id;
    if (c.sess.recFor(track) != null and !release) try finishRecording(c);
    try cmd(c, .{ .launch = .{ .track = track, .clip = clip, .release = release } });
}

pub fn stopTrack(c: *Core, track: Id) !void {
    _ = c.project.trackIndex(track) orelse return error.NotFound;
    try cmd(c, .{ .launch = .{ .track = track, .clip = 0 } });
}

pub fn sceneLaunch(c: *Core, scene: Id) !void {
    const si = S.sceneIndex(c.project, scene) orelse return error.NotFound;
    try cmd(c, .{ .scene = @intCast(si) });
}

pub fn setCapture(c: *Core, on: bool) !void {
    if (!on and c.sess.capture) {
        const st = c.eng.snapshot();
        for (c.sess.open.items) |o| try closeSpan(c, o, st.playhead_sample);
        c.sess.open.clearRetainingCapacity();
        try flush(c);
    }
    c.sess.capture = on;
}

/// Start recording into (track, scene), or finish the recording running there.
pub fn slotRecord(c: *Core, track: Id, scene: Id) !void {
    const p = c.project;
    if (c.sess.n_rec > 0) {
        if (c.sess.recFor(track)) |r| if (r.scene == scene) return finishRecording(c);
        return error.BadValue; // one recording at a time (Session Record starts several together)
    }
    const ti = p.trackIndex(track) orelse return error.NotFound;
    _ = S.sceneIndex(p, scene) orelse return error.NotFound;
    if (p.tracks.items[ti].role != .normal) return error.BadValue;
    if (S.slotClip(p, ti, scene) != null) return error.BadValue; // slot taken
    if (!p.tracks.items[ti].arm) _ = try c.apply(.{ .set_track_arm = .{ .track = track, .on = true } }, 0);
    const st = c.eng.snapshot();
    const start = if (st.playing) nextLine(c, st.playhead) else st.playhead;
    if (!st.recording) try c.host.vt.record(c.host.ctx);
    c.sess.recs[0] = .{ .track = track, .scene = scene, .start = start };
    c.sess.n_rec = 1;
    c.say(.info, "Recording into the slot", .{});
}

/// Live's Session Record button: every armed track records a new clip into `scene` (null = the
/// first scene); when a slot there is taken the next scene down with all of them free is used,
/// and with none free a new scene is added at the end. Pressed while recording: the clips end on
/// the next quantisation line and play on (Live: "the new clips continue playing").
pub fn sessionRecord(c: *Core, scene: ?Id) !void {
    if (c.sess.n_rec > 0) return finishRecording(c);
    const p = c.project;
    var armed: [16]usize = undefined;
    var na: usize = 0;
    for (p.tracks.items, 0..) |*t, i| if (t.arm and t.role == .normal and na < armed.len) {
        armed[na] = i;
        na += 1;
    };
    if (na == 0) return c.say(.warn, "Session Record: arm a track first", .{});
    const from: usize = if (scene) |sid| S.sceneIndex(p, sid) orelse 0 else 0;
    var target: ?Id = null;
    var si = from;
    while (si < p.scenes.items.len) : (si += 1) {
        const sid = p.scenes.items[si].id;
        const free = for (armed[0..na]) |ti| {
            if (S.slotClip(p, ti, sid) != null) break false;
        } else true;
        if (free) {
            target = sid;
            break;
        }
    }
    if (target == null) { // Live adds a scene when the slots are taken
        const r = try c.apply(.{ .add_scene = .{} }, 0);
        target = r.created;
    }
    const st = c.eng.snapshot();
    const start = if (st.playing) nextLine(c, st.playhead) else st.playhead;
    for (armed[0..na]) |ti| {
        c.sess.recs[c.sess.n_rec] = .{ .track = c.project.tracks.items[ti].id, .scene = target.?, .start = start };
        c.sess.n_rec += 1;
    }
    if (!st.recording) try c.host.vt.record(c.host.ctx);
    c.say(.info, "Session Record: {d} track(s) into scene {d}", .{ na, (S.sceneIndex(c.project, target.?) orelse 0) + 1 });
}

fn finishRecording(c: *Core) !void {
    if (c.sess.n_rec == 0 or c.sess.recs[0].stop != null) return;
    const st = c.eng.snapshot();
    const stop = @max(nextLine(c, st.playhead + 1), c.sess.recs[0].start + 1);
    for (c.sess.recs[0..c.sess.n_rec]) |*r| r.stop = stop;
}

/// Every frame: capture spans, end a slot recording on its line.
pub fn poll(c: *Core) void {
    var evs: [128]engine.SessEvent = undefined;
    while (true) {
        const n = c.eng.drainSession(&evs);
        for (evs[0..n]) |ev| onEvent(c, ev) catch |e| std.log.err("session capture: {t}", .{e});
        if (n < evs.len) break;
    }
    flush(c) catch |e| std.log.err("session capture not written: {t}", .{e});
    if (c.sess.n_rec > 0) if (c.sess.recs[0].stop) |stop| if (!c.sess.recs[0].ended) {
        const st = c.eng.snapshot();
        if (st.recording and st.playhead < stop) return;
        if (st.recording) c.eng.transport(.rec_off) catch return;
        for (c.sess.recs[0..c.sess.n_rec]) |*r| r.ended = true;
    };
}

fn onEvent(c: *Core, ev: engine.SessEvent) !void {
    if (!c.sess.capture) return;
    const s = &c.sess;
    var i: usize = 0;
    while (i < s.open.items.len) {
        if (s.open.items[i].track == ev.track) {
            try closeSpan(c, s.open.items[i], ev.pos);
            _ = s.open.swapRemove(i);
        } else i += 1;
    }
    if (ev.clip != 0) try s.open.append(c.gpa, .{ .track = ev.track, .clip = ev.clip, .pos = ev.pos, .lpos = ev.lpos });
}

fn closeSpan(c: *Core, o: Open, end_pos: i64) !void {
    const p = c.project;
    const sr = c.eng.sample_rate;
    const tk = struct {
        fn f(x: i64, bpm: f64, rate: f64) Tick {
            return core.time.sampleToTick(@floatFromInt(x), bpm, rate);
        }
    }.f;
    const start = tk(o.pos, p.tempo_bpm, sr);
    const len = tk(end_pos, p.tempo_bpm, sr) - start;
    if (len <= 0 or S.slotOf(p, o.clip) == null) return;
    try c.sess.spans.append(c.gpa, .{ .clip = o.clip, .start = start, .length = len, .phase = tk(o.lpos, p.tempo_bpm, sr) });
}

fn flush(c: *Core) !void {
    const s = &c.sess;
    if (s.spans.items.len == 0) return;
    defer s.spans.clearRetainingCapacity();
    _ = try c.apply(.{ .capture_session = .{ .spans = s.spans.items } }, 0);
    c.say(.info, "Captured {d} session clip(s) into the arrangement", .{s.spans.items.len});
}

/// A finished audio take on the recording slot's track → that slot's clip (the `add_clip` the
/// take made becomes `add_session_clip`, trimmed to the grid lines). False: not ours.
pub fn slotTake(c: *Core, x: *P.Command) bool {
    if (x.* != .add_clip) return false;
    const r = (c.sess.recFor(x.add_clip.track) orelse return false).*;
    const ac = x.add_clip;
    const p = c.project;
    const m = p.findMedia(ac.media) orelse return false;
    const stop = r.stop orelse ac.start + ac.length;
    const len = @min(stop, ac.start + ac.length) - r.start;
    if (len <= 0 or r.start < ac.start) {
        c.sess.dropRec(r.track);
        return false; // too short: keep it as an arrangement clip
    }
    const frames: u64 = @intFromFloat(@round(core.time.tickToSample(r.start - ac.start, p.tempo_bpm, m.sample_rate)));
    x.* = .{ .add_session_clip = .{ .track = r.track, .scene = r.scene, .media = ac.media, .offset = frames, .length = len, .name = ac.name } };
    return true;
}

/// A finished MIDI take on the recording slot's track → that slot's clip with the notes that
/// fall inside it. True when handled.
pub fn slotMidiTake(c: *Core, t: anytype) bool {
    const r = (c.sess.recFor(t.track) orelse return false).*;
    c.sess.dropRec(r.track);
    const stop = r.stop orelse t.end;
    const len = @min(stop, t.end) - r.start;
    if (len <= 0) return false;
    const group = 0x534c_4f54_0000_0000 | (c.project.revision & 0xffff_ffff); // "SLOT"
    const added = c.applyGrouped(.{ .add_session_clip = .{ .track = r.track, .scene = r.scene, .length = len, .name = core.Name.from("Recorded") } }, group, false) catch |e| {
        std.log.err("recorded slot clip not added: {t}", .{e});
        return false;
    };
    var notes: usize = 0;
    for (t.notes) |n| {
        const tick = n.tick + (t.start - r.start);
        if (tick < 0 or tick >= len) continue;
        _ = c.applyGrouped(.{ .add_note = .{ .clip = added.created, .tick = tick, .length = n.length, .key = n.key, .velocity = @max(n.velocity, 1.0 / 127.0) } }, group, false) catch continue;
        notes += 1;
    }
    c.host.vt.publish(c.host.ctx, false);
    launchRecorded(c, r.track, added.created);
    c.say(.info, "Recorded {d} note(s) into the slot", .{notes});
    return true;
}

/// The slot clip just recorded plays on (at its quantisation).
pub fn launchRecorded(c: *Core, track: Id, clip: Id) void {
    c.sess.dropRec(track);
    c.host.vt.publish(c.host.ctx, false);
    cmd(c, .{ .launch = .{ .track = track, .clip = clip } }) catch {};
}
