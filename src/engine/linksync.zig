//! D139: Ableton Link on the audio thread. The app owns one `LinkSync` (the Link peer plus a
//! session state made up front) and hands it to the engine (`Engine.setLink`); every audio
//! cycle then, while Link is on:
//!
//!   * captures the session with the realtime-safe `captureAudio` (no allocation, no lock);
//!   * Play / Record start quantised: the transport's beat at the playhead is requested at
//!     "now" in the session (`requestBeatAtTime`, quantum = one bar), which alone means now and
//!     with peers means the next time the session is at that beat's phase; the transport then
//!     waits, silent, and starts on the exact sample;
//!   * while playing, keeps the transport on the session's phase: a phase error over 1 ms
//!     (other tempo for a moment, clock drift, a locate) moves the playhead by that much;
//!   * Start Stop Sync (option): our Play / Stop go to the session, and a peer's start / stop
//!     starts / stops the transport (quantised the same way).
//!
//! Tempo goes both ways on the app thread (src/app/link_ctl.zig, the `captureApp` path); the
//! audio thread only checks that the playing graph has the session's tempo before it corrects
//! the phase (it does not while the two differ, e.g. a held Nudge or a tempo on its way).
const std = @import("std");
const link = @import("link");
const core = @import("core");

const Atomic = core.rt.Atomic; // 64-bit values work on wasm32 too (the web build compiles this, unused)
const lm = link.math;

pub const LinkSync = struct {
    link: link.Link,
    /// Audio thread only (made here, off the audio thread).
    st: link.SessionState,
    /// Control thread writes, audio thread reads.
    on: Atomic(bool) = .init(false),
    start_stop: Atomic(bool) = .init(false),
    /// The quantum (beats per bar), f64 bits.
    quantum_bits: Atomic(u64) = .init(@bitCast(@as(f64, 4))),
    /// Output latency added to "now" when a block has no host timestamp, µs.
    lat_us: Atomic(i64) = .init(0),
    /// Device latency added to the block's host timestamp, µs.
    host_lat_us: Atomic(i64) = .init(0),
    /// mach ticks → µs (Link's macOS clock is mach_absolute_time).
    host_to_us: f64 = 1e-3,
    // audio thread state
    pending: bool = false,
    pending_rec: bool = false,
    /// The transport's beat (quarter notes from the song start) where it will start.
    start_beat: f64 = 0,
    /// The session's isPlaying as last seen (Start Stop Sync).
    session_playing: bool = false,
    // published (audio thread → anyone)
    waiting: Atomic(bool) = .init(false),
    /// Last measured phase error (session − transport), µs; and playhead moves made.
    phase_err_us: Atomic(i64) = .init(0),
    corrections: Atomic(u64) = .init(0),
    /// The transport's and the session's beat at the last block (f64 bits), for tests / MCP.
    local_beat_bits: Atomic(u64) = .init(0),
    link_beat_bits: Atomic(u64) = .init(0),
    /// The session time those two beats are at, µs.
    beat_at_us: Atomic(i64) = .init(0),

    pub fn create(gpa: std.mem.Allocator, bpm: f64) !*LinkSync {
        var l = try link.Link.create(bpm);
        errdefer l.destroy();
        var st = try link.SessionState.create();
        errdefer st.destroy();
        const s = try gpa.create(LinkSync);
        s.* = .{ .link = l, .st = st, .host_to_us = hostToMicros() };
        return s;
    }

    /// After the engine no longer has it (`Engine.setLink(null)` or the engine destroyed).
    pub fn destroy(s: *LinkSync, gpa: std.mem.Allocator) void {
        s.link.enable(false);
        s.st.destroy();
        s.link.destroy();
        gpa.destroy(s);
    }

    pub fn quantum(s: *const LinkSync) f64 {
        return @bitCast(s.quantum_bits.load(.acquire));
    }
    pub fn setQuantum(s: *LinkSync, beats_per_bar: u8) void {
        s.quantum_bits.store(@bitCast(lm.quantum(beats_per_bar)), .release);
    }
    pub fn localBeat(s: *const LinkSync) f64 {
        return @bitCast(s.local_beat_bits.load(.acquire));
    }
    pub fn linkBeat(s: *const LinkSync) f64 {
        return @bitCast(s.link_beat_bits.load(.acquire));
    }

    /// The session time of a block's first sample: the device's host timestamp (+ its latency)
    /// when there is one, else the Link clock now (+ the output latency).
    pub fn blockTime(s: *const LinkSync, host: u64, at_us: i64) i64 {
        if (at_us != 0) return at_us;
        if (host != 0) return @as(i64, @intFromFloat(@as(f64, @floatFromInt(host)) * s.host_to_us)) + s.host_lat_us.load(.monotonic);
        return s.link.clockMicros() + s.lat_us.load(.monotonic);
    }

    // ---- audio thread (called by engine.cycleChunk with the session captured)

    /// Play / Record pressed (or a peer started, `from_session`) with the transport at
    /// `beat`: request that beat now in the session; the transport waits for it.
    pub fn requestStart(s: *LinkSync, beat: f64, t: i64, rec: bool, from_session: bool) void {
        const q = s.quantum();
        if (from_session) {
            s.st.requestBeatAtStartPlayingTime(beat, q);
        } else if (s.start_stop.load(.acquire)) {
            s.st.setIsPlayingAndRequestBeatAtTime(true, t, beat, q);
            s.session_playing = true;
        } else s.st.requestBeatAtTime(beat, t, q);
        s.link.commitAudio(s.st);
        s.pending = true;
        s.pending_rec = rec;
        s.start_beat = beat;
        s.waiting.store(true, .release);
    }

    /// Stop pressed here (the session stops too with Start Stop Sync).
    pub fn localStop(s: *LinkSync, t: i64) void {
        s.cancel();
        if (!s.start_stop.load(.acquire)) return;
        s.st.setIsPlaying(false, t);
        s.link.commitAudio(s.st);
        s.session_playing = false;
    }

    pub fn cancel(s: *LinkSync) void {
        s.pending = false;
        s.pending_rec = false;
        s.waiting.store(false, .release);
    }

    pub const Remote = enum { none, start, stop };

    /// Start Stop Sync: did a peer start or stop the session since the last block?
    pub fn remote(s: *LinkSync) Remote {
        if (!s.start_stop.load(.acquire)) {
            s.session_playing = s.st.isPlaying();
            return .none;
        }
        const sp = s.st.isPlaying();
        if (sp == s.session_playing) return .none;
        s.session_playing = sp;
        return if (sp) .start else .stop;
    }

    /// Where in this block (`n` samples from session time `t`) the pending start falls (null:
    /// later). Clears `pending` when it does.
    pub fn startAt(s: *LinkSync, t: i64, n: usize, sr: f64) ?usize {
        if (!s.pending) return null;
        const q = s.quantum();
        const b0 = s.st.beatAtTime(t, q);
        const b1 = s.st.beatAtTime(t + @as(i64, @intFromFloat(@as(f64, @floatFromInt(n)) * 1e6 / sr)), q);
        const k = lm.startOffset(b0, b1, s.start_beat, n) orelse return null;
        s.pending = false;
        s.waiting.store(false, .release);
        return k;
    }

    /// Playing: the playhead move (samples) that puts the transport (at sample `pos`, graph
    /// tempo `bpm`) on the session's phase at time `t`; 0 when within 1 ms, or while the
    /// tempos differ.
    pub fn phaseCorrection(s: *LinkSync, pos: i64, t: i64, bpm: f64, sr: f64) i64 {
        const q = s.quantum();
        const local = lm.beatsAtSample(@floatFromInt(pos), bpm, sr);
        const lb = s.st.beatAtTime(t, q);
        s.local_beat_bits.store(@bitCast(local), .release);
        s.link_beat_bits.store(@bitCast(lb), .release);
        s.beat_at_us.store(t, .release);
        if (@abs(s.st.tempo() - bpm) > lm.tempo_eps) return 0;
        const err = lm.phaseError(lb, local, q);
        s.phase_err_us.store(@intFromFloat(err * 60 / bpm * 1e6), .release);
        const c = lm.correction(err, bpm, sr);
        if (c != 0) _ = s.corrections.fetchAdd(1, .monotonic);
        return c;
    }
};

const MachTimebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *MachTimebase) c_int;

fn hostToMicros() f64 {
    if (comptime @import("builtin").os.tag != .macos) return 1e-3; // ns (CLOCK_MONOTONIC)
    var tb: MachTimebase = .{ .numer = 1, .denom = 1 };
    if (mach_timebase_info(&tb) != 0 or tb.denom == 0) return 1e-3;
    return @as(f64, @floatFromInt(tb.numer)) / @as(f64, @floatFromInt(tb.denom)) / 1000.0;
}
