//! D139: Ableton Link (tempo, beat phase and start/stop shared between apps on a network) through
//! Ableton's own open-source Link SDK (GPL-2.0-or-later, https://github.com/Ableton/link), fetched
//! by src/link/fetch-deps.sh and compiled from its `abl_link` C binding by build_part.zig.
//!
//! `available` is false when the SDK was not fetched, and on the web build (a browser cannot
//! join a Link session: no UDP multicast); then `Link.create` fails with `error.Unavailable`
//! and the UI keeps its explanatory switch.
//!
//! Threads (the SDK's rules): `captureAudio` / `commitAudio` only on the audio thread, with a
//! `SessionState` made beforehand (they neither allocate nor lock); `captureApp` /
//! `commitApp` on any other thread. Times are the Link clock's microseconds (`clockMicros`);
//! beats are quarter notes; the quantum is the bar length in beats.
const std = @import("std");
const build = @import("link_build");

pub const available = build.available;
pub const math = @import("math.zig");

const c = if (available) struct {
    pub const Handle = extern struct { impl: ?*anyopaque };
    pub const State = extern struct { impl: ?*anyopaque };
    pub extern fn abl_link_create(bpm: f64) Handle;
    pub extern fn abl_link_destroy(l: Handle) void;
    pub extern fn abl_link_is_enabled(l: Handle) bool;
    pub extern fn abl_link_enable(l: Handle, on: bool) void;
    pub extern fn abl_link_is_start_stop_sync_enabled(l: Handle) bool;
    pub extern fn abl_link_enable_start_stop_sync(l: Handle, on: bool) void;
    pub extern fn abl_link_num_peers(l: Handle) u64;
    pub extern fn abl_link_clock_micros(l: Handle) i64;
    pub extern fn abl_link_create_session_state() State;
    pub extern fn abl_link_destroy_session_state(s: State) void;
    pub extern fn abl_link_capture_audio_session_state(l: Handle, s: State) void;
    pub extern fn abl_link_commit_audio_session_state(l: Handle, s: State) void;
    pub extern fn abl_link_capture_app_session_state(l: Handle, s: State) void;
    pub extern fn abl_link_commit_app_session_state(l: Handle, s: State) void;
    pub extern fn abl_link_tempo(s: State) f64;
    pub extern fn abl_link_set_tempo(s: State, bpm: f64, at: i64) void;
    pub extern fn abl_link_beat_at_time(s: State, t: i64, q: f64) f64;
    pub extern fn abl_link_phase_at_time(s: State, t: i64, q: f64) f64;
    pub extern fn abl_link_time_at_beat(s: State, b: f64, q: f64) i64;
    pub extern fn abl_link_request_beat_at_time(s: State, b: f64, t: i64, q: f64) void;
    pub extern fn abl_link_force_beat_at_time(s: State, b: f64, t: i64, q: f64) void;
    pub extern fn abl_link_set_is_playing(s: State, on: bool, t: i64) void;
    pub extern fn abl_link_is_playing(s: State) bool;
    pub extern fn abl_link_time_for_is_playing(s: State) i64;
    pub extern fn abl_link_request_beat_at_start_playing_time(s: State, b: f64, q: f64) void;
    pub extern fn abl_link_set_is_playing_and_request_beat_at_time(s: State, on: bool, t: i64, b: f64, q: f64) void;
} else struct {
    pub const Handle = struct { impl: ?*anyopaque = null };
    pub const State = struct { impl: ?*anyopaque = null };
};

/// Link's tempo range (the SDK clamps to it as well).
pub const min_bpm: f64 = 20;
pub const max_bpm: f64 = 999;

/// One Link peer. Created disabled: nothing goes on the network until `enable(true)`.
pub const Link = struct {
    h: c.Handle,

    pub fn create(bpm: f64) error{Unavailable}!Link {
        if (!available) return error.Unavailable;
        const h = c.abl_link_create(std.math.clamp(bpm, min_bpm, max_bpm));
        if (h.impl == null) return error.Unavailable;
        return .{ .h = h };
    }
    pub fn destroy(l: *Link) void {
        if (available) c.abl_link_destroy(l.h);
        l.h = .{ .impl = null };
    }
    pub fn enable(l: Link, on: bool) void {
        if (available) c.abl_link_enable(l.h, on);
    }
    pub fn isEnabled(l: Link) bool {
        return available and c.abl_link_is_enabled(l.h);
    }
    pub fn enableStartStopSync(l: Link, on: bool) void {
        if (available) c.abl_link_enable_start_stop_sync(l.h, on);
    }
    pub fn startStopSync(l: Link) bool {
        return available and c.abl_link_is_start_stop_sync_enabled(l.h);
    }
    /// Other peers in the session (0 = alone). Realtime-safe.
    pub fn peers(l: Link) u64 {
        return if (available) c.abl_link_num_peers(l.h) else 0;
    }
    /// The Link clock now, µs. Realtime-safe.
    pub fn clockMicros(l: Link) i64 {
        return if (available) c.abl_link_clock_micros(l.h) else 0;
    }
    /// Audio thread only (realtime-safe).
    pub fn captureAudio(l: Link, s: SessionState) void {
        if (available) c.abl_link_capture_audio_session_state(l.h, s.h);
    }
    pub fn commitAudio(l: Link, s: SessionState) void {
        if (available) c.abl_link_commit_audio_session_state(l.h, s.h);
    }
    /// Any thread but the audio thread (not realtime-safe).
    pub fn captureApp(l: Link, s: SessionState) void {
        if (available) c.abl_link_capture_app_session_state(l.h, s.h);
    }
    pub fn commitApp(l: Link, s: SessionState) void {
        if (available) c.abl_link_commit_app_session_state(l.h, s.h);
    }
};

/// A snapshot of the session's timeline and start/stop state (capture, read / change, commit).
/// Create it off the audio thread.
pub const SessionState = struct {
    h: c.State,

    pub fn create() error{Unavailable}!SessionState {
        if (!available) return error.Unavailable;
        const h = c.abl_link_create_session_state();
        if (h.impl == null) return error.Unavailable;
        return .{ .h = h };
    }
    pub fn destroy(s: *SessionState) void {
        if (available) c.abl_link_destroy_session_state(s.h);
        s.h = .{ .impl = null };
    }
    pub fn tempo(s: SessionState) f64 {
        return if (available) c.abl_link_tempo(s.h) else 120;
    }
    pub fn setTempo(s: SessionState, bpm: f64, at: i64) void {
        if (available) c.abl_link_set_tempo(s.h, std.math.clamp(bpm, min_bpm, max_bpm), at);
    }
    pub fn beatAtTime(s: SessionState, t: i64, q: f64) f64 {
        return if (available) c.abl_link_beat_at_time(s.h, t, q) else 0;
    }
    pub fn phaseAtTime(s: SessionState, t: i64, q: f64) f64 {
        return if (available) c.abl_link_phase_at_time(s.h, t, q) else 0;
    }
    pub fn timeAtBeat(s: SessionState, b: f64, q: f64) i64 {
        return if (available) c.abl_link_time_at_beat(s.h, b, q) else 0;
    }
    /// Quantized launch: alone, `b` is at `t`; with peers, at the next time after `t` whose
    /// session phase matches `b`'s.
    pub fn requestBeatAtTime(s: SessionState, b: f64, t: i64, q: f64) void {
        if (available) c.abl_link_request_beat_at_time(s.h, b, t, q);
    }
    pub fn forceBeatAtTime(s: SessionState, b: f64, t: i64, q: f64) void {
        if (available) c.abl_link_force_beat_at_time(s.h, b, t, q);
    }
    pub fn setIsPlaying(s: SessionState, on: bool, t: i64) void {
        if (available) c.abl_link_set_is_playing(s.h, on, t);
    }
    pub fn isPlaying(s: SessionState) bool {
        return available and c.abl_link_is_playing(s.h);
    }
    pub fn timeForIsPlaying(s: SessionState) i64 {
        return if (available) c.abl_link_time_for_is_playing(s.h) else 0;
    }
    pub fn requestBeatAtStartPlayingTime(s: SessionState, b: f64, q: f64) void {
        if (available) c.abl_link_request_beat_at_start_playing_time(s.h, b, q);
    }
    pub fn setIsPlayingAndRequestBeatAtTime(s: SessionState, on: bool, t: i64, b: f64, q: f64) void {
        if (available) c.abl_link_set_is_playing_and_request_beat_at_time(s.h, on, t, b, q);
    }
};

test {
    _ = math;
    if (available) _ = @import("tests.zig");
}
