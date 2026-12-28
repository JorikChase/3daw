//! D139: Ableton Link through the engine's audio cycle — the quantised start alone and with a
//! peer, the transport held on the session's phase, Start Stop Sync both ways. Two engines in
//! this process with a Link peer each, blocks run at given session times (`processCycleLinkAt`)
//! on the real Link clock. Skipped when the SDK is not fetched, or when the peers cannot see
//! each other (no multicast). D145: the glide (drift taken out by a playback-rate trim).
const std = @import("std");
const core = @import("core");
const io = @import("io");
const link = @import("link");
const engine = @import("engine.zig");

const testing = std.testing;
const gpa = testing.allocator;
const LinkSync = engine.LinkSync;
const link_sync = @import("linksync.zig");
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
    // Switching Link on resets its session on Link's own thread. A Play committed in the same
    // moment can get lost in that reset (no person is that fast): let it happen first.
    sleepMs(100);
    const t0 = a.l.link.clockMicros();
    try a.e.transport(.play);
    a.run(t0);
    // Another Link program on this network: not alone, and Play rightly waits for its bar.
    if (a.l.link.peers() != 0) return error.SkipZigTest;
    try testing.expect(a.e.snapshot().playing); // no peers: no wait
    try testing.expect(!a.l.waiting.load(.acquire));
    var t = t0 + block_us;
    for (0..200) |_| { // ~1 s
        a.run(t);
        t += block_us;
    }
    // A glide on its way (see below) has rendered samples not heard yet, so the playhead is
    // off by up to its size until it lands: let it land, then compare. It takes at most 20 ms
    // out at 0.25 %, 8 s of audio.
    const most: usize = @intCast(@divTrunc(@as(i64, 10_000_000), block_us));
    var more: usize = 0;
    while ((a.l.glide.active or a.l.glide.len != 0) and more < most) : (more += 1) {
        a.run(t);
        t += block_us;
    }
    try testing.expect(more < most);
    // the session's beat at the next block is the transport's beat there (same magnitude:
    // beat 0 was requested at Play)
    var st = try link.SessionState.create();
    defer st.destroy();
    a.l.link.captureApp(st);
    var sb = st.beatAtTime(t, 4);
    // Link hands the audio thread's Play to the app side on its own thread: wait for it, at most 1 s.
    var waited: usize = 0;
    while (@abs(sb - a.beat()) > 0.002 and waited < 100) : (waited += 1) {
        sleepMs(10);
        a.l.link.captureApp(st);
        sb = st.beatAtTime(t, 4);
    }
    // One that joined meanwhile moves the session to its beat: nothing to compare.
    if (a.l.link.peers() != 0) return error.SkipZigTest;
    try testing.expectApproxEqAbs(sb, a.beat(), 0.002); // block rounding of the µs clock
    // Alone the playhead never jumps. A rate glide (D145) may happen when the machine is slow
    // to run the blocks against the real Link clock (seen on a loaded M1); it is not an error.
    try testing.expectEqual(@as(u64, 0), a.l.jumps.load(.acquire));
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

// ---------------------------------------------------------------- D145: the glide

/// A 200 Hz sine at sample `i` (the "song" in the glide tests); its largest step between two
/// samples is `slope`.
fn src(i: i64) f32 {
    return @floatCast(0.5 * @sin(2 * std.math.pi * 200 * @as(f64, @floatFromInt(i)) / sr));
}
const slope: f64 = 0.5 * 2 * std.math.pi * 200 / sr;

test "D145 glide: the resampler takes exactly the extra samples, never steps, and lands back on whole samples" {
    var bufs: [2][link_sync.Glide.cap]f32 = undefined;
    for ([_]i64{ 100, -100, 7, -1 }) |extra| {
        var g: link_sync.Glide = .{ .buf = .{ &bufs[0], &bufs[1] } };
        var next: i64 = 0; // the transport's next source sample
        var heard: i64 = 0; // output samples so far
        var prev: f32 = 0;
        var max_step: f64 = 0;
        var max_trim: f64 = 0;
        const sizes = [_]usize{ 240, 61, 512, 1, 97, 240, 333 };
        var k: usize = 0;
        var started = false;
        var done_at: ?i64 = null;
        while (heard < 4 * 48_000) : (k += 1) {
            if (k == 10) {
                g.start(@floatFromInt(extra));
                started = true;
            }
            const n = sizes[k % sizes.len];
            var ol: [512]f32 = undefined;
            var orr: [512]f32 = undefined;
            const out_l = ol[0..n];
            const out_r = orr[0..n];
            if (g.len > 0 and g.active) {
                const pl = g.plan(n);
                max_trim = @max(max_trim, @abs(pl.rate - 1));
                while (g.len < pl.need) : (g.len += 1) {
                    g.buf[0][g.len] = src(next);
                    g.buf[1][g.len] = -src(next);
                    next += 1;
                }
                g.emit(out_l, out_r, pl.rate);
            } else {
                const m = if (g.len > 0) g.drain(out_l, out_r) else 0;
                for (m..n) |i| {
                    out_l[i] = src(next);
                    out_r[i] = -src(next);
                    next += 1;
                }
            }
            for (out_l, out_r) |x, y| {
                if (heard > 0) max_step = @max(max_step, @abs(@as(f64, x) - prev));
                try testing.expectEqual(x, -y);
                prev = x;
                heard += 1;
            }
            g.last = .{ out_l[n - 1], out_r[n - 1] };
            if (started and !g.active and g.len == 0 and done_at == null) done_at = heard;
        }
        try testing.expect(done_at != null);
        // every extra sample was taken, and nothing else: the transport is `extra` ahead
        try testing.expectEqual(heard + extra, next);
        // back on whole samples: what plays now is the source itself, bit-exact
        try testing.expectEqual(src(next - 1), prev);
        // no step bigger than the sine's own (played at most 0.25 % faster), and the trim kept
        try testing.expect(max_step <= slope * (1 + lm.max_trim) + 1e-4);
        try testing.expect(max_trim <= lm.max_trim + 1e-12);
        const secs = @as(f64, @floatFromInt(done_at.?)) / sr;
        std.debug.print("[link] glide {d} samples: done after {d:.3} s of audio, largest step {d:.5} (sine's own {d:.5}), trim {d:.4} %\n", .{ extra, secs, max_step, slope, max_trim * 100 });
    }
}

/// A peer playing a 200 Hz sine clip (20 s), alone in its session.
fn sinePeer(a: *Peer) !void {
    try a.init(120);
    const n: usize = 20 * 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = src(@intCast(i));
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try a.store.put(1, 48_000, ch);
    _ = try a.p.addMedia(gpa, "media/sine.wav", 48_000, 1, n);
    const t = (try a.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("sine") } })).created;
    _ = try a.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = core.time.sampleToTick(@floatFromInt(n), 120, 48_000) } });
    try a.e.publish(&a.p, &a.store);
}

test "D145 link engine: a 5 ms drift glides back onto the session's phase without a jump; 30 ms and a locate jump" {
    if (!link.available) return error.SkipZigTest;
    var a: Peer = undefined;
    try sinePeer(&a);
    defer a.deinit();
    a.on(false);
    var t = a.l.link.clockMicros();
    try a.e.transport(.play);
    for (0..100) |_| {
        a.run(t);
        t += block_us;
    }
    try testing.expectEqual(@as(u64, 0), a.l.corrections.load(.acquire));
    a.l.inject_us.store(5000, .release); // a 5 ms stall's worth: the transport is 240 samples ahead
    a.run(t);
    t += block_us;
    var prev = a.out[0][block - 1];
    var max_step: f64 = 0;
    var min_ppm: i64 = 0;
    var blocks: usize = 0;
    var last_err: u64 = std.math.maxInt(u64);
    var monotonic = true;
    while (blocks < 2000) : (blocks += 1) {
        a.run(t);
        t += block_us;
        for (a.out[0]) |x| {
            max_step = @max(max_step, @abs(@as(f64, x) - prev));
            prev = x;
        }
        min_ppm = @min(min_ppm, a.l.trim_ppm.load(.acquire));
        const e = @abs(a.l.phase_err_us.load(.acquire));
        if (e > last_err +| 21) monotonic = false; // one sample of measuring noise
        last_err = e;
        if (!a.l.glide.active and a.l.glide.len == 0 and blocks > 2) break;
    }
    const secs = @as(f64, @floatFromInt(blocks)) * @as(f64, block) / sr;
    std.debug.print("[link] 5 ms drift: glided out in {d:.2} s, trim {d} ppm, largest step {d:.5} (sine's own {d:.5}), phase error now {d} µs; glides {d}, jumps {d}\n", .{ secs, min_ppm, max_step, slope, a.l.phase_err_us.load(.acquire), a.l.glides.load(.acquire), a.l.jumps.load(.acquire) });
    try testing.expectEqual(@as(u64, 1), a.l.glides.load(.acquire));
    try testing.expectEqual(@as(u64, 0), a.l.jumps.load(.acquire));
    try testing.expectEqual(@as(i64, -2500), min_ppm); // slower (the transport was ahead), by the cap
    try testing.expect(monotonic);
    try testing.expect(max_step <= slope * (1 + lm.max_trim) + 1e-4);
    try testing.expect(secs < 2.2 and secs > 1.8); // 240 samples at 0.25 % = 96 000 samples = 2 s
    // back on phase: one more block measures it
    a.run(t);
    t += block_us;
    try testing.expect(@abs(a.l.phase_err_us.load(.acquire)) <= 21);

    // 30 ms: past the glide limit, the playhead moves at once
    a.l.inject_us.store(-30_000, .release);
    for (0..3) |_| {
        a.run(t);
        t += block_us;
    }
    try testing.expectEqual(@as(u64, 1), a.l.jumps.load(.acquire));
    try testing.expectEqual(@as(u64, 1), a.l.glides.load(.acquire));
    try testing.expect(@abs(a.l.phase_err_us.load(.acquire)) <= 21);

    // a locate 3 ms off the phase is a new position, not drift: put on phase at once
    const at = a.beat() + 8 + 0.006; // 3 ms at 120 BPM
    try a.e.transport(.{ .locate = core.time.quarters(at) });
    for (0..3) |_| {
        a.run(t);
        t += block_us;
    }
    try testing.expectEqual(@as(u64, 2), a.l.jumps.load(.acquire));
    try testing.expectEqual(@as(u64, 1), a.l.glides.load(.acquire));
    try testing.expect(@abs(a.l.phase_err_us.load(.acquire)) <= 21);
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
        if (k == 250) a.l.inject_us.store(2000, .release); // D145: a glide follows (to k = 400)
        if (k == 400) try a.e.transport(.stop); // Start Stop Sync: a commit
        if (k == 450) try a.e.transport(.play);
        a.run(t);
        t += block_us;
    }
    const after = core.rt.tripwire.read().?;
    std.debug.print("[rt] link: alloc {d} lock {d} wait {d} syscall {d}\n", .{ after.alloc - before.alloc, after.lock - before.lock, after.wait - before.wait, after.syscall - before.syscall });
    try testing.expect(a.l.jumps.load(.acquire) >= 1);
    try testing.expect(a.l.glides.load(.acquire) >= 1);
    try testing.expectEqual(total(before), total(after));
}
