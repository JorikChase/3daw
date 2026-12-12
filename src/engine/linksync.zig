//! D139: Ableton Link on the audio thread. The app owns one `LinkSync` (the Link peer plus a
//! session state made up front) and hands it to the engine (`Engine.setLink`); every audio
//! cycle then, while Link is on:
//!
//!   * captures the session with the realtime-safe `captureAudio` (no allocation, no lock);
//!   * Play / Record start quantised: the transport's beat at the playhead is requested at
//!     "now" in the session (`requestBeatAtTime`, quantum = one bar), which alone means now and
//!     with peers means the next time the session is at that beat's phase; the transport then
//!     waits, silent, and starts on the exact sample;
//!   * while playing, keeps the transport on the session's phase (D145): a phase error over
//!     1 ms (clock drift, a tempo on its way, a short stall) is glided out by trimming the
//!     playback rate by at most 0.25 % (`Glide`: the block is rendered from slightly more or
//!     fewer source samples and resampled, so nothing skips); an error over 20 ms (a long
//!     stall, a peer's new phase) moves the playhead at once, as does any error right after a
//!     locate, a start or Link switched on (a new position, not drift);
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
const max_block = @import("graph.zig").max_block;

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
    /// Last measured phase error (session − transport), µs; and corrections made (glides +
    /// jumps), glides (D145: rate trims) and jumps (playhead moves).
    phase_err_us: Atomic(i64) = .init(0),
    corrections: Atomic(u64) = .init(0),
    glides: Atomic(u64) = .init(0),
    jumps: Atomic(u64) = .init(0),
    /// The playback rate of the last block, parts per million off 1 (0 = not gliding).
    trim_ppm: Atomic(i64) = .init(0),
    /// Test hook (MCP `transport_link` drift_ms): move the transport by this many µs at the next
    /// block, as a stall would, without telling the correction.
    inject_us: Atomic(i64) = .init(0),
    /// Audio thread: the rate-trim resampler (D145).
    glide: Glide = .{},
    /// Audio thread: the next correction is a jump whatever its size (after a locate, a start,
    /// Link switched on: a new position is not drift, it is put on phase at once).
    resync: bool = true,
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
        errdefer gpa.destroy(s);
        const buf = try gpa.alloc(f32, 2 * Glide.cap);
        s.* = .{ .link = l, .st = st, .host_to_us = hostToMicros(), .glide = .{ .buf = .{ buf[0..Glide.cap], buf[Glide.cap..] } } };
        return s;
    }

    /// After the engine no longer has it (`Engine.setLink(null)` or the engine destroyed).
    pub fn destroy(s: *LinkSync, gpa: std.mem.Allocator) void {
        s.link.enable(false);
        s.st.destroy();
        s.link.destroy();
        const all: []f32 = s.glide.buf[0].ptr[0 .. 2 * Glide.cap];
        gpa.free(all);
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

    /// Playing (D145): measure the transport (at sample `pos`, graph tempo `bpm`) against the
    /// session's phase at time `t`. Below 1 ms nothing; up to 20 ms a glide starts (the
    /// resampler takes it from here); past that, returns the playhead move (samples), and a
    /// glide on its way is dropped. Nothing while the tempos differ.
    pub fn phaseStep(s: *LinkSync, pos: i64, t: i64, bpm: f64, sr: f64) i64 {
        const q = s.quantum();
        // the sample the listener hears at `t`: the resampler may have rendered ahead
        const here = @as(f64, @floatFromInt(pos)) - s.glide.ahead();
        const local = lm.beatsAtSample(here, bpm, sr);
        const lb = s.st.beatAtTime(t, q);
        s.local_beat_bits.store(@bitCast(local), .release);
        s.link_beat_bits.store(@bitCast(lb), .release);
        s.beat_at_us.store(t, .release);
        if (@abs(s.st.tempo() - bpm) > lm.tempo_eps) return 0;
        const err = lm.phaseError(lb, local, q);
        s.phase_err_us.store(@intFromFloat(err * 60 / bpm * 1e6), .release);
        var f = lm.fix(err, bpm, sr);
        if (s.resync) {
            s.resync = false;
            switch (f) {
                .glide => |c| f = .{ .jump = c },
                else => {},
            }
        }
        switch (f) {
            .none => return 0,
            .glide => |c| {
                if (s.glide.active) return 0; // one at a time: it is measured again when done
                s.glide.start(@floatFromInt(c));
                _ = s.glides.fetchAdd(1, .monotonic);
                _ = s.corrections.fetchAdd(1, .monotonic);
                return 0;
            },
            .jump => {
                s.glide.reset();
                _ = s.jumps.fetchAdd(1, .monotonic);
                _ = s.corrections.fetchAdd(1, .monotonic);
                return @as(i64, @intFromFloat(@round(here + lm.samplesForBeats(err, bpm, sr)))) - pos;
            },
        }
    }
};

/// D145: the playback-rate trim. While a glide runs, each block of `n` output samples is made
/// from `n + extra` source samples (|extra| ≤ 0.25 % of n) rendered ahead into `buf` and read
/// back with 4-point Hermite interpolation, until the `remaining` extra samples are used up;
/// the read position then lands on a whole sample again and the few samples rendered ahead are
/// played out as they are (`drain`), so going in and out of a glide is seamless. Buffers are
/// made with the LinkSync (off the audio thread); nothing here allocates or locks.
pub const Glide = struct {
    /// Source samples a block can need: a whole `max_block` at the largest trim, plus the
    /// interpolator's history and look-ahead, with room to spare.
    pub const cap = 2 * max_block;

    buf: [2][]f32 = .{ &.{}, &.{} },
    /// Source samples in `buf`; `buf[len]` would be the transport's sample `pos`.
    len: usize = 0,
    /// Read position in `buf` of the next output sample (≥ 1: `buf[floor(pos) - 1]` is kept).
    pos: f64 = 0,
    /// Extra source samples still to take (signed) and this block's share.
    remaining: f64 = 0,
    extra: f64 = 0,
    active: bool = false,
    /// The last output sample of the previous block (the interpolator's first history).
    last: [2]f32 = .{ 0, 0 },

    /// Source samples rendered but not yet heard.
    pub fn ahead(g: *const Glide) f64 {
        return if (g.len == 0) 0 else @as(f64, @floatFromInt(g.len)) - g.pos;
    }

    pub fn reset(g: *Glide) void {
        g.len = 0;
        g.pos = 0;
        g.remaining = 0;
        g.extra = 0;
        g.active = false;
    }

    pub fn start(g: *Glide, extra: f64) void {
        if (g.len == 0) {
            g.buf[0][0] = g.last[0];
            g.buf[1][0] = g.last[1];
            g.len = 1;
            g.pos = 1;
        }
        g.remaining = extra;
        g.active = true;
    }

    /// This block's rate and the source samples `buf` must hold for it.
    pub fn plan(g: *Glide, n: usize) struct { rate: f64, need: usize } {
        const nf: f64 = @floatFromInt(n);
        const lim = lm.max_trim * nf;
        g.extra = std.math.clamp(g.remaining, -lim, lim);
        const rate = (nf + g.extra) / nf;
        const last_p = g.pos + (nf - 1) * rate;
        return .{ .rate = rate, .need = @as(usize, @intFromFloat(@floor(last_p))) + 3 };
    }

    /// Resample `buf` into the block at `rate` (from `plan`, with `buf` filled to `need`).
    pub fn emit(g: *Glide, out_l: []f32, out_r: []f32, rate: f64) void {
        for (out_l, out_r, 0..) |*l, *r, i| {
            const p = g.pos + @as(f64, @floatFromInt(i)) * rate;
            const fl = @floor(p);
            const k: usize = @intFromFloat(fl);
            const f: f32 = @floatCast(p - fl);
            l.* = hermite(g.buf[0][k - 1 ..][0..4], f);
            r.* = hermite(g.buf[1][k - 1 ..][0..4], f);
        }
        g.pos += @as(f64, @floatFromInt(out_l.len)) + g.extra;
        g.remaining -= g.extra;
        if (@abs(g.remaining) < 1e-6) { // done: back on a whole sample
            g.remaining = 0;
            g.extra = 0;
            g.pos = @round(g.pos);
            g.active = false;
        }
        g.compact();
    }

    /// After a glide: play the samples rendered ahead as they are. Returns how many.
    pub fn drain(g: *Glide, out_l: []f32, out_r: []f32) usize {
        const p: usize = @intFromFloat(g.pos);
        const m = @min(g.len - p, out_l.len);
        @memcpy(out_l[0..m], g.buf[0][p..][0..m]);
        @memcpy(out_r[0..m], g.buf[1][p..][0..m]);
        g.pos += @floatFromInt(m);
        if (p + m == g.len) g.reset() else g.compact();
        return m;
    }

    fn compact(g: *Glide) void {
        const fl: usize = @intFromFloat(@floor(g.pos));
        if (fl <= 1) return;
        const drop = fl - 1;
        for (0..2) |c| std.mem.copyForwards(f32, g.buf[c][0 .. g.len - drop], g.buf[c][drop..g.len]);
        g.len -= drop;
        g.pos -= @floatFromInt(drop);
    }
};

/// 4-point, 3rd-order Hermite (Catmull-Rom) between `y[1]` (f = 0) and `y[2]` (f = 1).
fn hermite(y: *const [4]f32, f: f32) f32 {
    const c1 = 0.5 * (y[2] - y[0]);
    const c2 = y[0] - 2.5 * y[1] + 2 * y[2] - 0.5 * y[3];
    const c3 = 0.5 * (y[3] - y[0]) + 1.5 * (y[1] - y[2]);
    return ((c3 * f + c2) * f + c1) * f + y[1];
}

const MachTimebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *MachTimebase) c_int;

fn hostToMicros() f64 {
    if (comptime @import("builtin").os.tag != .macos) return 1e-3; // ns (CLOCK_MONOTONIC)
    var tb: MachTimebase = .{ .numer = 1, .denom = 1 };
    if (mach_timebase_info(&tb) != 0 or tb.denom == 0) return 1e-3;
    return @as(f64, @floatFromInt(tb.numer)) / @as(f64, @floatFromInt(tb.denom)) / 1000.0;
}
