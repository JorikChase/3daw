//! D139: the Link SDK as 3DAW calls it — the timeline of one session state, and two Link peers
//! in this process finding each other (loopback is enough), agreeing on tempo after a change,
//! sharing beat phase and start/stop. Only compiled when the SDK was fetched.
const std = @import("std");
const link = @import("root.zig");

const testing = std.testing;
const Link = link.Link;
const SessionState = link.SessionState;

fn sleepMs(ms: u64) void {
    var ts: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&ts, null);
}

test "link SDK: beat at time, phase, time at beat, request beat at start" {
    var l = try Link.create(120);
    defer l.destroy();
    var s = try SessionState.create();
    defer s.destroy();
    l.captureApp(s);
    try testing.expectApproxEqAbs(@as(f64, 120), s.tempo(), 1e-9);
    const t0 = l.clockMicros();
    s.requestBeatAtTime(0, t0, 4); // alone: beat 0 is now
    try testing.expectApproxEqAbs(@as(f64, 0), s.beatAtTime(t0, 4), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 1), s.beatAtTime(t0 + 500_000, 4), 1e-6); // 120 BPM
    try testing.expectApproxEqAbs(@as(f64, 1), s.phaseAtTime(t0 + 2_500_000, 4), 1e-6); // beat 5 = bar 2 beat 1
    try testing.expectApproxEqAbs(@as(f64, 3), s.phaseAtTime(t0 - 500_000, 4), 1e-6); // negative beats wrap
    try testing.expect(@abs(s.timeAtBeat(2, 4) - (t0 + 1_000_000)) <= 1);
    // the inverse holds at another tempo too
    s.setTempo(90, t0);
    try testing.expectApproxEqAbs(@as(f64, 90), s.tempo(), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 3), s.beatAtTime(s.timeAtBeat(3, 4), 4), 1e-6);
    // start/stop: playing from t0 + 1 s, with beat 0 there
    s.setIsPlaying(true, t0 + 1_000_000);
    try testing.expect(s.isPlaying());
    try testing.expectEqual(t0 + 1_000_000, s.timeForIsPlaying());
    s.requestBeatAtStartPlayingTime(0, 4);
    try testing.expectApproxEqAbs(@as(f64, 0), s.beatAtTime(t0 + 1_000_000, 4), 1e-6);
    // the commit is what the session (and the next capture) sees
    l.commitApp(s);
    var s2 = try SessionState.create();
    defer s2.destroy();
    l.captureApp(s2);
    try testing.expectApproxEqAbs(@as(f64, 90), s2.tempo(), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), s2.beatAtTime(t0 + 1_000_000, 4), 1e-6);
}

/// Waits up to `ms` for `cond(ctx)`.
fn waitFor(ms: u64, ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) bool {
    var waited: u64 = 0;
    while (waited < ms) : (waited += 20) {
        if (cond(ctx)) return true;
        sleepMs(20);
    }
    return cond(ctx);
}

const Pair = struct {
    a: Link,
    b: Link,
    sa: SessionState,
    sb: SessionState,

    fn joined(p: *Pair) bool {
        return p.a.peers() == 1 and p.b.peers() == 1;
    }
    fn tempoOf(p: *Pair, which: u8) f64 {
        const l = if (which == 0) p.a else p.b;
        const s = if (which == 0) p.sa else p.sb;
        l.captureApp(s);
        return s.tempo();
    }
    fn bAt133(p: *Pair) bool {
        return @abs(p.tempoOf(1) - 133) < 1e-3; // µs per beat on the wire
    }
    fn aAt97(p: *Pair) bool {
        return @abs(p.tempoOf(0) - 97) < 1e-3;
    }
    fn bPlaying(p: *Pair) bool {
        p.b.captureApp(p.sb);
        return p.sb.isPlaying();
    }
};

test "link SDK: two peers on this machine join, agree on tempo both ways, share phase and start/stop" {
    var p: Pair = .{ .a = try Link.create(120), .b = try Link.create(90), .sa = try SessionState.create(), .sb = try SessionState.create() };
    defer {
        p.a.enable(false);
        p.b.enable(false);
        p.sa.destroy();
        p.sb.destroy();
        p.a.destroy();
        p.b.destroy();
    }
    p.a.enable(true);
    p.b.enable(true);
    try testing.expect(p.a.isEnabled());
    if (!waitFor(15_000, &p, Pair.joined)) {
        // No multicast on this machine (sandbox, no network interface up): nothing to test.
        std.debug.print("link SDK: the two peers did not find each other in 15 s (no multicast?); skipped\n", .{});
        return error.SkipZigTest;
    }
    // one session: one tempo (whichever peer's timeline won)
    try testing.expect(waitFor(5_000, &p, struct {
        fn f(x: *Pair) bool {
            return @abs(x.tempoOf(0) - x.tempoOf(1)) < 1e-3;
        }
    }.f));

    // a changes the tempo: b follows
    p.a.captureApp(p.sa);
    p.sa.setTempo(133, p.a.clockMicros());
    p.a.commitApp(p.sa);
    try testing.expect(waitFor(5_000, &p, Pair.bAt133));
    // and back the other way
    p.b.captureApp(p.sb);
    p.sb.setTempo(97, p.b.clockMicros());
    p.b.commitApp(p.sb);
    try testing.expect(waitFor(5_000, &p, Pair.aAt97));

    // the same phase at the same moment (each has its own beat magnitude)
    const now = p.a.clockMicros();
    p.a.captureApp(p.sa);
    p.b.captureApp(p.sb);
    const pa = p.sa.phaseAtTime(now, 4);
    const pb = p.sb.phaseAtTime(now, 4);
    const d = link.math.phaseError(pa, pb, 4);
    try testing.expect(@abs(d) < 0.01); // under 10 ms at 97 BPM; in practice ~µs

    // b joins late with a quantized start: its beat 0 lands on a bar line of the session
    p.b.captureApp(p.sb);
    const tb = p.b.clockMicros();
    p.sb.requestBeatAtTime(0, tb, 4);
    p.b.commitApp(p.sb);
    p.b.captureApp(p.sb);
    const at = p.sb.timeAtBeat(0, 4);
    try testing.expect(at >= tb - 1);
    p.a.captureApp(p.sa);
    try testing.expect(@abs(link.math.phaseError(p.sa.phaseAtTime(at, 4), 0, 4)) < 0.01);

    // start/stop sync: a starts, b sees it
    p.a.enableStartStopSync(true);
    p.b.enableStartStopSync(true);
    p.a.captureApp(p.sa);
    p.sa.setIsPlaying(true, p.a.clockMicros());
    p.a.commitApp(p.sa);
    try testing.expect(waitFor(5_000, &p, Pair.bPlaying));
}
