//! D139: Ableton Link, app side (the audio-thread half is src/engine/linksync.zig). Once a
//! frame on the UI thread, with the SDK's app path (`captureApp` / `commitApp`):
//!
//!   * tempo both ways: a tempo edited here goes to the session (an undo step, as any edit); a
//!     peer's tempo becomes the project's without an undo step (D146), and an undo / redo of
//!     something else does not take it back (`afterHistory`);
//!   * the quantum follows the time signature (a bar);
//!   * the peer count: in the control bar's Link switch ("1 Link", as Live) and on the status
//!     line when it changes;
//!   * headless (`--no-audio`): while Link is on, the engine runs on the Link clock here, so
//!     two headless 3DAWs play in phase (usertests; there is no device to clock it).
//!
//! On / off and Start Stop Sync are Settings ▸ Link (saved in settings.zon) and the switch.
const std = @import("std");
const engine = @import("engine");
const ui = @import("ui");
const mcp = @import("mcp");
const App = @import("app.zig").App;

const T = ui.types;
const link = engine.link;
const lm = link.math;
const Stringify = std.json.Stringify;

pub const State = struct {
    sync: ?*engine.LinkSync = null,
    /// App-path session state (UI thread).
    st: ?link.SessionState = null,
    tempo: lm.TempoSync = .{},
    on: bool = false,
    start_stop: bool = false,
    peers: u64 = 0,
    /// D146: the project's tempo is the session's, taken from a peer since the last tempo
    /// change made here (an undo / redo must not take it back).
    peer_tempo: bool = false,
    /// Headless clock: session time of the next block, µs (0 = not running).
    clock_us: f64 = 0,
    out: [2][256]f32 = undefined,
};

pub fn init(app: *App, on: bool, start_stop: bool) void {
    const s = &app.lk;
    if (!link.available) return;
    const sync = engine.LinkSync.create(app.gpa, app.project.tempo_bpm) catch |e| {
        std.log.warn("link: unavailable ({t})", .{e});
        return;
    };
    s.st = link.SessionState.create() catch {
        sync.destroy(app.gpa);
        return;
    };
    s.sync = sync;
    sync.setQuantum(app.project.beats_per_bar);
    app.engine.setLink(sync);
    setStartStop(app, start_stop);
    if (on) setOn(app, true);
}

/// After the engine is gone (its audio thread reads `sync`).
pub fn deinit(app: *App) void {
    const s = &app.lk;
    if (s.st) |*st| st.destroy();
    s.st = null;
    if (s.sync) |l| l.destroy(app.gpa);
    s.sync = null;
}

pub fn setOn(app: *App, on: bool) void {
    const s = &app.lk;
    const l = s.sync orelse return;
    if (on == s.on) return;
    s.on = on;
    if (on) {
        // our tempo first: alone it stands; joining a session, the session's wins
        const st = s.st.?;
        l.link.captureApp(st);
        st.setTempo(app.project.tempo_bpm, l.link.clockMicros());
        l.link.commitApp(st);
        s.tempo.reset(app.project.tempo_bpm);
        s.peers = 0;
        l.link.enable(true);
        l.on.store(true, .release);
        app.say("Link on: tempo and beat shared with Link apps on this network", .{});
    } else {
        l.on.store(false, .release);
        l.link.enable(false);
        s.clock_us = 0;
        app.say("Link off: the tempo is this project's own", .{});
    }
}

pub fn setStartStop(app: *App, on: bool) void {
    const s = &app.lk;
    s.start_stop = on;
    const l = s.sync orelse return;
    l.link.enableStartStopSync(on);
    l.start_stop.store(on, .release);
}

/// Settings ▸ Link and the control bar's switch.
pub fn apply(app: *App, r: T.SettingsReq) void {
    switch (r) {
        .link => |on| if (app.lk.sync == null) {
            app.say("Link is not in this build (run src/link/fetch-deps.sh, then build again)", .{});
        } else setOn(app, on),
        .link_start_stop => |on| {
            setStartStop(app, on);
            app.say("Link Start Stop Sync {s}", .{if (on) "on: Play and Stop are shared with the session" else "off"});
        },
        else => {},
    }
}

pub fn poll(app: *App) void {
    const s = &app.lk;
    const l = s.sync orelse return;
    if (!s.on) return;
    l.setQuantum(app.project.beats_per_bar);
    const st = s.st.?;
    l.link.captureApp(st);
    if (app.core.nudge == 0) switch (s.tempo.step(app.project.tempo_bpm, st.tempo())) {
        .push => |bpm| {
            st.setTempo(bpm, l.link.clockMicros());
            l.link.commitApp(st);
            s.peer_tempo = false;
        },
        .pull => |bpm| {
            // D146: not an undo step (the tempo is the session's, not an edit made here)
            _ = app.applyUntracked(.{ .set_tempo = .{ .bpm = bpm } }) catch |e| std.log.warn("link: tempo {d:.2} not applied ({t})", .{ bpm, e });
            s.peer_tempo = true;
        },
        .none => {},
    };
    const n = l.link.peers();
    if (n != s.peers) {
        s.peers = n;
        app.say("Link: {d} {s} connected", .{ n, if (n == 1) "app" else "apps" });
        std.log.info("link: {d} peer(s)", .{n});
    }
    if (!app.audio_running) headlessClock(app, l) else s.clock_us = 0;
}

/// D146: after an undo / redo. A peer's tempo is not an undo step, so a step taken back from
/// before it would also take the tempo back (and send that to the session): while the tempo
/// is a peer's, it stays. A tempo set here and undone goes back (and to the session), as before.
pub fn afterHistory(app: *App) void {
    const s = &app.lk;
    if (!s.on or !s.peer_tempo or s.sync == null) return;
    const want = s.tempo.project; // the peer's tempo as the project took it
    if (@abs(app.project.tempo_bpm - want) <= lm.tempo_eps) return;
    _ = app.applyUntracked(.{ .set_tempo = .{ .bpm = want } }) catch |e| std.log.warn("link: tempo {d:.2} not kept ({t})", .{ want, e });
}

/// No device (`--no-audio`): run the engine on the Link clock, a block at a time, up to now.
fn headlessClock(app: *App, l: *engine.LinkSync) void {
    const s = &app.lk;
    const now: f64 = @floatFromInt(l.link.clockMicros());
    const n = s.out[0].len;
    const blk_us = @as(f64, @floatFromInt(n)) * 1e6 / app.engine.sample_rate;
    if (s.clock_us == 0 or now - s.clock_us > 250_000) s.clock_us = now; // start, or after a stall: no burst
    app.syncEngine() catch {};
    while (s.clock_us + blk_us <= now) {
        app.engine.processCycleLinkAt(@intFromFloat(@round(s.clock_us)), &.{}, &s.out[0], &s.out[1]);
        s.clock_us += blk_us;
    }
}

pub fn fillStatus(app: *App, out: *T.Status) void {
    const s = &app.lk;
    const l = s.sync orelse return;
    out.link = .{ .available = true, .on = s.on, .start_stop = s.start_stop, .peers = @intCast(@min(s.peers, std.math.maxInt(u32))), .waiting = l.waiting.load(.acquire) };
}

/// MCP `transport_link`: switch Link / Start Stop Sync, then report the session.
pub fn mcpRequest(app: *App, on: ?bool, start_stop: ?bool, drift_ms: ?f64, s: *Stringify) !void {
    const k = &app.lk;
    if (start_stop) |x| apply(app, .{ .link_start_stop = x });
    if (on) |x| apply(app, .{ .link = x });
    if (on != null or start_stop != null) @import("settings_ctl.zig").save(app);
    if (drift_ms) |d| if (k.sync) |l| if (std.math.isFinite(d)) l.inject_us.store(@intFromFloat(std.math.clamp(d, -10_000, 10_000) * 1000), .release);
    poll(app);
    const l = k.sync orelse return s.write(.{ .available = false, .on = false, .why = "no Link SDK in this build (src/link/fetch-deps.sh)" });
    const st = k.st.?;
    l.link.captureApp(st);
    const now = l.link.clockMicros();
    const q = l.quantum();
    const snap = app.engine.snapshot();
    const tpq: f64 = @floatFromInt(engine.core.time.ticks_per_quarter);
    try s.write(.{
        .available = true,
        .on = k.on,
        .start_stop = k.start_stop,
        .peers = l.link.peers(),
        .tempo = app.project.tempo_bpm,
        .session_tempo = st.tempo(),
        .quantum = q,
        .session_playing = st.isPlaying(),
        .playing = snap.playing,
        .waiting = l.waiting.load(.acquire),
        .clock_us = now,
        .session_beat = st.beatAtTime(now, q),
        .session_phase = st.phaseAtTime(now, q),
        .beat = @as(f64, @floatFromInt(snap.playhead)) / tpq,
        .last_local_beat = l.localBeat(),
        .last_session_beat = l.linkBeat(),
        .last_beat_at_us = l.beat_at_us.load(.acquire),
        .phase_err_us = l.phase_err_us.load(.acquire),
        .corrections = l.corrections.load(.acquire),
        .glides = l.glides.load(.acquire),
        .jumps = l.jumps.load(.acquire),
        .trim_ppm = l.trim_ppm.load(.acquire),
        .headless_clock = !app.audio_running and k.on,
    });
}
