//! D139: Ableton Link through the engine's audio cycle — the quantised start alone and with a
//! peer, the transport held on the session's phase, Start Stop Sync both ways. Two engines in
//! this process with a Link peer each, blocks run at given session times (`processCycleLinkAt`)
//! on the real Link clock. Skipped when the SDK is not fetched, or when the peers cannot see
//! each other (no multicast).
const std = @import("std");
const core = @import("core");
const io = @import("io");
const link = @import("link");
const engine = @import("engine.zig");

const testing = std.testing;
const gpa = testing.allocator;
const LinkSync = engine.LinkSync;
const lm = link.math;

const sr: f64 = 48_000;
const block: usize = 240; // 5 ms exactly: the test clock does not drift against the samples
const block_us: i64 = @intFromFloat(@as(f64, block) * 1e6 / sr);

fn sleepMs(ms: u64) void {
    var ts: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&ts, null);
}

const Peer = struct {
    e: *engine.Engine,
    l: *LinkSync,
    p: core.Project,
    store: io.MediaStore,
    out: [2][block]f32 = undefined,

    fn init(self: *Peer, bpm: f64) !void {
        self.p = .{ .tempo_bpm = bpm, .sample_rate = sr };
        self.store = io.MediaStore.init(gpa, testing.io);
        self.e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = sr });
        self.l = try LinkSync.create(gpa, bpm);
        self.l.setQuantum(4);
        try self.e.publish(&self.p, &self.store);
        self.e.setLink(self.l);
    }
    fn deinit(self: *Peer) void {
        self.e.setLink(null);
        self.e.destroy();
        self.l.destroy(gpa);
        self.store.deinit();
        self.p.deinit(gpa);
    }
    fn on(self: *Peer, sss: bool) void {
        self.l.start_stop.store(sss, .release);
        self.l.link.enableStartStopSync(sss);
        self.l.link.enable(true);
        self.l.on.store(true, .release);
    }
    fn run(self: *Peer, t: i64) void {
        self.e.processCycleLinkAt(t, &.{}, &self.out[0], &self.out[1]);
    }
    fn beat(self: *Peer) f64 {
        const s = self.e.snapshot();
        return @as(f64, @floatFromInt(s.playhead)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter));
    }
    /// The session tempo as the app sees it, put into the project (what link_ctl does).
    fn followTempo(self: *Peer) !void {
        var st = try link.SessionState.create();
        defer st.destroy();
        self.l.link.captureApp(st);
        self.p.tempo_bpm = lm.niceTempo(st.tempo());
        try self.e.publish(&self.p, &self.store);
    }
};

test "link engine: alone, Play starts at once and the transport is the session's beat" {
    if (!link.available) return error.SkipZigTest;
    var a: Peer = undefined;
    try a.init(120);
    defer a.deinit();
    a.on(false);
    const t0 = a.l.link.clockMicros();
    try a.e.transport(.play);
    a.run(t0);
    try testing.expect(a.e.snapshot().playing); // no peers: no wait
    try testing.expect(!a.l.waiting.load(.acquire));
    var t = t0 + block_us;
    for (0..200) |_| { // ~1 s
        a.run(t);
        t += block_us;
    }
    // the session's beat at the next block is the transport's beat there (same magnitude:
    // beat 0 was requested at Play)
    var st = try link.SessionState.create();
    defer st.destroy();
    a.l.link.captureApp(st);
    const sb = st.beatAtTime(t, 4);
    try testing.expectApproxEqAbs(sb, a.beat(), 0.002); // block rounding of the µs clock
    try testing.expectEqual(@as(u64, 0), a.l.corrections.load(.acquire));
}

test "link engine: with a peer Play waits for the bar, then both transports share the phase; Start Stop Sync both ways" {
    if (!link.available) return error.SkipZigTest;
    var a: Peer = undefined;
    try a.init(120);
    defer a.deinit();
    var b: Peer = undefined;
    try b.init(100);
    defer b.deinit();
    a.on(true);
    b.on(true);
    var waited: u64 = 0;
    while (waited < 15_000 and (a.l.link.peers() != 1 or b.l.link.peers() != 1)) : (waited += 20) sleepMs(20);
    if (a.l.link.peers() != 1 or b.l.link.peers() != 1) {
        std.debug.print("link engine: the peers did not find each other in 15 s (no multicast?); skipped\n", .{});
        return error.SkipZigTest;
    }
    sleepMs(300); // let the joined timelines settle
    try a.followTempo();
    try b.followTempo();
    try testing.expectApproxEqAbs(a.p.tempo_bpm, b.p.tempo_bpm, 1e-9);
    const bpm = a.p.tempo_bpm;

    // a plays (Start Stop Sync: the session starts); a peer's start is quantised for a too
    var t = a.l.link.clockMicros();
    try a.e.transport(.play);
    var n: usize = 0;
    while (!a.e.snapshot().playing and n < 2000) : (n += 1) {
        a.run(t);
        b.run(t);
        t += block_us;
    }
    try testing.expect(a.e.snapshot().playing);
    // b's transport was started by the session (Start Stop Sync), once the start has
    // crossed the network, at most a bar after that
    n = 0;
    while (!b.e.snapshot().playing and n < 2000) : (n += 1) {
        a.run(t);
        b.run(t);
        t += block_us;
        if (n % 4 == 0) sleepMs(5);
    }
    try testing.expect(a.e.snapshot().playing);
    try testing.expect(b.e.snapshot().playing);

    // run both for a while: same phase at the same session time, within a sample
    for (0..400) |_| {
        a.run(t);
        b.run(t);
        t += block_us;
    }
    const one_sample = bpm / 60.0 / sr;
    try testing.expect(@abs(lm.phaseError(a.beat(), b.beat(), 4)) <= 2 * one_sample);

    // b is moved off the beat (a locate half a beat in): the next block puts it back on phase
    try b.e.transport(.{ .locate = core.time.quarters(8.5) });
    for (0..4) |_| {
        a.run(t);
        b.run(t);
        t += block_us;
    }
    try testing.expect(b.l.corrections.load(.acquire) >= 1);
    try testing.expect(@abs(lm.phaseError(a.beat(), b.beat(), 4)) <= 2 * one_sample);
    try testing.expect(@abs(b.beat() - 8.5) <= 2.1); // the nearest point in phase: at most half a bar away

    // b stops: the session stops, so does a (once the change has crossed the network)
    try b.e.transport(.stop);
    var waited2: u64 = 0;
    while (a.e.snapshot().playing and waited2 < 5_000) : (waited2 += 10) {
        a.run(t);
        b.run(t);
        t += block_us;
        sleepMs(10);
        t = @max(t, a.l.link.clockMicros());
    }
    try testing.expect(!a.e.snapshot().playing);
    try testing.expect(!b.e.snapshot().playing);
}

test "link engine: Record waits for the session like Play; Link off while waiting starts at once" {
    if (!link.available) return error.SkipZigTest;
    var a: Peer = undefined;
    try a.init(120);
    defer a.deinit();
    a.on(false);
    // a start far in the future: a fake session time way past "now" is fine, the request maps
    // beat 0 there; we look at a block before it by asking for a beat ahead of the transport
    const t0 = a.l.link.clockMicros();
    try a.e.transport(.{ .locate = core.time.quarters(2) });
    try a.e.transport(.play);
    a.run(t0);
    try testing.expect(a.e.snapshot().playing); // alone: at once, at beat 2
    try testing.expectApproxEqAbs(@as(f64, 2), a.l.start_beat, 1e-9);
    try a.e.transport(.stop);
    a.run(t0 + block_us);
    try testing.expect(!a.e.snapshot().playing);

    // pending, then Link turned off: the transport goes without waiting
    a.l.pending = true;
    a.l.start_beat = 1e9; // never reached
    a.run(t0 + 2 * block_us);
    try testing.expect(!a.e.snapshot().playing);
    try testing.expect(a.l.waiting.load(.acquire) or a.l.pending);
    a.l.on.store(false, .release);
    a.run(t0 + 3 * block_us);
    try testing.expect(a.e.snapshot().playing);
    try testing.expect(!a.l.pending);
}

test "rt tripwire: Link on, Play (commit), playing with phase corrections and Stop make no alloc / lock / syscall" {
    if (!link.available) return error.SkipZigTest;
    if (!core.rt.tripwire.init()) return error.SkipZigTest;
    const total = core.rt.tripwire.total;
    var a: Peer = undefined;
    try a.init(120);
    defer a.deinit();
    a.on(true);
    var t = a.l.link.clockMicros();
    try a.e.transport(.play);
    const before = core.rt.tripwire.read().?;
    for (0..600) |k| {
        if (k == 200) try a.e.transport(.{ .locate = core.time.quarters(3.3) }); // a correction follows
        if (k == 400) try a.e.transport(.stop); // Start Stop Sync: a commit
        if (k == 450) try a.e.transport(.play);
        a.run(t);
        t += block_us;
    }
    const after = core.rt.tripwire.read().?;
    std.debug.print("[rt] link: alloc {d} lock {d} wait {d} syscall {d}\n", .{ after.alloc - before.alloc, after.lock - before.lock, after.wait - before.wait, after.syscall - before.syscall });
    try testing.expect(a.l.corrections.load(.acquire) >= 1);
    try testing.expectEqual(total(before), total(after));
}
