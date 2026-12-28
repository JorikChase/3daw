//! `zig build bench` — engine performance + realtime audit (docs/perf/2026-12.md).
//!
//! Builds a worst-case project and drives the engine's realtime path (`Engine.processCycle`, the
//! same call the CoreAudio IOProc makes) at 64 and 128 samples, timing every cycle:
//!   - 200 audio tracks, a 1-bar clip every bar for 64 bars (8 synthesised stereo media)
//!   - heavy automation: gain + pan lanes with a bent point every 1/16, an EQ band gain lane every
//!     1/8, a compressor threshold lane every 1/4, on every track; an LFO on the EQ freq of 32 tracks
//!   - every native FX: EQ (4 bands) + compressor on every track, then delay, saturator, limiter,
//!     multiband, tune, reverb, shaper in rotation; the 5 analysis devices (scope, correlation,
//!     spectrum, loudness, width) on 40 tracks
//!   - Session view: 64 tracks × 4 scenes of 1-bar clips, launch quantised to the beat, a new
//!     scene launched every beat (64 clips start together on each beat)
//!   - the control thread republishes the project every 100 ms of audio (edits while playing)
//! Prints cycle time (mean / p99 / p99.9 / max), CPU % of the period, deadline misses against the
//! 0.85 × period budget (R3), graph compile time, peak RSS, and — when the rtcheck interposer is
//! loaded (the build step does that) — allocations, locks, waits and syscalls on the audio thread.
//!
//!   zig build bench                         simulated realtime (no device), 30 s per buffer size
//!   zig build bench -- --seconds 10         shorter
//!   zig build bench -- --tracks 100         smaller project
//!   zig build bench -- --device             also run on CoreAudio for real xruns (≤ −30 dBFS)
//!   zig build bench -- --dropouts           17-track song against the clock (bench_dropouts.zig)
//!   zig build bench -- --workers 3          one worker count only (0 = single thread)
const std = @import("std");
const core = @import("core");
const io = @import("io");
const eng = @import("engine");

const Name = core.Name;
const q = core.time.quarters;
const print = std.debug.print;

extern "c" fn mach_absolute_time() u64;
const Timebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *Timebase) c_int;

const Opts = struct {
    tracks: usize = 200,
    seconds: f64 = 30,
    device: bool = false,
    breakdown: bool = false,
    dropouts: bool = false,
    /// Only this worker count (default: single thread and the automatic count).
    workers: ?u32 = null,
    /// Only this breakdown row (for profiling one feature).
    row: ?[]const u8 = null,
    bars: u32 = 64,
};

/// What goes into the song. `full` is the worst case; `--breakdown` turns one thing on at a time.
const Features = struct {
    eq: bool = true,
    comp: bool = true,
    /// One device kind on every track instead of the rotation (breakdown).
    only: ?core.project.DeviceKind = null,
    rotation: bool = true,
    analysis_tracks: usize = 40,
    auto_gainpan: bool = true,
    auto_eq: bool = true,
    auto_comp: bool = true,
    lfo_tracks: usize = 32,
    session_tracks: usize = 64,

    const none: Features = .{ .eq = false, .comp = false, .rotation = false, .analysis_tracks = 0, .auto_gainpan = false, .auto_eq = false, .auto_comp = false, .lfo_tracks = 0, .session_tracks = 0 };
};

const sr: f64 = 48_000;
const bpm: f64 = 120;

fn noise(seed: *u32) f32 {
    seed.* = seed.* *% 1664525 +% 1013904223;
    return @as(f32, @floatFromInt(seed.*)) / 4294967296.0 * 2 - 1;
}

const Song = struct {
    p: core.Project,
    store: io.MediaStore,
    n_scenes: u16,
    analysis: usize,
};

fn buildSong(gpa: std.mem.Allocator, sio: std.Io, o: Opts, f: Features) !Song {
    var s: Song = .{ .p = .{ .tempo_bpm = bpm, .sample_rate = sr }, .store = .init(gpa, sio), .n_scenes = 4, .analysis = 0 };
    const p = &s.p;
    // 8 stereo media, 2 s each: tones + noise, different per media
    const media_frames = 96_000;
    for (0..8) |m| {
        const ch = try gpa.alloc([]f32, 2);
        var seed: u32 = @intCast(m + 1);
        for (0..2) |c| {
            ch[c] = try gpa.alloc(f32, media_frames);
            const f1 = 55.0 * @as(f64, @floatFromInt(m + 1));
            for (ch[c], 0..) |*v, i| {
                const t = @as(f64, @floatFromInt(i)) / sr;
                v.* = @floatCast(0.2 * @sin(2 * std.math.pi * f1 * t) + 0.1 * @sin(2 * std.math.pi * f1 * 3.01 * t + @as(f64, @floatFromInt(c))));
                v.* += 0.05 * noise(&seed);
            }
        }
        _ = try s.store.put(@intCast(m + 1), sr, ch);
        _ = try p.addMedia(gpa, "media/bench.wav", sr, 2, media_frames);
    }
    _ = try core.project.ensureMain(p, gpa); // every track sums into the main track, as in the app
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .quarter } });
    var scenes: [4]core.Id = undefined;
    for (&scenes) |*sc| sc.* = (try p.apply(gpa, .{ .add_scene = .{} })).created;

    const rot = [_]core.project.DeviceKind{ .delay, .saturator, .limiter, .multiband, .tune, .reverb, .shaper };
    const ana = [_]core.project.DeviceKind{ .scope, .correlation, .spectrum, .loudness, .width };
    var pts: std.ArrayList(core.project.auto_takes.NewAutoPoint) = .empty;
    defer pts.deinit(gpa);
    var seed: u32 = 12345;

    for (0..o.tracks) |ti| {
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
        // arrangement: a 1-bar clip every bar
        var bar: u32 = 0;
        while (bar < o.bars) : (bar += 1) {
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = @intCast(1 + (ti + bar) % 8), .start = q(@floatFromInt(bar * 4)), .length = q(4), .offset = (bar * 997) % 40_000 } });
        }
        // devices: EQ (4 bands) + compressor + one rotating FX
        var eq: core.Id = core.project.none;
        if (f.eq or f.auto_eq or f.lfo_tracks > 0) {
            eq = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
            for (0..4) |b| _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = @intCast(b), .value = .{ .on = true, .kind = if (b == 0) .low_cut else .bell, .freq_hz = 80 * std.math.pow(f32, 3, @floatFromInt(b)), .gain_db = 3, .q = 1 } } });
        }
        var comp: core.Id = core.project.none;
        if (f.comp or f.auto_comp) comp = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .compressor } })).created;
        if (f.only) |k| {
            _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = k } });
            if (core.fx.isAnalysis(fxKind(k) orelse .compressor)) s.analysis += 1;
        } else if (f.rotation) _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = rot[ti % rot.len] } });
        if (ti < f.analysis_tracks) {
            _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = ana[ti % ana.len] } });
            s.analysis += 1;
        }
        // automation
        const lanes = [_]struct { addr: core.project.ParamAddr, step: f64, lo: f32, hi: f32 }{
            .{ .addr = .{ .owner = t, .param = core.project.params.track_gain }, .step = 0.25, .lo = 0.05, .hi = 0.35 }, // −57..−37 dB: quiet on a device
            .{ .addr = .{ .owner = t, .param = core.project.params.track_pan }, .step = 0.25, .lo = 0.2, .hi = 0.8 },
            .{ .addr = .{ .owner = eq, .param = core.project.params.eq(1, core.project.params.eq_gain) }, .step = 0.5, .lo = 0.3, .hi = 0.7 },
            .{ .addr = .{ .owner = comp, .param = 0 }, .step = 1, .lo = 0.3, .hi = 0.9 },
        };
        for (lanes, 0..) |ln, li| {
            const on = switch (li) {
                0, 1 => f.auto_gainpan,
                2 => f.auto_eq,
                else => f.auto_comp,
            };
            if (!on) continue;
            const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = ln.addr } })).created;
            pts.clearRetainingCapacity();
            var at: f64 = 0;
            while (at < @as(f64, @floatFromInt(o.bars * 4))) : (at += ln.step) {
                const u = (noise(&seed) + 1) / 2;
                try pts.append(gpa, .{ .tick = q(at), .value = ln.lo + (ln.hi - ln.lo) * u, .bend = noise(&seed) * 0.6 });
            }
            _ = try p.apply(gpa, .{ .add_auto_points = .{ .lane = lane, .points = pts.items } });
        }
        if (ti < f.lfo_tracks) {
            const lfo = (try p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .lfo } })).created;
            _ = try p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = eq, .param = core.project.params.eq(2, core.project.params.eq_freq) }, .depth = 0.2 } });
        }
        // Session view: 64 tracks with a 1-bar clip in each of the 4 scenes
        if (ti < f.session_tracks) for (scenes, 0..) |sc, k| {
            _ = try p.apply(gpa, .{ .add_session_clip = .{ .track = t, .scene = sc, .media = @intCast(1 + (ti + k) % 8), .length = q(4), .offset = k * 5000 } });
        };
    }
    return s;
}

const Stats = struct {
    buffer: u32,
    cycles: usize,
    mean_us: f64,
    p99_us: f64,
    p999_us: f64,
    max_us: f64,
    period_us: f64,
    misses: usize,
    swaps: u64,
};

fn pct(sorted: []const f64, p: f64) f64 {
    const i: usize = @intFromFloat(@min(@as(f64, @floatFromInt(sorted.len - 1)), @ceil(p * @as(f64, @floatFromInt(sorted.len))) - 1));
    return sorted[i];
}

fn runSim(gpa: std.mem.Allocator, sio: std.Io, song: *Song, buffer: u32, seconds: f64, ticks_ns: f64, workers: u32) !Stats {
    const e = try eng.Engine.create(gpa, .{ .io = sio, .device = .none, .sample_rate = sr, .buffer_frames = buffer, .workers = workers });
    defer e.destroy();
    try e.publish(&song.p, &song.store);
    try e.transport(.play);
    const l = try gpa.alloc(f32, buffer);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, buffer);
    defer gpa.free(r);
    const warm: usize = @intFromFloat(1.0 * sr / @as(f64, @floatFromInt(buffer)));
    const n: usize = @intFromFloat(seconds * sr / @as(f64, @floatFromInt(buffer)));
    const times = try gpa.alloc(f64, n);
    defer gpa.free(times);
    const beat: u64 = @intFromFloat(sr * 60 / bpm);
    const republish: u64 = @intFromFloat(sr * 0.1);
    var frames: u64 = 0;
    var next_launch: u64 = beat / 2;
    var next_pub: u64 = republish;
    var scene: u16 = 0;
    var k: usize = 0;
    while (k < warm + n) : (k += 1) {
        // control thread work between cycles (not timed): scene launch mid-beat, republish
        if (frames >= next_launch) {
            try e.transport(.{ .session = .{ .scene = scene } });
            scene = (scene + 1) % song.n_scenes;
            next_launch += beat;
        }
        if (frames >= next_pub) {
            try e.publish(&song.p, &song.store);
            next_pub += republish;
            _ = e.snapshot();
        }
        const t0 = mach_absolute_time();
        e.processCycle(&.{}, l, r);
        const dt = @as(f64, @floatFromInt(mach_absolute_time() - t0)) * ticks_ns / 1000.0;
        if (k >= warm) times[k - warm] = dt;
        frames += buffer;
    }
    const snap = e.snapshot();
    const swaps = snap.graph_swaps;
    if (workers > 0) print("  parallel: {d} workers, {d} parallel / {d} single segments, {d}/{d} nodes on workers, fallbacks {d}, max idle wait {d:.0} µs\n", .{ snap.workers, snap.par.parallel_segments, snap.par.single_segments, snap.par.worker_nodes, snap.par.total_nodes, snap.par.fallbacks, @as(f64, @floatFromInt(snap.par.max_wait_ns)) / 1000 });
    var sum: f64 = 0;
    for (times) |t| sum += t;
    const period_us = @as(f64, @floatFromInt(buffer)) / sr * 1e6;
    var misses: usize = 0;
    for (times) |t| {
        if (t > 0.85 * period_us) misses += 1;
    }
    std.mem.sort(f64, times, {}, std.sort.asc(f64));
    return .{ .buffer = buffer, .cycles = n, .mean_us = sum / @as(f64, @floatFromInt(n)), .p99_us = pct(times, 0.99), .p999_us = pct(times, 0.999), .max_us = times[n - 1], .period_us = period_us, .misses = misses, .swaps = swaps };
}

fn runDevice(gpa: std.mem.Allocator, sio: std.Io, song: *Song, buffer: u32, seconds: f64, workers: u32) !void {
    const e = try eng.Engine.create(gpa, .{ .io = sio, .buffer_frames = buffer, .output_ceiling_db = -30, .workers = workers });
    defer e.destroy();
    try e.publish(&song.p, &song.store);
    try e.start();
    try e.transport(.play);
    const beat_ms: i64 = @intFromFloat(60_000 / bpm);
    var elapsed: i64 = 0;
    var scene: u16 = 0;
    var last_pub: i64 = 0;
    const tick: i64 = 25;
    while (elapsed < @as(i64, @intFromFloat(seconds * 1000))) : (elapsed += tick) {
        try sio.sleep(.fromMilliseconds(tick), .awake);
        if (@mod(elapsed, beat_ms) < tick) {
            try e.transport(.{ .session = .{ .scene = scene } });
            scene = (scene + 1) % song.n_scenes;
        }
        if (elapsed - last_pub >= 100) {
            try e.publish(&song.p, &song.store);
            last_pub = elapsed;
        }
        _ = e.snapshot();
    }
    const s = e.snapshot();
    const dev_buf = e.deviceBuffer();
    e.stop();
    print("RESULT device workers={d} buffer={d} (device {?d}) seconds={d} xruns={d} graph_swaps={d} parallel_segments={d} worker_nodes={d}/{d} fallbacks={d} workgroup_joined={d} rt_policy={d}\n", .{ workers, buffer, dev_buf, seconds, s.xruns, s.graph_swaps, s.par.parallel_segments, s.par.worker_nodes, s.par.total_nodes, s.par.fallbacks, s.par.workgroup_joined, s.par.rt_policy_ok });
}

fn maxRssMb() f64 {
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    return @as(f64, @floatFromInt(ru.maxrss)) / (1024 * 1024); // bytes on macOS
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const sio = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var o: Opts = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--device")) o.device = true
        else if (std.mem.eql(u8, a, "--dropouts")) o.dropouts = true
        else if (std.mem.eql(u8, a, "--breakdown")) o.breakdown = true
        else if (std.mem.eql(u8, a, "--workers") and i + 1 < args.len) {
            i += 1;
            o.workers = try std.fmt.parseInt(u32, args[i], 10);
        }
        else if (std.mem.eql(u8, a, "--row") and i + 1 < args.len) {
            i += 1;
            o.row = args[i];
            o.breakdown = true;
        }
        else if (std.mem.eql(u8, a, "--tracks") and i + 1 < args.len) {
            i += 1;
            o.tracks = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--seconds") and i + 1 < args.len) {
            i += 1;
            o.seconds = try std.fmt.parseFloat(f64, args[i]);
        } else return error.UnknownOption;
    }
    var tb: Timebase = .{ .numer = 1, .denom = 1 };
    _ = mach_timebase_info(&tb);
    const ticks_ns = @as(f64, @floatFromInt(tb.numer)) / @as(f64, @floatFromInt(tb.denom));
    const audit = core.rt.tripwire.init();

    if (o.dropouts) return @import("bench_dropouts.zig").main(gpa, sio, o.seconds, o.workers, ticks_ns);
    if (o.breakdown) return breakdown(gpa, sio, o, ticks_ns);
    const t0 = mach_absolute_time();
    var song = try buildSong(gpa, sio, o, .{});
    defer song.p.deinit(gpa);
    defer song.store.deinit();
    const build_ms = @as(f64, @floatFromInt(mach_absolute_time() - t0)) * ticks_ns / 1e6;
    var n_points: usize = 0;
    var n_clips: usize = 0;
    var n_sess: usize = 0;
    for (song.p.tracks.items) |t| {
        n_points += t.auto_points.items.len;
        for (t.clips.items) |c| {
            if (c.lane != core.project.none and p_isScene(&song.p, c.lane)) n_sess += 1 else n_clips += 1;
        }
    }

    // graph compile time (control thread cost of every edit)
    {
        const e = try eng.Engine.create(gpa, .{ .io = sio, .device = .none, .sample_rate = sr });
        defer e.destroy();
        var best: f64 = std.math.inf(f64);
        for (0..5) |_| {
            const c0 = mach_absolute_time();
            try e.publish(&song.p, &song.store);
            best = @min(best, @as(f64, @floatFromInt(mach_absolute_time() - c0)) * ticks_ns / 1e6);
        }
        print("project: {d} tracks, {d} clips, {d} automation points, {d} session clips, {d} analysis devices (built in {d:.0} ms)\n", .{ song.p.tracks.items.len, n_clips, n_points, n_sess, song.analysis, build_ms });
        print("graph compile + publish: {d:.1} ms (best of 5)\n", .{best});
    }

    print("rt audit: {s}\n", .{if (audit) "rtcheck interposer loaded" else "OFF (run through `zig build bench` to load librtcheck)"});
    const before = core.rt.tripwire.read();
    const auto_w = o.workers orelse eng.engine.parWorkersAuto();
    for ([_]u32{ 64, 128 }) |b| for ([_]u32{ 0, auto_w }) |nw| {
        if (o.workers) |want| if (want != nw) continue;
        const s = try runSim(gpa, sio, &song, b, o.seconds, ticks_ns, nw);
        print("RESULT sim workers={d} buffer={d} cycles={d} mean_us={d:.1} p99_us={d:.1} p999_us={d:.1} max_us={d:.1} period_us={d:.1} cpu_mean={d:.1}% cpu_worst={d:.1}% misses={d} swaps={d}\n", .{ nw, s.buffer, s.cycles, s.mean_us, s.p99_us, s.p999_us, s.max_us, s.period_us, 100 * s.mean_us / s.period_us, 100 * s.max_us / s.period_us, s.misses, s.swaps });
    };
    if (core.rt.tripwire.read()) |after| {
        const b0 = before.?;
        const d = core.rt.tripwire.Counts{ .alloc = after.alloc - b0.alloc, .lock = after.lock - b0.lock, .wait = after.wait - b0.wait, .syscall = after.syscall - b0.syscall, .first = after.first };
        print("RESULT rt alloc={d} lock={d} wait={d} syscall={d} first={s}\n", .{ d.alloc, d.lock, d.wait, d.syscall, std.mem.sliceTo(&d.first, 0) });
    }
    print("RESULT memory peak_rss_mb={d:.0}\n", .{maxRssMb()});
    if (o.device) for ([_]u32{ 64, 128 }) |b| for ([_]u32{ 0, auto_w }) |nw| {
        if (o.workers) |want| if (want != nw) continue;
        try runDevice(gpa, sio, &song, b, @min(o.seconds, 20), nw);
    };
}

fn p_isScene(p: *const core.Project, id: core.Id) bool {
    for (p.scenes.items) |s| if (s.id == id) return true;
    return false;
}

fn fxKind(k: core.project.DeviceKind) ?core.fx.Kind {
    return switch (k) {
        .eq, .shaper, .plugin => null,
        inline else => |t| @field(core.fx.Kind, @tagName(t)),
    };
}

/// Cost of one thing at a time: 8 tracks with only that feature, µs per track per cycle (minus
/// the bare 8-track baseline), at 64 and 128 samples. Session launches are on in the "session" row.
fn breakdown(gpa: std.mem.Allocator, sio: std.Io, o: Opts, ticks_ns: f64) !void {
    var none = Features.none;
    none.eq = false;
    const K = core.project.DeviceKind;
    const rows = [_]Row{
        .{ .name = "bare (clips only)", .f = none },
        .{ .name = "gain+pan automation (1/16)", .f = with(none, "auto_gainpan") },
        .{ .name = "eq 4 bands", .f = with(none, "eq") },
        .{ .name = "eq + band-gain automation", .f = with(with(none, "eq"), "auto_eq") },
        .{ .name = "eq + LFO on freq", .f = blk: {
            var x = with(none, "eq");
            x.lfo_tracks = 1000;
            break :blk x;
        } },
        .{ .name = "compressor", .f = with(none, "comp") },
        .{ .name = "compressor + threshold automation", .f = with(with(none, "comp"), "auto_comp") },
        .{ .name = "session: 4 scenes, launch every beat", .f = blk: {
            var x = none;
            x.session_tracks = 1000;
            break :blk x;
        } },
    } ++ kinds(none, &[_]K{ .delay, .saturator, .limiter, .multiband, .tune, .reverb, .shaper, .scope, .correlation, .spectrum, .loudness, .width });
    const nt = 8;
    var base = [2]f64{ 0, 0 };
    print("BREAKDOWN µs per track per cycle (8 tracks, minus bare), {d} s per row\n", .{o.seconds});
    print("{s:<40} {s:>10} {s:>10}\n", .{ "feature", "@64", "@128" });
    for (rows, 0..) |row, ri| {
        if (o.row) |want| if (ri != 0 and !std.mem.eql(u8, want, row.name)) continue;
        var oo = o;
        oo.tracks = nt;
        var song = try buildSong(gpa, sio, oo, row.f);
        defer song.p.deinit(gpa);
        defer song.store.deinit();
        var v: [2]f64 = undefined;
        for ([_]u32{ 64, 128 }, 0..) |b, bi| {
            const s = try runSim(gpa, sio, &song, b, o.seconds, ticks_ns, 0);
            v[bi] = s.mean_us;
        }
        if (ri == 0) base = v;
        const d = if (ri == 0) v else .{ v[0] - base[0], v[1] - base[1] };
        print("BREAKDOWN {s:<30} {d:>10.2} {d:>10.2}\n", .{ row.name, d[0] / nt, d[1] / nt });
    }
}

fn with(f: Features, comptime field: []const u8) Features {
    var x = f;
    @field(x, field) = true;
    return x;
}

const Row = struct { name: []const u8, f: Features };

fn kinds(none: Features, comptime ks: []const core.project.DeviceKind) [ks.len]Row {
    var out: [ks.len]Row = undefined;
    inline for (ks, 0..) |k, i| {
        var x = none;
        x.only = k;
        out[i] = .{ .name = @tagName(k), .f = x };
    }
    return out;
}
