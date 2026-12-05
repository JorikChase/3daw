//! Headless tests for src/ui: layout, hit-testing, input → requests (synthetic events through
//! the same queue as OS input), tree. Every emitted edit is applied to a real core.Project, so
//! a command the model would reject fails the test.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Name = core.Name;
extern fn clock_gettime_nsec_np(clock: c_int) u64;

const Fixture = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,

    fn init(gpa: std.mem.Allocator, n_tracks: usize) !Fixture {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        for (0..n_tracks) |i| {
            var b: [16]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0x4c9bff } })).created;
            // clips at bar 1 (1 bar) and bar 3 (2 bars), media offset 0 / 1 s
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = Name.from("a") } });
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 8 * tpq, .offset = 48_000, .name = Name.from("b") } });
        }
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
    }

    fn deinit(f: *Fixture) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }

    /// One frame; applies all edits to the project (must succeed). Returns a copy of the requests.
    fn frame(f: *Fixture, status: T.Status) ![]T.Request {
        const reqs = f.v.update(&f.p, status);
        const out = try f.gpa.dupe(T.Request, reqs);
        for (out) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
        return out;
    }

    fn ev(f: *Fixture, e: T.Event) !void {
        try f.v.inject(e);
    }

    fn centre(f: *Fixture, target: view.Target) [2]f32 {
        const n = f.v.findNode(target) orelse @panic("node not drawn");
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }

    fn click(f: *Fixture, target: view.Target, mods: T.Mods) !void {
        const c = f.centre(target);
        try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.ev(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
    }
};

test "layout: fixed M1 workspace regions do not overlap" {
    const t = tk.defaults();
    const L = view.Layout.compute(1440, 900, &t);
    try testing.expect(L.top.y + L.top.h <= L.ruler.y);
    try testing.expect(L.ruler.y + L.ruler.h <= L.arr.y);
    try testing.expect(L.arr.y + L.arr.h <= L.panel.y);
    try testing.expectEqual(@as(f32, 900), L.panel.y + L.panel.h);
    try testing.expectEqual(L.headers.x + L.headers.w, L.lanes.x);
    const R = view.transportRects(L);
    for ([_]@import("draw.zig").Rect{ R.play, R.stop, R.record, R.loop, R.position, R.tempo, R.meter }) |r| {
        try testing.expect(r.y >= 0 and r.y + r.h <= L.top.h);
    }
    const P = view.deviceParts(L);
    try testing.expect(P.graph.x + P.graph.w <= P.list.x);
    try testing.expect(P.graph.y >= L.panel.y and P.graph.y + P.graph.h <= L.panel.y + L.panel.h);
}

test "hit-testing: every drawn clip's centre resolves to that clip; buttons to themselves" {
    var f = try Fixture.init(testing.allocator, 30);
    defer f.deinit();
    testing.allocator.free(try f.frame(.{}));
    var clips: usize = 0;
    for (f.v.nodes.items) |n| switch (n.target) {
        .clip => {
            const r = n.rect.intersect(n.clip);
            if (r.w < 20) continue;
            clips += 1;
            try testing.expectEqualDeep(n.target, f.v.hitTest(r.x + r.w / 2, r.y + r.h / 2));
        },
        .mute, .solo, .arm, .play, .stop, .record, .loop_toggle => {
            if (n.rect.intersect(n.clip).h < n.rect.h) continue;
            try testing.expectEqualDeep(n.target, f.v.hitTest(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2));
        },
        else => {},
    };
    try testing.expect(clips >= 20);
    // clip edges are trim handles
    const c = f.v.findNode(.{ .clip = f.p.tracks.items[0].clips.items[1].id }).?;
    try testing.expectEqualDeep(view.Target{ .clip_r = f.p.tracks.items[0].clips.items[1].id }, f.v.hitTest(c.rect.x + c.rect.w - 1, c.rect.y + 20));
    try testing.expectEqualDeep(view.Target{ .clip_l = f.p.tracks.items[0].clips.items[1].id }, f.v.hitTest(c.rect.x + 1, c.rect.y + 20));
}

test "track header buttons emit toggles; transport buttons and keys emit transport requests" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t1 = f.p.tracks.items[1].id;
    try f.click(.{ .mute = t1 }, .{});
    try f.click(.{ .arm = t1 }, .{});
    try f.click(.play, .{});
    try f.click(.record, .{});
    try f.click(.loop_toggle, .{});
    try f.ev(.{ .key = .{ .key = .space } });
    try f.ev(.{ .key = .{ .key = .z, .mods = .{ .cmd = true } } });
    try f.ev(.{ .key = .{ .key = .z, .mods = .{ .cmd = true, .shift = true } } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(f.p.tracks.items[1].mute and f.p.tracks.items[1].arm);
    try testing.expectEqual(@as(usize, 8), r.len);
    try testing.expectEqual(T.Transport.play, r[2].transport);
    try testing.expectEqual(T.Transport.record, r[3].transport);
    try testing.expectEqual(T.Transport.toggle_loop, r[4].transport);
    try testing.expectEqual(T.Transport.toggle_play, r[5].transport);
    try testing.expect(r[6] == .undo and r[7] == .redo);
    // ruler click locates (snapped to the beat)
    const L = f.v.layout();
    try f.ev(.{ .pointer_down = .{ .x = L.lanes.x + 20 * 5 + 3, .y = L.ruler.y + 15 } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    try testing.expectEqual(@as(core.Tick, 5 * tpq), r2[0].transport.locate);
}

test "clip drag: move_clip per change, one coalesce key per drag, snaps, crosses tracks" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id; // starts at quarter 8
    const c = f.centre(.{ .clip = clip });
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c[0] + 41, .y = c[1] } }); // +2.05 quarters → snaps to +2
    try f.ev(.{ .pointer_move = .{ .x = c[0] + 41, .y = c[1] + 48 * 2 } }); // two tracks down
    try f.ev(.{ .pointer_up = .{ .x = c[0] + 41, .y = c[1] + 48 * 2 } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expectEqual(@as(usize, 2), r.len);
    try testing.expectEqual(r[0].edit.coalesce, r[1].edit.coalesce);
    try testing.expect(r[0].edit.coalesce != 0);
    try testing.expectEqual(@as(core.Tick, 10 * tpq), r[0].edit.cmd.move_clip.start);
    const loc = f.p.findClip(clip).?;
    try testing.expectEqual(@as(usize, 2), loc.track);
    try testing.expectEqual(@as(core.Tick, 10 * tpq), f.p.tracks.items[2].clips.items[loc.clip].start);
    try testing.expectEqual(clip, f.v.sel_clip.?);
    // a second drag gets a different key (separate undo step)
    gpa.free(try f.frame(.{}));
    const c2 = f.centre(.{ .clip = clip });
    try f.ev(.{ .pointer_down = .{ .x = c2[0], .y = c2[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c2[0] + 20, .y = c2[1] } });
    try f.ev(.{ .pointer_up = .{ .x = c2[0] + 20, .y = c2[1] } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    try testing.expect(r2[0].edit.coalesce != r[0].edit.coalesce);
}

test "trim: right edge changes length (clamped to media), left edge moves start and offset" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id; // q8..q16, offset 48000 (1 s)
    var n = f.v.findNode(.{ .clip_r = clip }).?;
    try f.ev(.{ .pointer_down = .{ .x = n.rect.x + 3, .y = n.rect.y + 20 } });
    try f.ev(.{ .pointer_up = .{ .x = n.rect.x + 3 - 40, .y = n.rect.y + 20 } }); // −2 quarters
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(core.Tick, 6 * tpq), f.p.tracks.items[0].clips.items[1].length);
    n = f.v.findNode(.{ .clip_l = clip }).?;
    try f.ev(.{ .pointer_down = .{ .x = n.rect.x + 3, .y = n.rect.y + 20 } });
    try f.ev(.{ .pointer_up = .{ .x = n.rect.x + 3 - 100, .y = n.rect.y + 20 } }); // −5 q, but only 1 s = 2 q of media before
    gpa.free(try f.frame(.{}));
    const c = f.p.tracks.items[0].clips.items[1];
    try testing.expectEqual(@as(core.Tick, 6 * tpq), c.start);
    try testing.expectEqual(@as(u64, 0), c.offset);
    try testing.expectEqual(@as(core.Tick, 8 * tpq), c.length); // end unchanged at q14
}

test "view modes: V global, Shift+V clip override, Alt+V track override (D49)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[1].id;
    const clip = f.p.tracks.items[1].clips.items[0].id;
    try f.ev(.{ .key = .{ .key = .v } });
    try f.click(.{ .clip = clip }, .{});
    try f.ev(.{ .key = .{ .key = .v, .mods = .{ .shift = true } } });
    try f.ev(.{ .key = .{ .key = .v, .mods = .{ .shift = true } } });
    gpa.free(try f.frame(.{}));
    try f.click(.{ .track_header = tr }, .{});
    for (0..3) |_| try f.ev(.{ .key = .{ .key = .v, .mods = .{ .alt = true } } });
    gpa.free(try f.frame(.{}));
    // V again repeats from the updated project each frame
    try testing.expectEqual(core.ViewMode.three_band, f.p.view_mode);
    try testing.expectEqual(@as(?core.ViewMode, .rainbow), f.p.tracks.items[1].clips.items[0].view_mode);
    try testing.expectEqual(@as(?core.ViewMode, .three_band), f.p.tracks.items[1].view_mode);
    try testing.expectEqual(core.ViewMode.rainbow, f.p.effectiveViewMode(&f.p.tracks.items[1], &f.p.tracks.items[1].clips.items[0]));
    try testing.expectEqual(core.ViewMode.three_band, f.p.effectiveViewMode(&f.p.tracks.items[1], &f.p.tracks.items[1].clips.items[1]));
    // cycle wraps back to inherit
    try testing.expectEqual(@as(?core.ViewMode, null), view.cycleOverride(.spectrogram));
}

test "gain/pan drags coalesce and stay in range; double-click resets; delete removes the clip" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    const g = f.centre(.{ .gain = t0 });
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    for (1..20) |k| try f.ev(.{ .pointer_move = .{ .x = g[0] + @as(f32, @floatFromInt(k)) * 30, .y = g[1] } });
    try f.ev(.{ .pointer_up = .{ .x = g[0] + 600, .y = g[1] } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    for (r) |q| try testing.expectEqual(r[0].edit.coalesce, q.edit.coalesce);
    try testing.expectEqual(view.gain_max, f.p.tracks.items[0].gain_db);
    const pn = f.centre(.{ .pan = t0 });
    try f.ev(.{ .pointer_down = .{ .x = pn[0], .y = pn[1] } });
    try f.ev(.{ .pointer_up = .{ .x = pn[0] - 500, .y = pn[1] } });
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1], .clicks = 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, -1), f.p.tracks.items[0].pan);
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[0].gain_db);
    const clip = f.p.tracks.items[0].clips.items[0].id;
    try f.click(.{ .clip = clip }, .{});
    try f.ev(.{ .key = .{ .key = .delete } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(?core.project.Project.ClipLoc, null), f.p.findClip(clip));
}

test "device panel: add EQ, enable + drag a band, Q by scroll; response callback is used" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const Resp = struct {
        var calls: usize = 0;
        fn call(_: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, _: f64, freqs: []const f64, out: []f64) void {
            calls += 1;
            for (freqs, out) |fr, *o| o.* = if (bands[3].on and @abs(@log(fr / bands[3].freq_hz)) < 0.3) bands[3].gain_db else 0;
        }
    };
    f.v.response = .{ .call = Resp.call };
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .add_eq = tr }, .{});
    gpa.free(try f.frame(.{}));
    const dev = f.p.tracks.items[0].devices.items[0].id;
    gpa.free(try f.frame(.{}));
    try f.click(.{ .eq_band_toggle = .{ .dev = dev, .band = 3 } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].devices.items[0].eq[3].on);
    gpa.free(try f.frame(.{})); // handle appears in the frame after the edit is applied
    const h = f.centre(.{ .eq_band = .{ .dev = dev, .band = 3 } });
    const g = view.deviceParts(f.v.layout()).graph;
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
    try f.ev(.{ .pointer_move = .{ .x = view.graphX(g, 2000), .y = view.graphY(g, 6) } });
    try f.ev(.{ .pointer_up = .{ .x = view.graphX(g, 2000), .y = view.graphY(g, 6) } });
    gpa.free(try f.frame(.{}));
    var b = f.p.tracks.items[0].devices.items[0].eq[3];
    try testing.expectApproxEqRel(@as(f32, 2000), b.freq_hz, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 6), b.gain_db, 0.11);
    const h2 = f.centre(.{ .eq_band = .{ .dev = dev, .band = 3 } });
    try f.ev(.{ .scroll = .{ .x = h2[0], .y = h2[1], .dx = 0, .dy = -50 } });
    gpa.free(try f.frame(.{}));
    b = f.p.tracks.items[0].devices.items[0].eq[3];
    try testing.expect(b.q > 1.0 and b.q < 1.3);
    try testing.expect(Resp.calls >= 2);
    try testing.expectApproxEqAbs(@as(f64, 6), std.mem.max(f64, f.v.curve_db), 0.2);
}

test "file drop → import request with track, snapped tick and stable paths" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    var path_buf = "/tmp/a.wav".*;
    try f.ev(.{ .file_drop = .{ .x = L.lanes.x + 20 * 4 + 2, .y = L.arr.y + 48 + 10, .paths = &.{&path_buf} } });
    path_buf[5] = 'X'; // caller's buffer may change: the queue holds a copy
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expectEqual(f.p.tracks.items[1].id, r[0].import.track.?);
    try testing.expectEqual(@as(core.Tick, 4 * tpq), r[0].import.at);
    try testing.expectEqualStrings("/tmp/a.wav", r[0].import.paths[0]);
    // below the last track → new track
    try f.ev(.{ .file_drop = .{ .x = L.lanes.x + 10, .y = L.arr.y + 48 * 3 + 20, .paths = &.{"/tmp/b.wav"} } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    try testing.expectEqual(@as(?core.Id, null), r2[0].import.track);
}

test "tree: valid JSON, stable ids, off-screen clips present, states reflect model" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 40);
    defer f.deinit();
    _ = try f.p.apply(gpa, .{ .set_track_solo = .{ .track = f.p.tracks.items[2].id, .on = true } });
    _ = try f.p.apply(gpa, .{ .set_view_mode = .{ .target = .clip, .id = f.p.tracks.items[2].clips.items[0].id, .mode = .spectrogram } });
    const meters = [_]T.Meter{ .{ .peak = .{ 0.5, 0.25 } }, .{} };
    gpa.free(try f.frame(.{ .playing = true, .playhead = 3 * tpq, .meters = &meters, .loop_on = true, .loop_start = 0, .loop_end = 16 * tpq }));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const js = aw.written();
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, js, .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    var ids = std.StringHashMap(std.json.Value).init(gpa);
    defer ids.deinit();
    for (nodes) |n| try ids.put(n.object.get("id").?.string, n);
    try testing.expectEqual(nodes.len, ids.count()); // ids unique
    var b: [96]u8 = undefined;
    const t2 = f.p.tracks.items[2];
    const solo = ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.header.solo", .{t2.id})).?;
    try testing.expect(solo.object.get("states").?.object.get("checked").?.bool);
    const c0 = ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.clip.{d}", .{ t2.id, t2.clips.items[0].id })).?;
    try testing.expectEqualStrings("spectrogram", c0.object.get("states").?.object.get("view_override").?.string);
    const last = f.p.tracks.items[39];
    const off = ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.clip.{d}", .{ last.id, last.clips.items[0].id })).?;
    try testing.expect(!off.object.get("states").?.object.get("visible").?.bool);
    try testing.expect(ids.get("transport.play").?.object.get("states").?.object.get("checked").?.bool);
    try testing.expect(ids.get("arrangement.loop") != null);
    try testing.expectEqualStrings("rainbow", ids.get("app").?.object.get("states").?.object.get("view_mode").?.string);

    // filters: visible only, and one subtree
    var vw: std.Io.Writer.Allocating = .init(gpa);
    defer vw.deinit();
    try f.v.writeTree(&vw.writer, &f.p, .{ .visible_only = true });
    const vp = try std.json.parseFromSlice(std.json.Value, gpa, vw.written(), .{});
    defer vp.deinit();
    const vn = vp.value.object.get("nodes").?.array.items;
    try testing.expect(vn.len < nodes.len / 2);
    for (vn) |n| try testing.expect(n.object.get("states").?.object.get("visible").?.bool);
    var rw: std.Io.Writer.Allocating = .init(gpa);
    defer rw.deinit();
    const root = try std.fmt.bufPrint(&b, "arrangement.track.{d}", .{t2.id});
    try f.v.writeTree(&rw.writer, &f.p, .{ .root = root });
    const rp = try std.json.parseFromSlice(std.json.Value, gpa, rw.written(), .{});
    defer rp.deinit();
    const rn = rp.value.object.get("nodes").?.array.items;
    try testing.expectEqual(@as(usize, 1 + 1 + 3 + 3 + 2), rn.len); // track, header, M/S/R, gain/pan/meter, 2 clips
}

test "200-track frame: headless layout + draw-list cost" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 200);
    defer f.deinit();
    const t0 = clock_gettime_nsec_np(8); // CLOCK_UPTIME_RAW
    for (0..50) |i| {
        f.v.scroll_y = @as(f32, @floatFromInt(i)) * 150;
        f.v.scroll_x = @as(f32, @floatFromInt(i)) * 10;
        gpa.free(try f.frame(.{ .playing = true }));
    }
    const per_frame_ms = @as(f64, @floatFromInt(clock_gettime_nsec_np(8) - t0)) / 1e6 / 50;
    try testing.expect(per_frame_ms < 5); // Debug build; ReleaseFast numbers come from bench-ui
    try testing.expect(f.v.n_instances > 100);
}
