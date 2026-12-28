//! Engine golden and path tests (docs/m1/WS-A.md):
//!  (a) offline render of a 2-track project (clips + EQ + pan) == independent reference, ≤ −120 dBFS
//!  (b) realtime path (`processCycle`, odd block sizes) == offline render, bit-exact, across graph swaps
//!  (c) project save → load → render is bit-identical
//!  (d) SRC: a 44.1 kHz clip in a 48 kHz project matches the analytic signal within −90 dBFS
//!  plus recording through the realtime path with injected input, and an opt-in CoreAudio run.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");
const graph = @import("graph.zig");
const render = @import("render.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;
const q = core.time.quarters;

fn noise(seed: *u32) f32 {
    seed.* = seed.* *% 1664525 +% 1013904223;
    return @as(f32, @floatFromInt(seed.*)) / 4294967296.0 * 2 - 1;
}

/// Deterministic test material: tones + a little noise.
fn signal(n: usize, rate: f64, f1: f64, f2: f64, seed0: u32) ![]f32 {
    const x = try gpa.alloc(f32, n);
    var seed = seed0;
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / rate;
        v.* = @floatCast(0.3 * @sin(2 * std.math.pi * f1 * t) + 0.15 * @sin(2 * std.math.pi * f2 * t));
        v.* += 0.05 * noise(&seed);
    }
    return x;
}

const Fixture = struct {
    p: core.Project,
    store: io.MediaStore,
    t1: core.Id,
    t2: core.Id,
    eq1: core.Id,
    eq2: core.Id,

    fn deinit(f: *Fixture) void {
        f.p.deinit(gpa);
        f.store.deinit();
    }
};

/// 2 tracks: stereo media on A (gain −3 dB, pan −0.5, EQ low cut + bell), mono media on B
/// (clip gain −6 dB, offset, pan +0.7, EQ high shelf + notch), at 120 BPM / 48 kHz.
fn makeFixture() !Fixture {
    var f: Fixture = .{ .p = .{ .tempo_bpm = 120, .sample_rate = 48_000 }, .store = .init(gpa, testing.io), .t1 = 0, .t2 = 0, .eq1 = 0, .eq2 = 0 };
    errdefer f.deinit();
    const n = 48_000;
    const a0 = try signal(n, 48_000, 110, 2500, 1);
    const a1 = try signal(n, 48_000, 220, 5000, 2);
    const b0 = try signal(n, 48_000, 330, 7000, 3);
    {
        const ch = try gpa.alloc([]f32, 2);
        ch[0] = a0;
        ch[1] = a1;
        _ = try f.store.put(1, 48_000, ch);
        const chb = try gpa.alloc([]f32, 1);
        chb[0] = b0;
        _ = try f.store.put(2, 48_000, chb);
    }
    _ = try f.p.addMedia(gpa, "media/0001-a.wav", 48_000, 2, n);
    _ = try f.p.addMedia(gpa, "media/0002-b.wav", 48_000, 1, n);
    const p = &f.p;
    f.t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    f.t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("B") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = f.t1, .media = 1, .start = 0, .length = q(1.5) } });
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = f.t1, .media = 1, .start = q(1.75), .length = q(0.5), .offset = 1000 } });
    const c2 = (try p.apply(gpa, .{ .add_clip = .{ .track = f.t2, .media = 2, .start = q(0.5), .length = q(1.5), .offset = 777 } })).created;
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = c2, .db = -6 } });
    _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = f.t1, .db = -3 } });
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = f.t1, .pan = -0.5 } });
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = f.t2, .pan = 0.7 } });
    f.eq1 = (try p.apply(gpa, .{ .add_device = .{ .track = f.t1, .kind = .eq } })).created;
    f.eq2 = (try p.apply(gpa, .{ .add_device = .{ .track = f.t2, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = f.eq1, .band = 0, .value = .{ .on = true, .kind = .low_cut, .freq_hz = 80, .slope_db = 24 } } });
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = f.eq1, .band = 1, .value = .{ .on = true, .kind = .bell, .freq_hz = 2500, .gain_db = -6, .q = 1.5 } } });
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = f.eq2, .band = 2, .value = .{ .on = true, .kind = .high_shelf, .freq_hz = 6000, .gain_db = 4 } } });
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = f.eq2, .band = 5, .value = .{ .on = true, .kind = .notch, .freq_hz = 330, .q = 4 } } });
    return f;
}

fn peakDiff(a: [2][]const f32, b: [2][]const f32) f64 {
    var m: f64 = 0;
    for (0..2) |c| for (a[c], b[c]) |x, y| {
        m = @max(m, @abs(@as(f64, x) - y));
    };
    return m;
}

fn dbfs(x: f64) f64 {
    return 20 * std.math.log10(x + 1e-300);
}

/// Independent reference for (a): straight from the model with dsp primitives, no engine code.
fn reference(f: *const Fixture, frames: usize) ![2][]f32 {
    const out_l = try gpa.alloc(f32, frames);
    const out_r = try gpa.alloc(f32, frames);
    @memset(out_l, 0);
    @memset(out_r, 0);
    const bpm = f.p.tempo_bpm;
    const sr = f.p.sample_rate;
    const l = try gpa.alloc(f32, frames);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, frames);
    defer gpa.free(r);
    for (f.p.tracks.items) |t| {
        @memset(l, 0);
        @memset(r, 0);
        for (t.clips.items) |c| {
            const b = f.store.get(c.media).?;
            const s: usize = @intFromFloat(@round(core.time.tickToSample(c.start, bpm, sr)));
            const e: usize = @intFromFloat(@round(core.time.tickToSample(c.start + c.length, bpm, sr)));
            const g = dsp.dbToLin(c.gain_db);
            for (s..@min(e, frames)) |i| {
                const idx = c.offset + (i - s);
                if (idx >= b.frames()) break;
                l[i] += b.channels[0][idx] * g;
                r[i] += b.channels[if (b.channels.len > 1) 1 else 0][idx] * g;
            }
        }
        for (t.devices.items) |d| {
            var eq = dsp.TrackEq.init(sr);
            eq.configure(&d.eq, d.eq_cfg.gain_scale);
            if (!d.bypass) eq.process(l, r, null);
        }
        const pg = dsp.panGain(t.pan);
        const fg = dsp.dbToLin(t.gain_db);
        for (out_l, out_r, l, r) |*ol, *or_, x, y| {
            ol.* += x * (fg * pg[0]);
            or_.* += y * (fg * pg[1]);
        }
    }
    return .{ out_l, out_r };
}

test "(a) golden: offline render of a 2-track project == independent reference (≤ −120 dBFS)" {
    var f = try makeFixture();
    defer f.deinit();
    const got = try engine.renderToBuffers(gpa, &f.p, &f.store, .{});
    defer for (got) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, 54_000), got[0].len); // last clip ends at 2.25 quarters
    const want = try reference(&f, got[0].len);
    defer for (want) |c| gpa.free(c);
    const d = peakDiff(got, want);
    std.debug.print("\n[a] offline vs reference: peak diff {e:.2} ({d:.1} dBFS), signal peak {d:.3}\n", .{ d, dbfs(d), dsp.meter.peak(got[0]) });
    try testing.expect(dsp.meter.peak(got[0]) > 0.05 and dsp.meter.peak(got[1]) > 0.05);
    try testing.expect(dbfs(d) <= -120);

    // negative control: a different pan must not null
    _ = try f.p.apply(gpa, .{ .set_track_pan = .{ .track = f.t2, .pan = 0.6 } });
    const off = try engine.renderToBuffers(gpa, &f.p, &f.store, .{});
    defer for (off) |c| gpa.free(c);
    try testing.expect(dbfs(peakDiff(off, want)) > -60);
}

test "(b) realtime path == offline render, bit-exact, across graph swaps" {
    var f = try makeFixture();
    defer f.deinit();
    const total: usize = 48_000;
    const swap_at: usize = 16_384; // multiple of the offline block (4096)
    const same_at: usize = 32_768;

    // P2: an EQ edit, a fader move and a mute toggle, all through commands
    var p2 = try f.p.clone(gpa);
    defer p2.deinit(gpa);
    _ = try p2.apply(gpa, .{ .set_eq_band = .{ .device = f.eq1, .band = 1, .value = .{ .on = true, .kind = .bell, .freq_hz = 1800, .gain_db = 3, .q = 0.9 } } });
    _ = try p2.apply(gpa, .{ .set_track_gain = .{ .track = f.t2, .db = -10 } });

    // realtime path
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&f.p, &f.store);
    try e.transport(.play);
    const rt_l = try gpa.alloc(f32, total);
    defer gpa.free(rt_l);
    const rt_r = try gpa.alloc(f32, total);
    defer gpa.free(rt_r);
    const sizes = [_]usize{ 128, 61, 256, 1, 512, 97, 64, 1024 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < total) : (k += 1) {
        if (pos == swap_at) try e.publish(&p2, &f.store);
        if (pos == same_at) try e.publish(&p2, &f.store); // identical republish must be inaudible
        var n = sizes[k % sizes.len];
        const next_event = if (pos < swap_at) swap_at else if (pos < same_at) same_at else total;
        n = @min(n, next_event - pos);
        const no_input: []const []const f32 = &.{};
        e.processCycle(no_input, rt_l[pos..][0..n], rt_r[pos..][0..n]);
        pos += n;
    }
    const st = e.snapshot();
    try testing.expectEqual(@as(u64, 3), st.graph_swaps);
    try testing.expectEqual(p2.revision, st.revision);
    try testing.expect(st.playing);
    try testing.expectEqual(@as(usize, 2), st.n_tracks);

    // offline: same graphs, 4096 blocks, swap at the same sample
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g1 = try graph.compile(gpa, &f.p, &f.store, 48_000, &slots);
    defer g1.destroy(gpa);
    const g2 = try graph.compile(gpa, &p2, &f.store, 48_000, &slots);
    defer g2.destroy(gpa);
    const r = try render.Renderer.create(gpa, 48_000);
    defer r.destroy(gpa);
    r.playing = true;
    const off_l = try gpa.alloc(f32, total);
    defer gpa.free(off_l);
    const off_r = try gpa.alloc(f32, total);
    defer gpa.free(off_r);
    pos = 0;
    while (pos < total) {
        const g = if (pos < swap_at) g1 else g2;
        const n = @min(engine.offline_block, total - pos);
        r.process(g, off_l[pos..][0..n], off_r[pos..][0..n]);
        pos += n;
    }
    try testing.expectEqualSlices(f32, off_l, rt_l);
    try testing.expectEqualSlices(f32, off_r, rt_r);
    // and the swap really changed the audio after swap_at
    const g1_only = try engine.renderToBuffers(gpa, &f.p, &f.store, .{ .end = q(2) });
    defer for (g1_only) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, g1_only[0][0..swap_at], rt_l[0..swap_at]);
    try testing.expect(peakDiff(.{ g1_only[0][swap_at..], g1_only[1][swap_at..] }, .{ rt_l[swap_at..], rt_r[swap_at..] }) > 1e-3);
}

test "(c) save → load → render is bit-identical" {
    const io_ = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try makeFixture();
    defer f.deinit();
    // Put the fixture's media on disk (float WAV, lossless) and import it the normal way.
    var p: core.Project = .{ .tempo_bpm = 100 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, io_);
    defer store.deinit();
    for ([_]core.MediaId{ 1, 2 }, [_][]const u8{ "a.wav", "b.wav" }) |id, name| {
        const b = f.store.get(id).?;
        try io.wav.writeFile(gpa, io_, tmp.dir, name, b.channels, 48_000, .f32);
        const got = try io.project_file.importWav(gpa, io_, tmp.dir, name, tmp.dir, "Song.3daw", &p, &store);
        try testing.expectEqual(id, got);
    }
    // same tracks/clips/devices as the fixture, rebuilt by commands on the new project
    for (f.p.tracks.items) |t| {
        const nt = (try p.apply(gpa, .{ .add_track = .{ .name = t.name } })).created;
        _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = nt, .db = t.gain_db } });
        _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = nt, .pan = t.pan } });
        for (t.clips.items) |c| {
            const nc = (try p.apply(gpa, .{ .add_clip = .{ .track = nt, .media = c.media, .start = c.start, .length = c.length, .offset = c.offset } })).created;
            _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = nc, .db = c.gain_db } });
        }
        for (t.devices.items) |d| {
            const nd = (try p.apply(gpa, .{ .add_device = .{ .track = nt, .kind = .eq } })).created;
            for (d.eq, 0..) |b, i| if (b.on) {
                _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = nd, .band = @intCast(i), .value = b } });
            };
        }
    }
    const before = try engine.renderToBuffers(gpa, &p, &store, .{});
    defer for (before) |c| gpa.free(c);

    try io.project_file.save(gpa, io_, tmp.dir, "Song.3daw", &p);
    var p2 = try io.project_file.load(gpa, io_, tmp.dir, "Song.3daw");
    defer p2.deinit(gpa);
    var store2 = io.MediaStore.init(gpa, io_);
    defer store2.deinit();
    try testing.expectEqual(@as(usize, 0), try io.project_file.loadMedia(gpa, io_, tmp.dir, "Song.3daw", &p2, &store2));
    const after = try engine.renderToBuffers(gpa, &p2, &store2, .{});
    defer for (after) |c| gpa.free(c);
    try testing.expect(dsp.meter.peak(before[0]) > 0.05);
    try testing.expectEqualSlices(f32, before[0], after[0]);
    try testing.expectEqualSlices(f32, before[1], after[1]);

    // renderOffline writes the same samples to a WAV
    const st = try engine.renderOfflineTo(gpa, io_, &p2, &store2, .{}, tmp.dir, "Song.3daw/render.wav");
    try testing.expectEqual(@as(u64, before[0].len), st.frames);
    var w = try io.wav.readFile(gpa, io_, tmp.dir, "Song.3daw/render.wav");
    defer w.deinit(gpa);
    try testing.expectEqualSlices(f32, before[1], w.channels[1]);
}

test "(d) golden: 44.1 kHz clip in a 48 kHz project == analytic signal within −90 dBFS" {
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const freqs = [_]f64{ 220, 1000, 4000, 9000, 15000 };
    const amp = 0.18;
    const src_rate = 44_100.0;
    const n_src: usize = 44_100;
    const x = try gpa.alloc(f32, n_src);
    for (x, 0..) |*v, i| {
        var s: f64 = 0;
        for (freqs) |fq| s += amp * @sin(2 * std.math.pi * fq * @as(f64, @floatFromInt(i)) / src_rate);
        v.* = @floatCast(s);
    }
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try store.put(1, src_rate, ch);
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-tones.wav", src_rate, 1, n_src);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(2) } }); // 1 s
    const got = try engine.renderToBuffers(gpa, &p, &store, .{});
    defer for (got) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, 48_000), got[0].len);
    const pg = dsp.panGain(0);
    var worst: f64 = 0;
    // skip 20 ms at each end: the media really starts/ends there, so the kernel sees silence
    for (960..48_000 - 960) |i| {
        var s: f64 = 0;
        for (freqs) |fq| s += amp * @sin(2 * std.math.pi * fq * @as(f64, @floatFromInt(i)) / 48_000.0);
        worst = @max(worst, @abs(@as(f64, got[0][i]) - s * pg[0]));
        worst = @max(worst, @abs(@as(f64, got[1][i]) - s * pg[1]));
    }
    std.debug.print("[d] SRC 44.1k→48k (5 tones ≤ 15 kHz): peak error {d:.1} dBFS\n", .{dbfs(worst)});
    try testing.expect(dbfs(worst) <= -90);
}

test "recording: injected input through processCycle → disk thread → 24-bit take → add_clip" {
    const io_ = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, io_);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Mic") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    _ = try p.apply(gpa, .{ .set_track_input = .{ .track = t, .input = 1 } });

    const e = try engine.Engine.create(gpa, .{ .io = io_, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);
    try e.transport(.{ .locate = q(4) });
    try e.transport(.record);

    const frames = 10 * 512 + 77;
    const in0 = try gpa.alloc(f32, frames);
    defer gpa.free(in0);
    const in1 = try signal(frames, 48_000, 440, 3000, 9);
    defer gpa.free(in1);
    @memset(in0, 0.9); // the other input channel must not end up in the take
    var out_l: [512]f32 = undefined;
    var out_r: [512]f32 = undefined;
    var pos: usize = 0;
    while (pos < frames) {
        const n = @min(512, frames - pos);
        e.processCycle(&.{ in0[pos..][0..n], in1[pos..][0..n] }, out_l[0..n], out_r[0..n]);
        pos += n;
    }
    try testing.expect(e.snapshot().recording);
    try e.transport(.stop);
    e.processCycle(&.{}, out_l[0..64], out_r[0..64]);
    try testing.expect(!e.snapshot().recording);

    var takes: []engine.Take = &.{};
    var waited: usize = 0;
    while (takes.len == 0 and waited < 2000) : (waited += 5) {
        gpa.free(takes);
        takes = try e.drainRecorded(gpa);
        if (takes.len == 0) try io_.sleep(.fromMilliseconds(5), .awake);
    }
    defer gpa.free(takes);
    try testing.expectEqual(@as(usize, 1), takes.len);
    const tk = &takes[0];
    try testing.expectEqual(t, tk.track);
    try testing.expectEqual(q(4), tk.start);
    try testing.expectEqual(@as(u64, frames), tk.frames);
    try testing.expectEqualStrings("media/rec-0001-t1.wav", tk.path.slice());
    for (in1, tk.samples) |a, b| try testing.expect(@abs(a - b) <= 0.6 / 8388608.0);
    // the file on disk holds the same samples
    var w = try io.wav.readFile(gpa, io_, tmp.dir, "Rec.3daw/media/rec-0001-t1.wav");
    defer w.deinit(gpa);
    try testing.expectEqualSlices(f32, tk.samples, w.channels[0]);
    try testing.expectEqual(@as(u16, 24), w.src_bits);

    // commit: media registered, samples in the store, proposed add_clip lands at the take
    const cmd = try tk.commit(gpa, &p, &store);
    try testing.expectEqual(q(4), cmd.add_clip.start);
    _ = try p.apply(gpa, cmd);
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = false } });
    const out = try engine.renderToBuffers(gpa, &p, &store, .{ .start = q(4) });
    defer for (out) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, frames), out[0].len);
    const pg = dsp.panGain(0);
    for (out[0], w.channels[0]) |a, b| try testing.expectEqual(b * pg[0], a);
    try testing.expectEqual(@as(u64, 0), e.snapshot().rec_dropped_frames);
}

test "transport: loop wraps sample-accurately; locate; tempo change keeps musical position" {
    var f = try makeFixture();
    defer f.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    // no EQ here: after the wrap the filters carry the loop end's tail, so only a dry
    // project can be compared with a fresh render from the loop start
    _ = try f.p.apply(gpa, .{ .set_device_bypass = .{ .device = f.eq1, .on = true } });
    _ = try f.p.apply(gpa, .{ .set_device_bypass = .{ .device = f.eq2, .on = true } });
    try e.publish(&f.p, &f.store);
    try e.transport(.{ .set_loop = .{ .on = true, .start = q(0.5), .end = q(1) } }); // 12000..24000
    try e.transport(.{ .locate = q(0.75) });
    try e.transport(.play);
    var l: [1000]f32 = undefined;
    var r: [1000]f32 = undefined;
    for (0..7) |_| e.processCycle(&.{}, &l, &r); // 18000 + 7000 → wraps at 24000 → 12000 + 1000
    try testing.expectEqual(@as(i64, 13_000), e.snapshot().playhead_sample);
    // the wrapped output equals the loop start's audio
    const ref = try engine.renderToBuffers(gpa, &f.p, &f.store, .{ .start = q(0.5), .end = q(0.5) + q(0.5) });
    defer for (ref) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, ref[0][0..1000], &l); // samples 12000..13000 (gains already settled)

    try e.transport(.{ .set_loop = .{} });
    try e.transport(.{ .locate = q(1) });
    e.processCycle(&.{}, l[0..1], r[0..1]);
    try testing.expectEqual(q(1) + core.time.sampleToTick(1, 120, 48_000), e.snapshot().playhead);
    _ = try f.p.apply(gpa, .{ .set_tempo = .{ .bpm = 60 } });
    try e.publish(&f.p, &f.store);
    e.processCycle(&.{}, l[0..1], r[0..1]);
    const s = e.snapshot();
    try testing.expectEqual(@as(i64, 48_003), s.playhead_sample); // 24001 samples at 120 bpm → 48002 at 60, +1 rendered
    try e.transport(.stop);
    e.processCycle(&.{}, l[0..1], r[0..1]);
    try testing.expect(!e.snapshot().playing);
}

test "meters: per-track and master peaks reach snapshot" {
    var f = try makeFixture();
    defer f.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&f.p, &f.store);
    try e.transport(.play);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    for (0..40) |_| e.processCycle(&.{}, &l, &r);
    _ = e.snapshot(); // takes the message pushed after the first cycle
    e.processCycle(&.{}, &l, &r); // pushes everything accumulated since
    const s = e.snapshot();
    try testing.expectEqual(@as(usize, 2), s.n_tracks);
    try testing.expectEqual(f.t1, s.tracks[0].id);
    try testing.expect(s.tracks[0].peak[0] > s.tracks[0].peak[1]); // panned left
    try testing.expect(s.tracks[1].peak[1] > s.tracks[1].peak[0]); // panned right
    try testing.expect(s.master_peak[0] > 0.05);
    // D174: Main's RMS travels with the peak (0 < RMS ≤ peak for real audio)
    try testing.expect(s.master_rms[0] > 0 and s.master_rms[0] <= s.master_peak[0]);
    const s2 = e.snapshot(); // a second reader inside the hold window sees the same peaks
    try testing.expectEqual(@as(usize, 2), s2.n_tracks);
    try testing.expectEqual(s.master_peak, s2.master_peak);
    try testing.expectEqual(s.tracks[0].peak, s2.tracks[0].peak);
    e.dropPeakHold(); // the hold runs out
    const s3 = e.snapshot(); // nothing processed since: peaks reset, list kept
    try testing.expectEqual(@as(usize, 2), s3.n_tracks);
    try testing.expectEqual(@as(f32, 0), s3.master_peak[0]);
    try testing.expectEqual(@as(f32, 0), s3.master_rms[0]);
}

/// One mono media (`x`, 48 kHz) on one track (no devices), 120 BPM.
const OneTrack = struct { p: core.Project, store: io.MediaStore, track: core.Id, clip: core.Id };
fn oneTrack(x: []f32) !OneTrack {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    errdefer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    errdefer store.deinit();
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try store.put(1, 48_000, ch);
    _ = try p.addMedia(gpa, "media/0001-x.wav", 48_000, 1, x.len);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = core.time.sampleToTick(@floatFromInt(x.len), 120, 48_000) } })).created;
    return .{ .p = p, .store = store, .track = t, .clip = c };
}

test "clip fades: they run over a whole looped clip, also when longer than a pass" {
    const x = try gpa.alloc(f32, 48_000);
    @memset(x, 0.5); // DC, so the output is the fade gain itself
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const center = dsp.panGain(0)[0];
    // passes of 2 beats less one sample: the last one is a leftover of a few samples
    _ = try s.p.apply(gpa, .{ .set_clip_loop = .{ .clip = s.clip, .on = true, .start = 0, .end = 47_999 } });
    _ = try s.p.apply(gpa, .{ .trim_clip = .{ .clip = s.clip, .start = 0, .length = q(6), .offset = 0 } });
    _ = try s.p.apply(gpa, .{ .set_clip_fades = .{ .clip = s.clip, .fade_in = q(2.5), .fade_out = q(3), .shape = .linear } });
    const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out) |c| gpa.free(c);
    const n = 144_000;
    try testing.expectEqual(@as(usize, n), out[0].len);
    var worst: f64 = 0;
    for (out[0], 0..) |v, i| {
        const fx: f64 = @floatFromInt(i);
        const want: f64 = if (fx < 60_000) fx / 60_000 else if (fx >= n - 72_000) (n - 1 - fx) / 72_000 else 1;
        worst = @max(worst, @abs(@as(f64, v) - 0.5 * center * want));
    }
    try testing.expect(dbfs(worst) < -100);
}

test "clip fades: sample-accurate curves, realtime == offline" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0.5); // DC, so the output is the fade gain itself
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const center = dsp.panGain(0)[0];
    // 0.25 quarter = 6000 samples in, 0.5 quarter = 12000 samples out (120 BPM, 48 kHz)
    for ([_]core.project.FadeShape{ .linear, .equal_power, .s_curve }) |shape| {
        _ = try s.p.apply(gpa, .{ .set_clip_fades = .{ .clip = s.clip, .fade_in = q(0.25), .fade_out = q(0.5), .shape = shape } });
        const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (out) |c| gpa.free(c);
        try testing.expectEqual(@as(usize, n), out[0].len);
        const fi: f64 = 6000;
        const fo: f64 = 12000;
        var worst: f64 = 0;
        for (out[0], 0..) |v, i| {
            const fx: f64 = @floatFromInt(i);
            const u: f64 = if (fx < fi) fx / fi else if (fx >= n - fo) (n - 1 - fx) / fo else 1;
            const want: f64 = switch (shape) {
                .linear => u,
                .equal_power => @sin(u * std.math.pi / 2),
                .s_curve => 0.5 - 0.5 * @cos(u * std.math.pi),
            };
            worst = @max(worst, @abs(@as(f64, v) - 0.5 * center * want));
        }
        try testing.expectEqual(@as(f32, 0), out[0][0]); // fade-in starts at silence
        try testing.expectEqual(@as(f32, 0), out[0][n - 1]); // fade-out ends at silence
        try testing.expectEqual(out[0][20_000], out[0][30_000]); // flat between the fades
        try testing.expect(dbfs(worst) < -100);

        // realtime path with odd blocks gives the same samples
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
        defer e.destroy();
        try e.publish(&s.p, &s.store);
        try e.transport(.play);
        const rl = try gpa.alloc(f32, n);
        defer gpa.free(rl);
        const rr = try gpa.alloc(f32, n);
        defer gpa.free(rr);
        const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7 };
        var pos: usize = 0;
        var k: usize = 0;
        while (pos < n) : (k += 1) {
            const m = @min(sizes[k % sizes.len], n - pos);
            e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
            pos += m;
        }
        try testing.expectEqualSlices(f32, out[0], rl);
        try testing.expectEqualSlices(f32, out[1], rr);
    }
    try testing.expectError(error.BadValue, s.p.apply(gpa, .{ .set_clip_fades = .{ .clip = s.clip, .fade_in = q(1.5), .fade_out = q(1) } }));
}

/// Max |y[n] − y[n−1]| over both channels in [a, b).
fn maxDelta(ch: [2][]const f32, a: usize, b: usize) f64 {
    var m: f64 = 0;
    for (0..2) |c| for (a + 1..b) |i| {
        m = @max(m, @abs(@as(f64, ch[c][i]) - ch[c][i - 1]));
    };
    return m;
}

/// Render `graphs[k]` from sample `at[k]` on (offline Renderer, `block` frames per call).
fn renderSwaps(graphs: []const *graph.Graph, at: []const usize, total: usize, block: usize) ![2][]f32 {
    const r = try render.Renderer.create(gpa, 48_000);
    defer r.destroy(gpa);
    r.playing = true;
    const l = try gpa.alloc(f32, total);
    const rr = try gpa.alloc(f32, total);
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < total) {
        while (k + 1 < at.len and pos >= at[k + 1]) k += 1;
        var m = @min(block, total - pos);
        if (k + 1 < at.len) m = @min(m, at[k + 1] - pos);
        r.process(graphs[k], l[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    return .{ l, rr };
}

/// The M1 behaviour (coefficients switch instantly, filter memory kept) for the negative control.
fn renderUnsmoothed(x: []const f32, bands: []const [core.project.eq_bands]core.EqBand, at: []const usize) ![]f32 {
    const out = try gpa.dupe(f32, x);
    const dummy = try gpa.alloc(f32, x.len);
    defer gpa.free(dummy);
    @memcpy(dummy, x);
    var eq = dsp.TrackEq.init(48_000);
    for (bands, 0..) |b, k| {
        eq.configure(&b, 1);
        const end = if (k + 1 < at.len) at[k + 1] else x.len;
        eq.process(out[at[k]..end], dummy[at[k]..end], null);
    }
    return out;
}

test "EQ smoothing: band edits glide/crossfade without clicks; block-size independent" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.25 * @sin(2 * std.math.pi * 100 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .eq } })).created;

    // States: a 100 Hz bell at 0 dB → +18 dB (glide), then a 48 dB/oct low cut at 400 Hz switches
    // on (structural: crossfade), then a fast drag of the bell 100 → 3000 Hz in 64-sample steps.
    var states: std.ArrayList([core.project.eq_bands]core.EqBand) = .empty;
    defer states.deinit(gpa);
    var at: std.ArrayList(usize) = .empty;
    defer at.deinit(gpa);
    var bands: [core.project.eq_bands]core.EqBand = @splat(.{});
    bands[0] = .{ .on = true, .kind = .bell, .freq_hz = 100, .gain_db = 0, .q = 2 };
    try states.append(gpa, bands);
    try at.append(gpa, 0);
    bands[0].gain_db = 18;
    try states.append(gpa, bands);
    try at.append(gpa, 10_003);
    bands[1] = .{ .on = true, .kind = .low_cut, .freq_hz = 400, .slope_db = 48 };
    try states.append(gpa, bands);
    try at.append(gpa, 20_011);
    bands[1].on = false;
    try states.append(gpa, bands);
    try at.append(gpa, 28_000);
    for (0..100) |k| {
        bands[0].freq_hz = 100 * std.math.pow(f32, 30, @as(f32, @floatFromInt(k + 1)) / 100);
        try states.append(gpa, bands);
        try at.append(gpa, 32_000 + 64 * k);
    }

    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    var graphs: std.ArrayList(*graph.Graph) = .empty;
    defer {
        for (graphs.items) |g| g.destroy(gpa);
        graphs.deinit(gpa);
    }
    for (states.items) |b| {
        for (b, 0..) |band, i| _ = try s.p.apply(gpa, .{ .set_eq_band = .{ .device = dev, .band = @intCast(i), .value = band } });
        try graphs.append(gpa, try graph.compile(gpa, &s.p, &s.store, 48_000, &slots));
    }
    const smooth = try renderSwaps(graphs.items, at.items, n, 4096);
    defer for (smooth) |c| gpa.free(c);
    const odd = try renderSwaps(graphs.items, at.items, n, 61);
    defer for (odd) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, smooth[0], odd[0]); // offline == any block size
    try testing.expectEqualSlices(f32, smooth[1], odd[1]);

    const raw = try renderUnsmoothed(x, states.items, at.items);
    defer gpa.free(raw);
    const pg = dsp.panGain(0)[0];
    for (raw) |*v| v.* *= pg;

    // Reference: the steepest a clean 100 Hz sine at the louder setting can move per sample
    // (+18 dB bell: amplitude ≈ 0.25·7.94·0.707), i.e. a click shows as a bigger delta.
    const amp = 0.25 * dsp.dbToLin(18) * pg;
    const clean = 2 * std.math.pi * 100 / 48_000.0 * amp;
    const windows = [_][2]usize{ .{ 10_003, 12_000 }, .{ 20_011, 22_000 }, .{ 28_000, 30_000 }, .{ 32_000, 40_000 } };
    const names = [_][]const u8{ "gain +18 dB", "low cut on", "low cut off", "freq sweep" };
    std.debug.print("\n[eq smoothing] clean 100 Hz max delta {d:.4}\n", .{clean});
    var any_raw_click = false;
    for (windows, names) |w, name| {
        const ds = maxDelta(.{ smooth[0], smooth[1] }, w[0] - 1, w[1]);
        const dr = maxDelta(.{ raw, raw }, w[0] - 1, w[1]);
        std.debug.print("  {s}: smoothed {d:.4}, unsmoothed {d:.4}\n", .{ name, ds, dr });
        try testing.expect(ds <= clean * 1.1);
        any_raw_click = any_raw_click or dr > clean * 1.5;
    }
    try testing.expect(any_raw_click); // negative control: M1's instant switch does click
}

fn rampShape(target: core.project.ShapeTarget, rate: core.project.ShapeRate) core.project.Shape {
    var sh: core.project.Shape = .{ .target = target, .rate = rate, .depth = 1, .n = 3 };
    sh.points[0] = .{ .x = 0, .y = 0 };
    sh.points[1] = .{ .x = 0.5, .y = 1, .bend = 0.4 };
    sh.points[2] = .{ .x = 1, .y = 0.2 };
    return sh;
}

test "shaper: track volume lane == dsp.Shaper reference" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * 220 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const lane = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track } })).created;
    const shape = rampShape(.volume, .quarter);
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = lane, .shape = shape } });
    const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (got) |c| gpa.free(c);

    // reference: the DSP module alone over the whole clip, then the track's centre pan gain
    const l = try gpa.dupe(f32, x);
    defer gpa.free(l);
    const r = try gpa.dupe(f32, x);
    defer gpa.free(r);
    var sh = try dsp.shaper.Shaper.prepare(gpa, 48_000, 0);
    defer sh.deinit(gpa);
    sh.setShape(&shape);
    sh.processAtSample(0, 120, l, r);
    const pg = dsp.panGain(0);
    for (l, r) |*a, *b| {
        a.* *= pg[0];
        b.* *= pg[1];
    }
    const d = peakDiff(got, .{ l, r });
    std.debug.print("\n[shaper] volume lane vs dsp.Shaper reference: {d:.1} dBFS\n", .{dbfs(d)});
    try testing.expect(dbfs(d) <= -120);
    try testing.expect(@abs(got[0][1]) < 0.01); // the ramp starts at 0
    try testing.expect(dsp.meter.peak(got[0][10_000..14_000]) > 0.3); // and peaks at the cycle middle
}

test "shaper: volume + time lanes and a shaper device; realtime == offline across odd blocks and a swap" {
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * 330 * @as(f64, @floatFromInt(i)) / 48_000) + 0.1 * @sin(2 * std.math.pi * 57 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const vol = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track } })).created;
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = vol, .shape = rampShape(.volume, .half) } });
    const tl = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track, .clip = s.clip, .target = .time } })).created;
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = tl, .shape = rampShape(.time, .eighth) } });
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .shaper } })).created;
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = dev, .shape = rampShape(.pan, .bar_1) } });
    var p2 = try s.p.clone(gpa);
    defer p2.deinit(gpa);
    _ = try p2.apply(gpa, .{ .set_shape = .{ .target = vol, .shape = rampShape(.filter_cutoff, .quarter) } });
    const swap_at: usize = 40_960;

    // offline: two graphs from one SlotMap (so shaper states carry over the swap), 4096 blocks
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g1 = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g1.destroy(gpa);
    const g2 = try graph.compile(gpa, &p2, &s.store, 48_000, &slots);
    defer g2.destroy(gpa);
    const off = try renderSwaps(&.{ g1, g2 }, &.{ 0, swap_at }, n, 4096);
    defer for (off) |c| gpa.free(c);

    // realtime: the engine, odd blocks, republish at the same sample
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        if (pos == swap_at) try e.publish(&p2, &s.store);
        var m = @min(sizes[k % sizes.len], n - pos);
        if (pos < swap_at) m = @min(m, swap_at - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
    try testing.expectEqualSlices(f32, off[1], rr);

    // the lanes really act: vs the same song without lanes and device
    var dry = try s.p.clone(gpa);
    defer dry.deinit(gpa);
    _ = try dry.apply(gpa, .{ .remove_lane = .{ .lane = vol } });
    _ = try dry.apply(gpa, .{ .remove_lane = .{ .lane = tl } });
    _ = try dry.apply(gpa, .{ .remove_device = .{ .device = dev } });
    const d = try engine.renderToBuffers(gpa, &dry, &s.store, .{});
    defer for (d) |c| gpa.free(c);
    try testing.expect(peakDiff(.{ off[0][0..swap_at], off[1][0..swap_at] }, .{ d[0][0..swap_at], d[1][0..swap_at] }) > 0.05);
    // time lane alone changes the waveform (not just its level): compare against volume-only
    var vol_only = try dry.clone(gpa);
    defer vol_only.deinit(gpa);
    const t2 = (try vol_only.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track, .clip = s.clip, .target = .time } })).created;
    _ = try vol_only.apply(gpa, .{ .set_shape = .{ .target = t2, .shape = rampShape(.time, .eighth) } });
    const tm = try engine.renderToBuffers(gpa, &vol_only, &s.store, .{});
    defer for (tm) |c| gpa.free(c);
    const td = peakDiff(tm, d);
    std.debug.print("\n[shaper] time lane vs dry: peak diff {d:.3}; lanes+device realtime == offline (bit-exact)\n", .{td});
    try testing.expect(td > 0.05);
}

// ---- D192 tool blocks
fn blockSong(n: usize) !OneTrack {
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * 330 * @as(f64, @floatFromInt(i)) / 48_000) + 0.1 * @sin(2 * std.math.pi * 57 * @as(f64, @floatFromInt(i)) / 48_000));
    return oneTrack(x);
}

test "D192 blocks: a lane, a clip lane, a device and a hosted module; dry outside; realtime == offline across a swap" {
    const n = 192_000; // 8 beats at 120
    const qt = core.time.ticks_per_quarter;
    var s = try blockSong(n);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dry = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (dry) |c| gpa.free(c);
    const vol = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track } })).created;
    const tl = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track, .clip = s.clip, .target = .time } })).created;
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .shaper } })).created;
    const mod = (try s.p.apply(gpa, .{ .add_shaper_module = .{ .device = dev, .target = .liquid } })).created;
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = vol, .start = qt, .length = qt, .loop = @divTrunc(qt, 4), .shape = rampShape(.volume, .quarter) } });
    const tb = (try s.p.apply(gpa, .{ .add_block = .{ .lane = tl, .start = 3 * qt, .length = qt, .shape = rampShape(.time, .quarter) } })).created;
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = dev, .start = 5 * qt, .length = @divTrunc(qt, 2), .shape = rampShape(.volume, .quarter) } });
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = mod, .start = 6 * qt, .length = qt, .shape = rampShape(.liquid, .quarter) } });
    var p2 = try s.p.clone(gpa);
    defer p2.deinit(gpa);
    _ = try p2.apply(gpa, .{ .set_block = .{ .block = tb, .start = 3 * qt, .length = 2 * qt, .loop = qt } });

    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g1 = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g1.destroy(gpa);
    const g2 = try graph.compile(gpa, &p2, &s.store, 48_000, &slots);
    defer g2.destroy(gpa);
    const swap_at: usize = 80_000; // inside the time block
    const off = try renderSwaps(&.{ g1, g2 }, &.{ 0, swap_at }, n, 4096);
    defer for (off) |c| gpa.free(c);

    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        if (pos == swap_at) try e.publish(&p2, &s.store);
        var m = @min(sizes[k % sizes.len], n - pos);
        if (pos < swap_at) m = @min(m, swap_at - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
    try testing.expectEqualSlices(f32, off[1], rr);
    // outside every block the song is untouched to the bit; inside each it is not
    for ([_][2]usize{ .{ 0, 24_000 }, .{ 48_000, 72_000 }, .{ 132_000, 144_000 }, .{ 168_000, n } }) |w| {
        try testing.expectEqualSlices(f32, dry[0][w[0]..w[1]], rl[w[0]..w[1]]);
        try testing.expectEqualSlices(f32, dry[1][w[0]..w[1]], rr[w[0]..w[1]]);
    }
    for ([_][2]usize{ .{ 24_000, 48_000 }, .{ 72_000, 96_000 }, .{ 96_000, 120_000 }, .{ 120_000, 132_000 }, .{ 144_000, 168_000 } }) |w|
        try testing.expect(!std.mem.eql(f32, dry[0][w[0]..w[1]], rl[w[0]..w[1]]));
}

test "D198: a block's spline, S curve and LFO sound exactly as drawn, sample by sample; realtime == offline" {
    const n = 96_000;
    const qt = core.time.ticks_per_quarter;
    var s = try blockSong(n);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dry = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (dry) |c| gpa.free(c);
    const vol = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track } })).created;
    var spline: core.project.Shape = .{ .n = 5 };
    spline.points[0] = .{ .x = 0, .y = 0.3 };
    spline.points[1] = .{ .x = 0.2, .y = 0.9, .seg = .smooth };
    spline.points[2] = .{ .x = 0.55, .y = 0.4, .seg = .smooth, .tan = -0.7 };
    spline.points[3] = .{ .x = 0.8, .y = 0.7, .seg = .s_curve, .bend = 0.5 };
    spline.points[4] = .{ .x = 1, .y = 0.3, .seg = .smooth };
    var lfo: core.project.Shape = .{ .src = .lfo };
    core.curves.bake(&lfo);
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = vol, .start = 0, .length = 2 * qt, .loop = qt, .shape = spline } });
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = vol, .start = 2 * qt, .length = 2 * qt, .loop = qt, .shape = lfo } });
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (off) |c| gpa.free(c);
    var worst: f64 = 0;
    for (0..n) |i| {
        const edge = i % 48_000;
        if (edge < 480 or edge > 48_000 - 480) continue; // the 5 ms block edges
        const u = @as(f64, @floatFromInt(i % 24_000)) / 24_000;
        const y = core.curves.eval(if (i < 48_000) &spline else &lfo, u);
        worst = @max(worst, @abs(off[0][i] - dry[0][i] * y));
    }
    try testing.expect(worst < 1e-5);

    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 512, 7, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
}

test "D192: lanes without blocks sound bit-identical whether or not another lane has some" {
    const n = 96_000;
    const qt = core.time.ticks_per_quarter;
    var s = try blockSong(n);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    for (std.enums.values(core.project.ShapeTarget)) |t| {
        const l = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track, .target = t } })).created;
        var sh = core.project.Shape.forTarget(t);
        sh.points[0].y = 0.3;
        sh.points[1].y = 0.8;
        _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = l, .shape = sh } });
    }
    const before = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (before) |c| gpa.free(c);
    // the reference: every looping lane through the untouched `Shaper.processAtSample`, in series
    const l = try gpa.dupe(f32, s.store.get(1).?.channels[0][0..n]);
    defer gpa.free(l);
    const r = try gpa.dupe(f32, l);
    defer gpa.free(r);
    for (s.p.tracks.items[0].lanes.items) |*x| {
        var sh = try dsp.shaper.Shaper.prepare(gpa, 48_000, 2);
        defer sh.deinit(gpa);
        sh.setShape(&x.shape);
        sh.processAtSample(0, 120, l, r);
    }
    const pg = dsp.panGain(0);
    for (l, r) |*a, *b| {
        a.* *= pg[0];
        b.* *= pg[1];
    }
    try testing.expectEqualSlices(f32, l, before[0]);
    try testing.expectEqualSlices(f32, r, before[1]);
    // one more lane whose only block lies past the audio changes nothing
    const extra = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track, .target = .filter_cutoff } })).created;
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = extra, .start = 100 * qt, .length = qt } });
    const after = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (after) |c| gpa.free(c);
    const m = @min(after[0].len, n);
    try testing.expectEqualSlices(f32, before[0][0..m], after[0][0..m]);
    try testing.expectEqualSlices(f32, before[1][0..m], after[1][0..m]);
}

test "D192: blocks that overlap after a concurrent edit: the later start wins, the rest stays" {
    const qt = core.time.ticks_per_quarter;
    var s = try blockSong(96_000);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const vol = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track } })).created;
    const a = (try s.p.apply(gpa, .{ .add_block = .{ .lane = vol, .start = 0, .length = qt } })).created;
    const b = (try s.p.apply(gpa, .{ .add_block = .{ .lane = vol, .start = qt, .length = qt } })).created;
    for (s.p.tracks.items[0].blocks.items) |*x| {
        if (x.id == a) x.length = 4 * qt; // as a merge leaves it
        if (x.id == b) x.on = false; // an off block still covers its span: rest there
    }
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g.destroy(gpa);
    const segs = g.tracks[0].lanes[0].placed.?.segs;
    try testing.expectEqual(@as(usize, 2), segs.len);
    try testing.expectEqual(@as(i64, 24_000), segs[0].b);
    try testing.expectEqual(@as(i64, 48_000), segs[1].a);
    try testing.expectEqual(@as(i64, 96_000), segs[1].b);
    try testing.expectEqual(segs[0].org, segs[1].org);
}

// ---- Shaper modules (D62)
test "shaper modules: device + hosted modules == dsp chain; module param automation; realtime == offline" {
    const n = 72_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * 330 * @as(f64, @floatFromInt(i)) / 48_000) + 0.1 * @sin(2 * std.math.pi * 57 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const P = core.project;
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .shaper } })).created;
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = dev, .shape = rampShape(.volume, .quarter) } });
    var shapes: [4]P.Shape = undefined;
    shapes[0] = rampShape(.volume, .quarter);
    shapes[0].p = P.moduleDefaults(.volume);
    const kinds = [_]P.ShapeTarget{ .crush, .liquid, .pitch };
    var mods: [3]core.Id = undefined;
    for (kinds, 0..) |k, i| {
        mods[i] = (try s.p.apply(gpa, .{ .add_shaper_module = .{ .device = dev, .target = k } })).created;
        var sh = rampShape(k, if (i == 1) .bar_1 else .eighth);
        sh.p = P.moduleDefaults(k);
        sh.depth = 0.8;
        _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = mods[i], .shape = sh } });
        shapes[i + 1] = sh;
    }
    const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (got) |c| gpa.free(c);

    // reference: the four DSP modules in series over the whole clip, then the centre pan gain
    const l = try gpa.dupe(f32, x);
    defer gpa.free(l);
    const r = try gpa.dupe(f32, x);
    defer gpa.free(r);
    for (&shapes) |*sh| {
        var k = try dsp.shaper.Shaper.prepare(gpa, 48_000, 0);
        defer k.deinit(gpa);
        k.setShape(sh);
        k.processAtSample(0, 120, l, r);
    }
    const pg = dsp.panGain(0);
    for (l, r) |*a, *b| {
        a.* *= pg[0];
        b.* *= pg[1];
    }
    const d = peakDiff(.{ got[0][0..n], got[1][0..n] }, .{ l, r });
    std.debug.print("\n[shaper modules] volume → crush → liquid → pitch device vs dsp chain: {d:.1} dBFS\n", .{dbfs(d)});
    try testing.expect(dbfs(d) <= -120);

    // module off = skipped; first module off = skipped
    var p_off = try s.p.clone(gpa);
    defer p_off.deinit(gpa);
    _ = try p_off.apply(gpa, .{ .set_lane_on = .{ .lane = mods[0], .on = false } });
    const off = try engine.renderToBuffers(gpa, &p_off, &s.store, .{});
    defer for (off) |c| gpa.free(c);
    try testing.expect(peakDiff(off, got) > 0.01);

    // automate the crush module's Bits (param 0), then realtime (odd blocks) == offline
    const al = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = .{ .owner = mods[0], .param = P.params.shaperParam(0) } } })).created;
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = al, .tick = 0, .value = 1 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = al, .tick = core.time.quarters(2), .value = 0 } });
    const auto_off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (auto_off) |c| gpa.free(c);
    try testing.expect(peakDiff(auto_off, got) > 1e-3); // 16 → 1 bit vs the 4-bit default
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, auto_off[0][0..n], rl);
    try testing.expectEqualSlices(f32, auto_off[1][0..n], rr);
}

test "D63 curve input: a module driven by a track lane / an automation lane == reference; realtime == offline" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * 220 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const P = core.project;
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .shaper } })).created;
    // the source: a track lane (off, so it does not act itself) with a ramp at 1/2
    const src = (try s.p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.track } })).created;
    const ramp = rampShape(.volume, .half);
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = src, .shape = ramp } });
    _ = try s.p.apply(gpa, .{ .set_lane_on = .{ .lane = src, .on = false } });
    _ = try s.p.apply(gpa, .{ .set_shape_input = .{ .target = dev, .input = src } });
    const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (got) |c| gpa.free(c);
    // reference: the volume module with the lane's curve as its y (its own points ignored)
    const l = try gpa.dupe(f32, x);
    defer gpa.free(l);
    const r = try gpa.dupe(f32, x);
    defer gpa.free(r);
    {
        var k = try dsp.shaper.Shaper.prepare(gpa, 48_000, 0);
        defer k.deinit(gpa);
        const own: P.Shape = .{ .p = P.moduleDefaults(.volume) };
        k.setShape(&own);
        const ext = try gpa.alloc(f32, n);
        defer gpa.free(ext);
        for (ext, 0..) |*e, i| e.* = dsp.shaper.evalShape(&ramp, @as(f64, @floatFromInt(i)) / 48_000.0);
        k.ext = ext;
        k.processAtSample(0, 120, l, r);
    }
    const pg = dsp.panGain(0);
    for (l, r) |*a, *b| {
        a.* *= pg[0];
        b.* *= pg[1];
    }
    const d = peakDiff(.{ got[0][0..n], got[1][0..n] }, .{ l, r });
    std.debug.print("\n[shaper D63] device volume driven by a track lane vs reference: {d:.1} dBFS\n", .{dbfs(d)});
    try testing.expect(dbfs(d) <= -120);

    // an automation lane as the input (a fade 1 → 0 over 2 quarters); realtime == offline
    const al = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = .{ .owner = s.track, .param = P.params.track_pan } } })).created;
    _ = try s.p.apply(gpa, .{ .set_auto_lane_on = .{ .lane = al, .on = false } }); // input only
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = al, .tick = 0, .value = 1 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = al, .tick = core.time.quarters(1), .value = 0 } });
    _ = try s.p.apply(gpa, .{ .set_shape_input = .{ .target = dev, .input = al } });
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (off) |c| gpa.free(c);
    try testing.expect(@abs(off[0][100]) > 0.01 or @abs(off[0][101]) > 0.01); // starts open
    try testing.expect(dsp.meter.peak(off[0][24_100..30_000]) < 1e-6); // closed after 1 quarter
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0][0..n], rl);
    try testing.expectEqualSlices(f32, off[1][0..n], rr);
}

test "preview voice: mixed at its gain while stopped, replaced, stopped" {
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var a: [300]f32 = undefined;
    @memset(&a, 0.5);
    try e.preview(&a, &a, -12);
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    e.processCycle(&.{}, &l, &r);
    try testing.expectApproxEqAbs(0.5 * dsp.dbToLin(-12), l[0], 1e-7);
    try testing.expectEqual(@as(u64, 44), e.previewLeft());
    e.processCycle(&.{}, &l, &r);
    try testing.expect(l[43] != 0 and l[44] == 0); // ran out mid-block
    try e.preview(&a, &a, 0);
    try e.previewStop(); // the stop replaces the pending preview before it ever plays
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
    try testing.expectEqual(@as(u64, 0), e.previewLeft());
    // offline render never includes it
    try e.preview(&a, &a, 0);
}

const plugins = @import("plugins");
const test_opts = @import("engine_test");

/// Loads WS-P's CLAP test plugin (64-sample delay × gain) for any plugin device.
const TestLoader = struct {
    loads: usize = 0,
    fn load(ctx: ?*anyopaque, _: core.Id, ref: *const core.project.PluginRef, sr: f64, max_block: u32) ?*plugins.Instance {
        const tl: *TestLoader = @ptrCast(@alignCast(ctx.?));
        tl.loads += 1;
        const info: plugins.Info = .{ .format = .clap, .uid = ref.uid.slice(), .name = "test", .path = test_opts.testplug };
        return plugins.loadInfo(gpa, info, sr, max_block, .{ .sandbox = ref.sandbox, .offline = true }) catch null;
    }
    fn loader(tl: *TestLoader) graph.PluginLoader {
        return .{ .ctx = tl, .load = load };
    }
};

test "plugins: PDC aligns a 64-sample plugin track with a dry track; realtime == offline; offline aligned to song time" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    // track 2: same clip, with the plugin
    const t2 = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Plug") } })).created;
    _ = try s.p.apply(gpa, .{ .add_clip = .{ .track = t2, .media = 1, .start = 0, .length = s.p.tracks.items[0].clips.items[0].length } });
    const dev = (try s.p.apply(gpa, .{ .add_plugin = .{ .track = t2, .format = .clap, .uid = Name.from("com.3daw.test.delay-gain") } })).created;
    _ = dev;

    var tl: TestLoader = .{};
    // offline (prepare on "main", render) — aligned to song time
    const off = try engine.Offline.prepare(gpa, &s.p, &s.store, tl.loader());
    try testing.expectEqual(@as(u32, 64), off.latency());
    const got = try off.render(.{}, null);
    off.destroy();
    defer for (got) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, n), got[0].len);
    // reference: both tracks dry, summed, at centre pan
    const pg = dsp.panGain(0);
    var worst: f64 = 0;
    for (got[0], x) |v, xi| worst = @max(worst, @abs(@as(f64, v) - 2 * xi * pg[0]));
    std.debug.print("\n[pdc] plugin track (64 smp latency) + dry track vs aligned reference: {d:.1} dBFS\n", .{dbfs(worst)});
    try testing.expect(dbfs(worst) <= -120);

    // without compensation the sum would comb-filter: check the plugin really delays
    var s2 = try s.p.clone(gpa);
    defer s2.deinit(gpa);
    _ = try s2.apply(gpa, .{ .remove_track = .{ .track = s.track } });
    const o2 = try engine.Offline.prepare(gpa, &s2, &s.store, tl.loader());
    try testing.expectEqual(@as(u32, 64), o2.latency());
    o2.destroy();

    // realtime (engine, odd blocks) == renderer offline (4096 blocks), both unaligned (raw device output)
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var tl2: TestLoader = .{};
    e.setPluginLoader(tl2.loader());
    try e.publish(&s.p, &s.store);
    try testing.expectEqual(@as(u32, 64), e.latency());
    try testing.expect(e.pluginInstance(dev_of(&s.p)) != null);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    // device output = song delayed by the graph latency
    for (rl[64..], got[0][0 .. n - 64]) |a, b| try testing.expectEqual(b, a);
    for (rl[0..64]) |a| try testing.expectEqual(@as(f32, 0), a);
    try testing.expectEqual(@as(usize, 1), tl2.loads);
    // republish: the same instance is kept (no reload)
    try e.publish(&s.p, &s.store);
    try testing.expectEqual(@as(usize, 1), tl2.loads);
}

fn dev_of(p: *const core.Project) core.Id {
    for (p.tracks.items) |t| for (t.devices.items) |d| if (d.kind == .plugin) return d.id;
    return 0;
}

const automation = @import("automation.zig");

test "M3 automation: track gain ramp == analytic, step exact at the point sample" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0.5);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const lane = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = .{ .owner = s.track, .param = core.project.params.track_gain } } })).created;
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0.5 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1), .value = 1.0 } }); // 0..24000: linear in v
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1.25), .value = 1.0 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1.25), .value = 0.3 } }); // step at 30000
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1.75), .value = 0.8, .bend = 0.6 } }); // bent 30000..42000
    const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out) |c| gpa.free(c);
    const pg = dsp.panGain(0)[0];
    var worst: f64 = 0;
    for (out[0], 0..) |v, i| {
        const fi: f64 = @floatFromInt(i);
        const nv: f64 = if (i < 24_000) 0.5 + 0.5 * fi / 24_000.0 else if (i < 30_000) 1.0 else if (i < 42_000) 0.3 + 0.5 * dsp.shaper.bendCurve((fi - 30_000) / 12_000, 0.6) else 0.8;
        const db: f64 = -60 + 66 * nv;
        const want = 0.5 * std.math.pow(f64, 10, db / 20) * pg;
        worst = @max(worst, @abs(@as(f64, v) - want));
    }
    std.debug.print("\n[auto] gain ramp + step + bend vs analytic: {d:.1} dBFS\n", .{dbfs(worst)});
    try testing.expect(dbfs(worst) <= -110);
    // the step lands on its sample
    try testing.expect(out[0][29_999] > 0.4 and out[0][30_000] < 0.01);
}

test "M3 modulation: LFO on an EQ band gain + random S&H on pan + macro on shaper depth; realtime == offline" {
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(i)) / 48_000) + 0.2 * @sin(2 * std.math.pi * 150 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const P = core.project;
    const eq = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .eq } })).created;
    _ = try s.p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 2, .value = .{ .on = true, .kind = .bell, .freq_hz = 1000, .gain_db = 0, .q = 1 } } });
    const sh = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .shaper } })).created;
    var shape: P.Shape = .{ .rate = .sixteenth, .n = 2 };
    shape.points[0] = .{ .x = 0, .y = 0 };
    shape.points[1] = .{ .x = 1, .y = 1 };
    _ = try s.p.apply(gpa, .{ .set_shape = .{ .target = sh, .shape = shape } });
    const lfo = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = s.track, .kind = .lfo } })).created;
    var tri: P.Shape = .{ .rate = .quarter, .n = 3 };
    tri.points[0] = .{ .x = 0, .y = 0 };
    tri.points[1] = .{ .x = 0.5, .y = 1 };
    tri.points[2] = .{ .x = 1, .y = 0 };
    _ = try s.p.apply(gpa, .{ .set_modulator_shape = .{ .modulator = lfo, .shape = tri } });
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = eq, .param = P.params.eq(2, P.params.eq_gain) }, .depth = 0.4 } }); // ±24 dB
    const rnd = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = s.track, .kind = .random } })).created;
    _ = try s.p.apply(gpa, .{ .set_modulator_shape = .{ .modulator = rnd, .shape = .{ .rate = .eighth } } });
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = rnd, .addr = .{ .owner = s.track, .param = P.params.track_pan }, .depth = 0.5 } });
    const mac = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = s.track, .kind = .macro } })).created;
    _ = try s.p.apply(gpa, .{ .set_macro_value = .{ .modulator = mac, .value = 0.6 } });
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = mac, .addr = .{ .owner = sh, .param = P.params.shaper_depth }, .depth = -0.5, .bipolar = false } });

    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (off) |c| gpa.free(c);
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
    try testing.expectEqualSlices(f32, off[1], rr);
    // the modulation really acts: vs the same song with the modulators off
    var dry = try s.p.clone(gpa);
    defer dry.deinit(gpa);
    for ([_]core.Id{ lfo, rnd, mac }) |id| _ = try dry.apply(gpa, .{ .set_modulator_on = .{ .modulator = id, .on = false } });
    const d = try engine.renderToBuffers(gpa, &dry, &s.store, .{});
    defer for (d) |c| gpa.free(c);
    const diff = peakDiff(off, d);
    // random pan moves L/R apart differently
    var lr: f64 = 0;
    for (off[0][20_000..90_000], off[1][20_000..90_000]) |a, b| lr = @max(lr, @abs(@as(f64, a) - b));
    std.debug.print("\n[mod] LFO→EQ gain, S&H→pan, macro→shaper depth: realtime == offline (bit-exact); vs unmodulated {d:.3}, L≠R {d:.3}\n", .{ diff, lr });
    try testing.expect(diff > 0.05 and lr > 0.01);
}

fn pluginModSong(sandbox: bool) !struct { p: core.Project, store: io.MediaStore } {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * 220 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    errdefer s.p.deinit(gpa);
    const P = core.project;
    const dev = (try s.p.apply(gpa, .{ .add_plugin = .{ .track = s.track, .format = .clap, .uid = Name.from("com.3daw.test.delay-gain"), .sandbox = sandbox } })).created;
    const level: P.ParamAddr = .{ .owner = dev, .param = 4 }; // the test plugin's linear Level
    const lane = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = level } })).created;
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0.2 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1.5), .value = 0.9 } });
    const lfo = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = s.track, .kind = .lfo } })).created;
    var tri: P.Shape = .{ .rate = .eighth, .n = 3 };
    tri.points[0] = .{ .x = 0, .y = 0 };
    tri.points[1] = .{ .x = 0.5, .y = 1 };
    tri.points[2] = .{ .x = 1, .y = 0 };
    _ = try s.p.apply(gpa, .{ .set_modulator_shape = .{ .modulator = lfo, .shape = tri } });
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = level, .depth = 0.3 } });
    return .{ .p = s.p, .store = s.store };
}

test "M3 plugins: automation + LFO mod on the CLAP test plugin's Level; offline == realtime, in-process == sandboxed" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    const n = 48_000;
    var outs: [2][2][]f32 = undefined;
    for ([_]bool{ false, true }, 0..) |sandbox, mi| {
        var s = try pluginModSong(sandbox);
        defer s.p.deinit(gpa);
        defer s.store.deinit();
        var tl: TestLoader = .{};
        const off = try engine.Offline.prepare(gpa, &s.p, &s.store, tl.loader());
        const got = try off.render(.{}, null);
        off.destroy();
        outs[mi] = got;

        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
        defer e.destroy();
        var tl2: TestLoader = .{};
        e.setPluginLoader(tl2.loader());
        try e.publish(&s.p, &s.store);
        try e.transport(.play);
        const rl = try gpa.alloc(f32, n + 64);
        defer gpa.free(rl);
        const rr = try gpa.alloc(f32, n + 64);
        defer gpa.free(rr);
        const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
        var pos: usize = 0;
        var k: usize = 0;
        while (pos < n + 64) : (k += 1) {
            const m = @min(sizes[k % sizes.len], n + 64 - pos);
            e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
            pos += m;
        }
        // device output = song delayed by the plugin latency (64)
        try testing.expectEqualSlices(f32, got[0], rl[64..][0..n]);
        try testing.expectEqualSlices(f32, got[1], rr[64..][0..n]);
    }
    defer for (outs) |o| for (o) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, outs[0][0], outs[1][0]); // sandbox == in process
    // level really follows automation + mod: quiet at the start (0.2 ± 0.3 → clamps at 0), loud later
    const early = dsp.meter.peak(outs[0][0][100..2000]);
    const late = dsp.meter.peak(outs[0][0][40_000..47_000]);
    std.debug.print("\n[plugin mod] Level automation 0.2→0.9 + LFO ±0.3: peak early {d:.3}, late {d:.3}; realtime == offline, sandbox == in-process\n", .{ early, late });
    try testing.expect(late > early + 0.1);
}

test "fades past the clip length (merged peer state) are clamped at compile: fade_in + fade_out ≤ length" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0.5);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    // what a concurrent edit can leave in the doc (WS-M no longer clamps): bypasses core.apply
    const c = &s.p.tracks.items[0].clips.items[0];
    c.fade_in = q(1.5);
    c.fade_out = q(1.5); // 3 quarters of fades on a 2-quarter clip
    c.fade_shape = .linear;
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g.destroy(gpa);
    const gc = g.tracks[0].clips[0];
    try testing.expect(gc.fade_in + gc.fade_out <= gc.end - gc.start);
    try testing.expectEqual(@as(i64, 36_000), gc.fade_in); // fade-in kept, fade-out gets the rest
    try testing.expectEqual(@as(i64, 12_000), gc.fade_out);
    const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out) |ch| gpa.free(ch);
    for (out[0]) |v| try testing.expect(std.math.isFinite(v) and v <= 0.5 * dsp.panGain(0)[0] + 1e-6);
    try testing.expectEqual(@as(f32, 0), out[0][0]);
    try testing.expectEqual(@as(f32, 0), out[0][n - 1]);
}

test "offline render speed (informative)" {
    var f = try makeFixture();
    defer f.deinit();
    // 8 tracks × 60 s of clips at 48 kHz, every track with 2 EQs (4 + 2 bands)
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "a", 48_000, 2, 48_000);
    _ = try p.addMedia(gpa, "b", 48_000, 1, 48_000);
    for (0..8) |i| {
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
        var at: core.Tick = 0;
        while (at < q(120)) : (at += q(2)) _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = @intCast(1 + i % 2), .start = at, .length = q(2) } });
        for (0..2) |_| {
            const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
            for (0..4) |b| _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = @intCast(b), .value = .{ .on = true, .freq_hz = 200 * @as(f32, @floatFromInt(b + 1)), .gain_db = 2 } } });
        }
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const st = try engine.renderOfflineTo(gpa, testing.io, &p, &f.store, .{}, tmp.dir, "bench.wav");
    std.debug.print("[bench] offline: {d:.0} s of 8 tracks × 8 EQ bands in {d:.3} s = {d:.0}× realtime\n", .{ st.seconds_audio, st.seconds_wall, st.seconds_audio / st.seconds_wall });
}

// Opt-in hardware run: THREEDAW_DEVICE_TEST=1 zig build test-engine
// Plays the fixture at ≤ −30 dBFS (ceiling) for 3 s while republishing every 10 ms, then 1 s
// with a track armed (aggregate device with the default input; input is silent under Claude).
test "CoreAudio run (opt-in)" {
    if (std.c.getenv("THREEDAW_DEVICE_TEST") == null) return error.SkipZigTest;
    const io_ = testing.io;
    var f = try makeFixture();
    defer f.deinit();
    for (f.p.tracks.items) |t| _ = try f.p.apply(gpa, .{ .set_track_gain = .{ .track = t.id, .db = -40 } });
    const e = try engine.Engine.create(gpa, .{ .io = io_, .buffer_frames = 128, .output_ceiling_db = -30 });
    defer e.destroy();
    try e.publish(&f.p, &f.store);
    try e.start();
    try e.transport(.{ .set_loop = .{ .on = true, .start = 0, .end = q(2) } });
    try e.transport(.play);
    var publishes: usize = 0;
    for (0..300) |_| {
        try io_.sleep(.fromMilliseconds(10), .awake);
        try e.publish(&f.p, &f.store);
        publishes += 1;
        _ = e.snapshot();
    }
    const s = e.snapshot();
    std.debug.print("\n[device] sr {d} buffer {?d}: xruns {d}, graph swaps {d}/{d} publishes, playing {}\n", .{ s.sample_rate, e.deviceBuffer(), s.xruns, s.graph_swaps, publishes, s.playing });
    _ = try f.p.apply(gpa, .{ .set_track_arm = .{ .track = f.t2, .on = true } });
    try e.publish(&f.p, &f.store); // restarts the device with input (aggregate)
    try io_.sleep(.fromMilliseconds(1000), .awake);
    const s2 = e.snapshot();
    std.debug.print("[device] with input: running {}, xruns {d}\n", .{ s2.running, s2.xruns });
    e.stop();
    try testing.expect(s.playing);
}

test "envelope follower: the live value reaches the snapshot (non-zero with signal)" {
    const x = try gpa.alloc(f32, 48_000);
    for (x, 0..) |*v, i| v.* = 0.5 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
    var f = try oneTrack(x);
    defer f.p.deinit(gpa);
    defer f.store.deinit();
    const env = (try f.p.apply(gpa, .{ .add_modulator = .{ .track = f.track, .kind = .envelope_follower } })).created;
    _ = try f.p.apply(gpa, .{ .set_modulator_source = .{ .modulator = env, .source = f.track, .smooth_ms = 5 } });
    const lfo = (try f.p.apply(gpa, .{ .add_modulator = .{ .track = f.track, .kind = .lfo } })).created;
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&f.p, &f.store);
    try e.transport(.play);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    for (0..20) |_| {
        e.processCycle(&.{}, &l, &r);
        _ = e.snapshot();
    }
    e.processCycle(&.{}, &l, &r);
    const s = e.snapshot();
    const v = s.modValue(env) orelse return error.TestUnexpectedResult;
    try testing.expect(v > 0.05); // RMS of a 0.5 sine ≈ 0.35
    try testing.expect(s.modValue(lfo) != null);
    // a later snapshot with nothing processed keeps the last value
    try testing.expectEqual(v, e.snapshot().modValue(env).?);
}

// ---------------------------------------------------------------- M4 MIDI

fn midiSong(sandbox: bool) !core.Project {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    errdefer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    _ = try p.apply(gpa, .{ .set_instrument = .{ .track = t, .format = .clap, .uid = Name.from("com.3daw.test.synth"), .sandbox = sandbox } });
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = q(1), .length = q(4) } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = q(1), .key = 69, .velocity = 1 } });
    const b = (try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = q(0.5), .length = q(1), .key = 60, .velocity = 0.5 } })).created;
    _ = try p.apply(gpa, .{ .set_note_expression = .{ .note = b, .bend = 12, .pan = -1 } });
    return p;
}

/// The test synth (src/plugins/testplug.zig) computed here with the same f64 maths: note A (69,
/// vel 1) on 24000..48000, note B (60 + 12 st, vel 0.5, pan hard left) on 36000..60000.
fn midiReference(n: usize) [2][]f32 {
    const out = [2][]f32{ gpa.alloc(f32, n) catch unreachable, gpa.alloc(f32, n) catch unreachable };
    const V = struct { on: bool = false, key: f64, vel: f64, tuning: f64 = 0, pan: f64 = 0.5, phase: f64 = 0.25 };
    var v = [2]V{ .{ .key = 69, .vel = 1 }, .{ .key = 60, .vel = 0.5, .tuning = 12, .pan = 0 } };
    const pg = dsp.panGain(0);
    for (0..n) |f| {
        if (f == 24000) v[0].on = true;
        if (f == 36000) v[1].on = true;
        if (f == 48000) v[0].on = false;
        if (f == 60000) v[1].on = false;
        var l: f64 = 0;
        var r: f64 = 0;
        for (&v) |*x| if (x.on) {
            const s = 0.25 * x.vel * @cos(2 * std.math.pi * (x.phase - 0.25));
            l += s * @min(1, 2 * (1 - x.pan));
            r += s * @min(1, 2 * x.pan);
            const hz = 440 * std.math.pow(f64, 2, (x.key - 69 + x.tuning) / 12);
            x.phase = @mod(x.phase + hz / 48_000, 1);
        };
        out[0][f] = @as(f32, @floatCast(l)) * pg[0];
        out[1][f] = @as(f32, @floatCast(r)) * pg[1];
    }
    return out;
}

test "M4 MIDI golden: clip notes reach the CLAP test synth sample-accurately; offline == realtime == reference; sandbox == in-process" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    const n = 144_000; // 3 s = 6 quarters at 120 bpm
    const ref = midiReference(n);
    defer for (ref) |c| gpa.free(c);
    var outs: [2][2][]f32 = undefined;
    for ([_]bool{ false, true }, 0..) |sandbox, mi| {
        var p = try midiSong(sandbox);
        defer p.deinit(gpa);
        var store = io.MediaStore.init(gpa, testing.io);
        defer store.deinit();
        var tl: TestLoader = .{};
        const off = try engine.Offline.prepare(gpa, &p, &store, tl.loader());
        const got = try off.render(.{ .end = q(6) }, null);
        off.destroy();
        outs[mi] = got;
        try testing.expectEqual(@as(usize, n), got[0].len);

        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
        defer e.destroy();
        var tl2: TestLoader = .{};
        e.setPluginLoader(tl2.loader());
        try e.publish(&p, &store);
        try e.transport(.play);
        const rl = try gpa.alloc(f32, n);
        defer gpa.free(rl);
        const rr = try gpa.alloc(f32, n);
        defer gpa.free(rr);
        const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
        var pos: usize = 0;
        var k: usize = 0;
        while (pos < n) : (k += 1) {
            const m = @min(sizes[k % sizes.len], n - pos);
            e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
            pos += m;
        }
        try testing.expectEqualSlices(f32, got[0], rl);
        try testing.expectEqualSlices(f32, got[1], rr);
    }
    defer for (outs) |o| for (o) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, outs[0][0], outs[1][0]);
    var worst: f64 = 0;
    for (0..2) |c| for (outs[0][c], ref[c]) |a, b| {
        worst = @max(worst, @abs(@as(f64, a) - b));
    };
    std.debug.print("\n[midi] clip notes → CLAP test synth vs reference: {d:.1} dBFS; realtime (odd blocks) == offline, sandbox == in-process\n", .{dbfs(worst)});
    try testing.expect(dbfs(worst) <= -120);
    try testing.expectEqual(@as(f32, 0), outs[0][0][23_999]);
    try testing.expect(outs[0][0][24_000] != 0); // first sample of the first note
}

test "M4 MIDI: stop and loop wrap end sounding notes; live input plays on an armed MIDI track while stopped" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    var p = try midiSong(false);
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var tl: TestLoader = .{};
    e.setPluginLoader(tl.loader());
    var ring: graph.midi.Ring = .{};
    e.setMidiInput(&ring);
    try e.publish(&p, &store);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    // play into note A, then stop: silence from the next block on
    try e.transport(.{ .locate = q(1) });
    try e.transport(.play);
    e.processCycle(&.{}, &l, &r);
    try testing.expect(dsp.meter.peak(&l) > 0.1);
    try e.transport(.stop);
    e.processCycle(&.{}, &l, &r);
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
    // not armed: live input is not monitored
    _ = ring.push(.{ .bytes = .{ 0x90, 72, 100 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
    _ = ring.push(.{ .bytes = .{ 0x80, 72, 0 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);
    // armed MIDI track monitors live input through its instrument, transport stopped
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = p.tracks.items[0].id, .on = true } });
    try e.publish(&p, &store);
    _ = ring.push(.{ .bytes = .{ 0x90, 72, 100 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);
    try testing.expect(l[0] != 0 and dsp.meter.peak(&l) > 0.1);
    _ = ring.push(.{ .bytes = .{ 0x80, 72, 0 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
}

test "M4 MIDI record: live input on an armed MIDI track becomes a take (clip + notes) when recording stops" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    var p = try midiSong(false);
    defer p.deinit(gpa);
    const tid = p.tracks.items[0].id;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = tid, .on = true } });
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var tl: TestLoader = .{};
    e.setPluginLoader(tl.loader());
    var ring: graph.midi.Ring = .{};
    e.setMidiInput(&ring);
    try e.publish(&p, &store);
    var l: [480]f32 = undefined; // 10 ms blocks
    var r: [480]f32 = undefined;
    try e.transport(.{ .locate = q(8) });
    try e.transport(.record);
    e.processCycle(&.{}, &l, &r); // take starts at beat 8
    _ = ring.push(.{ .bytes = .{ 0x90, 67, 64 }, .len = 3 });
    e.processCycle(&.{}, &l, &r); // note at +480 samples
    for (0..49) |_| e.processCycle(&.{}, &l, &r);
    _ = ring.push(.{ .bytes = .{ 0x80, 67, 0 }, .len = 3 }); // off at +50 blocks
    e.processCycle(&.{}, &l, &r);
    e.processCycle(&.{}, &l, &r);
    try e.transport(.stop);
    e.processCycle(&.{}, &l, &r);
    const takes = try e.drainMidiTakes(gpa);
    defer {
        for (takes) |*t| t.deinit(gpa);
        gpa.free(takes);
    }
    try testing.expectEqual(@as(usize, 1), takes.len);
    try testing.expectEqual(tid, takes[0].track);
    try testing.expectEqual(q(8), takes[0].start);
    try testing.expectEqual(@as(usize, 1), takes[0].notes.len);
    const nt = takes[0].notes[0];
    try testing.expectEqual(@as(u8, 67), nt.key);
    try testing.expectEqual(core.time.sampleToTick(480, 120, 48_000), nt.tick);
    try testing.expectEqual(core.time.sampleToTick(480 * 50, 120, 48_000), nt.length);
    try testing.expect(@abs(nt.velocity - 64.0 / 127.0) < 1e-6);
}

test "M5 MIDI: audition plays one track unarmed; timestamped live input lands on its sample; per-track source/channel filter" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    var p = try midiSong(false);
    defer p.deinit(gpa);
    const tid = p.tracks.items[0].id;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var tl: TestLoader = .{};
    e.setPluginLoader(tl.loader());
    var ring: graph.midi.Ring = .{};
    e.setMidiInput(&ring);
    try e.publish(&p, &store);
    var l: [512]f32 = undefined;
    var r: [512]f32 = undefined;
    // audition: the track is not armed and the transport is stopped
    try testing.expect(e.audition(tid, 72, 0.8, true));
    e.processCycle(&.{}, &l, &r);
    try testing.expect(l[0] != 0);
    try testing.expect(e.audition(tid, 72, 0, false));
    e.processCycle(&.{}, &l, &r);
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
    // unarmed: live input is still not monitored
    _ = ring.push(.{ .bytes = .{ 0x90, 72, 100 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
    _ = ring.push(.{ .bytes = .{ 0x80, 72, 0 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);

    // armed: a message stamped 100 samples after the previous block began plays at sample 100
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = tid, .on = true } });
    try e.publish(&p, &store);
    const hps = e.hostUnitsPerSample();
    try testing.expect(hps > 0);
    const H: u64 = 50_000_000_000;
    const at = struct {
        fn f(h: u64, k: f64, samples: f64) u64 {
            return h - @as(u64, @intFromFloat(@round(k * samples)));
        }
    }.f;
    _ = ring.push(.{ .bytes = .{ 0x90, 72, 100 }, .len = 3, .host_time = at(H, hps, 512 - 100) });
    e.processCycleAt(H, &.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(l[0..100]));
    try testing.expect(l[100] != 0);
    _ = ring.push(.{ .bytes = .{ 0x80, 72, 0 }, .len = 3 });
    e.processCycle(&.{}, &l, &r);
    e.processCycle(&.{}, &l, &r);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));

    // filter: source "Keystep", channel 2
    _ = try p.apply(gpa, .{ .set_track_midi_input = .{ .track = tid, .device = core.Name.from("Keystep"), .channel = 2 } });
    try e.publish(&p, &store);
    const ks = graph.midi.sourceId("Keystep");
    for ([_]graph.midi.Msg{
        .{ .bytes = .{ 0x91, 72, 100 }, .len = 3, .src = graph.midi.sourceId("Other") }, // other device
        .{ .bytes = .{ 0x90, 72, 100 }, .len = 3, .src = ks }, // channel 1
    }) |m| {
        _ = ring.push(m);
        e.processCycle(&.{}, &l, &r);
        try testing.expectEqual(@as(f32, 0), dsp.meter.peak(&l));
    }
    _ = ring.push(.{ .bytes = .{ 0x91, 72, 100 }, .len = 3, .src = ks });
    e.processCycle(&.{}, &l, &r);
    try testing.expect(l[0] != 0);
}

// ---------------------------------------------------------------- M4 stretch

fn zcHz(x: []const f32, sr: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0;
    var count: usize = 0;
    for (1..x.len) |i| if (x[i - 1] < 0 and x[i] >= 0) {
        const f = @as(f64, @floatFromInt(i - 1)) + x[i - 1] / (x[i - 1] - x[i]);
        if (first == null) first = f else count += 1;
        last = f;
    };
    if (count == 0) return 0;
    return sr * @as(f64, @floatFromInt(count)) / (last - first.?);
}

test "many stretched clips on one bar: got ready over many blocks, the output stays the same" {
    // docs/perf/2026-12-dropouts.md: 12 clips starting together cost 108 FFT frames in one block
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = try gpa.alloc(f32, 96_000);
    var rng = std.Random.DefaultPrng.init(1);
    for (ch[0]) |*v| v.* = 0.1 * (rng.random().float(f32) - 0.5);
    _ = try store.put(1, 48_000, ch);
    _ = try p.addMedia(gpa, "media/0001-x.wav", 48_000, 1, 96_000);
    for (0..12) |_| {
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
        const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = q(4), .length = q(2) } })).created;
        _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .complex_pro } });
    }
    p.tempo_bpm = 126; // other than the clips' own: they stretch
    const from: usize = @intFromFloat(@round(core.time.tickToSample(q(4), 126, 48_000)));
    const block = 128;
    const lead = from / block * block;
    const len = 120 * block;
    var out: [3][]f32 = undefined;
    var worst: [3]u64 = @splat(0);
    // 0: from the song's start; 1: Play right before the clips (nothing could be got ready);
    // 2: as 0, on worker threads
    for (0..3) |i| {
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = if (i == 2) 2 else 0, .par_deadline_fallback = false });
        defer e.destroy();
        try e.publish(&p, &store);
        var l: [block]f32 = undefined;
        var r: [block]f32 = undefined;
        if (i == 1) {
            e.processCycle(&.{}, &l, &r); // takes the graph (and moves the playhead to its tempo)
            e.rt.renderer.pos = @intCast(lead);
        }
        try e.transport(.play);
        if (i != 1) for (0..lead / block) |_| e.processCycle(&.{}, &l, &r);
        out[i] = try gpa.alloc(f32, len);
        var before: u64 = 0;
        for (e.rt.renderer.pv) |*v| before += v.frames;
        for (0..len / block) |b| {
            e.processCycle(&.{}, out[i][b * block ..][0..block], &r);
            var now: u64 = 0;
            for (e.rt.renderer.pv) |*v| now += v.frames;
            worst[i] = @max(worst[i], now - before);
            before = now;
        }
    }
    defer for (out) |o| gpa.free(o);
    try testing.expect(dsp.meter.peak(out[0]) > 0.05);
    try testing.expectEqualSlices(f32, out[1], out[0]);
    try testing.expectEqualSlices(f32, out[0], out[2]);
    std.debug.print("[stretch start] FFT frames in the worst block: {d} got ready, {d} not, {d} on workers\n", .{ worst[0], worst[1], worst[2] });
    try testing.expect(worst[1] >= 60); // what a block had to do without
    try testing.expect(worst[0] <= 26); // two per clip at most, and what is got ready
    try testing.expect(worst[2] <= 26);
}

test "song audio ahead of the playhead is locked in memory, and let go once played" {
    if (!engine.keep_mod.supported) return error.SkipZigTest;
    const x = try gpa.alloc(f32, 48_000 * 20);
    @memset(x, 0.1);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .keep = true });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    const k = e.keep.?;
    const Wait = struct { // the helper thread looks every 100 ms
        fn bytes(kk: anytype, lo: u64, hi: u64) !void {
            for (0..100) |_| {
                const b = kk.stats().bytes;
                if (b >= lo and b <= hi) return;
                try testing.io.sleep(.fromMilliseconds(50), .awake);
            }
            std.debug.print("locked: {d} bytes, want {d}..{d}\n", .{ kk.stats().bytes, lo, hi });
            return error.TestUnexpectedResult;
        }
    };
    const sec = 48_000 * 4;
    try Wait.bytes(k, 6 * sec, 9 * sec); // 6 s ahead, in pieces of 4 s
    try testing.expectEqual(@as(u64, 0), k.stats().failed);
    var l: [4096]f32 = undefined;
    var r: [4096]f32 = undefined;
    try e.transport(.play);
    while (e.rt.playhead_sample.load(.acquire) < 48_000 * 17) e.processCycle(&.{}, &l, &r);
    try Wait.bytes(k, 3 * sec, 5 * sec); // the last piece
    // a changed fader is no new plan
    const plans = k.stats().plans;
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = s.track, .db = -6 } });
    try e.publish(&s.p, &s.store);
    try testing.io.sleep(.fromMilliseconds(250), .awake);
    try testing.expectEqual(plans, k.stats().plans);
}

test "warped clips: stretch follows markers and tempo, pitch independent, realtime == offline" {
    const n0 = 96_000; // 2 s of 440 Hz at 48 kHz
    const x = try gpa.alloc(f32, n0);
    for (x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    _ = try s.p.apply(gpa, .{ .set_clip_warp = .{ .clip = s.clip, .on = true, .mode = .complex } });
    // the end marker moves from beat 4 to beat 8: the 2 s sample now spans 8 beats (4 s at 120)
    const end_m = s.p.tracks.items[0].warp_markers.items[1].id;
    _ = try s.p.apply(gpa, .{ .move_warp_marker = .{ .marker = end_m, .frame = n0, .tick = q(8) } });
    _ = try s.p.apply(gpa, .{ .trim_clip = .{ .clip = s.clip, .start = 0, .length = q(8), .offset = 0 } });

    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(8) });
    defer for (off) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, 192_000), off[0].len);
    try testing.expectApproxEqRel(@as(f64, 440), zcHz(off[0][20_000..170_000], 48_000), 0.002);
    try testing.expect(dsp.meter.peak(off[0][185_000..190_000]) > 0.2); // still sounding near the end

    // realtime, odd block sizes, same start: bit-exact
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, off[0].len);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, off[0].len);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333, 4096 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < rl.len) : (k += 1) {
        const m = @min(sizes[k % sizes.len], rl.len - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
    try testing.expectEqualSlices(f32, off[1], rr);

    // half the tempo: same 8 beats now last 8 s, pitch unchanged
    var slow = try s.p.clone(gpa);
    defer slow.deinit(gpa);
    _ = try slow.apply(gpa, .{ .set_tempo = .{ .bpm = 60 } });
    const so = try engine.renderToBuffers(gpa, &slow, &s.store, .{ .start = 0, .end = q(8) });
    defer for (so) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, 384_000), so[0].len);
    try testing.expectApproxEqRel(@as(f64, 440), zcHz(so[0][40_000..340_000], 48_000), 0.002);
    try testing.expect(dsp.meter.peak(so[0][370_000..380_000]) > 0.2);

    // +12 semitones: an octave up, same length
    var up = try s.p.clone(gpa);
    defer up.deinit(gpa);
    _ = try up.apply(gpa, .{ .set_clip_pitch = .{ .clip = s.clip, .transpose = 12 } });
    const uo = try engine.renderToBuffers(gpa, &up, &s.store, .{ .start = 0, .end = q(8) });
    defer for (uo) |c| gpa.free(c);
    try testing.expectApproxEqRel(@as(f64, 880), zcHz(uo[0][20_000..170_000], 48_000), 0.002);

    // re-pitch: speed and pitch together (half speed → 220 Hz); beats: pitch kept
    for ([_]struct { m: core.project.WarpMode, hz: f64 }{ .{ .m = .repitch, .hz = 220 }, .{ .m = .beats, .hz = 440 }, .{ .m = .tones, .hz = 440 } }) |cs| {
        var rp = try s.p.clone(gpa);
        defer rp.deinit(gpa);
        _ = try rp.apply(gpa, .{ .set_clip_warp = .{ .clip = s.clip, .on = true, .mode = cs.m } });
        const ro = try engine.renderToBuffers(gpa, &rp, &s.store, .{ .start = 0, .end = q(8) });
        defer for (ro) |c| gpa.free(c);
        // beats on a pure tone: one segment, played once then silent: measure its first second
        const seg = if (cs.m == .beats) ro[0][2_000..40_000] else ro[0][20_000..170_000];
        try testing.expectApproxEqRel(cs.hz, zcHz(seg, 48_000), 0.003);
    }
    std.debug.print("\n[stretch] complex 2x + tempo halving + transpose, re-pitch/beats/tones: pitch and length as mapped; realtime == offline (bit-exact)\n", .{});
}

test "Beats settings reach the renderer: Preserve grid, Transient Loop Mode, no join clicks" {
    const n0 = 96_000; // 2 s of a 220 Hz tone with harmonics: no onsets, so slices come from the grid
    const x = try gpa.alloc(f32, n0);
    for (x, 0..) |*v, i| {
        var a: f64 = 0;
        for (1..12) |k| a += @sin(2 * std.math.pi * 220 * @as(f64, @floatFromInt(k * i)) / 48_000) / @as(f64, @floatFromInt(k));
        v.* = @floatCast(0.25 * a);
    }
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    _ = try s.p.apply(gpa, .{ .set_clip_warp = .{ .clip = s.clip, .on = true, .mode = .beats } });
    // the 2 s (4 beats) now span 8 beats: every quarter-note slice is slowed down 2×
    const end_m = s.p.tracks.items[0].warp_markers.items[1].id;
    _ = try s.p.apply(gpa, .{ .move_warp_marker = .{ .marker = end_m, .frame = n0, .tick = q(8) } });
    _ = try s.p.apply(gpa, .{ .trim_clip = .{ .clip = s.clip, .start = 0, .length = q(8), .offset = 0 } });
    var ref: f32 = 0;
    for (2..x.len) |i| ref = @max(ref, @abs(x[i] - 2 * x[i - 1] + x[i - 2]));
    const Stats = struct { quiet: usize, click: f32 };
    const stats = struct {
        fn f(y: []const f32, r: f32) Stats {
            var quiet: usize = 0;
            var i: usize = 4_800;
            while (i + 480 <= 187_200) : (i += 480) quiet += @intFromBool(dsp.meter.peak(y[i .. i + 480]) < 0.01);
            var c: f32 = 0;
            var j: usize = 24_000; // slice joins every half second of timeline
            while (j < 190_000) : (j += 24_000) {
                for (j - 48..j + 48) |k| c = @max(c, @abs(y[k] - 2 * y[k - 1] + y[k - 2]));
            }
            return .{ .quiet = quiet, .click = c / r };
        }
    }.f;
    for ([_]struct { lp: core.project.TransientLoop, legacy: bool }{ .{ .lp = .back_forth, .legacy = false }, .{ .lp = .forward, .legacy = false }, .{ .lp = .off, .legacy = false }, .{ .lp = .back_forth, .legacy = true } }) |cs| {
        _ = try s.p.apply(gpa, .{ .set_clip_beats = .{ .clip = s.clip, .preserve = .quarter, .loop = cs.lp } });
        graph.beats_legacy = cs.legacy;
        defer graph.beats_legacy = false;
        const o = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(8) });
        defer for (o) |c| gpa.free(c);
        const st = stats(o[0], ref);
        // each slice starts at its grid line with the source's own pitch
        try testing.expectApproxEqRel(@as(f64, 220), zcHz(o[0][24_200..34_000], 48_000), 0.003);
        if (cs.legacy or cs.lp == .off) {
            try testing.expect(st.quiet > 150); // half of every slice is silence
        } else {
            try testing.expectEqual(@as(usize, 0), st.quiet);
            try testing.expect(st.click < 3);
        }
    }
    // a Beats clip renders the same in realtime, in odd blocks
    _ = try s.p.apply(gpa, .{ .set_clip_beats = .{ .clip = s.clip, .preserve = .eighth, .loop = .forward, .envelope = 70 } });
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(8) });
    defer for (off) |c| gpa.free(c);
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, off[0].len);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, off[0].len);
    defer gpa.free(rr);
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < rl.len) : (k += 1) {
        const m = @min(([_]usize{ 1, 97, 512, 33, 4096 })[k % 5], rl.len - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
}

test "warped .als render (opt-in: TDAW_ALS_RENDER=<set.als>, TDAW_ALS_OUT=<dir>)" {
    const als_path = std.mem.span(std.c.getenv("TDAW_ALS_RENDER") orelse return error.SkipZigTest);
    const out_dir = std.mem.span(std.c.getenv("TDAW_ALS_OUT") orelse return error.SkipZigTest);
    const io_ = testing.io;
    const proj = try std.fs.path.join(gpa, &.{ out_dir, "import.3daw" });
    defer gpa.free(proj);
    var r = try io.als.importAls(gpa, io_, als_path, proj);
    defer r.deinit(gpa);
    for (r.report.lines) |l| std.debug.print("  | {s}\n", .{l});
    var store = io.MediaStore.init(gpa, io_);
    defer store.deinit();
    _ = try io.project_file.loadMedia(gpa, io_, std.Io.Dir.cwd(), proj, &r.project, &store);
    var dir = try std.Io.Dir.cwd().openDir(io_, out_dir, .{});
    defer dir.close(io_);
    var modes = [_]usize{0} ** @typeInfo(core.project.WarpMode).@"enum".fields.len;
    for (r.project.tracks.items) |t| for (t.clips.items) |c| if (c.warp.on) {
        modes[@intFromEnum(c.warp.mode)] += 1;
    };
    {
        var sl: graph.SlotMap = .{};
        defer sl.deinit(gpa);
        const gg = try graph.compile(gpa, &r.project, &store, 48_000, &sl);
        defer gg.destroy(gpa);
        var shown: usize = 0;
        for (gg.tracks, 0..) |gt, ti| for (gt.clips, 0..) |gc, ci| if (shown < 40) {
            shown += 1;
            const cc = r.project.tracks.items[ti].clips.items[ci];
            const ms = try core.project.clipMarkers(gpa, &r.project.tracks.items[ti], cc.id);
            defer gpa.free(ms);
            const m = r.project.findMedia(cc.media).?;
            std.debug.print("  clip {s}: start {d:.3} q len {d:.3} q offset {d} media {d} Hz {d} fr; markers:", .{ cc.name.slice(), @as(f64, @floatFromInt(cc.start)) / 705_600, @as(f64, @floatFromInt(cc.length)) / 705_600, cc.offset, m.sample_rate, m.frames });
            for (ms) |x| std.debug.print(" ({d},{d:.3}q)", .{ x.frame, @as(f64, @floatFromInt(x.tick)) / 705_600 });
            if (gc.warp) |w| {
                std.debug.print("\n    map:", .{});
                for (w.map.t, w.map.s) |a, b| std.debug.print(" ({d:.0}->{d:.0})", .{ a, b });
                std.debug.print(" clip [{d},{d}) rate {d:.4} algo {t} onsets {d}\n", .{ gc.start, gc.end, w.rate, w.algo, w.onsets.len });
            } else std.debug.print("\n    UNWARPED in graph\n", .{});
        };
    }
    std.debug.print("  warped core clips by mode beats/tones/texture/re-pitch/complex/pro: {any}\n", .{modes});
    const warped = try engine.renderOfflineTo(gpa, io_, &r.project, &store, .{}, dir, "warped.wav");
    std.debug.print("  warped render: {d:.1} s of audio in {d:.2} s ({d:.0}x realtime)\n", .{ warped.seconds_audio, warped.seconds_wall, warped.seconds_audio / warped.seconds_wall });
    // the same set with warp off everywhere (what 3DAW played before M4)
    var flat = try r.project.clone(gpa);
    defer flat.deinit(gpa);
    for (flat.tracks.items) |*t| for (t.clips.items) |*c| {
        c.warp.on = false;
    };
    const plain = try engine.renderOfflineTo(gpa, io_, &flat, &store, .{}, dir, "unwarped.wav");
    std.debug.print("  unwarped render: {d:.1} s of audio in {d:.2} s ({d:.0}x realtime)\n", .{ plain.seconds_audio, plain.seconds_wall, plain.seconds_audio / plain.seconds_wall });
    // timing: how many onsets of each render sit on the set's 1/16 grid
    for (0..r.project.tracks.items.len) |solo| for ([_]struct { p: *core.Project, name: []const u8 }{ .{ .p = &r.project, .name = "warped" }, .{ .p = &flat, .name = "unwarped" } }) |v| {
        for (v.p.tracks.items, 0..) |*t, i| t.mute = i != solo;
        std.debug.print("  track {s} ", .{v.p.tracks.items[solo].name.slice()});
        const ch = try engine.renderToBuffers(gpa, v.p, &store, .{});
        defer for (ch) |c| gpa.free(c);
        if (solo == 1) {
            var nb: [64]u8 = undefined;
            try io.wav.writeFile(gpa, io_, dir, try std.fmt.bufPrint(&nb, "track2-{s}.wav", .{v.name}), &.{ ch[0], ch[1] }, 48_000, .f32);
        }
        const on = try dsp.stretch.detectOnsets(gpa, ch[0], ch[1], 48_000);
        defer gpa.free(on);
        const grid = 48_000.0 * 60 / r.project.tempo_bpm / 4;
        var near: usize = 0;
        var devs: std.ArrayList(f64) = .empty;
        defer devs.deinit(gpa);
        for (on[1..]) |o| {
            const d = @abs(@mod(o + grid / 2, grid) - grid / 2);
            if (d < 0.006 * 48_000) near += 1;
            try devs.append(gpa, d / 48);
        }
        std.mem.sort(f64, devs.items, {}, std.sort.asc(f64));
        const med = if (devs.items.len > 0) devs.items[devs.items.len / 2] else 0;
        std.debug.print("{s}: {d} onsets, {d:.0} % within 6 ms of the 1/16 grid, median deviation {d:.1} ms\n", .{ v.name, on.len - 1, 100 * @as(f64, @floatFromInt(near)) / @as(f64, @floatFromInt(@max(on.len - 1, 1))), med });
    };
}

test "warped clip at natural speed plays bit-exact like the unwarped clip" {
    const x = try gpa.alloc(f32, 48_000);
    var seed: u32 = 9;
    for (x) |*v| v.* = noise(&seed) * 0.3;
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const a = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (a) |c| gpa.free(c);
    _ = try s.p.apply(gpa, .{ .set_clip_warp = .{ .clip = s.clip, .on = true, .mode = .complex } });
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
    defer g.destroy(gpa);
    try testing.expectEqual(@as(u32, 1), g.warp_natural);
    const b = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (b) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, a[0], b[0]);
}

// ---------------------------------------------------------------- M4 mixer

fn sine(n: usize) ![]f32 {
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 48_000));
    return x;
}

fn worstDiff(got: []const f32, x: []const f32, k: f64) f64 {
    var worst: f64 = 0;
    for (got, x) |v, xi| worst = @max(worst, @abs(@as(f64, v) - k * xi));
    return worst;
}

test "M4: a send at -6 dB adds exactly dbToLin(-6) of the track to the master through a centred return" {
    const x = try sine(24_000);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const r = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Return A") } })).created;
    _ = try s.p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    const pc: f64 = dsp.panGain(0)[0];
    const sg: f64 = dsp.dbToLin(-6);
    inline for (.{ false, true }) |pre| {
        _ = try s.p.apply(gpa, .{ .set_send = .{ .track = s.track, .target = r, .db = -6, .pre = pre } });
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        const w = @max(worstDiff(got[0], x, pc + sg), worstDiff(got[1], x, pc + sg));
        std.debug.print("\n[m4] send -6 dB ({s}) vs dry + 0.501×dry: {d:.1} dBFS\n", .{ if (pre) "pre" else "post", dbfs(w) });
        try testing.expect(dbfs(w) <= -120);
    }
    // post-fader follows the fader, pre-fader does not
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = s.track, .db = -150 } });
    {
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        try testing.expect(dbfs(worstDiff(got[0], x, sg)) <= -120); // pre send still at -6 dB
    }
    _ = try s.p.apply(gpa, .{ .set_send = .{ .track = s.track, .target = r, .db = -6, .pre = false } });
    {
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        try testing.expect(dbfs(worstDiff(got[0], x, 0)) <= -120);
    }
}

test "M4: group gain, mute and solo apply to its children (nested groups too)" {
    const x = try sine(24_000);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const g1 = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Outer"), .index = 0 } })).created;
    const g2 = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Inner"), .index = 1 } })).created;
    const other = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Other") } })).created;
    _ = other;
    for ([_]core.Id{ g1, g2 }) |g| _ = try s.p.apply(gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    _ = try s.p.apply(gpa, .{ .set_track_parent = .{ .track = g2, .parent = g1 } });
    _ = try s.p.apply(gpa, .{ .set_track_parent = .{ .track = s.track, .parent = g2 } });
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = g1, .db = -12 } });
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = g2, .db = -6 } });
    const pc: f64 = dsp.panGain(0)[0];
    const k = pc * @as(f64, dsp.dbToLin(-12)) * @as(f64, dsp.dbToLin(-6));
    {
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        const w = worstDiff(got[0], x, k);
        std.debug.print("\n[m4] child through groups at -6 and -12 dB vs analytic: {d:.1} dBFS\n", .{dbfs(w)});
        try testing.expect(dbfs(w) <= -120);
    }
    // soloing the child keeps both groups audible
    _ = try s.p.apply(gpa, .{ .set_track_solo = .{ .track = s.track, .on = true } });
    {
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        try testing.expect(dbfs(worstDiff(got[0], x, k)) <= -120);
    }
    // muting the outer group silences the child
    _ = try s.p.apply(gpa, .{ .set_track_mute = .{ .track = g1, .on = true } });
    {
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        try testing.expect(dbfs(worstDiff(got[0], x, 0)) <= -120);
    }
}

test "M4: PDC aligns a plugin inside a group with a dry track and a send to a return" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    const n = 24_000;
    const x = try sine(n);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const len = s.p.tracks.items[0].clips.items[0].length;
    const g = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Group") } })).created;
    _ = try s.p.apply(gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    const t2 = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Plug") } })).created;
    _ = try s.p.apply(gpa, .{ .add_clip = .{ .track = t2, .media = 1, .start = 0, .length = len } });
    _ = try s.p.apply(gpa, .{ .add_plugin = .{ .track = t2, .format = .clap, .uid = Name.from("com.3daw.test.delay-gain") } });
    _ = try s.p.apply(gpa, .{ .set_track_parent = .{ .track = t2, .parent = g } });
    const r = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Return") } })).created;
    _ = try s.p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    _ = try s.p.apply(gpa, .{ .set_send = .{ .track = s.track, .target = r, .db = -6, .pre = true } });
    var tl: TestLoader = .{};
    const off = try engine.Offline.prepare(gpa, &s.p, &s.store, tl.loader());
    try testing.expectEqual(@as(u32, 64), off.latency());
    const got = try off.render(.{}, null);
    off.destroy();
    defer for (got) |c| gpa.free(c);
    const pc: f64 = dsp.panGain(0)[0];
    const w = worstDiff(got[0], x, 2 * pc + @as(f64, dsp.dbToLin(-6)));
    std.debug.print("\n[m4] plugin in a group + dry + send→return vs aligned reference: {d:.1} dBFS\n", .{dbfs(w)});
    try testing.expect(dbfs(w) <= -120);
}

test "main track: a centred main at 0 dB changes nothing; its fader scales tracks and returns; solo keeps it" {
    const x = try sine(24_000);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const r = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Return A") } })).created;
    _ = try s.p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    _ = try s.p.apply(gpa, .{ .set_send = .{ .track = s.track, .target = r, .db = -6, .pre = true } });
    const pc: f64 = dsp.panGain(0)[0];
    const sg: f64 = dsp.dbToLin(-6);
    const without = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (without) |c| gpa.free(c);
    const m = try core.project.ensureMain(&s.p, gpa);
    {
        const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
        defer for (got) |c| gpa.free(c);
        try testing.expectEqualSlices(f32, without[0], got[0]); // balance pan: unity at centre
        try testing.expectEqualSlices(f32, without[1], got[1]);
    }
    _ = try s.p.apply(gpa, .{ .set_track_gain = .{ .track = m, .db = -6 } });
    _ = try s.p.apply(gpa, .{ .set_track_solo = .{ .track = s.track, .on = true } });
    const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (got) |c| gpa.free(c);
    const w = @max(worstDiff(got[0], x, (pc + sg) * sg), worstDiff(got[1], x, (pc + sg) * sg));
    std.debug.print("\n[main] main -6 dB over track + return vs reference: {d:.1} dBFS\n", .{dbfs(w)});
    try testing.expect(dbfs(w) <= -120);
}

// ---------------------------------------------------------------- M5 pitch

fn tuneHz(y: []const f32, fs: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0;
    var count: usize = 0;
    for (1..y.len) |i| if (y[i - 1] < 0 and y[i] >= 0) {
        const fr = @as(f64, @floatFromInt(i - 1)) + y[i - 1] / (y[i - 1] - y[i]);
        if (first == null) first = fr else count += 1;
        last = fr;
    };
    return fs * @as(f64, @floatFromInt(count)) / (last - first.?);
}

test "M5 pitch: tune FX device — PDC latency, automated mix, on pitch offline and realtime, live readout" {
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .tune } })).created;
    // mix automated: 0 for the first second, a step to 1 at 1 s (= 2 quarters at 120 BPM)
    const lane = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = .{ .owner = dev, .param = core.fx.tune.mix } } })).created;
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(2), .value = 0 } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(2), .value = 1 } });

    const lat = dsp.tune.Tune.latencyFor(48_000, .mix);
    const off = try engine.Offline.prepare(gpa, &s.p, &s.store, null);
    try testing.expectEqual(@as(u32, @intCast(lat)), off.latency());
    const got = try off.render(.{}, null);
    off.destroy();
    defer for (got) |c| gpa.free(c);
    const pg = dsp.panGain(0)[0];
    // mix 0: the input, exactly, aligned to song time by PDC
    for (got[0][0 .. 48_000 - lat], x[0 .. 48_000 - lat]) |a, b| try testing.expectEqual(b * pg, a);
    // mix 1: on pitch
    const hz = tuneHz(got[0][60_000..90_000], 48_000);
    std.debug.print("\n[tune] engine offline: +30 c sine → {d:.3} c from A3 (latency {d} smp)\n", .{ 1200 * @log2(hz / 220), lat });
    try testing.expect(@abs(1200 * @log2(hz / 220)) < 1);

    // realtime engine, odd block sizes: raw device output = offline delayed by the latency
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try testing.expectEqual(@as(u32, @intCast(lat)), e.latency());
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    for (rl[lat..], got[0][0 .. n - lat]) |a, b| try testing.expectEqual(b, a);
    const ro = e.slots.fxs.find(dev).?.tuneReadout();
    std.debug.print("[tune] readout: detected {d:.2} Hz, corrected {d:.2} Hz, note {d}\n", .{ ro.detected_hz, ro.corrected_hz, ro.note });
    try testing.expectApproxEqAbs(@as(f32, @floatCast(f_in)), ro.detected_hz, 0.3);
    try testing.expectApproxEqAbs(@as(f32, 220), ro.corrected_hz, 0.3);
    try testing.expectEqual(@as(i32, 57), ro.note);

    // the panel's view of it: the FX meter slots
    try testing.expectEqual(ro.note, @as(i32, @intFromFloat(e.slots.fxs.find(dev).?.grDb()[2])));
    // bypass removes the latency (PDC recomputed)
    _ = try s.p.apply(gpa, .{ .set_device_bypass = .{ .device = dev, .on = true } });
    const o2 = try engine.Offline.prepare(gpa, &s.p, &s.store, null);
    try testing.expectEqual(@as(u32, 0), o2.latency());
    o2.destroy();
}

test "M5 pitch: a dry track and a tune track line up (PDC)" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    var prng = std.Random.DefaultPrng.init(4);
    for (x) |*v| v.* = 0.3 * (prng.random().float(f32) * 2 - 1);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const t2 = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Tuned") } })).created;
    _ = try s.p.apply(gpa, .{ .add_clip = .{ .track = t2, .media = 1, .start = 0, .length = s.p.tracks.items[0].clips.items[0].length } });
    _ = try s.p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .tune } });
    const off = try engine.Offline.prepare(gpa, &s.p, &s.store, null);
    const got = try off.render(.{}, null);
    off.destroy();
    defer for (got) |c| gpa.free(c);
    const pg = dsp.panGain(0)[0];
    var worst: f64 = 0;
    for (got[0], x) |v, xi| worst = @max(worst, @abs(@as(f64, v) - 2 * xi * pg));
    std.debug.print("[tune] noise through tune + dry track vs aligned reference: {d:.1} dBFS\n", .{dbfs(worst)});
    try testing.expect(dbfs(worst) <= -120);
}

test "Tune (D84): Auto = Live on an armed track, Mix otherwise; reported latency = PDC; manual override" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 233.0 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .tune } })).created;
    const live: u32 = @intCast(dsp.tune.Tune.latencyFor(48_000, .live));
    const mix: u32 = @intCast(dsp.tune.Tune.latencyFor(48_000, .mix));
    try testing.expect(live * 1000 < 15 * 48_000); // D83: < 15 ms
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    const Case = struct { arm: bool, mode: f32, want: u32 };
    for ([_]Case{
        .{ .arm = false, .mode = 0, .want = mix }, // Auto, recorded track → Mix (D84)
        .{ .arm = true, .mode = 0, .want = live }, // Auto, armed → Live
        .{ .arm = true, .mode = 2, .want = mix }, // override: Mix while armed
        .{ .arm = false, .mode = 1, .want = live }, // override: Live on a recorded track
    }) |c| {
        _ = try s.p.apply(gpa, .{ .set_track_arm = .{ .track = s.track, .on = c.arm } });
        _ = try s.p.apply(gpa, .{ .set_fx_param = .{ .device = dev, .param = core.fx.tune.mode, .value = c.mode } });
        try e.publish(&s.p, &s.store);
        try testing.expectEqual(c.want, e.latency());
        const off = try engine.Offline.prepare(gpa, &s.p, &s.store, null);
        try testing.expectEqual(c.want, off.latency());
        off.destroy();
    }
}

test "Tune: a graph note edit on the timeline lands at its song time through the engine (PDC)" {
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    const f_in = 220 * std.math.pow(f64, 2, 30.0 / 1200.0);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * f_in * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .tune } })).created;
    // a note from 0.5 s to 1.5 s (media frames) retuned to C4 (+2.7 st from A3 + 30 c)
    _ = try s.p.apply(gpa, .{ .add_tune_note = .{ .device = dev, .clip = s.clip, .start = 24_000, .end = 72_000, .centre = 57.3, .target = 60 } });
    const got = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (got) |c| gpa.free(c);
    const before = tuneHz(got[0][10_000..20_000], 48_000);
    const inside = tuneHz(got[0][30_000..66_000], 48_000);
    const after = tuneHz(got[0][76_000..86_000], 48_000);
    std.debug.print("[tune] engine graph edit: before {d:.1} c, inside {d:.1} c, after {d:.1} c re A3\n", .{ 1200 * @log2(before / 220), 1200 * @log2(inside / 220), 1200 * @log2(after / 220) });
    try testing.expect(@abs(1200 * @log2(before / 220)) < 2);
    try testing.expect(@abs(1200 * @log2(inside / 220) - 300) < 3);
    try testing.expect(@abs(1200 * @log2(after / 220)) < 2);
}

test "rt tripwire: Tune in Live and Mix, with graph edits and a mode switch while playing, is clean" {
    if (!core.rt.tripwire.init()) return error.SkipZigTest;
    const total = core.rt.tripwire.total;
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    var prng = std.Random.DefaultPrng.init(6);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 180.0 * @as(f64, @floatFromInt(i)) / 48_000) + 0.02 * prng.random().floatNorm(f64));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .tune } })).created;
    _ = try s.p.apply(gpa, .{ .add_tune_note = .{ .device = dev, .clip = s.clip, .start = 10_000, .end = 50_000, .centre = 54, .target = 55 } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    var l: [128]f32 = undefined;
    var r: [128]f32 = undefined;
    const before = core.rt.tripwire.read().?;
    for (0..1200) |k| {
        if (k == 400 or k == 800) {
            _ = try s.p.apply(gpa, .{ .set_track_arm = .{ .track = s.track, .on = k == 400 } });
            try e.publish(&s.p, &s.store);
        }
        e.processCycle(&.{}, &l, &r);
    }
    const after = core.rt.tripwire.read().?;
    std.debug.print("[rt] tune live/mix + edits + mode switch: alloc {d} lock {d} wait {d} syscall {d}\n", .{ after.alloc - before.alloc, after.lock - before.lock, after.wait - before.wait, after.syscall - before.syscall });
    try testing.expectEqual(total(before), total(after));
}

// ---- Reverb (D61)
test "Reverb: on a return (wet only by default), automated Space + LFO on Character, offline == realtime, no latency" {
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    var prng = std.Random.DefaultPrng.init(11);
    for (x, 0..) |*v, i| v.* = if (i < 9600) 0.4 * (prng.random().float(f32) * 2 - 1) else 0;
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const r = (try s.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Return A") } })).created;
    _ = try s.p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    _ = try s.p.apply(gpa, .{ .set_send = .{ .track = s.track, .target = r, .db = 0 } });
    const dev = (try s.p.apply(gpa, .{ .add_device = .{ .track = r, .kind = .reverb } })).created;
    const ri = s.p.trackIndex(r).?;
    const d = &s.p.tracks.items[ri].devices.items[0];
    try testing.expectEqual(@as(f32, 1), d.fx[core.fx.reverb.wet_only]);
    try testing.expectEqual(@as(f32, 1), d.fx[core.fx.reverb.mix]);
    // Space automated 1 s → 3 s over the first second; an LFO on Character
    const lane = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = r, .addr = .{ .owner = dev, .param = core.fx.reverb.space } } })).created;
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = core.fx.toNorm(core.fx.specs(.reverb)[core.fx.reverb.space], 1) } });
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(2), .value = core.fx.toNorm(core.fx.specs(.reverb)[core.fx.reverb.space], 3) } });
    const lfo = (try s.p.apply(gpa, .{ .add_modulator = .{ .track = r, .kind = .lfo } })).created;
    _ = try s.p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = dev, .param = core.fx.reverb.character }, .depth = 0.3 } });

    const off = try engine.Offline.prepare(gpa, &s.p, &s.store, null);
    try testing.expectEqual(@as(u32, 0), off.latency());
    const got = try off.render(.{}, null);
    off.destroy();
    defer for (got) |c| gpa.free(c);
    // the tail is there after the dry burst ends (wet only on the return, dry from the track)
    var tail: f64 = 0;
    for (got[0][24_000..48_000]) |v| tail += v * v;
    std.debug.print("\n[reverb] engine: tail energy 0.5–1 s after the burst {d:.3}\n", .{tail});
    try testing.expect(tail > 1);

    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, got[0], rl);
    try testing.expectEqualSlices(f32, got[1], rr);
    // meters: wet level is live
    try testing.expect(e.slots.fxs.find(dev).?.grDb()[0] > -120);
}

// ---- Linked clips + playlists (D69, A54)

test "A54 clip gain envelope: dB-linear breakpoints on source frames, × static gain, realtime == offline" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0.5);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const center = dsp.panGain(0)[0];
    _ = try s.p.apply(gpa, .{ .set_clip_gain = .{ .clip = s.clip, .db = -6 } });
    _ = try s.p.apply(gpa, .{ .add_gain_point = .{ .clip = s.clip, .frame = 12_000, .db = 0 } });
    _ = try s.p.apply(gpa, .{ .add_gain_point = .{ .clip = s.clip, .frame = 24_000, .db = -20 } });
    const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out) |c| gpa.free(c);
    var worst: f64 = 0;
    for (out[0], 0..) |v, i| {
        const f: f64 = @floatFromInt(i);
        const db: f64 = if (f <= 12_000) 0 else if (f >= 24_000) -20 else -20 * (f - 12_000) / 12_000;
        const want = 0.5 * center * std.math.pow(f64, 10, (db - 6) / 20);
        worst = @max(worst, @abs(@as(f64, v) - want));
    }
    try testing.expect(dbfs(worst) < -100);
    // realtime, odd blocks
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < n) : (k += 1) {
        const m = @min(sizes[k % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, out[0], rl);
}

test "D69: a linked instance plays the shared content; take-lane clips are silent; comp brings a lane in" {
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(@sin(@as(f64, @floatFromInt(i)) * 0.01) * 0.5);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const len = s.p.tracks.items[0].clips.items[0].length;
    // a linked instance right after the original, then a gain edit through the instance
    const b = (try s.p.apply(gpa, .{ .duplicate_clip = .{ .clip = s.clip, .start = len } })).created;
    _ = try s.p.apply(gpa, .{ .set_clip_gain = .{ .clip = b, .db = -6 } });
    const out = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, 2 * n), out[0].len);
    try testing.expectEqualSlices(f32, out[0][0..n], out[0][n .. 2 * n]); // both at -6 dB
    // move the instance to a take lane: silent, and the song ends after the original
    const pl = (try s.p.apply(gpa, .{ .add_playlist = .{ .track = s.track } })).created;
    _ = try s.p.apply(gpa, .{ .set_clip_lane = .{ .clip = b, .lane = pl } });
    const out2 = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out2) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, n), out2[0].len);
    // comp it back over its whole range
    _ = try s.p.apply(gpa, .{ .comp_playlist = .{ .playlist = pl, .start = len, .end = 2 * len } });
    const out3 = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (out3) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, out[0], out3[0]);
}

// ---------------------------------------------------------------- D75 Session view

/// One mono media: `ramp` = (i + 1) · 1e-5 (every sample distinct), else a constant 0.25.
fn sessionMedia(store: *io.MediaStore, p: *core.Project, id: core.MediaId, ramp: bool, n: usize) !void {
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = try gpa.alloc(f32, n);
    for (ch[0], 0..) |*v, i| v.* = if (ramp) @as(f32, @floatFromInt(i + 1)) * 1e-5 else 0.25;
    _ = try store.put(id, 48_000, ch);
    _ = try p.addMedia(gpa, if (ramp) "media/ramp.wav" else "media/dc.wav", 48_000, 1, n);
}

fn runRealtime(e: *engine.Engine, l: []f32, r: []f32, script: []const engine.Timed) !void {
    const sizes = [_]usize{ 128, 61, 256, 1, 512, 97, 64, 1024 };
    var pos: usize = 0;
    var k: usize = 0;
    var next: usize = 0;
    while (pos < l.len) : (k += 1) {
        while (next < script.len and script[next].at <= pos) : (next += 1) try e.transport(.{ .session = script[next].cmd });
        var n = @min(sizes[k % sizes.len], l.len - pos);
        if (next < script.len) n = @min(n, @as(usize, @intCast(script[next].at)) - pos);
        e.processCycle(&.{}, l[pos..][0..n], r[pos..][0..n]);
        pos += n;
    }
}

test "D75 session: launch lands on the bar, loops, stop button waits for the bar, back to arrangement" {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    try sessionMedia(&store, &p, 1, true, 48_000);
    try sessionMedia(&store, &p, 2, false, 48_000 * 10);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 2, .start = 0, .length = q(16) } });
    const s = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const c = (try p.apply(gpa, .{ .add_session_clip = .{ .track = t, .scene = s, .media = 1, .length = q(1) } })).created;

    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&p, &store);
    try e.transport(.play);
    const total = 210_000;
    const l = try gpa.alloc(f32, total);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, total);
    defer gpa.free(r);
    const bar = 96_000; // 4 quarters at 120 bpm
    try runRealtime(e, l, r, &.{
        .{ .at = 1280, .cmd = .{ .launch = .{ .track = t, .clip = c } } }, // mid-bar: waits for bar 2
        .{ .at = 150_016, .cmd = .{ .launch = .{ .track = t, .clip = 0 } } }, // stop button: bar 3
        .{ .at = 200_064, .cmd = .back_to_arrangement },
    });
    const gain = l[0] / 0.25; // track gain × pan law (centre)
    try testing.expect(gain > 0.5);
    try testing.expectEqual(l[0], l[bar - 1]); // the arrangement until the bar
    for (0..100) |k| try testing.expectApproxEqRel(gain * @as(f32, @floatFromInt(k + 1)) * 1e-5, l[bar + k], 1e-6);
    try testing.expectEqual(l[bar + 5], l[bar + 24_000 + 5]); // loop wrap: the same source sample
    try testing.expect(l[2 * bar - 1] != 0);
    for (l[2 * bar .. 200_064]) |x| try testing.expectEqual(@as(f32, 0), x); // stopped: silent, still off the arrangement
    try testing.expectEqual(l[0], l[200_064]); // back to the arrangement at once
    const st = e.snapshot();
    try testing.expect(!st.tracks[0].sess.override and st.tracks[0].sess.clip == 0);
}

test "D75 session: scenes, follow actions, legato, gate, toggle, repeat — offline == realtime, bit-exact" {
    var p: core.Project = .{ .tempo_bpm = 123, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    try sessionMedia(&store, &p, 1, true, 96_000);
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const b = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("B") } })).created;
    var scenes: [3]core.Id = undefined;
    for (&scenes) |*x| x.* = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    var ca: [3]core.Id = undefined;
    var cb: [3]core.Id = undefined;
    for (0..3) |i| {
        ca[i] = (try p.apply(gpa, .{ .add_session_clip = .{ .track = a, .scene = scenes[i], .media = 1, .length = q(1 + @as(f64, @floatFromInt(i))), .offset = 1000 * i } })).created;
        cb[i] = (try p.apply(gpa, .{ .add_session_clip = .{ .track = b, .scene = scenes[i], .media = 1, .length = q(0.75), .offset = 5000 + 300 * i } })).created;
    }
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .half } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = ca[0], .launch = .{ .follow = .{ .on = true, .count = 2, .a = .next, .b = .any, .chance_a = 60 } } } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = ca[1], .launch = .{ .legato = true, .quant = .sixteenth, .follow = .{ .on = true, .linked = false, .time = q(1.5), .a = .other } } } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = ca[2], .launch = .{ .loop = false, .quant = .none } } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = cb[0], .launch = .{ .mode = .gate, .quant = .eighth } } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = cb[1], .launch = .{ .mode = .toggle } } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = cb[2], .launch = .{ .mode = .repeat, .quant = .quarter } } });

    const script = [_]engine.Timed{
        .{ .at = 333, .cmd = .{ .scene = 0 } },
        .{ .at = 30_001, .cmd = .{ .launch = .{ .track = b, .clip = cb[0], .release = true } } }, // gate (scene-launched: not held)
        .{ .at = 40_000, .cmd = .{ .launch = .{ .track = b, .clip = cb[0] } } },
        .{ .at = 52_000, .cmd = .{ .launch = .{ .track = b, .clip = cb[0], .release = true } } },
        .{ .at = 70_000, .cmd = .{ .launch = .{ .track = a, .clip = ca[1] } } }, // legato
        .{ .at = 90_000, .cmd = .{ .launch = .{ .track = b, .clip = cb[1] } } }, // toggle on
        .{ .at = 120_000, .cmd = .{ .launch = .{ .track = b, .clip = cb[1] } } }, // toggle off
        .{ .at = 140_000, .cmd = .{ .launch = .{ .track = b, .clip = cb[2] } } }, // repeat while held
        .{ .at = 200_000, .cmd = .{ .launch = .{ .track = b, .clip = cb[2], .release = true } } },
        .{ .at = 230_000, .cmd = .{ .launch = .{ .track = a, .clip = ca[2] } } }, // one-shot, now
        .{ .at = 330_000, .cmd = .{ .scene = 2 } },
        .{ .at = 360_000, .cmd = .stop_all }, // at the next half-note line: 8 × 46829.3 → 374634
    };
    const total = 420_000;
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&p, &store);
    try e.transport(.play);
    const l = try gpa.alloc(f32, total);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, total);
    defer gpa.free(r);
    try runRealtime(e, l, r, &script);
    var events: [256]engine.SessEvent = undefined;
    const ne = e.drainSession(&events);
    try testing.expect(ne >= 10); // starts and stops, follow actions included

    const off = try engine.Offline.prepare(gpa, &p, &store, null);
    defer off.destroy();
    const got = try off.render(.{ .end = core.time.sampleToTick(total, 123, 48_000) + 1, .session = &script }, null);
    defer for (got) |x| gpa.free(x);
    try testing.expectEqualSlices(f32, got[0][0..total], l);
    try testing.expectEqualSlices(f32, got[1][0..total], r);
    // the session really played: sound after the first half-note line, silence after stop-all
    try testing.expect(dsp.meter.peak(l[24_000..96_000]) > 0);
    try testing.expectEqual(@as(f32, 0), l[0]);
    var silent = true;
    for (l[374_635..]) |x| silent = silent and x == 0;
    try testing.expect(silent);
    try testing.expect(dsp.meter.peak(l[360_000..374_634]) > 0); // until the line
}

test "D75 session: a MIDI session clip plays the test synth from its slot, looped == reference" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    var p = try midiSong(false);
    defer p.deinit(gpa);
    const t = p.tracks.items[0].id;
    const arr = p.tracks.items[0].midi_clips.items[0].id;
    const s = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const c = (try p.apply(gpa, .{ .set_clip_slot = .{ .clip = arr, .scene = s, .copy = true } })).created;
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = c, .launch = .{ .quant = .none } } });
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var tl: TestLoader = .{};
    e.setPluginLoader(tl.loader());
    try e.publish(&p, &store);
    const n = 2 * 96_000;
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);
    // launching from a stopped transport plays at once
    try runRealtime(e, l, r, &.{.{ .at = 0, .cmd = .{ .launch = .{ .track = t, .clip = c } } }});
    const ref = midiReference(96_000 + 24_000);
    defer for (ref) |x| gpa.free(x);
    var worst: f64 = 0;
    for (0..96_000) |k| {
        worst = @max(worst, @abs(@as(f64, l[k]) - ref[0][k + 24_000]));
        worst = @max(worst, @abs(@as(f64, r[k]) - ref[1][k + 24_000]));
    }
    try testing.expect(dbfs(worst) <= -120);
    try testing.expect(l[0] != 0); // note A on the first sample of the slot clip
    try testing.expect(peakDiff(.{ l[0..96_000], r[0..96_000] }, .{ l[96_000..], r[96_000..] }) < 1e-6); // second pass
}

// D155: track stereo Width (mid/side at the fader): 0 % = mono, 100 % = untouched (bit-exact),
// 200 % = side doubled; automated width is the same realtime (odd blocks) and offline.
test "D155 track width: mono, unity bit-exact, wide, automated realtime == offline" {
    const n = 48_000;
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    {
        const ch = try gpa.alloc([]f32, 2);
        ch[0] = try signal(n, 48_000, 110, 2500, 7);
        ch[1] = try signal(n, 48_000, 330, 700, 8);
        _ = try store.put(1, 48_000, ch);
    }
    _ = try p.addMedia(gpa, "media/0001-w.wav", 48_000, 2, n);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("W") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(1.5) } });
    const ref = try engine.renderToBuffers(gpa, &p, &store, .{});
    defer for (ref) |c| gpa.free(c);
    // 100 % (explicitly set) is the same samples
    _ = try p.apply(gpa, .{ .set_track_width = .{ .track = t, .width = 1 } });
    {
        const o = try engine.renderToBuffers(gpa, &p, &store, .{});
        defer for (o) |c| gpa.free(c);
        try testing.expectEqualSlices(f32, ref[0], o[0]);
        try testing.expectEqualSlices(f32, ref[1], o[1]);
    }
    // 0 % = mono: L == R == (L + R) / 2 of the reference
    _ = try p.apply(gpa, .{ .set_track_width = .{ .track = t, .width = 0 } });
    {
        const o = try engine.renderToBuffers(gpa, &p, &store, .{});
        defer for (o) |c| gpa.free(c);
        try testing.expectEqualSlices(f32, o[0], o[1]);
        for (0..ref[0].len) |i| try testing.expectApproxEqAbs((ref[0][i] + ref[1][i]) / 2, o[0][i], 1e-6);
    }
    // 200 %: mid kept, side doubled
    _ = try p.apply(gpa, .{ .set_track_width = .{ .track = t, .width = 2 } });
    {
        const o = try engine.renderToBuffers(gpa, &p, &store, .{});
        defer for (o) |c| gpa.free(c);
        for (0..ref[0].len) |i| {
            try testing.expectApproxEqAbs(ref[0][i] + ref[1][i], o[0][i] + o[1][i], 1e-5);
            try testing.expectApproxEqAbs(2 * (ref[0][i] - ref[1][i]), o[0][i] - o[1][i], 1e-5);
        }
    }
    // automated: 0 % → 200 % over a quarter; realtime (odd block sizes) == offline, bit-exact
    _ = try p.apply(gpa, .{ .set_track_width = .{ .track = t, .width = 1 } });
    const al = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = core.project.params.track_width } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = al, .tick = 0, .value = 0 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = al, .tick = q(1), .value = 1 } });
    const off = try engine.renderToBuffers(gpa, &p, &store, .{});
    defer for (off) |c| gpa.free(c);
    try testing.expectApproxEqAbs(off[0][10], off[1][10], 1e-3); // starts (nearly) mono: the ramp from 0 %
    try testing.expect(@abs(off[0][30000] - off[1][30000]) > 0.1); // wide after it
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&p, &store);
    try e.transport(.play);
    const len = off[0].len;
    const rl = try gpa.alloc(f32, len);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, len);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < len) : (k += 1) {
        const m = @min(sizes[k % sizes.len], len - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
    try testing.expectEqualSlices(f32, off[1], rr);
}

// Perf pass (docs/perf/2026-12.md): realtime tripwire. Runs only under `zig build test-rt` (the
// rtcheck interposer is loaded); elsewhere it skips.
test "rt tripwire: catches a malloc in a cycle; a heavy song through processCycle makes none" {
    if (!core.rt.tripwire.init()) return error.SkipZigTest;
    const total = core.rt.tripwire.total;
    // self-test: a deliberate allocation inside enter/leave is counted
    const c0 = core.rt.tripwire.read().?;
    core.rt.tripwire.enter();
    const m = std.c.malloc(64);
    core.rt.tripwire.leave();
    std.c.free(m);
    const c1 = core.rt.tripwire.read().?;
    try testing.expect(c1.alloc >= c0.alloc + 1);
    // every engine test before this one (cumulative, all threads marked realtime)
    std.debug.print("\n[rt] before this test: {d} violations (first: {s})\n", .{ total(c0), std.mem.sliceTo(&c0.first, 0) });
    if (std.c.getenv("TDAW_RT_STRICT") != null) try testing.expectEqual(@as(u64, 0), total(c0));

    // a mixed song: every device kind, automation, LFO, session launches, republish while playing
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    try sessionMedia(&store, &p, 1, false, 96_000);
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .quarter } });
    const sc = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const kinds = [_]core.project.DeviceKind{ .eq, .shaper, .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .scope, .correlation, .spectrum, .loudness, .width };
    for (kinds, 0..) |k, i| {
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
        _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(8) } });
        _ = try p.apply(gpa, .{ .add_session_clip = .{ .track = t, .scene = sc, .media = 1, .length = q(1) } });
        const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = k } })).created;
        const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = core.project.params.track_gain } } })).created;
        for (0..32) |j| _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(@as(f64, @floatFromInt(j)) * 0.25), .value = if (j % 2 == 0) 0.5 else 0.9, .bend = 0.4 } });
        if (i % 3 == 0) {
            const lfo = (try p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .lfo } })).created;
            _ = try p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = t, .param = core.project.params.track_pan } } });
        }
        _ = d;
    }
    _ = try core.project.ensureMain(&p, gpa);
    // single thread, then 4 workers (par.zig: workers mark themselves realtime while they run nodes)
    for ([_]u32{ 0, 4 }) |nw| {
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = nw, .par_deadline_fallback = false });
        defer e.destroy();
        try e.publish(&p, &store);
        try e.transport(.play);
        var l: [128]f32 = undefined;
        var r: [128]f32 = undefined;
        const before = core.rt.tripwire.read().?;
        for (0..1500) |k| { // 4 s at 128
            if (k % 100 == 50) try e.transport(.{ .session = .{ .scene = 0 } });
            if (k % 150 == 0) try e.publish(&p, &store);
            e.processCycle(&.{}, &l, &r);
        }
        const after = core.rt.tripwire.read().?;
        const st = e.snapshot();
        std.debug.print("[rt] {d} workers ({d} parallel segments, {d} nodes on workers): 14 tracks × every device, automation, LFO, launches, republish: alloc {d} lock {d} wait {d} syscall {d}\n", .{ nw, st.par.parallel_segments, st.par.worker_nodes, after.alloc - before.alloc, after.lock - before.lock, after.wait - before.wait, after.syscall - before.syscall });
        try testing.expectEqual(total(before), total(after));
        if (nw > 0 and @import("par.zig").supported) try testing.expect(st.par.worker_nodes > 0);
    }
}

test "MIDI depth: a CC 7 lane (automation of params.midiCc(7)) reaches the instrument as MIDI CC; offline == realtime" {
    if (comptime !plugins.available) return error.SkipZigTest; // no plugin hosting on this target
    var p = try midiSong(false);
    defer p.deinit(gpa);
    const tid = p.tracks.items[0].id;
    const P = core.project;
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = tid, .addr = .{ .owner = tid, .param = P.params.midiCc(7) } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 1 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1.25), .value = 1 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(1.25) + 1, .value = 0 } });
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var tl: TestLoader = .{};
    const off = try engine.Offline.prepare(gpa, &p, &store, tl.loader());
    const got = try off.render(.{ .end = q(3) }, null);
    off.destroy();
    defer for (got) |c| gpa.free(c);
    // note A sounds from 24000; the CC drops the volume to 0 at beat 1.25 (30000)
    try testing.expect(dsp.meter.peak(got[0][24_000..29_900]) > 0.1);
    try testing.expectEqual(@as(f32, 0), dsp.meter.peak(got[0][30_100..36_000]));

    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var tl2: TestLoader = .{};
    e.setPluginLoader(tl2.loader());
    try e.publish(&p, &store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, got[0].len);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, got[0].len);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 1, 97, 128, 1024, 333, 7 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < rl.len) : (k += 1) {
        const m = @min(sizes[k % sizes.len], rl.len - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, got[0], rl);
    std.debug.print("\n[midi depth] CC 7 lane → test synth: loud {d:.3} then silent; realtime == offline\n", .{dsp.meter.peak(got[0][24_000..29_900])});
}

// ---------------------------------------------------------------- parallel render (par.zig)

fn parSong(store: *io.MediaStore) !core.Project {
    var p: core.Project = .{ .tempo_bpm = 123, .sample_rate = 48_000 };
    errdefer p.deinit(gpa);
    const n = 96_000;
    {
        const ch = try gpa.alloc([]f32, 2);
        ch[0] = try signal(n, 48_000, 110, 2500, 11);
        ch[1] = try signal(n, 48_000, 165, 3300, 12);
        _ = try store.put(1, 48_000, ch);
        _ = try p.addMedia(gpa, "media/par-a.wav", 48_000, 2, n);
        const cm = try gpa.alloc([]f32, 1);
        cm[0] = try signal(n, 48_000, 440, 880, 13);
        _ = try store.put(2, 48_000, cm);
        _ = try p.addMedia(gpa, "media/par-b.wav", 48_000, 1, n);
    }
    _ = try core.project.ensureMain(&p, gpa);
    const P = core.project;
    var ret: [2]core.Id = undefined;
    for (&ret, [_]P.DeviceKind{ .reverb, .delay }) |*r, k| {
        r.* = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("R") } })).created;
        _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r.*, .role = .ret } });
        _ = try p.apply(gpa, .{ .add_device = .{ .track = r.*, .kind = k } });
    }
    var grp: [3]core.Id = undefined;
    for (&grp) |*g| {
        g.* = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("G") } })).created;
        _ = try p.apply(gpa, .{ .set_track_role = .{ .track = g.*, .role = .group } });
        _ = try p.apply(gpa, .{ .add_device = .{ .track = g.*, .kind = .compressor } });
    }
    _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = grp[1], .parent = grp[0] } }); // nested
    const sc = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .quarter } });
    var tr: [30]core.Id = undefined;
    var comp: [30]core.Id = undefined;
    const rot = [_]P.DeviceKind{ .delay, .saturator, .limiter, .multiband, .shaper, .loudness, .scope };
    for (&tr, 0..) |*t, i| {
        t.* = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
        if (i < 8) _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = t.*, .parent = grp[0] } }) else if (i < 14) _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = t.*, .parent = grp[1] } }) else if (i < 20) _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = t.*, .parent = grp[2] } });
        const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t.*, .media = @intCast(1 + i % 2), .start = q(@as(f64, @floatFromInt(i % 4)) * 0.25), .length = q(6), .offset = i * 311 } })).created;
        if (i == 25 or i == 26) _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .complex } });
        const eq = (try p.apply(gpa, .{ .add_device = .{ .track = t.*, .kind = .eq } })).created;
        _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 1, .value = .{ .on = true, .kind = .bell, .freq_hz = 300 + 50 * @as(f32, @floatFromInt(i)), .gain_db = 4, .q = 1 } } });
        comp[i] = (try p.apply(gpa, .{ .add_device = .{ .track = t.*, .kind = .compressor } })).created;
        _ = try p.apply(gpa, .{ .add_device = .{ .track = t.*, .kind = rot[i % rot.len] } });
        _ = try p.apply(gpa, .{ .set_send = .{ .track = t.*, .target = ret[i % 2], .db = -9, .pre = i % 3 == 0 } });
        if (i % 4 == 0) _ = try p.apply(gpa, .{ .set_send = .{ .track = t.*, .target = ret[1 - i % 2], .db = -15 } });
        if (i % 2 == 0) {
            const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t.*, .addr = .{ .owner = t.*, .param = P.params.track_gain } } })).created;
            for (0..24) |j| _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(@as(f64, @floatFromInt(j)) * 0.25), .value = if (j % 2 == 0) 0.6 else 0.85, .bend = 0.3 } });
        }
        if (i % 5 == 0) {
            const lfo = (try p.apply(gpa, .{ .add_modulator = .{ .track = t.*, .kind = .lfo } })).created;
            _ = try p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = eq, .param = P.params.eq(1, P.params.eq_gain) }, .depth = 0.3 } });
        }
        if (i >= 15 and i < 20) _ = try p.apply(gpa, .{ .add_session_clip = .{ .track = t.*, .scene = sc, .media = 1, .length = q(1), .offset = i * 1000 } });
    }
    // sidechains: keyed by an earlier track and by a later one (reads the previous segment's key)
    _ = try p.apply(gpa, .{ .set_sidechain = .{ .device = comp[3], .track = tr[0] } });
    _ = try p.apply(gpa, .{ .set_sidechain = .{ .device = comp[22], .track = tr[27] } });
    // an envelope follower on track 2 moves track 10's pan
    const env = (try p.apply(gpa, .{ .add_modulator = .{ .track = tr[10], .kind = .envelope_follower } })).created;
    _ = try p.apply(gpa, .{ .set_modulator_source = .{ .modulator = env, .source = tr[2], .smooth_ms = 5 } });
    _ = try p.apply(gpa, .{ .add_route = .{ .modulator = env, .addr = .{ .owner = tr[10], .param = P.params.track_pan } } });
    return p;
}

fn rtRender(p: *const core.Project, store: *const io.MediaStore, workers: u32, total: usize, script: []const engine.Timed) !struct { out: [2][]f32, st: engine.Status, latency: u32 } {
    // fallback off: it reacts to wall-clock waits, so on a loaded machine it would decide how
    // much of the render runs in parallel (output is identical either way)
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = workers, .par_deadline_fallback = false });
    defer e.destroy();
    try e.publish(p, store);
    try e.transport(.play);
    const l = try gpa.alloc(f32, total);
    const r = try gpa.alloc(f32, total);
    try runRealtime(e, l, r, script);
    return .{ .out = .{ l, r }, .st = e.snapshot(), .latency = e.latency() };
}

fn sameBits(a: [2][]const f32, b: [2][]const f32) bool {
    return std.mem.eql(u8, std.mem.sliceAsBytes(a[0]), std.mem.sliceAsBytes(b[0])) and std.mem.eql(u8, std.mem.sliceAsBytes(a[1]), std.mem.sliceAsBytes(b[1]));
}

test "parallel render: groups, returns, sends, sidechains, warp, automation, envelope follower, launches — bit-identical to single thread and offline" {
    if (!@import("par.zig").supported) return error.SkipZigTest;
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var p = try parSong(&store);
    defer p.deinit(gpa);
    const total = 3 * 48_000; // < 8 beats at 123 BPM (the offline range)
    // (A) no session commands: realtime single == realtime parallel; offline == realtime with the
    // envelope follower off (it lags one block by design, so it depends on the block size)
    var po = try p.clone(gpa);
    defer po.deinit(gpa);
    for (po.tracks.items) |t| for (t.modulators.items) |m| if (m.kind == .envelope_follower) {
        _ = try po.apply(gpa, .{ .set_modulator_on = .{ .modulator = m.id, .on = false } });
    };
    const off = try engine.renderToBuffers(gpa, &po, &store, .{ .start = 0, .end = q(8) });
    defer for (off) |c| gpa.free(c);
    const one_po = try rtRender(&po, &store, 0, total, &.{});
    defer for (one_po.out) |c| gpa.free(c);
    const par_po = try rtRender(&po, &store, 5, total, &.{});
    defer for (par_po.out) |c| gpa.free(c);
    // offline is aligned to song time (graph latency removed); realtime plays it `latency` later
    const lat = one_po.latency;
    const m = total - lat;
    const off_ok = sameBits(.{ off[0][0..m], off[1][0..m] }, .{ one_po.out[0][lat..], one_po.out[1][lat..] });
    const off_par_ok = sameBits(.{ off[0][0..m], off[1][0..m] }, .{ par_po.out[0][lat..], par_po.out[1][lat..] });
    std.debug.print("\n[par] graph latency {d}: offline == realtime single: {}, offline == realtime parallel: {}\n", .{ lat, off_ok, off_par_ok });
    try testing.expect(off_ok and off_par_ok);
    const one = try rtRender(&p, &store, 0, total, &.{});
    defer for (one.out) |c| gpa.free(c);
    for ([_]u32{ 1, 3, 7 }) |nw| {
        const par = try rtRender(&p, &store, nw, total, &.{});
        defer for (par.out) |c| gpa.free(c);
        std.debug.print("\n[par] {d} workers: {d} parallel segments, {d}/{d} nodes on workers, fallbacks {d}\n", .{ nw, par.st.par.parallel_segments, par.st.par.worker_nodes, par.st.par.total_nodes, par.st.par.fallbacks });
        try testing.expect(par.st.par.parallel_segments > 100);
        const ok = sameBits(.{ one.out[0], one.out[1] }, .{ par.out[0], par.out[1] });
        if (!ok) std.debug.print("[par] {d} workers: NOT bit-identical (peak diff {e})\n", .{ nw, peakDiff(.{ one.out[0], one.out[1] }, .{ par.out[0], par.out[1] }) });
        try testing.expect(ok);
    }
    try testing.expect(dsp.meter.peak(one.out[0]) > 0.01);
    // (B) session launches mid-play: single == parallel
    const script = [_]engine.Timed{ .{ .at = 30_000, .cmd = .{ .scene = 0 } }, .{ .at = 120_000, .cmd = .stop_all } };
    const s1 = try rtRender(&p, &store, 0, total, &script);
    defer for (s1.out) |c| gpa.free(c);
    const s4 = try rtRender(&p, &store, 4, total, &script);
    defer for (s4.out) |c| gpa.free(c);
    try testing.expect(sameBits(.{ s1.out[0], s1.out[1] }, .{ s4.out[0], s4.out[1] }));
    try testing.expect(!sameBits(.{ s1.out[0], s1.out[1] }, .{ one.out[0], one.out[1] })); // the launches did something
}

test "parallel render: the schedule keeps every edge forward and buses wait for their inputs" {
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    var p = try parSong(&store);
    defer p.deinit(gpa);
    var slots: graph.SlotMap = .{};
    defer slots.deinit(gpa);
    const g = try graph.compile(gpa, &p, &store, 48_000, &slots);
    defer g.destroy(gpa);
    const s = &g.sched;
    try testing.expectEqual(@as(usize, g.order.len), s.n);
    var deps_total: usize = 0;
    for (0..s.n) |i| {
        for (s.succOf(i)) |x| try testing.expect(x > i);
        deps_total += s.ndeps[i];
    }
    try testing.expectEqual(s.succ.len, deps_total);
    // the main track (last) waits for everything that outputs into it
    try testing.expect(s.ndeps[s.n - 1] > 0);
    try testing.expectEqual(@as(usize, 1), s.master.len);
    std.debug.print("\n[sched] {d} nodes, {d} edges, depth {d}, {d} send slots\n", .{ s.n, s.succ.len, s.depth, s.n_send_slots });
}

test "offline render: a fresh renderer starts with the metronome off (no clicks in a render)" {
    // regression pass 2026-12-11: Renderer.create set every field but `metro`, so an offline
    // render (render_offline, freeze, bounce) clicked on every beat whenever the reused heap
    // memory said "on" (usertest live_selection: a looped clip's render had metronome clicks)
    {
        // reused heap memory: every byte set, as a freed block can leave it
        const heap = try std.heap.page_allocator.alloc(u8, 96 << 20);
        defer std.heap.page_allocator.free(heap);
        @memset(heap, 0xff);
        var fba = std.heap.FixedBufferAllocator.init(heap);
        const r = try render.Renderer.create(fba.allocator(), 48_000);
        defer r.destroy(fba.allocator());
        // the stored byte itself, not the bool read (Debug fills new memory with 0xaa, whose
        // low bit reads as false; a ReleaseFast build sees whatever the memory held)
        try testing.expectEqual(@as(u8, 0), @as(*const u8, @ptrCast(&r.metro.on)).*);
        try testing.expect(!r.metro.on.load(.acquire));
    }
    // and a whole offline render of an empty song is digital silence
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    _ = try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } });
    const ch = try engine.renderToBuffers(gpa, &p, &store, .{ .start = 0, .end = core.time.quarters(8) });
    defer for (ch) |c| gpa.free(c);
    for (ch) |c| for (c) |x| try testing.expectEqual(@as(f32, 0), x);
}

test "metronome: the live engine clicks on the beats while playing, across a loop wrap; silent when stopped or off" {
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    try e.publish(&p, &store);
    e.setMetronome(true, 1);
    const n = 48_000 * 2;
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);
    const none: []const []const f32 = &.{};
    // stopped: no click
    e.processCycle(none, l[0..4800], r[0..4800]);
    for (l[0..4800]) |x| try testing.expectEqual(@as(f32, 0), x);
    // loop beats 0..3 (1.5 s at 120 BPM), play 2 s: clicks at 0, 0.5, 1.0, then the wrap at 1.5 s
    try e.transport(.{ .set_loop = .{ .on = true, .start = 0, .end = q(3) } });
    try e.transport(.play);
    var pos: usize = 0;
    while (pos < n) : (pos += 333) {
        const k = @min(333, n - pos);
        e.processCycle(none, l[pos..][0..k], r[pos..][0..k]);
    }
    const peak = struct {
        fn f(x: []const f32) f32 {
            var m: f32 = 0;
            for (x) |v| m = @max(m, @abs(v));
            return m;
        }
    }.f;
    for ([_]usize{ 0, 24_000, 48_000, 72_000 }) |at| try testing.expect(peak(l[at..][0..480]) > 0.3);
    try testing.expect(peak(l[2400..23_900]) < 1e-6);
    try testing.expect(peak(l[74_400..95_900]) < 1e-6);
    // off: silence again
    e.setMetronome(false, 1);
    e.processCycle(none, l[0..4800], r[0..4800]);
    @memset(l[0..4800], 0);
    e.processCycle(none, l[0..48_000], r[0..48_000]);
    try testing.expect(peak(l[0..48_000]) < 1e-6);
}

// ---------------------------------------------------------------- Settings ▸ Audio (R25)

fn recordFake(e: *engine.Engine, at: core.Tick, input: []const f32) ![]engine.Take {
    try e.transport(.{ .locate = at });
    try e.transport(.record);
    var out_l: [256]f32 = undefined;
    var out_r: [256]f32 = undefined;
    var pos: usize = 0;
    while (pos < input.len) {
        const n = @min(256, input.len - pos);
        e.processCycle(&.{input[pos..][0..n]}, out_l[0..n], out_r[0..n]);
        pos += n;
    }
    try e.transport(.stop);
    e.processCycle(&.{}, out_l[0..64], out_r[0..64]);
    var takes: []engine.Take = &.{};
    var waited: usize = 0;
    while (takes.len == 0 and waited < 2000) : (waited += 5) {
        gpa.free(takes);
        takes = try e.drainRecorded(gpa);
        if (takes.len == 0) try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return takes;
}

test "audio setup: recorded takes move earlier by the latency compensation, clipped at the song start" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Mic") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);
    try e.applySetup(.{ .driver_comp_ms = 10 }); // 480 samples (no device: no measured latency)
    try testing.expectEqual(@as(i64, 480), e.snapshot().rec_comp);

    const in = try signal(4000, 48_000, 300, 2000, 3);
    defer gpa.free(in);
    {
        const takes = try recordFake(e, q(4), in);
        defer {
            for (takes) |*tk| tk.deinit(gpa);
            gpa.free(takes);
        }
        try testing.expectEqual(@as(usize, 1), takes.len);
        try testing.expectEqual(core.time.sampleToTick(96_000 - 480, 120, 48_000), takes[0].start);
        try testing.expectEqual(@as(u64, 4000), takes[0].frames);
        try testing.expect(@abs(takes[0].samples[0] - in[0]) < 1e-6);
    }
    {
        // at the song start the first 480 frames (played before bar 1) are dropped
        const takes = try recordFake(e, 0, in);
        defer {
            for (takes) |*tk| tk.deinit(gpa);
            gpa.free(takes);
        }
        try testing.expectEqual(@as(usize, 1), takes.len);
        try testing.expectEqual(@as(core.Tick, 0), takes[0].start);
        try testing.expectEqual(@as(u64, 4000 - 480), takes[0].frames);
        try testing.expect(@abs(takes[0].samples[0] - in[480]) < 1e-6);
    }
}

test "audio setup: input meters see every channel; a disabled channel records silence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Mic") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);

    var a: [256]f32 = @splat(0.5);
    var b: [256]f32 = @splat(-0.25);
    var ol: [256]f32 = undefined;
    var or_: [256]f32 = undefined;
    e.processCycle(&.{ &a, &b }, &ol, &or_);
    const s = e.snapshot();
    try testing.expectEqual(@as(u8, 2), s.n_inputs);
    try testing.expectEqual(@as(f32, 0.5), s.in_peaks[0]);
    try testing.expectEqual(@as(f32, 0.25), s.in_peaks[1]);
    try testing.expectEqual(@as(f32, 0.5), e.snapshot().in_peaks[0]); // a second reader sees it too
    e.dropPeakHold();
    try testing.expectEqual(@as(f32, 0), e.snapshot().in_peaks[0]); // reset once the hold runs out

    try e.applySetup(.{ .in_mask = 0b10 }); // channel 1 off
    const takes = try recordFake(e, 0, &a);
    defer {
        for (takes) |*tk| tk.deinit(gpa);
        gpa.free(takes);
    }
    try testing.expectEqual(@as(usize, 1), takes.len);
    for (takes[0].samples) |x| try testing.expectEqual(@as(f32, 0), x);
}

test "audio setup: the test tone is a sine at the set level and frequency on both sides" {
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    var ol: [480]f32 = undefined;
    var or_: [480]f32 = undefined;
    e.processCycle(&.{}, &ol, &or_);
    for (ol) |x| try testing.expectEqual(@as(f32, 0), x);
    try e.applySetup(.{ .test_tone = true, .tone_db = -12, .tone_hz = 1000 });
    e.processCycle(&.{}, &ol, &or_);
    var pk: f32 = 0;
    for (ol, or_) |l, r| {
        try testing.expectEqual(l, r);
        pk = @max(pk, @abs(l));
    }
    try testing.expectApproxEqAbs(dsp.dbToLin(-12), pk, 1e-3);
    // 1 kHz at 48 kHz: 48 samples a period, so sample 12 is the first peak
    try testing.expectApproxEqAbs(dsp.dbToLin(-12), ol[12], 1e-4);
    try e.applySetup(.{});
    e.processCycle(&.{}, &ol, &or_);
    for (ol) |x| try testing.expectEqual(@as(f32, 0), x);
}

test "count-in: record_at plays from the pre-roll and the take starts where recording was asked for (also from bar 1)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Mic") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);
    const in = try signal(256 * 400, 48_000, 300, 2000, 5);
    defer gpa.free(in);
    for ([_]core.Tick{ q(8), 0 }) |target| {
        try e.transport(.{ .locate = target - q(4) }); // one bar of 4/4
        try e.transport(.{ .record_at = target });
        var ol: [256]f32 = undefined;
        var or_: [256]f32 = undefined;
        var pos: usize = 0;
        // the bar before: playing, not recording yet (the UI shows the count-in as recording)
        while (pos < 96_000 - 256) : (pos += 256) e.processCycle(&.{in[pos..][0..256]}, &ol, &or_);
        var s = e.snapshot();
        try testing.expect(s.playing and s.recording);
        while (pos < in.len) : (pos += 256) e.processCycle(&.{in[pos..][0..256]}, &ol, &or_);
        try e.transport(.stop);
        e.processCycle(&.{}, ol[0..64], or_[0..64]);
        s = e.snapshot();
        try testing.expect(!s.recording);
        var takes: []engine.Take = &.{};
        var waited: usize = 0;
        while (takes.len == 0 and waited < 2000) : (waited += 5) {
            gpa.free(takes);
            takes = try e.drainRecorded(gpa);
            if (takes.len == 0) try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        defer {
            for (takes) |*tk| tk.deinit(gpa);
            gpa.free(takes);
        }
        try testing.expectEqual(@as(usize, 1), takes.len);
        // block-accurate: starts within one block before the target, never after
        const err = target - takes[0].start;
        try testing.expect(err >= 0 and err < core.time.sampleToTick(256, 120, 48_000));
    }
}

test "loopback: a recorded metronome lands on the metronome to the sample (round trip = compensation)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Loop") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);
    e.setMetronome(true, 0.5);
    // the cable: output comes back as input D samples later; the driver reports exactly that
    const D = 480; // 10 ms
    try e.applySetup(.{ .driver_comp_ms = 10 });
    var played: std.ArrayList(f32) = .empty; // output by timeline sample, from 96 000 on
    defer played.deinit(gpa);
    try e.transport(.{ .locate = q(4) });
    try e.transport(.record);
    const block = 128;
    var ol: [block]f32 = undefined;
    var or_: [block]f32 = undefined;
    var in: [block]f32 = undefined;
    var pos: usize = 0;
    while (pos < 48_000 * 3) : (pos += block) {
        for (&in, 0..) |*x, k| x.* = if (pos + k >= D) played.items[pos + k - D] else 0;
        e.processCycle(&.{&in}, &ol, &or_);
        try played.appendSlice(gpa, &ol);
    }
    try e.transport(.stop);
    e.processCycle(&.{}, ol[0..64], or_[0..64]);
    var takes: []engine.Take = &.{};
    var waited: usize = 0;
    while (takes.len == 0 and waited < 2000) : (waited += 5) {
        gpa.free(takes);
        takes = try e.drainRecorded(gpa);
        if (takes.len == 0) try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    defer {
        for (takes) |*tk| tk.deinit(gpa);
        gpa.free(takes);
    }
    try testing.expectEqual(@as(usize, 1), takes.len);
    const tk = &takes[0];
    // the take starts D samples before the record position…
    try testing.expectEqual(core.time.sampleToTick(96_000 - D, 120, 48_000), tk.start);
    // …so take sample i is what played at timeline sample (96 000 − D + i): silence before the
    // record position, then the clicks exactly where they were played (24-bit rounding only)
    var clicks: usize = 0;
    for (tk.samples, 0..) |x, i| {
        const want: f32 = if (i < D) 0 else played.items[i - D];
        try testing.expect(@abs(x - want) <= 1.0 / 8388608.0);
        if (i >= D and @abs(want) > 0.05 and (i == D or @abs(played.items[i - D - 1]) <= 0.05)) clicks += 1;
    }
    try testing.expect(clicks >= 4); // beats at 2 s, 2.5 s, … were recorded
}

// ---------------------------------------------------------------- Live workflow gaps (docs/live-gaps.md)

test "punch: the take spans exactly the loop brace (punch-in + punch-out, compensated), playback goes on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Mic") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);
    try e.applySetup(.{ .driver_comp_ms = 10 }); // 480 samples of input compensation
    // brace bar 2 .. bar 3 (loop switch off: the brace is still the punch range)
    try e.transport(.{ .set_loop = .{ .on = false, .start = q(4), .end = q(8) } });
    try e.transport(.{ .set_punch = .{ .in = true, .out = true } });
    // a ramp so every input sample is identifiable: value = index / 1e6
    const n_in = 48_000 * 5;
    const in = try gpa.alloc(f32, n_in);
    defer gpa.free(in);
    for (in, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i)) / 1e6;
    try e.transport(.{ .locate = 0 });
    try e.transport(.record); // pressed at bar 1: nothing recorded until the brace
    var ol: [333]f32 = undefined; // odd block size: the punch points fall inside blocks
    var or_: [333]f32 = undefined;
    var pos: usize = 0;
    var saw_rec_after = false;
    while (pos < n_in) {
        const m = @min(ol.len, n_in - pos);
        e.processCycle(&.{in[pos..][0..m]}, ol[0..m], or_[0..m]);
        pos += m;
        if (pos > 4 * 48_000 + 2000) {
            const s = e.snapshot();
            try testing.expect(s.playing); // punch-out ends the take, not playback
            saw_rec_after = saw_rec_after or s.recording;
        }
    }
    try testing.expect(!saw_rec_after);
    try e.transport(.stop);
    e.processCycle(&.{}, ol[0..64], or_[0..64]);
    var takes: []engine.Take = &.{};
    var waited: usize = 0;
    while (takes.len == 0 and waited < 2000) : (waited += 5) {
        gpa.free(takes);
        takes = try e.drainRecorded(gpa);
        if (takes.len == 0) try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    defer {
        for (takes) |*tk| tk.deinit(gpa);
        gpa.free(takes);
    }
    try testing.expectEqual(@as(usize, 1), takes.len);
    // lands exactly on the brace start and is exactly the brace long (2 s = 96 000 frames)
    try testing.expectEqual(q(4), takes[0].start);
    try testing.expectEqual(@as(u64, 96_000), takes[0].frames);
    // its first sample is what arrived 480 samples after the brace start (input latency)
    try testing.expectApproxEqAbs(@as(f32, 96_000 + 480) / 1e6, takes[0].samples[0], 1e-6);
}

test "punch: punch-in only starts at the brace and runs on; pressed inside the brace it starts at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Mic") } })).created;
    _ = try p.apply(gpa, .{ .set_track_arm = .{ .track = t, .on = true } });
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.setProjectDir(tmp.dir, "Rec.3daw");
    try e.publish(&p, &store);
    try e.transport(.{ .set_loop = .{ .on = false, .start = q(4), .end = q(8) } });
    try e.transport(.{ .set_punch = .{ .in = true, .out = false } });
    const in = try signal(48_000 * 3, 48_000, 300, 2000, 9);
    defer gpa.free(in);
    {
        const takes = try recordFake(e, 0, in); // 3 s from bar 1: recording from 2 s to 3 s
        defer {
            for (takes) |*tk| tk.deinit(gpa);
            gpa.free(takes);
        }
        try testing.expectEqual(@as(usize, 1), takes.len);
        try testing.expectEqual(q(4), takes[0].start);
        try testing.expectEqual(@as(u64, 48_000), takes[0].frames);
    }
    {
        const takes = try recordFake(e, q(6), in[0..48_000]); // inside the brace: at once
        defer {
            for (takes) |*tk| tk.deinit(gpa);
            gpa.free(takes);
        }
        try testing.expectEqual(@as(usize, 1), takes.len);
        try testing.expectEqual(q(6), takes[0].start);
    }
    // punch off: as before
    try e.transport(.{ .set_punch = .{ .in = false, .out = false } });
    const takes = try recordFake(e, q(1), in[0..4800]);
    defer {
        for (takes) |*tk| tk.deinit(gpa);
        gpa.free(takes);
    }
    try testing.expectEqual(q(1), takes[0].start);
}

test "Complex Pro HQ: a warped clip renders through the two-resolution PV, pitch kept, realtime == offline" {
    const n0 = 96_000; // 2 s: 220 Hz + 247 Hz (27 Hz apart: Complex Pro smears them at 1.5×) at 48 kHz
    const x = try gpa.alloc(f32, n0);
    for (x, 0..) |*v, i| {
        const tt = @as(f64, @floatFromInt(i)) / 48_000;
        v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 220 * tt) + 0.2 * @sin(2 * std.math.pi * 247 * tt));
    }
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    _ = try s.p.apply(gpa, .{ .set_clip_warp = .{ .clip = s.clip, .on = true, .mode = .complex_pro_hq } });
    try testing.expectEqual(core.project.WarpMode.complex_pro_hq, s.p.tracks.items[0].clips.items[0].warp.mode);
    // 2 s over 6 beats (3 s at 120 BPM): 1.5× longer
    const end_m = s.p.tracks.items[0].warp_markers.items[1].id;
    _ = try s.p.apply(gpa, .{ .move_warp_marker = .{ .marker = end_m, .frame = n0, .tick = q(6) } });
    _ = try s.p.apply(gpa, .{ .trim_clip = .{ .clip = s.clip, .start = 0, .length = q(6), .offset = 0 } });
    {
        var sl: graph.SlotMap = .{};
        defer sl.deinit(gpa);
        const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &sl);
        defer g.destroy(gpa);
        try testing.expectEqual(dsp.stretch.Algo.hq, g.tracks[0].clips[0].warp.?.algo);
    }
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(6) });
    defer for (off) |c| gpa.free(c);
    try testing.expectEqual(@as(usize, 144_000), off[0].len);
    // both partials survive at their own levels (Complex Pro: about −6 dB and −9 dB here). R26's
    // `hq` still merges partials closer than ~3 bins of its 8192 window (220 + 233 Hz: the
    // weaker one is lost); docs/live-gaps.md
    const mid = off[0][40_000..][0..32_768];
    var mags: [2]f64 = .{ 0, 0 };
    for ([_]f64{ 220, 247 }, 0..) |hz, k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (mid, 0..) |v, i| {
            const ph = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 48_000;
            re += v * @cos(ph);
            im += v * @sin(ph);
        }
        mags[k] = @sqrt(re * re + im * im) / @as(f64, @floatFromInt(mid.len)) * 2;
    }
    const centre: f64 = dsp.panGain(0)[0]; // the track's pan law at centre
    try testing.expectApproxEqAbs(0.3 * centre, mags[0], 0.03);
    try testing.expectApproxEqAbs(0.2 * centre, mags[1], 0.03);
    // realtime, odd block sizes: bit-exact with the offline render
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, off[0].len);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, off[0].len);
    defer gpa.free(rr);
    const sizes = [_]usize{ 61, 97, 128, 1024, 7, 333, 4096 };
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < rl.len) : (k += 1) {
        const m = @min(sizes[k % sizes.len], rl.len - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);
}

test "crossfader: A/B-assigned tracks follow Main's crossfader, unassigned ones do not" {
    const x = try gpa.alloc(f32, 4800);
    @memset(x, 0.5);
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const centre = dsp.panGain(0)[0];
    const r0 = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(0.05) });
    defer for (r0) |c| gpa.free(c);
    try testing.expectApproxEqAbs(0.5 * centre, r0[0][100], 1e-6);
    _ = try s.p.apply(gpa, .{ .set_track_xfade = .{ .track = s.track, .side = .a } });
    for ([_]struct { x: f32, g: f32 }{ .{ .x = 0, .g = 1 }, .{ .x = 0.5, .g = 0.5 }, .{ .x = 1, .g = 0 }, .{ .x = -1, .g = 1 } }) |cs| {
        _ = try s.p.apply(gpa, .{ .set_crossfader = .{ .value = cs.x } });
        const r = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(0.05) });
        defer for (r) |c| gpa.free(c);
        try testing.expectApproxEqAbs(0.5 * centre * cs.g, r[0][100], 1e-6);
    }
    _ = try s.p.apply(gpa, .{ .set_track_xfade = .{ .track = s.track, .side = .none } });
    const r1 = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = q(0.05) });
    defer for (r1) |c| gpa.free(c);
    try testing.expectApproxEqAbs(0.5 * centre, r1[0][100], 1e-6);
}

test "Capture MIDI: live input is reported with the free-running clock, playing or not" {
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&p, &store);
    var l: [480]f32 = undefined;
    var r: [480]f32 = undefined;
    e.processCycle(&.{}, &l, &r);
    try testing.expect(e.injectMidi(.{ 0x90, 60, 100 }));
    e.processCycle(&.{}, &l, &r);
    try e.transport(.play);
    e.processCycle(&.{}, &l, &r);
    try testing.expect(e.injectMidi(.{ 0x80, 60, 0 }));
    e.processCycle(&.{}, &l, &r);
    // an audition (a piano-roll click) is not live input
    _ = e.audition(1, 64, 0.8, true);
    e.processCycle(&.{}, &l, &r);
    var buf: [8]graph.midi.CapMsg = undefined;
    const n = e.drainCapture(&buf);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(@as(i64, 480), buf[0].frame);
    try testing.expect(!buf[0].playing);
    try testing.expectEqual(@as(i64, 1440), buf[1].frame);
    try testing.expect(buf[1].playing);
    try testing.expectEqual(core.time.sampleToTick(480, 120, 48_000), buf[1].tick);
}

test "D100 Live clip edges: first whole sample at or after a fractional start; SRC keeps the phase" {
    // Measured on Live 12.2.7 (docs/tests/render-parity/report.md): a 48 kHz click clip starting
    // at song sample 39479.097 plays its first sample at 39480, bit-exact; a 44.1 kHz click lands
    // centred on the exact (fractional) position.
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const n48 = 2000;
    const n44 = 2000;
    const a = try gpa.alloc(f32, n48);
    @memset(a, 0);
    a[0] = 0.5;
    const b = try gpa.alloc(f32, n44);
    @memset(b, 0);
    b[1000] = 0.5;
    const cha = try gpa.alloc([]f32, 1);
    cha[0] = a;
    const chb = try gpa.alloc([]f32, 1);
    chb[0] = b;
    _ = try store.put(1, 48_000, cha);
    _ = try store.put(2, 44_100, chb);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 1, n48);
    _ = try p.addMedia(gpa, "media/0002-b.wav", 44_100, 1, n44);
    const start: core.Tick = 2948; // 100.27 samples at 120 BPM / 48 kHz: not a whole sample
    const exact = core.time.tickToSample(start, 120, 48_000);
    try testing.expect(exact - @floor(exact) > 0.2);
    const ta = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = ta, .media = 1, .start = start, .length = q(0.5) } });
    {
        const out = try engine.renderToBuffers(gpa, &p, &store, .{ .start = 0, .end = q(1) });
        defer for (out) |c| gpa.free(c);
        const want: usize = @intFromFloat(@ceil(exact));
        for (out[0], 0..) |v, i| try testing.expectEqual(@as(f32, if (i == want) 0.5 else 0), v);
    }
    _ = try p.apply(gpa, .{ .remove_track = .{ .track = ta } });
    const tb = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("B") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = tb, .media = 2, .start = start, .length = q(0.5) } });
    const out = try engine.renderToBuffers(gpa, &p, &store, .{ .start = 0, .end = q(1) });
    defer for (out) |c| gpa.free(c);
    const pos = exact + 1000.0 * 48_000.0 / 44_100.0;
    // centroid of the band-limited click around its expected place
    var s: f64 = 0;
    var m: f64 = 0;
    const c0: usize = @intFromFloat(pos - 40);
    for (c0..c0 + 81) |i| {
        s += out[0][i];
        m += @as(f64, @floatFromInt(i)) * out[0][i];
    }
    try testing.expectApproxEqAbs(pos, m / s, 0.02);
}

test "D100 Live clip declick: 4 ms smoothstep on free edges, none where clips abut" {
    // Measured on Live 12.2.7 at 48 kHz (P2's unwarped clips, report §3g): an arrangement clip
    // with Live's `Fade` switch fades in over its first 192 samples and out over its last 192,
    // smoothstep 3u² − 2u³ at every 32nd sample, linear between; an edge another clip abuts plays
    // at full level.
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0.5);
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try store.put(1, 48_000, ch);
    _ = try p.addMedia(gpa, "media/0001-dc.wav", 48_000, 1, n);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const a = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(1) } })).created;
    const b = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = q(1), .length = q(1) } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = q(3), .length = q(0.5) } });
    for ([_]core.Id{ a, b }) |id| _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = id, .fade_in = 0, .fade_out = 0, .declick = true } });
    const out = try engine.renderToBuffers(gpa, &p, &store, .{ .start = 0, .end = q(4) });
    defer for (out) |o| gpa.free(o);
    const y = out[0];
    // a: fade in from its first sample (Live's measured ratios 0.0741 / 0.2591 / 0.4999 / 0.7405)
    try testing.expectEqual(@as(f32, 0), y[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.5 * 0.0741), y[32], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5 * 0.2591), y[64], 2e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.25), y[96], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5 * 0.7405), y[128], 2e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5 * 0.0277), y[12], 1e-4); // linear between
    try testing.expectEqual(@as(f32, 0.5), y[192]);
    // a → b abut: no fade on either side of the join
    try testing.expectEqual(@as(f32, 0.5), y[23_999]);
    try testing.expectEqual(@as(f32, 0.5), y[24_000]);
    // b's free end: mirrored, 0 on its last sample
    try testing.expectEqual(@as(f32, 0), y[47_999]);
    try testing.expectApproxEqAbs(@as(f32, 0.25), y[47_999 - 96], 1e-4);
    try testing.expectEqual(@as(f32, 0.5), y[47_999 - 192]);
    // c: no `Fade` switch (3DAW's own clips): plain edges
    try testing.expectEqual(@as(f32, 0.5), y[72_000]);
    try testing.expectEqual(@as(f32, 0.5), y[83_999]);
}

test "D100 Beats: a sped-up clip starting inside a slice opens on its own first frame (Live)" {
    // Source: a 2 s chirp at 48 kHz: one slice (no onsets), yet every position is unique.
    // Warp 1.5× (3 beats of source per 2 beats of timeline); the clip starts 0.5 s into the
    // source. Live plays the source from that frame at the clip's first sample; continuing the
    // slice from frame 0 would open on frame 0.5 s / 1.5 = 0.33 s instead.
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| {
        const tt = @as(f64, @floatFromInt(i)) / 48_000.0;
        v.* = @floatCast(0.25 * @sin(2 * std.math.pi * (100 * tt + 100 * tt * tt)));
    }
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try store.put(1, 48_000, ch);
    _ = try p.addMedia(gpa, "media/0001-n.wav", 48_000, 1, n);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("B") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(1), .offset = 24_000 } })).created;
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 0, .tick = 0 } });
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 72_000, .tick = q(2) } }); // 1.5 s per beat-second
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .beats } });
    const out = try engine.renderToBuffers(gpa, &p, &store, .{ .start = 0, .end = q(1) });
    defer for (out) |o| gpa.free(o);
    // after the join (0.4 ms fade-in, 4 ms fade-out of the slice before), the source from 24000
    const pc = dsp.panGain(0)[0];
    var worst: f32 = 0;
    for (400..4000) |i| worst = @max(worst, @abs(out[0][i] - x[24_000 + i] * pc));
    if (worst >= 1e-5) {
        for ([_]usize{ 0, 16_000, 24_000 }) |o| {
            var w: f32 = 0;
            for (400..4000) |i| w = @max(w, @abs(out[0][i] - x[o + i] * pc));
            std.debug.print("\n[beats] from frame {d}: worst {d:.6}\n", .{ o, w });
        }
    }
    try testing.expect(worst < 1e-5);
}

test "D100 Beats: a detected transient lands on its warped time, its pre-roll before it (Live)" {
    // Measured on Live 12.2.7 (docs/tests/render-parity/report.md §3c): with clicks warped at
    // 1.33×, Live's slices put each click exactly on its warped time. Round 6 (§3h): a slice's
    // onset plays at its warped time, and a click out of silence has its onset on the click.
    var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
    defer p.deinit(gpa);
    var store = io.MediaStore.init(gpa, testing.io);
    defer store.deinit();
    const n = 96_000;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0);
    for ([_]usize{ 24_000, 48_000, 72_000 }) |c| {
        for (0..1200) |i| x[c + i] = @floatCast(0.6 * @exp(-@as(f64, @floatFromInt(i)) / 150) * @sin(2 * std.math.pi * 2000 * @as(f64, @floatFromInt(i)) / 48_000));
    }
    const ch = try gpa.alloc([]f32, 1);
    ch[0] = x;
    _ = try store.put(1, 48_000, ch);
    _ = try p.addMedia(gpa, "media/0001-c.wav", 48_000, 1, n);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("B") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(2) } })).created;
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 0, .tick = 0 } });
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 72_000, .tick = q(2) } }); // 1.5×
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .beats } });
    const out = try engine.renderToBuffers(gpa, &p, &store, .{ .start = 0, .end = q(2) });
    defer for (out) |o| gpa.free(o);
    const pc = dsp.panGain(0)[0];
    // the click at source 48000 sits on timeline 32000; the one at 24000 on 16000
    for ([_][2]usize{ .{ 24_000, 16_000 }, .{ 48_000, 32_000 } }) |m| {
        var worst: f32 = 0;
        for (0..600) |i| worst = @max(worst, @abs(out[0][m[1] + i] - x[m[0] + i] * pc));
        try testing.expect(worst < 1e-5);
    }
}

// ------------------------------------------------------------------ D130 plug-in freeze

const exp_ = @import("export.zig");

/// Offline render of [0, end) with `tl` loading plug-ins (null: none load).
fn renderWith(p: *const core.Project, store: *const io.MediaStore, tl: ?*TestLoader, end: core.Tick) ![2][]f32 {
    const off = try engine.Offline.prepare(gpa, p, store, if (tl) |l| l.loader() else null);
    defer off.destroy();
    return off.render(.{ .start = 0, .end = end }, null);
}

test "D130: a plug-in track with parameter and on/off automation freezes to media that plays exactly as live; unfreeze; save/reopen keeps it; an unloaded plug-in is never frozen" {
    if (comptime !plugins.available) return error.SkipZigTest;
    const n = 48_000;
    const x = try gpa.alloc(f32, n);
    for (x, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2 * std.math.pi * 330 * @as(f64, @floatFromInt(i)) / 48_000));
    var s = try oneTrack(x);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const P = core.project;
    const t = s.track;
    const dev = (try s.p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .clap, .uid = Name.from("com.3daw.test.delay-gain") } })).created;
    // Level (param 4) automated, and the device switched off for beat 0.5 .. 1 (Live's activator)
    const lvl = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = dev, .param = 4 } } })).created;
    for ([_][2]f64{ .{ 0, 1 }, .{ 0.25, 0.2 }, .{ 0.75, 0.9 }, .{ 1.5, 0.4 } }) |pt| _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = lvl, .tick = q(pt[0]), .value = @floatCast(pt[1]) } });
    const end = q(2.5); // past the clip: the tail of the 64-sample delay included
    var tl: TestLoader = .{};
    const no_switch = try renderWith(&s.p, &s.store, &tl, end);
    defer for (no_switch) |c| gpa.free(c);
    const on = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = dev, .param = P.params.device_on } } })).created;
    for ([_]struct { core.Tick, f32 }{ .{ 0, 1 }, .{ q(0.5), 1 }, .{ q(0.5) + 1, 0 }, .{ q(1), 0 }, .{ q(1) + 1, 1 } }) |pt| _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = on, .tick = pt[0], .value = pt[1] } });
    const live = try renderWith(&s.p, &s.store, &tl, end);
    defer for (live) |c| gpa.free(c);
    // the switch matters only while it is off (beat 0.5 .. 1 = samples 12000 .. 24000, + the
    // plug-in's 64-sample memory on each side)
    var first: ?usize = null;
    var last: usize = 0;
    for (live[0], no_switch[0], 0..) |a, b, i| if (a != b) {
        if (first == null) first = i;
        last = i;
    };
    std.debug.print("\n[d130] on/off automation changes samples {?d} .. {d}\n", .{ first, last });
    try testing.expect(first != null);
    try testing.expect(first.? >= 12_000 - 64 and last < 24_000 + 2 * 64);
    try testing.expect(dsp.meter.peak(live[0]) > 0.05);

    // freeze (as the app does: render with the offline loader, keep it as media)
    const re = try exp_.prepareTrack(gpa, &s.p, &s.store, tl.loader(), t, .freeze, null, 0);
    var m = try exp_.MemSink.init(gpa, 1);
    defer m.deinit();
    try re.run(m.sink(), null);
    const frames = re.streamFrames(0);
    const ch = m.get(0, frames);
    const start = exp_.trackStart(re, exp_.trackExtent(&s.p, t).?.start, s.p.tempo_bpm);
    re.destroy();
    const wav = try io.wav.write(gpa, &.{ ch[0], ch[1] }, 48_000, .f32);
    defer gpa.free(wav);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const media = try io.project_file.addMediaWav(gpa, testing.io, tmp.dir, "F.3daw", &s.p, &s.store, "T freeze.wav", wav);
    _ = try s.p.apply(gpa, .{ .set_track_freeze = .{ .track = t, .media = media, .start = start } });
    try testing.expectEqual(@as(usize, 1), s.p.findTrack(t).?.devices.items.len); // devices stay

    // frozen == live, bit for bit, with the plug-in loaded and without it (the frozen audio is
    // what plays: nothing is rendered again)
    const loads0 = tl.loads;
    const frozen = try renderWith(&s.p, &s.store, &tl, end);
    defer for (frozen) |c| gpa.free(c);
    try testing.expect(std.mem.eql(u8, std.mem.sliceAsBytes(live[0]), std.mem.sliceAsBytes(frozen[0])));
    try testing.expect(std.mem.eql(u8, std.mem.sliceAsBytes(live[1]), std.mem.sliceAsBytes(frozen[1])));
    try testing.expect(tl.loads > loads0); // the plug-in stays loaded (bypassed), as in Live
    // (no plug-in at all: the frozen audio still plays; aligned to song time it is the same sound)
    const frozen_no_plug = try renderWith(&s.p, &s.store, null, end);
    defer for (frozen_no_plug) |c| gpa.free(c);
    var worst: f32 = 0;
    for (live[0], frozen_no_plug[0]) |a, b| worst = @max(worst, @abs(a - b));
    std.debug.print("\n[d130] frozen without the plug-in vs live: worst {e}\n", .{worst});
    try testing.expect(worst == 0);

    // save and reopen: the frozen media file is in the project and still the same audio
    try io.project_file.save(gpa, testing.io, tmp.dir, "F.3daw", &s.p);
    var p2 = try io.project_file.load(gpa, testing.io, tmp.dir, "F.3daw");
    defer p2.deinit(gpa);
    try testing.expectEqual(media, p2.findTrack(t).?.freeze.media);
    try testing.expectEqual(start, p2.findTrack(t).?.freeze.start);
    var st2 = io.MediaStore.init(gpa, testing.io);
    defer st2.deinit();
    _ = try st2.putCopy(1, 48_000, &.{x}); // the source clip (not a file in this test)
    const loaded = try io.project_file.loadMedia(gpa, testing.io, tmp.dir, "F.3daw", &p2, &st2);
    try testing.expect(loaded >= 1);
    const reopened = try renderWith(&p2, &st2, null, end);
    defer for (reopened) |c| gpa.free(c);
    try testing.expect(std.mem.eql(u8, std.mem.sliceAsBytes(live[0]), std.mem.sliceAsBytes(reopened[0])));

    // unfreeze: live processing again, same sound; the media stays in the project (history)
    _ = try s.p.apply(gpa, .{ .unfreeze_track = .{ .track = t } });
    try testing.expect(s.p.findMedia(media) != null);
    const back = try renderWith(&s.p, &s.store, &tl, end);
    defer for (back) |c| gpa.free(c);
    try testing.expect(std.mem.eql(u8, std.mem.sliceAsBytes(live[0]), std.mem.sliceAsBytes(back[0])));

    // a plug-in that does not load (missing, crashed, refused its state) is never frozen: the
    // result would be kept for good
    try testing.expectError(error.PluginNotLoaded, exp_.prepareTrack(gpa, &s.p, &s.store, null, t, .freeze, null, 0));
    // … unless it is switched off (bypassed): then nothing of it is in the sound
    _ = try s.p.apply(gpa, .{ .set_device_bypass = .{ .device = dev, .on = true } });
    const re2 = try exp_.prepareTrack(gpa, &s.p, &s.store, null, t, .freeze, null, 0);
    re2.destroy();
}

test "D192 step 4: blocks on a parameter's lane: volume and EQ; untouched outside; realtime == offline" {
    const n = 192_000; // 8 beats at 120
    const qt = core.time.ticks_per_quarter;
    const pm = core.project.params;
    const af = @import("automation.zig");
    var s = try blockSong(n);
    defer s.p.deinit(gpa);
    defer s.store.deinit();
    const eq = (try s.p.apply(gpa, .{ .add_device = .{ .track = s.track, .kind = .eq } })).created;
    _ = try s.p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 0, .value = .{ .on = true, .freq_hz = 400 } } });
    const dry = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (dry) |c| gpa.free(c);
    const gl = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = .{ .owner = s.track, .param = pm.track_gain } } })).created;
    const el = (try s.p.apply(gpa, .{ .add_auto_lane = .{ .track = s.track, .addr = .{ .owner = eq, .param = pm.eq(0, pm.eq_gain) } } })).created;
    // lanes with nothing in them change nothing
    const empty = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (empty) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, dry[0], empty[0]);
    var flat: core.project.Shape = .{ .n = 2 };
    flat.points[0] = .{ .x = 0, .y = af.fromReal(.gain_db, -12) };
    flat.points[1] = .{ .x = 1, .y = af.fromReal(.gain_db, -12) };
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = gl, .start = 2 * qt, .length = qt, .shape = flat } });
    flat.points[0].y = af.fromReal(.eq_gain, 9);
    flat.points[1].y = flat.points[0].y;
    _ = try s.p.apply(gpa, .{ .add_block = .{ .lane = el, .start = 5 * qt, .length = qt, .shape = flat } });
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{});
    defer for (off) |c| gpa.free(c);
    try testing.expectEqualSlices(f32, dry[0][0..48_000], off[0][0..48_000]);
    try testing.expectEqualSlices(f32, dry[0][73_000..120_000], off[0][73_000..120_000]);
    const k = std.math.pow(f32, 10, -12.0 / 20.0);
    for (dry[0][50_000..70_000], off[0][50_000..70_000]) |a, b| try testing.expectApproxEqAbs(a * k, b, 2e-3);
    var d: f64 = 0;
    for (dry[0][125_000..140_000], off[0][125_000..140_000]) |a, b| d += @abs(a - b);
    try testing.expect(d / 15_000 > 1e-3);

    const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000 });
    defer e.destroy();
    try e.publish(&s.p, &s.store);
    try e.transport(.play);
    const rl = try gpa.alloc(f32, n);
    defer gpa.free(rl);
    const rr = try gpa.alloc(f32, n);
    defer gpa.free(rr);
    const sizes = [_]usize{ 1, 61, 97, 128, 1024, 7, 333 };
    var pos: usize = 0;
    var i: usize = 0;
    while (pos < n) : (i += 1) {
        const m = @min(sizes[i % sizes.len], n - pos);
        e.processCycle(&.{}, rl[pos..][0..m], rr[pos..][0..m]);
        pos += m;
    }
    try testing.expectEqualSlices(f32, off[0], rl);

    // over breakpoints: the block replaces them; half an amount is half way
    const at = struct {
        fn f(p: *const core.Project, st: anytype, lane: core.project.ParamAddr, x: i64) !f32 {
            var slots: graph.SlotMap = .{};
            defer slots.deinit(gpa);
            const g = try graph.compile(gpa, p, st, 48_000, &slots);
            defer g.destroy(gpa);
            for (g.tracks[0].targets) |*t| if (t.addr.eql(lane)) return t.auto(x);
            return error.NoTarget;
        }
    }.f;
    const addr: core.project.ParamAddr = .{ .owner = s.track, .param = pm.track_gain };
    _ = try s.p.apply(gpa, .{ .add_auto_point = .{ .lane = gl, .tick = 0, .value = 0.4 } });
    const y = af.fromReal(.gain_db, -12);
    try testing.expectApproxEqAbs(@as(f32, 0.4), try at(&s.p, &s.store, addr, 10_000), 1e-6);
    try testing.expectApproxEqAbs(y, try at(&s.p, &s.store, addr, 60_000), 1e-6);
    const b = s.p.tracks.items[0].blocks.items[0];
    var half = b.shape;
    half.depth = 0.5;
    _ = try s.p.apply(gpa, .{ .set_block_shape = .{ .block = b.id, .shape = half } });
    try testing.expectApproxEqAbs((y + 0.4) / 2, try at(&s.p, &s.store, addr, 60_000), 1e-6);
}
