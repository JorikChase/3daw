//! docs/export.md: mixdown / stems / freeze / flatten / bounce — the rendered result must play
//! back exactly as the original did (offline and realtime, single thread and parallel).
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io = @import("io");
const engine = @import("engine.zig");
const exp = @import("export.zig");
const graph = @import("graph.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Name = core.Name;
const q = core.time.quarters;
const P = core.project;

fn tone(n: usize, f1: f64, f2: f64, seed0: u32) ![]f32 {
    const x = try gpa.alloc(f32, n);
    var seed = seed0;
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / 48_000;
        seed = seed *% 1664525 +% 1013904223;
        v.* = @floatCast(0.3 * @sin(2 * std.math.pi * f1 * t) + 0.12 * @sin(2 * std.math.pi * f2 * t) + 0.03 * (@as(f64, @floatFromInt(seed)) / 4294967296.0 - 0.5));
    }
    return x;
}

const Song = struct {
    p: core.Project,
    store: io.MediaStore,
    t1: core.Id,
    t2: core.Id,
    t3: core.Id,
    grp: core.Id,
    ret: core.Id,

    fn deinit(s: *Song) void {
        s.p.deinit(gpa);
        s.store.deinit();
    }
};

/// Main track; group G (compressor) with T1 (EQ, saturator, send to R, gain automation) and T2
/// (delay, limiter: plugin latency); T3 (compressor keyed by T1, shaper lane); return R (reverb).
fn song() !Song {
    var s: Song = .{ .p = .{ .tempo_bpm = 120, .sample_rate = 48_000 }, .store = .init(gpa, testing.io), .t1 = 0, .t2 = 0, .t3 = 0, .grp = 0, .ret = 0 };
    errdefer s.deinit();
    const n = 96_000;
    for ([_]core.MediaId{ 1, 2 }, [_][2]f64{ .{ 220, 3300 }, .{ 110, 1700 } }) |id, f| {
        const ch = try gpa.alloc([]f32, 2);
        ch[0] = try tone(n, f[0], f[1], @intCast(id));
        ch[1] = try tone(n, f[0] * 1.5, f[1], @intCast(id + 7));
        _ = try s.store.put(id, 48_000, ch);
        _ = try s.p.addMedia(gpa, "media/m.wav", 48_000, 2, n);
    }
    const p = &s.p;
    _ = try P.ensureMain(p, gpa);
    s.ret = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("R") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = s.ret, .role = .ret } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = s.ret, .kind = .reverb } });
    s.grp = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("G") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = s.grp, .role = .group } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = s.grp, .kind = .compressor } });
    s.t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T1") } })).created;
    s.t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T2") } })).created;
    s.t3 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T3") } })).created;
    for ([_]core.Id{ s.t1, s.t2 }) |t| _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = t, .parent = s.grp } });
    // T1: two clips, EQ, saturator, a send, gain automation
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = s.t1, .media = 1, .start = 0, .length = q(3) } });
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = s.t1, .media = 2, .start = q(3.5), .length = q(2), .offset = 777 } });
    const eq = (try p.apply(gpa, .{ .add_device = .{ .track = s.t1, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 1, .value = .{ .on = true, .kind = .bell, .freq_hz = 900, .gain_db = 5, .q = 1 } } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = s.t1, .kind = .saturator } });
    _ = try p.apply(gpa, .{ .set_send = .{ .track = s.t1, .target = s.ret, .db = -8 } });
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = s.t1, .addr = .{ .owner = s.t1, .param = P.params.track_gain } } })).created;
    for (0..12) |j| _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = q(@as(f64, @floatFromInt(j)) * 0.5), .value = if (j % 2 == 0) 0.7 else 0.9, .bend = 0.3 } });
    // T2: clips + delay + limiter (latency)
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = s.t2, .media = 2, .start = q(1), .length = q(2) } });
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = s.t2, .media = 1, .start = q(3), .length = q(1.5), .offset = 4000 } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = s.t2, .kind = .delay } });
    _ = try p.apply(gpa, .{ .add_device = .{ .track = s.t2, .kind = .limiter } });
    // T3: compressor keyed by T1, a track shaper lane
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = s.t3, .media = 1, .start = q(0.5), .length = q(4), .offset = 9000 } });
    const comp = (try p.apply(gpa, .{ .add_device = .{ .track = s.t3, .kind = .compressor } })).created;
    _ = try p.apply(gpa, .{ .set_sidechain = .{ .device = comp, .track = s.t1 } });
    _ = try p.apply(gpa, .{ .add_shaper_lane = .{ .track = s.t3, .target = .volume } });
    return s;
}

const range_end = q(8);

fn mixOf(p: *const core.Project, store: *const io.MediaStore, workers: u32) ![2][]f32 {
    const re = try exp.Render.prepare(gpa, p, store, null, .{ .start = 0, .end = range_end, .workers = workers });
    defer re.destroy();
    var m = try exp.MemSink.init(gpa, 1);
    defer m.deinit();
    try re.run(m.sink(), null);
    const c = m.get(0, re.frames);
    return .{ try gpa.dupe(f32, c[0]), try gpa.dupe(f32, c[1]) };
}

fn free2(x: [2][]f32) void {
    gpa.free(x[0]);
    gpa.free(x[1]);
}

/// Byte-identical (also the sign of zero); prints where they part when not.
fn sameBits(a: [2][]const f32, b: [2][]const f32) bool {
    return bits(a, b) or same(a, b) and blk: {
        std.debug.print("[diff] equal values, different bits (signed zeros)\n", .{});
        break :blk false;
    };
}

fn bits(a: [2][]const f32, b: [2][]const f32) bool {
    return std.mem.eql(u8, std.mem.sliceAsBytes(a[0]), std.mem.sliceAsBytes(b[0])) and std.mem.eql(u8, std.mem.sliceAsBytes(a[1]), std.mem.sliceAsBytes(b[1]));
}

fn same(a: [2][]const f32, b: [2][]const f32) bool {
    const ok = std.mem.eql(f32, a[0], b[0]) and std.mem.eql(f32, a[1], b[1]);
    if (!ok) {
        var first: ?usize = null;
        var worst: f32 = 0;
        if (a[0].len != b[0].len) std.debug.print("\n[diff] lengths {d} vs {d}\n", .{ a[0].len, b[0].len });
        for (0..@min(a[0].len, b[0].len)) |i| for (0..2) |c| {
            const d = @abs(a[c][i] - b[c][i]);
            if (d > 0 and first == null) first = i;
            worst = @max(worst, d);
        };
        std.debug.print("\n[diff] first at {?d}, worst {e}\n", .{ first, worst });
    }
    return ok;
}

/// Render track `t` for `job`, add it as media and return its id and start.
fn renderTrack(s: *Song, t: core.Id, job: exp.TrackJob, workers: u32) !struct { media: core.MediaId, start: core.Tick, length: core.Tick } {
    const re = try exp.prepareTrack(gpa, &s.p, &s.store, null, t, job, null, workers);
    defer re.destroy();
    var m = try exp.MemSink.init(gpa, 1);
    defer m.deinit();
    try re.run(m.sink(), null);
    const n = re.streamFrames(0);
    const c = m.get(0, n);
    const id: core.MediaId = @intCast(s.p.media.items.len + 1);
    _ = try s.store.putCopy(id, 48_000, &.{ c[0], c[1] });
    _ = try s.p.addMedia(gpa, "media/render.wav", 48_000, 2, n);
    const ext = exp.trackExtent(&s.p, t).?;
    return .{ .media = id, .start = exp.trackStart(re, ext.start, s.p.tempo_bpm), .length = core.time.sampleToTick(@floatFromInt(n), s.p.tempo_bpm, 48_000) };
}

test "export: the mix from Render (single thread and parallel) == the offline render, bit for bit" {
    var s = try song();
    defer s.deinit();
    const off = try engine.renderToBuffers(gpa, &s.p, &s.store, .{ .start = 0, .end = range_end });
    defer free2(off);
    for ([_]u32{ 0, 3 }) |w| {
        const m = try mixOf(&s.p, &s.store, w);
        defer free2(m);
        try testing.expect(bits(.{ off[0], off[1] }, .{ m[0], m[1] }));
    }
    try testing.expect(dsp.meter.peak(off[0]) > 0.05);
}

test "freeze: the frozen track plays exactly as before (offline + realtime parallel); unfreeze round-trips; devices stay" {
    var s = try song();
    defer s.deinit();
    const before = try mixOf(&s.p, &s.store, 0);
    defer free2(before);
    const fz = try renderTrack(&s, s.t1, .freeze, 3);
    _ = try s.p.apply(gpa, .{ .set_track_freeze = .{ .track = s.t1, .media = fz.media, .start = fz.start } });
    // the devices are still there (plug-ins stay loaded), the chain is skipped
    try testing.expectEqual(@as(usize, 2), s.p.findTrack(s.t1).?.devices.items.len);
    {
        var slots: graph.SlotMap = .{};
        defer slots.deinit(gpa);
        const g = try graph.compile(gpa, &s.p, &s.store, 48_000, &slots);
        defer g.destroy(gpa);
        for (g.tracks) |t| if (t.id == s.t1) {
            try testing.expect(t.frozen != null);
            try testing.expect(t.eqs.len == 1 and t.fxs.len == 1);
        };
    }
    const frozen = try mixOf(&s.p, &s.store, 0);
    defer free2(frozen);
    try testing.expect(sameBits(.{ before[0], before[1] }, .{ frozen[0], frozen[1] }));
    // realtime engine, 3 workers, odd blocks: the same, `latency` later
    {
        const e = try engine.Engine.create(gpa, .{ .io = testing.io, .device = .none, .sample_rate = 48_000, .workers = 3 });
        defer e.destroy();
        try e.publish(&s.p, &s.store);
        try e.transport(.play);
        const total = before[0].len;
        const l = try gpa.alloc(f32, total + 4096);
        defer gpa.free(l);
        const r = try gpa.alloc(f32, total + 4096);
        defer gpa.free(r);
        var pos: usize = 0;
        var k: usize = 0;
        const sizes = [_]usize{ 128, 61, 256, 1, 512, 97, 64, 1024 };
        while (pos < l.len) : (k += 1) {
            const nn = @min(sizes[k % sizes.len], l.len - pos);
            e.processCycle(&.{}, l[pos..][0..nn], r[pos..][0..nn]);
            pos += nn;
        }
        const lat = e.latency();
        try testing.expect(sameBits(.{ before[0], before[1] }, .{ l[lat..][0..total], r[lat..][0..total] }));
    }
    _ = try s.p.apply(gpa, .{ .unfreeze_track = .{ .track = s.t1 } });
    try testing.expectEqual(@as(core.MediaId, 0), s.p.findTrack(s.t1).?.freeze.media);
    const thawed = try mixOf(&s.p, &s.store, 3);
    defer free2(thawed);
    try testing.expect(bits(.{ before[0], before[1] }, .{ thawed[0], thawed[1] }));
}

test "flatten: a frozen track becomes one clip, no devices, and still sounds the same" {
    var s = try song();
    defer s.deinit();
    const before = try mixOf(&s.p, &s.store, 0);
    defer free2(before);
    const fz = try renderTrack(&s, s.t2, .freeze, 0);
    _ = try s.p.apply(gpa, .{ .set_track_freeze = .{ .track = s.t2, .media = fz.media, .start = fz.start } });
    try testing.expectError(error.BadValue, s.p.apply(gpa, .{ .flatten_track = .{ .track = s.t1 } })); // not frozen
    _ = try s.p.apply(gpa, .{ .flatten_track = .{ .track = s.t2 } });
    const t = s.p.findTrack(s.t2).?;
    try testing.expectEqual(@as(usize, 1), t.clips.items.len);
    try testing.expectEqual(@as(usize, 0), t.devices.items.len);
    try testing.expectEqual(@as(core.MediaId, 0), t.freeze.media);
    const after = try mixOf(&s.p, &s.store, 3);
    defer free2(after);
    try testing.expect(sameBits(.{ before[0], before[1] }, .{ after[0], after[1] }));
}

test "bounce in place: clips (pre-FX) and the whole track (with FX) sound the same; originals hidden in 'Bounced'" {
    var s = try song();
    defer s.deinit();
    const before = try mixOf(&s.p, &s.store, 0);
    defer free2(before);
    // T2's clips through its devices as before
    const bc = try renderTrack(&s, s.t2, .bounce_clips, 3);
    _ = try s.p.apply(gpa, .{ .apply_bounce = .{ .track = s.t2, .media = bc.media, .start = bc.start, .length = bc.length } });
    // T3 with its compressor (keyed by T1) and its shaper lane baked in
    const bf = try renderTrack(&s, s.t3, .bounce_fx, 3);
    _ = try s.p.apply(gpa, .{ .apply_bounce = .{ .track = s.t3, .media = bf.media, .start = bf.start, .length = bf.length, .with_fx = true } });
    for ([_]core.Id{ s.t2, s.t3 }) |id| {
        const t = s.p.findTrack(id).?;
        var main: usize = 0;
        var hidden: usize = 0;
        for (t.clips.items) |c| {
            if (c.lane == P.none) main += 1 else hidden += 1;
        }
        try testing.expectEqual(@as(usize, 1), main);
        try testing.expect(hidden >= 1);
        try testing.expectEqualStrings(P.render_cmd.bounced_playlist, t.playlists.items[0].name.slice());
    }
    const t3 = s.p.findTrack(s.t3).?;
    try testing.expect(t3.devices.items[0].bypass and !t3.lanes.items[0].on);
    const after = try mixOf(&s.p, &s.store, 3);
    defer free2(after);
    try testing.expect(sameBits(.{ before[0], before[1] }, .{ after[0], after[1] }));
    // a bounce that would cut a clip is refused
    try testing.expectError(error.BadValue, s.p.apply(gpa, .{ .apply_bounce = .{ .track = s.t1, .media = bc.media, .start = q(1), .length = q(1) } }));
}

test "stems: post-fader stems of the main track's inputs add up to the mix; pre-FX stem is the raw clips" {
    var s = try song();
    defer s.deinit();
    const stems = [_]exp.Stem{ .{ .track = s.grp }, .{ .track = s.t3 }, .{ .track = s.ret }, .{ .track = s.t2, .point = .pre_fx } };
    const re = try exp.Render.prepare(gpa, &s.p, &s.store, null, .{ .start = 0, .end = range_end, .stems = &stems, .workers = 3 });
    defer re.destroy();
    var m = try exp.MemSink.init(gpa, 5);
    defer m.deinit();
    try re.run(m.sink(), null);
    const mix = m.get(0, re.frames);
    var worst: f32 = 0;
    for (0..re.frames) |i| for (0..2) |c| {
        const sum = m.get(1, re.frames)[c][i] + m.get(2, re.frames)[c][i] + m.get(3, re.frames)[c][i];
        worst = @max(worst, @abs(sum - mix[c][i]));
    };
    std.debug.print("\n[stems] |Σ stems − mix| max {e}\n", .{worst});
    try testing.expect(worst < 1e-6);
    // T2 pre-FX: its clips' sum, from song time 0 (no latency): silent before its first clip
    const pre = m.get(4, re.frames);
    try testing.expectEqual(@as(f32, 0), pre[0][100]);
    try testing.expect(dsp.meter.peak(pre[0][24_000..48_000]) > 0.1);
}

test "tail: an auto tail follows the reverb until it is silent (≤ the limit)" {
    var s = try song();
    defer s.deinit();
    const re = try exp.Render.prepare(gpa, &s.p, &s.store, null, .{ .start = 0, .end = q(6), .tail = .{ .auto = 6 }, .stems = &.{.{ .track = s.ret }}, .workers = 0 });
    defer re.destroy();
    var m = try exp.MemSink.init(gpa, 2);
    defer m.deinit();
    try re.run(m.sink(), null);
    const range: usize = 6 * 24_000;
    std.debug.print("\n[tail] range {d} frames, rendered {d} ({d:.2} s of tail)\n", .{ range, re.frames, @as(f64, @floatFromInt(re.frames - range)) / 48_000 });
    try testing.expect(re.frames > range and re.frames <= range + 6 * 48_000);
}

test "encode: dither is reproducible, peak and loudness targets land, SRC keeps the length" {
    const n = 96_000;
    const l = try tone(n, 440, 3000, 1);
    defer gpa.free(l);
    const r = try tone(n, 330, 2000, 2);
    defer gpa.free(r);
    const ch: [2][]const f32 = .{ l, r };
    var rep: exp.Report = undefined;
    const a = try exp.encode(gpa, ch, 48_000, .{ .format = .pcm16 }, &rep);
    defer gpa.free(a);
    const b = try exp.encode(gpa, ch, 48_000, .{ .format = .pcm16 }, null);
    defer gpa.free(b);
    try testing.expectEqualSlices(u8, a, b);
    try testing.expectEqual(@as(usize, 44 + n * 2 * 2), a.len);
    const pk = try exp.encode(gpa, ch, 48_000, .{ .format = .f32, .normalize_db = -1 }, &rep);
    defer gpa.free(pk);
    try testing.expectApproxEqAbs(@as(f32, -1), rep.out_peak_db, 0.01);
    const ld = try exp.encode(gpa, ch, 48_000, .{ .format = .pcm24, .loudness_lufs = -16 }, &rep);
    defer gpa.free(ld);
    try testing.expectApproxEqAbs(@as(f32, -16), rep.out_lufs, 0.1);
    const sr = try exp.encode(gpa, ch, 48_000, .{ .format = .pcm24, .sample_rate = 44_100 }, &rep);
    defer gpa.free(sr);
    try testing.expectEqual(@as(u32, 44_100), rep.sample_rate);
    try testing.expect(@abs(@as(i64, @intCast(rep.frames)) - 88_200) <= 1);
    var w = try io.wav.read(gpa, sr);
    defer w.deinit(gpa);
    try testing.expectEqual(@as(u32, 44_100), w.sample_rate);
}


// ---------------------------------------------------------------- D111 render dialog

const RO = core.render_opts;

const Rendered = struct {
    names: std.ArrayList([]u8) = .empty,
    files: std.ArrayList([]u8) = .empty,
    /// Raw f32 streams (before the file stage) by file, for the null test.
    raw: std.ArrayList([2][]f32) = .empty,

    fn deinit(r: *Rendered) void {
        for (r.names.items) |x| gpa.free(x);
        for (r.files.items) |x| gpa.free(x);
        for (r.raw.items) |x| free2(x);
        r.names.deinit(gpa);
        r.files.deinit(gpa);
        r.raw.deinit(gpa);
    }

    fn file(r: *const Rendered, name: []const u8) ?[]const u8 {
        for (r.names.items, r.files.items) |n, f| if (std.mem.eql(u8, n, name)) return f;
        return null;
    }
    fn rawOf(r: *const Rendered, name: []const u8) ?[2][]f32 {
        for (r.names.items, r.raw.items) |n, f| if (std.mem.eql(u8, n, name)) return f;
        return null;
    }
};

/// What the app's Long job does, in memory: plan → one render per pass → fold/encode per file.
fn renderDialog(p: *const core.Project, store: *const io.MediaStore, req: RO.Request) !Rendered {
    var pl = try exp.plan(gpa, p, req, "Song", "Song.wav");
    defer pl.deinit();
    var out: Rendered = .{};
    errdefer out.deinit();
    for (pl.passes) |pass| {
        var solo_p: ?core.Project = if (pass.solo != 0) try exp.soloed(gpa, p, pass.solo) else null;
        defer if (solo_p) |*x| x.deinit(gpa);
        const re = try exp.Render.prepare(gpa, if (solo_p) |*x| x else p, store, null, pass.spec);
        defer re.destroy();
        const ns = pass.spec.stems.len + @intFromBool(pass.spec.mix);
        var m = try exp.MemSink.init(gpa, ns);
        defer m.deinit();
        try re.run(m.sink(), null);
        for (pass.outs) |o| {
            const c = m.get(o.stream, re.streamFrames(o.stream));
            const raw: [2][]f32 = .{ try gpa.dupe(f32, c[0]), try gpa.dupe(f32, c[1]) };
            try out.raw.append(gpa, raw);
            const work: [2][]f32 = .{ try gpa.dupe(f32, c[0]), try gpa.dupe(f32, c[1]) };
            defer free2(work);
            try out.files.append(gpa, try exp.finishStream(gpa, work, re, req.settings, 7, null));
            try out.names.append(gpa, try gpa.dupe(u8, o.name));
        }
    }
    return out;
}

test "render dialog: three track modes — file count and names" {
    var s = try song();
    defer s.deinit();
    const base: RO.Request = .{ .start = 0, .end = q(4), .settings = .{ .include_fx = false } };
    {
        var r = try renderDialog(&s.p, &s.store, base);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 1), r.names.items.len);
        try testing.expectEqualStrings("Song.wav", r.names.items[0]);
    }
    {
        var req = base;
        req.settings.mode = .all;
        var r = try renderDialog(&s.p, &s.store, req);
        defer r.deinit();
        const want = [_][]const u8{ "Song Main.wav", "Song R.wav", "Song G.wav", "Song T1.wav", "Song T2.wav", "Song T3.wav" };
        try testing.expectEqual(want.len, r.names.items.len);
        for (want) |w| try testing.expect(r.file(w) != null);
    }
    {
        var req = base;
        req.settings.mode = .selected;
        req.tracks = &.{ s.t1, s.t3 };
        var r = try renderDialog(&s.p, &s.store, req);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 2), r.names.items.len);
        try testing.expectEqualStrings("Song T1.wav", r.names.items[0]);
        try testing.expectEqualStrings("Song T3.wav", r.names.items[1]);
    }
    {
        // with the returns and main effects: each track is its own (soloed) pass
        var req = base;
        req.settings.mode = .selected;
        req.settings.include_fx = true;
        req.tracks = &.{ s.t1, s.ret };
        var pl = try exp.plan(gpa, &s.p, req, "Song", "Song.wav");
        defer pl.deinit();
        try testing.expectEqual(@as(usize, 2), pl.passes.len);
        try testing.expectEqual(s.t1, pl.passes[1].solo);
        try testing.expectEqual(@as(usize, 2), pl.files());
    }
    // nothing selected = nothing to render
    var req = base;
    req.settings.mode = .selected;
    try testing.expectError(error.NothingToRender, exp.plan(gpa, &s.p, req, "Song", "Song.wav"));
}

test "render dialog: null test — Main == Σ top-level tracks + returns (below −90 dB), in the written files too" {
    var s = try song();
    defer s.deinit();
    var r = try renderDialog(&s.p, &s.store, .{ .start = 0, .end = range_end, .settings = .{ .mode = .all, .include_fx = false } });
    defer r.deinit();
    const main = r.rawOf("Song Main.wav").?;
    const parts = [_][]const u8{ "Song G.wav", "Song T3.wav", "Song R.wav" }; // T1, T2 sum into G
    var worst: f32 = 0;
    var peak: f32 = 0;
    for (0..main[0].len) |i| for (0..2) |c| {
        var sum: f32 = 0;
        for (parts) |n| sum += r.rawOf(n).?[c][i];
        worst = @max(worst, @abs(sum - main[c][i]));
        peak = @max(peak, @abs(main[c][i]));
    };
    const db = dsp.linToDb(worst);
    std.debug.print("\n[render null] |Σ − Main| max {e} ({d:.1} dBFS), Main peak {d:.3}\n", .{ worst, db, peak });
    try testing.expect(peak > 0.05 and db < -90);
    // the same from the 32-bit float files
    var w_main = try io.wav.read(gpa, r.file("Song Main.wav").?);
    defer w_main.deinit(gpa);
    var worst_f: f32 = 0;
    var ws: [3]io.wav.Audio = undefined;
    for (parts, 0..) |n, k| ws[k] = try io.wav.read(gpa, r.file(n).?);
    defer for (&ws) |*w| w.deinit(gpa);
    for (0..w_main.frames()) |i| for (0..2) |c| {
        var sum: f32 = 0;
        for (ws) |w| sum += w.channels[c][i];
        worst_f = @max(worst_f, @abs(sum - w_main.channels[c][i]));
    };
    try testing.expect(dsp.linToDb(worst_f) < -90);
}

test "render dialog: mono, normalise, loop tail fold, 32-bit float header, AIFF and FLAC" {
    var s = try song();
    defer s.deinit();
    // 32-bit float WAV (D112 default): format tag 3, 32 bits, stereo
    var r = try renderDialog(&s.p, &s.store, .{ .start = 0, .end = q(4) });
    defer r.deinit();
    const f = r.files.items[0];
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, f[20..22], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, f[22..24], .little));
    try testing.expectEqual(@as(u16, 32), std.mem.readInt(u16, f[34..36], .little));
    try testing.expectEqual(@as(usize, 44 + 96_000 * 2 * 4), f.len); // 4 beats at 120 = 2 s, stereo, 4 bytes
    // mono + normalise: one channel, peak exactly 0 dBFS
    var m = try renderDialog(&s.p, &s.store, .{ .start = 0, .end = q(4), .settings = .{ .mono = true, .normalize = true } });
    defer m.deinit();
    var w = try io.wav.read(gpa, m.files.items[0]);
    defer w.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), w.channels.len);
    try testing.expectApproxEqAbs(@as(f32, 1), dsp.meter.peak(w.channels[0]), 1e-6);
    // Render as Loop: same length as the range, and the reverb's tail is folded onto the start
    const loop_req: RO.Request = .{ .start = q(2), .end = q(6), .settings = .{ .loop = true, .mode = .selected, .include_fx = false } };
    var lp_req = loop_req;
    lp_req.tracks = &.{s.ret};
    var lp = try renderDialog(&s.p, &s.store, lp_req);
    defer lp.deinit();
    var nl_req = lp_req;
    nl_req.settings.loop = false;
    var nl = try renderDialog(&s.p, &s.store, nl_req);
    defer nl.deinit();
    var a = try io.wav.read(gpa, lp.files.items[0]);
    defer a.deinit(gpa);
    var b = try io.wav.read(gpa, nl.files.items[0]);
    defer b.deinit(gpa);
    try testing.expectEqual(b.frames(), a.frames()); // the range only
    try testing.expectEqual(@as(usize, 2 * 48_000), a.frames());
    // the raw stream ran past the range (the tail), and the loop's start carries it
    try testing.expect(lp.raw.items[0][0].len > a.frames());
    const tail_head = dsp.meter.peak(lp.raw.items[0][0][a.frames()..][0..4800]);
    std.debug.print("\n[loop] tail head peak {d:.4}, rendered {d} frames for a {d}-frame loop\n", .{ tail_head, lp.raw.items[0][0].len, a.frames() });
    try testing.expect(tail_head > 1e-4);
    // AIFF 24 / FLAC 16 come out of the same request
    var ai = try renderDialog(&s.p, &s.store, .{ .start = 0, .end = q(2), .settings = .{ .file_type = .aiff, .depth = .b24 } });
    defer ai.deinit();
    try testing.expectEqualStrings("FORM", ai.files.items[0][0..4]);
    try testing.expectEqualStrings("Song.wav", ai.names.items[0]); // main keeps the chosen name
    var fl = try renderDialog(&s.p, &s.store, .{ .start = 0, .end = q(2), .settings = .{ .file_type = .flac, .depth = .f32, .mode = .all, .include_fx = false } });
    defer fl.deinit();
    try testing.expectEqualStrings("fLaC", fl.files.items[0][0..4]);
    try testing.expect(fl.file("Song Main.flac") != null);
}

test "render dialog: 24-bit dither modes sit at the 24-bit floor; noise-shaped moves the noise up" {
    const n = 48_000;
    const l = try tone(n, 440, 3000, 1);
    defer gpa.free(l);
    for ([_]RO.Dither{ .none, .rectangular, .triangular, .shaped }) |d| {
        const bytes = try exp.encodeFile(gpa, .{ l, l }, 48_000, .{ .depth = .b16, .dither = d }, 3, null);
        defer gpa.free(bytes);
        var w = try io.wav.read(gpa, bytes);
        defer w.deinit(gpa);
        var err: f64 = 0;
        var hf: f64 = 0;
        var prev: f64 = 0;
        for (w.channels[0], l) |a, b| {
            const e = @as(f64, a) - b;
            err += e * e;
            hf += (e - prev) * (e - prev);
            prev = e;
        }
        const rms_db = 10 * std.math.log10(err / n);
        std.debug.print("\n[dither {s}] error {d:.1} dBFS rms, hf/total {d:.2}", .{ @tagName(d), rms_db, hf / err });
        try testing.expect(rms_db < -85 and rms_db > -110);
        if (d == .shaped) try testing.expect(hf / err > 2.5); // white noise ≈ 2
    }
}

test "clip loop: a looped unwarped audio clip renders exactly like the same audio placed as plain clips, at any pass count" {
    // usertest live_selection's loop A/B (the 2026-12-11 failure there was the metronome bug in
    // Renderer.create, see tests.zig "offline render: a fresh renderer …"); kept as coverage
    const n = 96_000; // 2 s at 48 kHz = 4 beats at 120 BPM
    for ([_]u32{ 2, 4, 5, 8 }) |passes| {
        var renders: [2][2][]f32 = undefined;
        for (0..2) |looped| {
            var store = io.MediaStore.init(gpa, testing.io);
            defer store.deinit();
            const ch = try gpa.alloc([]f32, 1);
            ch[0] = try tone(n, 220, 3300, 3);
            _ = try store.put(1, 48_000, ch);
            var p: core.Project = .{ .tempo_bpm = 120, .sample_rate = 48_000 };
            defer p.deinit(gpa);
            _ = try p.addMedia(gpa, "media/m.wav", 48_000, 1, n);
            _ = try P.ensureMain(&p, gpa);
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("T") } })).created;
            if (looped == 1) {
                const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = q(4) } })).created;
                _ = try p.apply(gpa, .{ .set_clip_loop = .{ .clip = c, .on = true, .start = 0, .end = n } });
                _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = 0, .length = q(@floatFromInt(4 * passes)), .offset = 0 } });
            } else for (0..passes) |k| {
                _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = q(@floatFromInt(4 * k)), .length = q(4) } });
            }
            const re = try exp.Render.prepare(gpa, &p, &store, null, .{ .start = 0, .end = q(@floatFromInt(4 * passes)), .workers = 4 });
            defer re.destroy();
            var m = try exp.MemSink.init(gpa, 1);
            defer m.deinit();
            try re.run(m.sink(), null);
            const c = m.get(0, re.frames);
            renders[looped] = .{ try gpa.dupe(f32, c[0]), try gpa.dupe(f32, c[1]) };
        }
        defer for (renders) |r| free2(r);
        if (!sameBits(renders[0], renders[1])) {
            std.debug.print("[loop] {d} passes: looped render differs from plain clips\n", .{passes});
            return error.TestExpectedEqual;
        }
    }
}
