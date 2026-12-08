//! Tests for `aaf.zig`: export → structure check → import round trips on generated projects,
//! crossfade import, the validator's rules, damaged files, file URLs.
const std = @import("std");
const core = @import("core");
const aaf = @import("aaf.zig");
const store = @import("aaf_store.zig");
const wav = @import("wav.zig");
const Io = std.Io;
const P = core.project;
const time = core.time;
const Name = core.Name;
const Obj = store.Obj;
const Graph = store.Graph;
const ids = aaf.ids;
const pid = aaf.pid;
const testing = std.testing;

/// Two WAVs (24-bit, so samples round-trip exactly) in `dir/media`, and a project using them.
fn testProject(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !core.Project {
    var p: core.Project = .{ .name = Name.from("Exchange Test") };
    errdefer p.deinit(gpa);
    _ = try p.apply(gpa, .{ .set_tempo = .{ .bpm = 120 } });
    try dir.createDirPath(io, "media");
    var tone: [2][]f32 = undefined;
    for (&tone, 0..) |*c, k| {
        c.* = try gpa.alloc(f32, 96_000);
        for (c.*, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(i)) * (0.01 + 0.007 * @as(f64, @floatFromInt(k)))));
    }
    defer for (tone) |c| gpa.free(c);
    try wav.writeFile(gpa, io, dir, "media/0001-kick.wav", &.{tone[0]}, 48000, .pcm24);
    try wav.writeFile(gpa, io, dir, "media/0002-vox st.wav", &.{ tone[0], tone[1] }, 48000, .pcm24);
    _ = try p.addMedia(gpa, "media/0001-kick.wav", 48000, 1, 96_000);
    _ = try p.addMedia(gpa, "media/0002-vox st.wav", 48000, 2, 96_000);

    const q = time.quarters;
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Kick") } })).created;
    _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = t1, .db = -6 } });
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = t1, .pan = -0.5 } });
    const k1 = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = q(2), .offset = 0, .name = Name.from("kick a") } })).created;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = k1, .fade_in = q(0.25), .fade_out = q(0.5), .shape = .s_curve } });
    // butted against k1 with its own fade-in: one Filler between the two transitions
    const k2 = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = q(2), .length = q(1), .offset = 12_000, .name = Name.from("kick b") } })).created;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = k2, .fade_in = q(0.25), .fade_out = 0, .shape = .equal_power } });
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = k2, .db = -3 } });
    // a clip on an alternate playlist (not exported, reported)
    const pl = (try p.apply(gpa, .{ .add_playlist = .{ .track = t1 } })).created;
    const alt = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = q(8), .length = q(1) } })).created;
    _ = try p.apply(gpa, .{ .set_clip_lane = .{ .clip = alt, .lane = pl } });

    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox") } })).created;
    const v1 = (try p.apply(gpa, .{ .add_clip = .{ .track = t2, .media = 2, .start = q(4), .length = q(3), .offset = 24_000, .name = Name.from("vox") } })).created;
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = v1, .db = 2 } });
    _ = try p.apply(gpa, .{ .add_gain_point = .{ .clip = v1, .frame = 48_000, .db = -6 } });
    _ = try p.apply(gpa, .{ .add_gain_point = .{ .clip = v1, .frame = 72_000, .db = 0 } });
    // a group (not exported) and an empty audio track
    const grp = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Bus") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = grp, .role = .group } });
    _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Empty") } });
    _ = try P.ensureMain(&p, gpa);
    return p;
}

fn mainClips(a: std.mem.Allocator, t: *const P.Track) ![]P.Clip {
    var out: std.ArrayList(P.Clip) = .empty;
    for (t.clips.items) |c| if (c.lane == P.none) try out.append(a, c);
    std.mem.sort(P.Clip, out.items, {}, struct {
        fn lt(_: void, l: P.Clip, r: P.Clip) bool {
            return l.start < r.start;
        }
    }.lt);
    return out.items;
}

fn findTrack(p: *const core.Project, name: []const u8) ?*const P.Track {
    for (p.tracks.items) |*t| if (std.mem.eql(u8, t.name.slice(), name)) return t;
    return null;
}

/// Static gain + envelope (linear in dB between points, flat outside), at a source frame.
fn effectiveGainDb(t: *const P.Track, c: *const P.Clip, frame: i64) f64 {
    const key = P.contentKey(c.link, c.id);
    var pts: [64]P.GainPoint = undefined;
    var n: usize = 0;
    for (t.gain_points.items) |g| if (g.clip == key and n < pts.len) {
        pts[n] = g;
        n += 1;
    };
    if (n == 0) return c.gain_db;
    std.mem.sort(P.GainPoint, pts[0..n], {}, struct {
        fn lt(_: void, l: P.GainPoint, r: P.GainPoint) bool {
            return l.frame < r.frame;
        }
    }.lt);
    const ps = pts[0..n];
    var db: f64 = ps[0].db;
    if (frame >= ps[n - 1].frame) {
        db = ps[n - 1].db;
    } else if (frame > ps[0].frame) {
        for (ps[1..], 0..) |q, i| if (frame <= q.frame) {
            const p0 = ps[i];
            const u = @as(f64, @floatFromInt(frame - p0.frame)) / @as(f64, @floatFromInt(q.frame - p0.frame));
            db = p0.db + (q.db - p0.db) * u;
            break;
        };
    }
    return c.gain_db + db;
}

const Null = struct {
    fn audio(_: ?*anyopaque, _: std.mem.Allocator, _: *const P.Media) ?wav.Audio {
        return null;
    }
    fn path(_: ?*anyopaque, _: std.mem.Allocator, m: *const P.Media) []const u8 {
        return m.path.slice();
    }
};

test "aaf: export → validate → import round trip (embedded and linked media)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "src.3daw");
    var src_dir = try tmp.dir.openDir(io, "src.3daw", .{});
    defer src_dir.close(io);
    var p = try testProject(gpa, io, src_dir);
    defer p.deinit(gpa);
    const src_path = try std.fs.path.join(gpa, &.{ root, "src.3daw" });
    defer gpa.free(src_path);

    const markers = [_]aaf.Marker{ .{ .name = "Verse", .sample = 96_000 }, .{ .name = "Chorus", .comment = "big", .sample = 192_000 } };
    for ([_]aaf.MediaMode{ .embed, .link }) |mode| {
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const aaf_path = try std.fmt.allocPrint(a, "{s}/out-{t}/Song.aaf", .{ root, mode });
        var rep = try aaf.exportAaf(gpa, io, &p, src_path, aaf_path, .{ .media = mode, .markers = &markers });
        defer rep.deinit();
        try testing.expectEqual(@as(usize, 3), rep.counts.tracks); // Kick, Vox, Empty
        try testing.expectEqual(@as(usize, 3), rep.counts.clips);
        try testing.expectEqual(@as(usize, 2), rep.counts.media);
        try testing.expectEqual(@as(usize, 0), rep.counts.missing_media);
        var saw_alt = false;
        var saw_group = false;
        for (rep.lines.items) |l| {
            if (std.mem.indexOf(u8, l, "alternate playlists") != null) saw_alt = true;
            if (std.mem.indexOf(u8, l, "group track") != null) saw_group = true;
        }
        try testing.expect(saw_alt and saw_group);

        // structure: our own reader + the spec rules
        const bytes = try Io.Dir.cwd().readFileAlloc(io, aaf_path, a, .limited(64 << 20));
        try testing.expectEqualSlices(u8, &ids.signature_4k, bytes[8..24]);
        const ins = try aaf.inspect(gpa, a, bytes);
        if (ins.problems.len > 0) {
            for (ins.problems) |pr| std.debug.print("problem: {s}\n", .{pr});
            return error.InvalidAaf;
        }
        for ([_][]const u8{ "CompositionMob", "MasterMob", "SourceMob", "Transition", "OperationGroup", "VaryingValue", "DescriptiveMarker", "EventMobSlot" }) |cls|
            try testing.expect(std.mem.indexOf(u8, ins.dump, cls) != null);
        if (mode == .embed) {
            try testing.expect(std.mem.indexOf(u8, ins.dump, "PCMDescriptor") != null);
            try testing.expect(std.mem.indexOf(u8, ins.dump, "EssenceData") != null);
        } else {
            try testing.expect(std.mem.indexOf(u8, ins.dump, "file://") != null);
            try testing.expect(std.mem.indexOf(u8, ins.dump, "vox%20st.wav") != null);
        }

        // import into a fresh project folder
        const dst = try std.fmt.allocPrint(a, "{s}/in-{t}.3daw", .{ root, mode });
        var r = try aaf.importAaf(gpa, io, aaf_path, dst, .{});
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.report.missing.items.len);
        try testing.expectEqual(@as(f64, 48000), r.project.sample_rate);
        try testing.expectEqual(@as(f64, 120), r.project.tempo_bpm);
        try testing.expectEqualStrings("Exchange Test", r.report.sequence_name);
        try testing.expectEqual(@as(usize, 2), r.report.markers.items.len);
        try testing.expectEqualStrings("Chorus", r.report.markers.items[1].name);
        try testing.expectEqualStrings("big", r.report.markers.items[1].comment);
        try testing.expectEqual(@as(i64, 192_000), r.report.markers.items[1].sample);

        const kick = findTrack(&r.project, "Kick").?;
        try testing.expectApproxEqAbs(@as(f32, -6), kick.gain_db, 1e-3);
        try testing.expectApproxEqAbs(@as(f32, -0.5), kick.pan, 1e-4);
        const want_k = try mainClips(a, findTrack(&p, "Kick").?);
        const got_k = try mainClips(a, kick);
        try testing.expectEqual(want_k.len, got_k.len);
        for (want_k, got_k) |w, g| {
            try testing.expectEqual(w.start, g.start);
            try testing.expectEqual(w.length, g.length);
            try testing.expectEqual(w.offset, g.offset);
            try testing.expectEqual(w.fade_in, g.fade_in);
            try testing.expectEqual(w.fade_out, g.fade_out);
            if (w.fade_in > 0 or w.fade_out > 0) try testing.expectEqual(w.fade_shape, g.fade_shape);
            try testing.expectApproxEqAbs(w.gain_db, g.gain_db, 1e-3);
            try testing.expectEqualStrings(w.name.slice(), g.name.slice());
        }
        const vox = findTrack(&r.project, "Vox").?;
        const want_v = (try mainClips(a, findTrack(&p, "Vox").?))[0];
        const got_v = (try mainClips(a, vox))[0];
        try testing.expectEqual(want_v.start, got_v.start);
        try testing.expectEqual(want_v.offset, got_v.offset);
        // the envelope may come back decomposed differently; the gain it gives must match
        var f: i64 = 24_000;
        while (f < 24_000 + 72_000) : (f += 6_000) {
            try testing.expectApproxEqAbs(effectiveGainDb(findTrack(&p, "Vox").?, &want_v, f), effectiveGainDb(vox, &got_v, f), 0.01);
        }
        try testing.expect(findTrack(&r.project, "Empty") != null);
        try testing.expect(findTrack(&r.project, "Bus") == null);
        // media: the same samples, channel counts kept
        try testing.expectEqual(@as(usize, 2), r.project.media.items.len);
        for (r.project.media.items) |m| {
            const orig_name = if (m.channels == 2) "media/0002-vox st.wav" else "media/0001-kick.wav";
            var want_a = try wav.readFile(gpa, io, src_dir, orig_name);
            defer want_a.deinit(gpa);
            const got_path = try std.fs.path.join(a, &.{ dst, m.path.slice() });
            var got_a = try wav.readFile(gpa, io, Io.Dir.cwd(), got_path);
            defer got_a.deinit(gpa);
            try testing.expectEqual(want_a.channels.len, got_a.channels.len);
            for (want_a.channels, got_a.channels) |wc, gc| try testing.expectEqualSlices(f32, wc, gc);
        }
    }
}

test "aaf: 512-byte sector files, and the validator's rules" {
    const gpa = testing.allocator;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } });
    var r = try aaf.render(gpa, &p, .{ .audio = Null.audio, .path = Null.path }, .{ .version = 3 });
    defer r.deinit(gpa);
    try testing.expectEqualSlices(u8, &ids.signature_512, r.bytes[8..24]);
    const ins = try aaf.inspect(gpa, a, r.bytes);
    try testing.expectEqual(@as(usize, 0), ins.problems.len);

    // broken graphs are caught
    var g = try Graph.init(gpa, ids.root);
    defer g.deinit();
    const h = try g.new(ids.header);
    try g.set(g.root, pid.header, .{ .strong = h });
    const seq = try g.new(ids.sequence);
    try g.set(seq, pid.data_definition, .{ .weak = aaf.weakDef(0x2605, &ids.dd_sound) }); // no Dictionary → dangling
    try g.setInt(seq, pid.length, i64, 10);
    const fill = try g.new(ids.filler);
    try g.set(fill, pid.data_definition, .{ .weak = aaf.weakDef(0x2605, &ids.dd_sound) });
    try g.setInt(fill, pid.length, i64, 7);
    const tr = try g.new(ids.transition);
    try g.set(tr, pid.data_definition, .{ .weak = aaf.weakDef(0x2605, &ids.dd_sound) });
    try g.setInt(tr, pid.length, i64, 3);
    try g.set(seq, pid.components, .{ .vector = try g.alloc().dupe(*Obj, &.{ tr, fill }) });
    try g.set(h, pid.content, .{ .strong = seq });
    const probs = try aaf.validate(a, g.root);
    var saw = [_]bool{ false, false, false, false, false };
    for (probs) |s| {
        if (std.mem.indexOf(u8, s, "does not resolve") != null) saw[0] = true;
        if (std.mem.indexOf(u8, s, "first or last") != null) saw[1] = true;
        if (std.mem.indexOf(u8, s, "sum of its components") != null) saw[2] = true;
        if (std.mem.indexOf(u8, s, "MetaDictionary") != null) saw[3] = true;
        if (std.mem.indexOf(u8, s, "required property") != null) saw[4] = true;
    }
    for (saw) |s| try testing.expect(s);
}

test "aaf: a crossfade between two clips imports as a cut with a fade on each side" {
    const gpa = testing.allocator;
    var p: core.Project = .{ .name = Name.from("X") };
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48000, 1, 480_000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = time.quarters(2), .offset = 0 } });
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = time.quarters(2), .length = time.quarters(2), .offset = 100_000 } });
    var r = try aaf.render(gpa, &p, .{ .audio = Null.audio, .path = Null.path }, .{ .media = .link });
    defer r.deinit(gpa);
    var rd = try store.read(gpa, r.bytes, .{});
    defer rd.graph.deinit();
    // splice a 4800-sample crossfade (cut point 2400) between the two clips: the second clip
    // grows 4800 at its head so it overlaps the first under the transition
    const content = rd.graph.root.strong(pid.header).?.strong(pid.content).?;
    var seq: *Obj = undefined;
    for (content.items(pid.mobs)) |mob| if (mob.isA(ids.composition_mob)) {
        seq = mob.items(pid.slots)[0].strong(pid.segment).?;
    };
    const cs = seq.items(pid.components);
    try testing.expectEqual(@as(usize, 2), cs.len);
    var x: aaf.Ex = .{ .gpa = gpa, .g = &rd.graph, .p = &p, .opts = .{}, .src = undefined, .report = &r.report, .rate = 48000, .seed = "t" };
    const tr = try x.fadeTransition(4800, .linear, true);
    try rd.graph.setInt(tr, pid.cut_point, i64, 2400);
    try rd.graph.setInt(cs[1], pid.length, i64, 48_000 + 4800);
    const st = aaf.readI64(cs[1].data(pid.start_time)).?;
    try rd.graph.setInt(cs[1], pid.start_time, i64, st - 4800);
    try rd.graph.set(seq, pid.components, .{ .vector = try rd.graph.alloc().dupe(*Obj, &.{ cs[0], tr, cs[1] }) });
    // the sequence length stays 96000 (48000 + 52800 - 4800)
    const dict = rd.graph.root.strong(pid.header).?.strong(pid.dictionary).?;
    x.used_defs = .{ .dissolve = true, .linear = true };
    const nd = try x.dictionary();
    for (nd.props.items) |pr| try rd.graph.set(dict, pr.pid, pr.value);
    const bytes = try store.write(gpa, &rd.graph, .{ .root_clsid = ids.root, .header_clsid = ids.signature_4k, .names = aaf.pidName });
    defer gpa.free(bytes);
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const ins = try aaf.inspect(gpa, ar.allocator(), bytes);
    for (ins.problems) |s| std.debug.print("problem: {s}\n", .{s});
    try testing.expectEqual(@as(usize, 0), ins.problems.len);

    var im = try aaf.importAafBytes(gpa, testing.io, bytes, "/nonexistent/X.aaf", "/nonexistent/X.3daw", .{ .write_media = false });
    defer im.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), im.report.counts.crossfades);
    const tk = findTrack(&im.project, "A").?;
    try testing.expectEqual(@as(usize, 2), tk.clips.items.len);
    const c0 = tk.clips.items[0];
    const c1 = tk.clips.items[1];
    // AAF: clip0 [0, 48000), transition [43200, 48000), clip1 [43200, 96000); cut at 45600
    const at = struct {
        fn f(s: f64) core.Tick {
            return time.sampleToTick(s, 120, 48000);
        }
    }.f;
    try testing.expectEqual(at(45_600), c0.length);
    try testing.expectEqual(at(45_600), c1.start);
    try testing.expectEqual(at(96_000) - at(45_600), c1.length);
    try testing.expectEqual(@as(u64, 100_000 - 4800 + 2400), c1.offset);
    try testing.expectEqual(at(2400), c0.fade_out);
    try testing.expectEqual(at(2400), c1.fade_in);
    try testing.expectEqual(@as(usize, 1), im.report.missing.items.len); // the linked file is absent
}

test "aaf: damaged files never crash the importer" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48000, 1, 48_000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = time.quarters(1) } })).created;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = c, .fade_in = time.quarters(0.25), .fade_out = time.quarters(0.25) } });
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = c, .db = -2 } });
    const Gen = struct {
        fn audio(_: ?*anyopaque, g: std.mem.Allocator, _: *const P.Media) ?wav.Audio {
            const ch = g.alloc([]f32, 1) catch return null;
            ch[0] = g.alloc(f32, 48_000) catch {
                g.free(ch);
                return null;
            };
            @memset(ch[0], 0.25);
            return .{ .sample_rate = 48000, .channels = ch };
        }
    };
    var r = try aaf.render(gpa, &p, .{ .audio = Gen.audio, .path = Null.path }, .{ .version = 3 });
    defer r.deinit(gpa);
    try testing.expectError(error.NotAaf, aaf.importAafBytes(gpa, testing.io, "not an aaf", "x.aaf", "x.3daw", .{ .write_media = false }));
    var seed: u32 = 7;
    for (0..200) |_| {
        const bad = try gpa.dupe(u8, r.bytes);
        defer gpa.free(bad);
        for (0..1 + seed % 12) |_| {
            seed = seed *% 1103515245 +% 12345;
            bad[512 + (seed >> 8) % (bad.len - 512)] ^= @truncate(seed >> 16 | 1);
        }
        if (aaf.importAafBytes(gpa, testing.io, bad, "/nonexistent/x.aaf", "/nonexistent/x.3daw", .{ .write_media = false })) |res| {
            var rr = res;
            rr.deinit(gpa);
        } else |_| {}
    }
}

test "aaf: file URLs" {
    const a = testing.allocator;
    const u = try aaf.fileUrl(a, "/Users/me/My Song/vox é.wav");
    defer a.free(u);
    try testing.expectEqualStrings("file:///Users/me/My%20Song/vox%20%C3%A9.wav", u);
    const back = try aaf.urlPath(a, u);
    defer a.free(back);
    try testing.expectEqualStrings("/Users/me/My Song/vox é.wav", back);
    const win = try aaf.urlPath(a, "file:///C:/Audio%20Files/a.wav");
    defer a.free(win);
    try testing.expectEqualStrings("C:/Audio Files/a.wav", win);
    const host = try aaf.urlPath(a, "file://localhost/Volumes/x.wav");
    defer a.free(host);
    try testing.expectEqualStrings("/Volumes/x.wav", host);
}
