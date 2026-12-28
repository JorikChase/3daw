//! D192 headless tests: tool rows under a track (ribbons, the open row, blocks, points, typing,
//! keys, over the audio), through the view's own events.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const rows = @import("rows_ui.zig");
const testing = std.testing;
const P = core.project;
const tpq = core.time.ticks_per_quarter;
const bar = 4 * tpq;

const F = struct {
    gpa: std.mem.Allocator = testing.allocator,
    p: core.Project,
    h: P.History = .{},
    v: view.View,
    track: core.Id = 0,
    playhead: core.Tick = 0,

    fn init() !F {
        const gpa = testing.allocator;
        var f: F = .{ .p = .{}, .v = undefined };
        _ = try f.p.addMedia(gpa, "media/a.wav", 48_000, 1, 48_000 * 60);
        f.track = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A"), .color = 0x4c9bff } })).created;
        f.v = try view.View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        f.v.ppq = 40;
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, .{ .playhead = f.playhead }, .{});
        for (reqs) |r| if (r == .edit) {
            _ = try f.h.do(f.gpa, &f.p, r.edit.cmd, r.edit.coalesce);
        };
    }
    fn tr(f: *F) *core.Track {
        return &f.p.tracks.items[0];
    }
    fn hit(f: *F, h: rows.Hit) !@import("draw.zig").Rect {
        return (f.v.findNode(.{ .row = h }) orelse return error.NotDrawn).rect;
    }
    fn down(f: *F, x: f32, y: f32, mods: T.Mods, clicks: u8) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .mods = mods, .clicks = clicks } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y, .mods = mods } });
        try f.frame();
        try f.frame();
    }
    fn click(f: *F, h: rows.Hit, mods: T.Mods, clicks: u8) !void {
        const r = try f.hit(h);
        try f.down(r.x + r.w / 2, r.y + r.h / 2, mods, clicks);
    }
    fn drag(f: *F, x0: f32, y0: f32, x1: f32, y1: f32, mods: T.Mods) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x0, .y = y0, .mods = mods } });
        try f.frame();
        for (1..5) |s| {
            const k = @as(f32, @floatFromInt(s)) / 4;
            try f.v.inject(.{ .pointer_move = .{ .x = x0 + (x1 - x0) * k, .y = y0 + (y1 - y0) * k, .mods = mods } });
            try f.frame();
        }
        try f.v.inject(.{ .pointer_up = .{ .x = x1, .y = y1, .mods = mods } });
        try f.frame();
        try f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
        try f.frame();
    }
    fn tx(f: *F, t: core.Tick) f32 {
        return f.v.tickToX(f.v.layout(), t);
    }
    fn block(f: *F, i: usize) core.Block {
        return f.tr().blocks.items[i];
    }
    /// A track lane with a block at bars 2–4 (loop 1 bar), its row open.
    fn placed(f: *F, target: P.ShapeTarget) !struct { lane: core.Id, block: core.Id } {
        const lane = (try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = f.track, .target = target } })).created;
        const b = (try f.p.apply(f.gpa, .{ .add_block = .{ .lane = lane, .start = bar, .length = 2 * bar, .loop = bar } })).created;
        try f.frame();
        try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
        try testing.expectEqual(lane, f.v.rows.open);
        return .{ .lane = lane, .block = b };
    }
};

test "D192 rows: one ribbon per tool, hosted modules and clip tools included; one open at a time" {
    var f = try F.init();
    defer f.deinit();
    const gpa = f.gpa;
    const dev = (try f.p.apply(gpa, .{ .add_device = .{ .track = f.track, .kind = .shaper } })).created;
    const mod = (try f.p.apply(gpa, .{ .add_shaper_module = .{ .device = dev, .target = .pitch } })).created;
    const lane = (try f.p.apply(gpa, .{ .add_shaper_lane = .{ .track = f.track, .target = .pan } })).created;
    var cl: [3]core.Id = undefined;
    for (0..3) |i| { // the same tool on three clips is one row
        const c = (try f.p.apply(gpa, .{ .add_clip = .{ .track = f.track, .media = 1, .start = @as(core.Tick, @intCast(i)) * 2 * bar, .length = bar } })).created;
        cl[i] = (try f.p.apply(gpa, .{ .add_shaper_lane = .{ .track = f.track, .clip = c, .target = .time } })).created;
    }
    _ = try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("B") } });
    try f.frame();
    var buf: [rows.max_rows]rows.Row = undefined;
    const rs = rows.rowsOf(f.tr(), &buf);
    try testing.expectEqual(@as(usize, 4), rs.len);
    try testing.expectEqual(P.ShapeTarget.time, rs[0].kind);
    try testing.expectEqual(lane, rs[1].lane);
    try testing.expectEqual(dev, rs[2].lane);
    try testing.expectEqual(mod, rs[3].lane);
    const L = f.v.layout();
    const plain = f.v.trackH(f.track);
    try testing.expectApproxEqAbs(plain + 4 * rows.ribbon_h, f.v.rowTop(L, 1), 0.01);
    try f.click(.{ .part = .name, .lane = mod }, .{}, 1);
    try testing.expectApproxEqAbs(plain + 3 * rows.ribbon_h + rows.open_h, f.v.rowTop(L, 1), 0.01);
    try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
    try testing.expectEqual(lane, f.v.rows.open);
    try testing.expectApproxEqAbs(plain + 3 * rows.ribbon_h + rows.open_h, f.v.rowTop(L, 1), 0.01);
    // arrows walk the rows; Esc closes; the first row's v folds them into one line
    try f.key(.down, .{});
    try testing.expectEqual(dev, f.v.rows.open);
    try f.key(.escape, .{});
    try testing.expectEqual(P.none, f.v.rows.open);
    try f.click(.{ .part = .fold, .lane = f.track }, .{}, 1);
    try testing.expectApproxEqAbs(plain + rows.stack_h, f.v.rowTop(L, 1), 0.01);
    try f.click(.{ .part = .fold, .lane = f.track }, .{}, 1);
    try testing.expectApproxEqAbs(plain + 4 * rows.ribbon_h, f.v.rowTop(L, 1), 0.01);
    // ⇧O hides every row; the tree lists what is drawn
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"role\":\"tool_row\"") != null);
    try f.key(.o, .{ .shift = true });
    try testing.expectApproxEqAbs(plain, f.v.rowTop(L, 1), 0.01);
}

test "D192 rows: draw a block, move, copy, trim, stretch, split, duplicate, delete; one undo step each" {
    var f = try F.init();
    defer f.deinit();
    const lane = (try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = f.track } })).created;
    try f.frame();
    try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
    // draw over bars 2–3 along the strip
    const strip = try f.hit(.{ .part = .strip, .lane = lane });
    const y = strip.y + 6;
    try f.drag(f.tx(bar) + 4, y, f.tx(3 * bar) - 4, y, .{});
    try testing.expectEqual(@as(usize, 1), f.tr().blocks.items.len);
    try testing.expectEqual(bar, f.block(0).start);
    try testing.expectEqual(2 * bar, f.block(0).length);
    const a = f.block(0).id;
    try testing.expectEqual(a, f.v.rows.sel);
    // move two bars on: one undo step
    try f.drag(f.tx(2 * bar), y, f.tx(4 * bar) + 2, y, .{});
    try testing.expectEqual(3 * bar, f.block(0).start);
    try testing.expect(try f.h.undo(f.gpa, &f.p));
    try testing.expectEqual(bar, f.block(0).start);
    try testing.expect(try f.h.redo(f.gpa, &f.p));
    try f.frame();
    // ⌥-drag copies back to bar 1; ⌘ goes off the grid
    try f.drag(f.tx(4 * bar), y, f.tx(bar) + 1, y, .{ .alt = true });
    try testing.expectEqual(@as(usize, 2), f.tr().blocks.items.len);
    try testing.expectEqual(@as(core.Tick, 0), f.block(1).start);
    try testing.expectEqual(f.block(1).id, f.v.rows.sel);
    try f.drag(f.tx(bar), y, f.tx(bar) + 7, y, .{ .cmd = true });
    try testing.expectEqual(core.time.quarters(7.0 / 40.0), f.block(1).start);
    try testing.expect(try f.h.undo(f.gpa, &f.p));
    try f.frame();
    // the right edge under the strip makes it longer: the loop stays; in the strip it stretches
    const b = f.block(1).id;
    const loop0 = f.block(1).loop;
    const tr0 = try f.hit(.{ .part = .trim_r, .lane = lane, .block = b });
    try f.drag(tr0.x + 3, tr0.y + 40, f.tx(3 * bar) - 1, tr0.y + 40, .{});
    try testing.expectEqual(3 * bar, f.block(1).length);
    try testing.expectEqual(loop0, f.block(1).loop);
    const st = try f.hit(.{ .part = .stretch_r, .lane = lane, .block = b });
    try f.drag(st.x + 3, st.y + 5, f.tx(bar) + @divTrunc(0, 1), st.y + 5, .{});
    try testing.expectEqual(bar, f.block(1).length);
    try testing.expectEqual(@divExact(loop0, 3), f.block(1).loop);
    // ⌘E splits at the playhead, ⌘D copies after itself, 0 switches off, ⌫ removes
    f.playhead = tpq;
    try f.key(.e, .{ .cmd = true });
    try testing.expectEqual(@as(usize, 3), f.tr().blocks.items.len);
    try testing.expectEqual(tpq, core.blocks.get(&f.p, f.v.rows.sel).?.start);
    try f.key(.d, .{ .cmd = true });
    try testing.expectEqual(bar, core.blocks.get(&f.p, f.v.rows.sel).?.start);
    try f.key(.digit0, .{});
    try testing.expect(!core.blocks.get(&f.p, f.v.rows.sel).?.on);
    const n = f.tr().blocks.items.len;
    try f.key(.backspace, .{});
    try testing.expectEqual(n - 1, f.tr().blocks.items.len);
    // ⇧⌘L adds a tool and opens its row
    f.v.sel_track = f.track;
    try f.key(.l, .{ .cmd = true, .shift = true });
    try testing.expectEqual(f.tr().lanes.items[1].id, f.v.rows.open);
    try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
    // the whole song again
    try f.click(.{ .part = .whole, .lane = lane }, .{}, 1);
    try testing.expectEqual(@as(usize, 0), f.tr().blocks.items.len);
}

test "D192 rows: a block dragged over another cuts it only where it is dropped" {
    var f = try F.init();
    defer f.deinit();
    const s = try f.placed(.volume);
    const far = (try f.p.apply(f.gpa, .{ .add_block = .{ .lane = s.lane, .start = 5 * bar, .length = bar } })).created;
    try f.frame();
    const r = try f.hit(.{ .part = .block, .lane = s.lane, .block = s.block });
    try f.drag(r.x + 20, r.y + 5, r.x + 20 + 40 * 4 * 6, r.y + 5, .{});
    try testing.expectEqual(7 * bar, core.blocks.get(&f.p, s.block).?.start);
    try testing.expectEqual(bar, core.blocks.get(&f.p, far).?.length);
}

test "D192 rows: points add on the grid, drag fine with Shift, bend with Alt, delete, type a value" {
    var f = try F.init();
    defer f.deinit();
    const s = try f.placed(.time);
    const body = try f.hit(.{ .part = .block_body, .lane = s.lane, .block = s.block });
    const Hh = struct {
        fn pt(b: core.Block, i: usize) P.ShapePoint {
            return b.shape.points[i];
        }
    };
    // in the second pass, a little off beat 3: lands on the grid
    const px = f.tx(2 * bar + 2 * tpq);
    try f.drag(px + 3, body.y + 40, px + 3, body.y + 50, .{});
    try testing.expectEqual(@as(u8, 3), f.block(0).shape.n);
    try testing.expectApproxEqAbs(@as(f32, 0.5), Hh.pt(f.block(0), 1).x, 1e-4);
    try testing.expectEqual(@as(?u8, 1), f.v.rows.pt);
    // type: "1.5" beats back at position 0.5 of a 4-beat pass
    try f.key(.enter, .{});
    try testing.expect(f.v.rows.typing);
    try f.v.inject(.{ .text = .{ .text = "1.5" } });
    try f.key(.enter, .{});
    try testing.expectApproxEqAbs(@as(f32, 0.125), Hh.pt(f.block(0), 1).y, 1e-5);
    var aw: std.Io.Writer.Allocating = .init(f.gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    try testing.expect(std.mem.indexOf(u8, aw.written(), "1.50 beats back") != null);
    // Shift: a tenth of the travel, off the grid
    const hr = try f.hit(.{ .part = .point, .idx = 1, .lane = s.lane, .block = s.block });
    const y0 = Hh.pt(f.block(0), 1).y;
    try f.drag(hr.x + 6, hr.y + 6, hr.x + 6 + 40, hr.y + 6 - 20, .{ .shift = true });
    try testing.expectApproxEqAbs(@as(f32, 0.5 + 0.1 * 0.25), Hh.pt(f.block(0), 1).x, 1e-3);
    try testing.expect(Hh.pt(f.block(0), 1).y - y0 > 0.005 and Hh.pt(f.block(0), 1).y - y0 < 0.05);
    // ⌥-drag up on the falling first segment bulges it up; keys nudge; ⌫ deletes, the ends stay
    try f.drag(f.tx(bar + tpq), body.y + 30, f.tx(bar + tpq), body.y, .{ .alt = true });
    try testing.expect(Hh.pt(f.block(0), 1).bend > 0.3);
    try f.key(.up, .{});
    try f.key(.tab, .{});
    try testing.expectEqual(@as(?u8, 2), f.v.rows.pt);
    try f.key(.backspace, .{});
    try testing.expectEqual(@as(u8, 3), f.block(0).shape.n);
    try f.key(.tab, .{ .shift = true });
    try f.key(.backspace, .{});
    try testing.expectEqual(@as(u8, 2), f.block(0).shape.n);
}

test "D192 rows: over the audio the same curve is edited on the track; clip tools stay on their clip" {
    var f = try F.init();
    defer f.deinit();
    const c = (try f.p.apply(f.gpa, .{ .add_clip = .{ .track = f.track, .media = 1, .start = 2 * bar, .length = 4 * bar } })).created;
    const lane = (try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = f.track, .clip = c, .target = .volume } })).created;
    _ = try f.p.apply(f.gpa, .{ .add_block = .{ .lane = lane, .start = bar, .length = bar } });
    try f.frame();
    try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
    try testing.expect(f.v.findNode(.{ .row = .{ .part = .block_body, .over = true, .lane = lane, .block = f.block(0).id } }) == null);
    try f.key(.o, .{});
    const r = try f.hit(.{ .part = .block_body, .over = true, .lane = lane, .block = f.block(0).id });
    try testing.expectApproxEqAbs(f.tx(3 * bar), r.x, 0.6); // the clip's start + a bar
    const row = f.v.trackRow(f.v.layout(), 0);
    try testing.expect(r.y >= row.y and r.y + r.h <= row.y + row.h + 4);
    try f.down(r.x + r.w / 2, r.y + r.h / 2, .{}, 1);
    try testing.expectEqual(@as(u8, 3), f.block(0).shape.n);
    // moving it on the row snaps to the song's grid
    const st = try f.hit(.{ .part = .block, .lane = lane, .block = f.block(0).id });
    try f.drag(st.x + 20, st.y + 5, st.x + 20 + 160, st.y + 5, .{});
    try testing.expectEqual(2 * bar, f.block(0).start);
}

test "D192 rows: every look and small tracks draw inside the instance budget" {
    var f = try F.init();
    defer f.deinit();
    const s = try f.placed(.volume);
    for (std.enums.values(P.ShapeTarget)) |t| _ = try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = f.track, .target = t } });
    for ([_]f32{ 2, 20, 400 }) |z| for ([_]f32{ 24, 64 }) |h| {
        f.v.ppq = z;
        try f.v.track_hs.put(f.gpa, f.track, h);
        try f.frame();
        try f.frame();
        const n = try f.hit(.{ .part = .name, .lane = s.lane });
        try testing.expect(n.h <= rows.ribbon_h);
        try testing.expect(f.v.n_instances < f.v.instances.len / 2);
    };
}

test "D192 rows: tools on the docked Main track: the pointer over their rows is on Main" {
    var f = try F.init();
    defer f.deinit();
    const main = try P.ensureMain(&f.p, f.gpa);
    f.v.lh.on = true; // the Arrange + Session layout docks Returns and Main
    const lane = (try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = main } })).created;
    try f.frame();
    try f.frame();
    const r = try f.hit(.{ .part = .name, .lane = lane });
    const at = f.v.trackAtY(f.v.layout(), &f.p, r.y + r.h / 2) orelse return error.NoTrack;
    try testing.expectEqual(main, f.p.tracks.items[at].id);
    try f.down(r.x + r.w / 2, r.y + r.h / 2, .{}, 1);
    try testing.expectEqual(lane, f.v.rows.open);
}
