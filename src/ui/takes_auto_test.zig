//! Headless tests (model + hit tests) for take lanes (loop takes, swipe comp over lane clips,
//! Promote, rating, Flatten, + Lane) and automation editing (parameter picker, Edit/Draw tools,
//! rubber-band selection, group move, stretch, copy/paste, delete, segment shapes, follow clips).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const ae = @import("autoedit_ui.zig");
const takes = @import("takes_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const M = core.project;
const bar = 4 * tpq;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    track: core.Id = 0,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/rec.wav", 48_000, 1, 48_000 * 120);
        var f: F = .{ .gpa = gpa, .p = p, .v = undefined };
        f.track = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox"), .color = 0x4c9bff } })).created;
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        f.v.ppq = 20;
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, .{ .playhead = 8 * bar }, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
    }
    fn tr(f: *F) *core.Track {
        return &f.p.tracks.items[f.p.trackIndex(f.track).?];
    }
    fn click(f: *F, target: view.Target, mods: T.Mods) !void {
        const n = f.v.findNode(target) orelse return error.NotDrawn;
        try f.clickAt(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2, mods);
    }
    fn clickAt(f: *F, x: f32, y: f32, mods: T.Mods) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
    }
    fn drag(f: *F, x0: f32, y0: f32, x1: f32, y1: f32, mods: T.Mods) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x0, .y = y0, .mods = mods } });
        try f.frame();
        for (1..9) |s| {
            const k = @as(f32, @floatFromInt(s)) / 8;
            try f.v.inject(.{ .pointer_move = .{ .x = x0 + (x1 - x0) * k, .y = y0 + (y1 - y0) * k, .mods = mods } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = x1, .y = y1, .mods = mods } });
        try f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn tx(f: *F, t: core.Tick) f32 {
        return f.v.tickToX(f.v.layout(), t);
    }
    /// Open the automation of the track with one Volume lane.
    fn lane(f: *F) !core.Id {
        try f.click(.{ .auto_toggle = f.track }, .{});
        const bt = f.v.findNode(.{ .ae_button = @as(u32, 0) << 24 | @as(u32, @truncate(f.track & 0xffffff)) }) orelse return error.NotDrawn;
        try f.clickAt(bt.rect.x + 5, bt.rect.y + 5, .{}); // + Lane: the picker
        try testing.expect(f.v.ae.picker != null);
        var buf: [64]ae.Pick = undefined;
        const list = ae.params(&f.v, &f.p, f.track, &buf);
        const vol = for (list, 0..) |it, k| {
            if (std.mem.eql(u8, it.label[0..it.len], "Volume")) break k;
        } else return error.NoVolume;
        try f.click(.{ .ae_pick = @intCast(vol) }, .{});
        try testing.expectEqual(@as(usize, 1), f.tr().auto_lanes.items.len);
        try f.frame();
        return f.tr().auto_lanes.items[0].id;
    }
    fn body(f: *F, lane_id: core.Id) @import("draw.zig").Rect {
        return @import("automation_ui.zig").laneBodyOf(&f.v, f.v.layout(), &f.p, lane_id).?;
    }
    fn pts(f: *F) []core.AutoPoint {
        return f.tr().auto_points.items;
    }
};

// ------------------------------------------------------------------ takes

test "takes: loop takes show as lanes; swipe over a lane clip comps; rate, Promote, + Lane, Flatten" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    _ = try f.p.apply(f.gpa, .{ .add_loop_takes = .{ .track = f.track, .media = 1, .start = 0, .length = 12 * bar, .loop_start = 0, .loop_end = 4 * bar } });
    try f.frame();
    try f.frame();
    try testing.expectEqual(@as(usize, 2), f.tr().playlists.items.len);
    const pl0 = f.tr().playlists.items[0].id;
    try testing.expect(f.v.findNode(.{ .take_lane = pl0 }) != null);
    // swipe bar 2 of take 1 (over its clip) → the main playlist plays take 1 there
    var lane_clip: ?core.Id = null;
    for (f.tr().clips.items) |c| if (c.lane == pl0) {
        lane_clip = c.id;
    };
    const cn = f.v.findNode(.{ .clip = lane_clip.? }).?;
    const y = cn.rect.y + cn.rect.h / 2;
    try f.drag(f.tx(bar) + 2, y, f.tx(2 * bar) + 2, y, .{});
    var from_take1: usize = 0;
    for (f.tr().clips.items) |c| if (c.lane == M.none and c.start == bar) {
        from_take1 += 1;
    };
    try testing.expectEqual(@as(usize, 1), from_take1);
    try testing.expect(f.tr().playlists.items.len == 2); // the take stays
    // rating cycles 1..5, 0
    try f.click(.{ .take_btn = .{ .playlist = pl0, .btn = .rate } }, .{});
    try testing.expectEqual(@as(u8, 1), f.tr().playlists.items[0].rating);
    // + Lane, Promote (the take becomes the main playlist), Flatten
    try f.click(.{ .take_btn = .{ .playlist = pl0, .btn = .add } }, .{});
    try testing.expectEqual(@as(usize, 3), f.tr().playlists.items.len);
    const before_main = blk: {
        var n: usize = 0;
        for (f.tr().clips.items) |c| n += @intFromBool(c.lane == M.none);
        break :blk n;
    };
    try f.click(.{ .take_btn = .{ .playlist = f.tr().playlists.items[1].id, .btn = .promote } }, .{});
    var after_main: usize = 0;
    for (f.tr().clips.items) |c| after_main += @intFromBool(c.lane == M.none);
    try testing.expect(after_main != before_main or after_main == 1);
    try f.click(.{ .take_btn = .{ .playlist = f.tr().playlists.items[0].id, .btn = .flatten } }, .{});
    try testing.expectEqual(@as(usize, 0), f.tr().playlists.items.len);
    try testing.expect(!f.tr().show_lanes);
    // MCP tree lists the take controls while shown
    try f.click(.{ .takes_toggle = f.track }, .{});
    try f.frame(); // the new lane draws on the next frame
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    try testing.expect(std.mem.indexOf(u8, aw.written(), ".take_lane.") != null);
}

// ------------------------------------------------------------------ automation

test "automation: picker adds a lane; click adds a point; draw tool pencils a range" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    const lid = try f.lane();
    const b = f.body(lid);
    try f.clickAt(f.tx(bar), b.y + b.h * 0.25, .{});
    try testing.expectEqual(@as(usize, 1), f.pts().len);
    try testing.expectApproxEqAbs(@as(f32, 0.75), f.pts()[0].value, 0.05);
    // Draw (B): a stroke across bars 2–4 writes points, replacing what was there
    try f.key(.b, .{});
    try testing.expectEqual(ae.Tool.draw, f.v.ae.tool);
    try f.drag(f.tx(2 * bar), b.y + 5, f.tx(4 * bar), b.y + b.h - 5, .{});
    try testing.expect(f.pts().len > 5);
    var lo: f32 = 1;
    var hi: f32 = 0;
    for (f.pts()) |q| if (q.tick >= 2 * bar) {
        lo = @min(lo, q.value);
        hi = @max(hi, q.value);
    };
    try testing.expect(hi > 0.8 and lo < 0.2); // top to bottom
    try f.key(.b, .{});
    try testing.expectEqual(ae.Tool.edit, f.v.ae.tool);
}

test "automation: rubber band, group move, stretch, copy/paste, shapes, delete" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    const lid = try f.lane();
    const np = [_]M.auto_takes.NewAutoPoint{ .{ .tick = bar, .value = 0.2 }, .{ .tick = 2 * bar, .value = 0.8 }, .{ .tick = 3 * bar, .value = 0.4 } };
    _ = try f.p.apply(f.gpa, .{ .add_auto_points = .{ .lane = lid, .points = &np } });
    try f.frame();
    const b = f.body(lid);
    // a box round the first two points selects them
    try f.drag(f.tx(bar) - 10, b.y + 1, f.tx(2 * bar) + 10, b.y + b.h - 1, .{});
    try testing.expectEqual(@as(u32, 2), f.v.ae.sel.count());
    // drag one selected point: both move one bar right
    const p0 = f.pts()[0].id;
    const h = f.v.findNode(.{ .auto_point = p0 }).?;
    try f.drag(h.rect.x + 5, h.rect.y + 5, h.rect.x + 5 + f.tx(2 * bar) - f.tx(bar), h.rect.y + 5, .{});
    try testing.expectEqual(@as(core.Tick, 2 * bar), f.pts()[0].tick);
    try testing.expectEqual(@as(core.Tick, 3 * bar), f.pts()[1].tick);
    // stretch: the right handle from bar 3 to bar 4 doubles the span from bar 2
    const sh = f.v.findNode(.{ .ae_stretch = .{ .lane = lid, .right = true } }).?;
    try f.drag(sh.rect.x + 4, sh.rect.y + 4, f.tx(4 * bar) + 1, sh.rect.y + 4, .{});
    try testing.expectEqual(@as(core.Tick, 2 * bar), f.pts()[0].tick);
    try testing.expectEqual(@as(core.Tick, 4 * bar), f.pts()[1].tick);
    // shapes: the chip cycles the selection's shape
    try f.click(.{ .ae_shape = lid }, .{});
    try testing.expectEqual(M.auto_takes.AutoShape.s_curve, f.pts()[0].shape);
    try testing.expectEqual(M.auto_takes.AutoShape.s_curve, f.pts()[1].shape);
    try f.key(.s, .{});
    try testing.expectEqual(M.auto_takes.AutoShape.step, f.pts()[1].shape);
    // ⌘C, then ⌘V at the playhead (bar 8) on the selected lane
    f.v.sel_lane = lid;
    try f.key(.c, .{ .cmd = true });
    try f.key(.v, .{ .cmd = true });
    try testing.expectEqual(@as(usize, 5), f.pts().len);
    var at8 = false;
    for (f.pts()) |q| at8 = at8 or q.tick == 8 * bar;
    try testing.expect(at8);
    // Delete removes the selection
    try f.key(.delete, .{});
    try testing.expectEqual(@as(usize, 3), f.pts().len);
    try testing.expectEqual(@as(u32, 0), f.v.ae.sel.count());
}

test "automation follows a moved clip on its track (and not when follow is off)" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const c = (try f.p.apply(f.gpa, .{ .add_clip = .{ .track = f.track, .media = 1, .start = bar, .length = bar, .name = core.Name.from("a") } })).created;
    try f.frame();
    const lid = try f.lane();
    const np = [_]M.auto_takes.NewAutoPoint{ .{ .tick = bar + tpq, .value = 0.9 }, .{ .tick = 4 * bar, .value = 0.1 } };
    _ = try f.p.apply(f.gpa, .{ .add_auto_points = .{ .lane = lid, .points = &np } });
    try f.frame();
    const cn = f.v.findNode(.{ .clip = c }).?;
    const y = cn.rect.y + cn.rect.h - 6;
    try f.drag(cn.rect.x + cn.rect.w / 2, y, cn.rect.x + cn.rect.w / 2 + f.tx(2 * bar) - f.tx(bar), y, .{});
    try testing.expectEqual(@as(core.Tick, 2 * bar), f.tr().clips.items[0].start);
    try testing.expectEqual(@as(core.Tick, 2 * bar + tpq), f.pts()[0].tick); // inside the clip: moved
    try testing.expectEqual(@as(core.Tick, 4 * bar), f.pts()[1].tick); // outside: stays
    // Follow off (the strip toggle): the next move leaves the automation
    try f.click(.{ .ae_button = @as(u32, 2) << 24 | @as(u32, @truncate(f.track & 0xffffff)) }, .{});
    try testing.expect(!f.v.ae.follow);
    const cn2 = f.v.findNode(.{ .clip = c }).?;
    try f.drag(cn2.rect.x + cn2.rect.w / 2, cn2.rect.y + cn2.rect.h - 6, cn2.rect.x + cn2.rect.w / 2 + f.tx(2 * bar) - f.tx(bar), cn2.rect.y + cn2.rect.h - 6, .{});
    try testing.expectEqual(@as(core.Tick, 2 * bar + tpq), f.pts()[0].tick);
}
