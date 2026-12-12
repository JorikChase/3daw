//! D139: the timeline arithmetic between 3DAW's transport (samples at a tempo) and a Link
//! session (beats at Link-clock microseconds). Pure Zig, no SDK: the engine's audio thread
//! and the app's tempo follower use it, and it is unit-tested without a network.
const std = @import("std");

/// Phase errors below this are left alone: 1 ms.
pub const max_phase_error_s: f64 = 0.001;
/// D145: errors up to this are glided out by trimming the playback rate (no jump in the
/// audio); larger ones (a stall, a locate, a peer's new phase) move the playhead at once.
/// 20 ms takes 8 s to glide at `max_trim`.
pub const max_glide_s: f64 = 0.020;
/// D145: the largest playback-rate trim while gliding: 0.25 % (4.3 cents, under the smallest
/// pitch change most listeners hear), so 1 ms of drift is gone in 0.4 s.
pub const max_trim: f64 = 0.0025;
/// Tempos closer than this are "the same": Link sends a tempo as whole microseconds per beat,
/// so 133 BPM comes back as 133.00006 (up to 0.0083 off at 999 BPM).
pub const tempo_eps: f64 = 0.01;

/// The Link quantum for a bar of `beats_per_bar` quarter notes (Live: quantum = bar length).
pub fn quantum(beats_per_bar: u8) f64 {
    return @floatFromInt(@max(beats_per_bar, 1));
}

/// A session tempo as the user would have typed it: the tempo with two decimals that Link
/// would send as the same microseconds per beat, else the tempo as it is.
pub fn niceTempo(bpm: f64) f64 {
    if (!(bpm > 0)) return bpm;
    const nice = @round(bpm * 100) / 100;
    const us = 60e6 / bpm;
    return if (@abs(60e6 / nice - us) <= 0.5 + 1e-9 or @abs(nice - bpm) < 1e-9) nice else bpm;
}

/// `beat` within its quantum, in [0, q) also for negative beats.
pub fn phase(beat: f64, q: f64) f64 {
    if (q <= 0) return 0;
    const p = @mod(beat, q);
    return if (p >= q) 0 else p;
}

/// How far the session (`link_beat`) is ahead of the transport (`local_beat`) in phase, in
/// beats, in [-q/2, q/2): moving the transport by this much puts both on the same phase.
pub fn phaseError(link_beat: f64, local_beat: f64, q: f64) f64 {
    if (q <= 0) return 0;
    var d = phase(link_beat - local_beat, q);
    if (d >= q / 2) d -= q;
    return d;
}

/// Quarter-note beats at timeline sample `pos` (constant tempo).
pub fn beatsAtSample(pos: f64, bpm: f64, sr: f64) f64 {
    return pos / sr * bpm / 60.0;
}

/// Samples spanned by `beats` at `bpm`.
pub fn samplesForBeats(beats: f64, bpm: f64, sr: f64) f64 {
    return beats * 60.0 / bpm * sr;
}

/// A block runs from session beat `b0` (its first sample) to `b1` (one past its last, `n`
/// samples later). Where does session beat `target` fall: the first sample at or after it
/// (0 if it has passed), or null if it is still ahead after this block.
pub fn startOffset(b0: f64, b1: f64, target: f64, n: usize) ?usize {
    if (b0 >= target) return 0;
    if (b1 <= target or b1 <= b0) return null;
    const f = (target - b0) / (b1 - b0) * @as(f64, @floatFromInt(n));
    const k: usize = @intFromFloat(@ceil(f - 1e-6)); // rounding noise is not a sample late
    return if (k >= n) null else k;
}

/// D145: what to do about a phase error (beats): nothing (below `max_phase_error_s`), glide
/// it out (whole samples, up to `max_glide_s`), or jump the playhead (whole samples).
pub const Fix = union(enum) { none, glide: i64, jump: i64 };

pub fn fix(err_beats: f64, bpm: f64, sr: f64) Fix {
    const s = samplesForBeats(err_beats, bpm, sr);
    if (!(@abs(s) >= max_phase_error_s * sr)) return .none; // also NaN
    const c: i64 = @intFromFloat(@round(s));
    return if (@abs(s) > max_glide_s * sr) .{ .jump = c } else .{ .glide = c };
}

/// Tempo both ways (app thread), once a frame: a project tempo that moved was changed here
/// (send it to the session); a session tempo that moved was changed by a peer (take it), unless
/// it is our own change arriving back.
pub const TempoSync = struct {
    /// The project tempo and the session tempo as last seen.
    project: f64 = 0,
    session: f64 = 0,

    pub const Action = union(enum) { none, push: f64, pull: f64 };

    pub fn reset(s: *TempoSync, bpm: f64) void {
        s.* = .{ .project = bpm, .session = bpm };
    }

    pub fn step(s: *TempoSync, project_bpm: f64, link_bpm: f64) Action {
        if (@abs(project_bpm - s.project) > tempo_eps) { // edited here
            s.project = project_bpm;
            return if (@abs(link_bpm - project_bpm) > tempo_eps) .{ .push = project_bpm } else .none;
        }
        if (@abs(link_bpm - s.session) > tempo_eps) { // the session moved
            s.session = link_bpm;
            if (@abs(link_bpm - project_bpm) <= tempo_eps) return .none; // our own change arriving
            s.project = niceTempo(link_bpm);
            return .{ .pull = s.project };
        }
        return .none;
    }
};

const testing = std.testing;

test "link math: quantum is the bar, phase wraps negatives into [0, q)" {
    try testing.expectEqual(@as(f64, 4), quantum(4));
    try testing.expectEqual(@as(f64, 3), quantum(3));
    try testing.expectEqual(@as(f64, 1), quantum(0));
    try testing.expectApproxEqAbs(@as(f64, 1.5), phase(5.5, 4), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 3.5), phase(-0.5, 4), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0), phase(8, 4), 1e-12);
}

test "link math: phase error takes the short way round the bar" {
    try testing.expectApproxEqAbs(@as(f64, 0.25), phaseError(4.25, 0, 4), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -0.25), phaseError(3.75, 0, 4), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0), phaseError(13, 1, 4), 1e-12); // same phase, other bar
    try testing.expectApproxEqAbs(@as(f64, -2), phaseError(2, 0, 4), 1e-12); // half a bar: [-q/2, q/2)
    try testing.expectApproxEqAbs(@as(f64, 1), phaseError(-1, -2, 3), 1e-12);
}

test "link math: beats and samples at a tempo" {
    try testing.expectApproxEqAbs(@as(f64, 2), beatsAtSample(48_000, 120, 48_000), 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 24_000), samplesForBeats(1, 120, 48_000), 1e-9);
    // D145: below 1 ms nothing; up to 20 ms a glide; past it a jump; whole samples, signed
    try testing.expectEqual(Fix.none, fix(0.001, 120, 48_000)); // 0.5 ms
    try testing.expectEqual(Fix{ .glide = 240 }, fix(0.01, 120, 48_000)); // 5 ms
    try testing.expectEqual(Fix{ .glide = -240 }, fix(-0.01, 120, 48_000));
    try testing.expectEqual(Fix{ .glide = 960 }, fix(0.04, 120, 48_000)); // 20 ms: still glided
    try testing.expectEqual(Fix{ .jump = 1200 }, fix(0.05, 120, 48_000)); // 25 ms
    try testing.expectEqual(Fix{ .jump = -12_000 }, fix(-0.5, 120, 48_000)); // a locate
}

test "link math: where a requested start beat falls in a block" {
    // beats 0.9 .. 1.1 over 100 samples: beat 1 is at sample 50
    try testing.expectEqual(@as(?usize, 50), startOffset(0.9, 1.1, 1.0, 100));
    try testing.expectEqual(@as(?usize, 0), startOffset(1.0, 1.2, 1.0, 100)); // exactly now
    try testing.expectEqual(@as(?usize, 0), startOffset(1.5, 1.7, 1.0, 100)); // already past
    try testing.expectEqual(@as(?usize, null), startOffset(0.5, 0.7, 1.0, 100)); // a later block
    try testing.expectEqual(@as(?usize, null), startOffset(0.9, 1.0, 1.0, 100)); // the next block's first sample
    try testing.expectEqual(@as(?usize, 1), startOffset(0.999, 1.099, 1.0, 100)); // rounds up: never early
}

test "link math: a tempo back from the session snaps to the one typed" {
    const back = 60e6 / @round(60e6 / 133.0); // what a peer sees: 133.00006
    try testing.expect(back != 133);
    try testing.expectEqual(@as(f64, 133), niceTempo(back));
    try testing.expectEqual(@as(f64, 120.5), niceTempo(60e6 / @round(60e6 / 120.5)));
    try testing.expectEqual(@as(f64, 998.77), niceTempo(60e6 / @round(60e6 / 998.77)));
    // a tempo nobody typed stays as it is
    const odd = 60e6 / 500_123.0;
    try testing.expectEqual(odd, niceTempo(odd));
}

test "link math: tempo follows both ways and does not echo" {
    var s: TempoSync = .{};
    s.reset(120);
    try testing.expectEqual(TempoSync.Action.none, s.step(120, 120));
    // a peer changes the session tempo: take it
    try testing.expectEqual(TempoSync.Action{ .pull = 128 }, s.step(120, 128));
    // once the project has it, nothing goes back out
    try testing.expectEqual(TempoSync.Action.none, s.step(128, 128));
    // the user edits the tempo here: send it
    try testing.expectEqual(TempoSync.Action{ .push = 90 }, s.step(90, 128));
    // until the session reports it, the old session tempo is not pulled back in, and the
    // µs-rounded echo is not a change
    try testing.expectEqual(TempoSync.Action.none, s.step(90, 128));
    try testing.expectEqual(TempoSync.Action.none, s.step(90, 60e6 / @round(60e6 / 90.0)));
    // a peer's tempo arrives µs-rounded and is taken as typed
    try testing.expectEqual(TempoSync.Action{ .pull = 133 }, s.step(90, 60e6 / @round(60e6 / 133.0)));
    // both moved in one frame: the local edit wins
    try testing.expectEqual(TempoSync.Action{ .push = 100 }, s.step(100, 95));
}
