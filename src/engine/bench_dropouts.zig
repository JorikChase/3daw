//! `zig build bench -- --dropouts`: a song of 17 tracks played against the clock, without a device
//! and without sound (docs/perf/2026-12-dropouts.md).
//!
//! A realtime thread calls the engine every 128 samples like CoreAudio does and notes every block
//! that is not finished when its time is up: how long it took, how late it was woken and how many
//! page faults the process had meanwhile. Rounds with and without `keep.zig` take turns, so both
//! see the same machine. Before that the same blocks run back to back: the pure cost.
const std = @import("std");
const core = @import("core");
const io = @import("io");
const eng = @import("engine");

const print = std.debug.print;
const q = core.time.quarters;
extern "c" fn mach_absolute_time() u64;
extern "c" fn mach_wait_until(t: u64) c_int;
extern "c" fn mach_thread_self() u32;
extern "c" fn thread_policy_set(thread: u32, flavor: u32, policy: *const anyopaque, count: u32) c_int;
extern "c" fn getloadavg(out: [*]f64, n: c_int) c_int;
const TimeConstraint = extern struct { period: u32, computation: u32, constraint: u32, preemptible: u32 };

const sr: f64 = 48_000;
const block = 128;
const n_tracks = 17;

const Song = struct { p: core.Project, store: io.MediaStore };

/// 17 tracks, each with 30 s of stereo audio of its own in 8-beat clips: most warped (all four
/// stretch kinds), EQ + compressor on each, shapers on six, one reverb, one delay. The song's tempo
/// is not the clips' own, so warping really stretches.
fn build(gpa: std.mem.Allocator, sio: std.Io, seconds: f64) !Song {
    var s: Song = .{ .p = .{ .tempo_bpm = 120, .sample_rate = sr }, .store = .init(gpa, sio) };
    const p = &s.p;
    const frames: usize = @intFromFloat(seconds * sr);
    for (0..n_tracks) |m| {
        const ch = try gpa.alloc([]f32, 2);
        for (ch, 0..) |*c, k| {
            c.* = try gpa.alloc(f32, frames);
            var rng = std.Random.DefaultPrng.init(m * 2 + k); // noise: does not compress to nothing
            const f = 55.0 * @as(f32, @floatFromInt(m + 1));
            for (c.*, 0..) |*v, i| {
                const beat = @as(f32, @floatFromInt(i % 24_000)) / 24_000;
                v.* = (0.1 * @sin(2 * std.math.pi * f * @as(f32, @floatFromInt(i % 48_000)) / 48_000) + 0.05 * (rng.random().float(f32) - 0.5)) * (1 - beat);
            }
        }
        _ = try s.store.put(@intCast(m + 1), sr, ch);
        _ = try p.addMedia(gpa, "media/bench.wav", sr, 2, frames);
    }
    _ = try core.project.ensureMain(p, gpa);
    const beats = seconds * 2;
    const modes = [_]core.project.WarpMode{ .complex_pro, .beats, .complex, .beats, .tones };
    for (0..n_tracks) |i| {
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } })).created;
        var at: f64 = 0;
        while (at + 8 <= beats) : (at += 8) {
            const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = @intCast(i + 1), .start = q(at), .length = q(8), .offset = @intFromFloat(at * 24_000) } })).created;
            if (i < 12) _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = modes[i % modes.len] } });
        }
        const e = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
        for (0..4) |b| _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = e, .band = @intCast(b), .value = .{ .on = true, .kind = .bell, .freq_hz = 100 * std.math.pow(f32, 4, @floatFromInt(b)), .gain_db = 2, .q = 1 } } });
        _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .compressor } });
        if (i % 3 == 0) _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .shaper } });
        if (i == 5) _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .reverb } });
        if (i == 6) _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .delay } });
    }
    p.tempo_bpm = 126;
    return s;
}

const Bad = struct { at: f64, ms: f64, late: f64, faults: i64 };

const Round = struct {
    e: *eng.Engine,
    ns: f64,
    clock: bool,
    ms: []f32,
    missed: usize = 0,
    woken_late: usize = 0,
    bad: [8]Bad = undefined,
    n_bad: usize = 0,

    fn faults() i64 {
        const r = std.posix.getrusage(std.posix.rusage.SELF);
        return @as(i64, @intCast(r.minflt)) + @as(i64, @intCast(r.majflt));
    }

    fn run(r: *Round) void {
        const per: u64 = @intFromFloat(block / sr * 1e9 / r.ns);
        if (r.clock) {
            const c: TimeConstraint = .{ .period = @intCast(per), .computation = @intCast(per / 2), .constraint = @intCast(per), .preemptible = 1 };
            _ = thread_policy_set(mach_thread_self(), 2, &c, 4);
        }
        var l: [block]f32 = undefined;
        var rr: [block]f32 = undefined;
        var next = mach_absolute_time() + per;
        for (r.ms, 0..) |*ms, i| {
            if (r.clock) _ = mach_wait_until(next);
            const f0 = faults();
            const t0 = mach_absolute_time();
            r.e.processCycle(&.{}, &l, &rr);
            const t1 = mach_absolute_time();
            ms.* = @floatCast(@as(f64, @floatFromInt(t1 - t0)) * r.ns / 1e6);
            if (r.clock and t1 > next + per) {
                r.missed += 1;
                const b: Bad = .{ .at = @as(f64, @floatFromInt(i * block)) / sr, .ms = ms.*, .late = @as(f64, @floatFromInt(t0 -| next)) * r.ns / 1e6, .faults = faults() - f0 };
                if (b.late > 1) r.woken_late += 1;
                if (r.n_bad < r.bad.len) {
                    r.bad[r.n_bad] = b;
                    r.n_bad += 1;
                } else {
                    var k: usize = 0;
                    for (r.bad, 0..) |x, j| if (x.ms < r.bad[k].ms) {
                        k = j;
                    };
                    if (b.ms > r.bad[k].ms) r.bad[k] = b;
                }
                next = t1; // a device starts afresh after a dropout
            }
            next += per;
        }
    }
};

fn loadNow() [2]f64 {
    var l: [3]f64 = .{ 0, 0, 0 };
    _ = getloadavg(&l, 3);
    var sw: extern struct { total: u64, avail: u64, used: u64, page: u32, enc: u32 } = undefined;
    var n: usize = @sizeOf(@TypeOf(sw));
    const used: f64 = if (std.c.sysctlbyname("vm.swapusage", &sw, &n, null, 0) == 0) @as(f64, @floatFromInt(sw.used)) / (1 << 30) else 0;
    return .{ l[0], used };
}

fn round(gpa: std.mem.Allocator, sio: std.Io, song: *Song, ns: f64, seconds: f64, workers: u32, clock: bool, keep: bool) !usize {
    const e = try eng.Engine.create(gpa, .{ .io = sio, .device = .none, .sample_rate = sr, .buffer_frames = block, .workers = workers, .keep = keep });
    defer e.destroy();
    try e.publish(&song.p, &song.store);
    if (clock) { // as in the app: the device runs, then Play
        var l: [block]f32 = undefined;
        var rr: [block]f32 = undefined;
        for (0..500) |_| {
            e.processCycle(&.{}, &l, &rr);
            try sio.sleep(.fromMilliseconds(3), .awake);
        }
    }
    try e.transport(.play);
    var r: Round = .{ .e = e, .ns = ns, .clock = clock, .ms = try gpa.alloc(f32, @intFromFloat(seconds * sr / block)) };
    defer gpa.free(r.ms);
    const l0 = loadNow();
    const t = try std.Thread.spawn(.{}, Round.run, .{&r});
    t.join();
    var sum: f64 = 0;
    for (r.ms) |m| sum += m;
    const s = e.snapshot();
    std.mem.sort(f32, r.ms, {}, std.sort.asc(f32));
    const n = r.ms.len;
    print("RESULT dropouts mode={s} keep={s} workers={d} blocks={d} mean_ms={d:.2} p99_ms={d:.2} p999_ms={d:.2} max_ms={d:.2} budget_ms=2.67 missed={d} woken_late={d} fallbacks={d} locked_mb={d} refused={d} load={d:.1} swap_gb={d:.1}\n", .{ if (clock) "clock" else "pure", if (keep) "on" else "off", workers, n, sum / @as(f64, @floatFromInt(n)), r.ms[n * 99 / 100], r.ms[n * 999 / 1000], r.ms[n - 1], r.missed, r.woken_late, s.par.fallbacks, s.kept.bytes >> 20, s.kept.failed, l0[0], l0[1] });
    std.mem.sort(Bad, r.bad[0..r.n_bad], {}, struct {
        fn f(_: void, a: Bad, b: Bad) bool {
            return a.ms > b.ms;
        }
    }.f);
    for (r.bad[0..r.n_bad]) |b| print("    worst: song {d:.2} s, block {d:.2} ms, woken {d:.2} ms late, {d} page faults\n", .{ b.at, b.ms, b.late, b.faults });
    return r.missed;
}

pub fn main(gpa: std.mem.Allocator, sio: std.Io, seconds: f64, workers: ?u32, ns: f64) !void {
    var song = try build(gpa, sio, 30);
    defer song.p.deinit(gpa);
    defer song.store.deinit();
    const w = workers orelse eng.engine.parWorkersAuto();
    const len = @min(seconds, 27);
    _ = try round(gpa, sio, &song, ns, len, 0, false, false);
    _ = try round(gpa, sio, &song, ns, len, w, false, false);
    var missed = [2]usize{ 0, 0 };
    for (0..2) |_| for ([_]bool{ false, true }, 0..) |k, i| {
        missed[i] += try round(gpa, sio, &song, ns, len, w, true, k);
    };
    print("RESULT dropouts total missed: keep off {d}, on {d}\n", .{ missed[0], missed[1] });
}
