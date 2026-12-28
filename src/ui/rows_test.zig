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
    const rs = rows.rowsOf(&f.v, f.tr(), &buf);
    try testing.expectEqual(@as(usize, 4), rs.len);
    try testing.expectEqual(P.ShapeTarget.time, rs[0].kind);
    try testing.expectEqual(lane, rs[1].lane);
    try testing.expectEqual(dev, rs[2].lane);
    try testing.expectEqual(mod, rs[3].lane);
    const L = f.v.layout();
    const plain = f.v.trackH(f.track);
    try testing.expectApproxEqAbs(plain + 4 * rows.ribbon_h, f.v.rowTop(L, 1), 0.01);
    try f.click(.{ .part = .name, .lane = mod }, .{}, 1);
    try testing.expectApproxEqAbs(plain + 3 * rows.ribbon_h + rows.open_h + rows.cbar.bar_h, f.v.rowTop(L, 1), 0.01);
    try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
    try testing.expectEqual(lane, f.v.rows.open);
    try testing.expectApproxEqAbs(plain + 3 * rows.ribbon_h + rows.open_h + rows.cbar.bar_h, f.v.rowTop(L, 1), 0.01);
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

fn itemRect(f: *F, id: u8) !@import("draw.zig").Rect {
    var buf: [rows.cbar.max_items]rows.cbar.Item = undefined;
    const L = f.v.layout();
    for (rows.cbar.items(&f.v, L, &f.p, rows.openRect(&f.v, L, &f.p).?, &buf)) |it| if (it.id == id) return it.r;
    return error.NoSuchItem;
}
fn pick(f: *F, id: u8) !void {
    const r = try itemRect(f, id);
    try f.v.inject(.{ .pointer_down = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
    try f.frame();
    try f.v.inject(.{ .pointer_up = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
    try f.frame();
    try f.frame();
}

test "D198 bar: sources, waves and sliders write the block; hovering previews and writes nothing; one undo step each" {
    var f = try F.init();
    defer f.deinit();
    const C = rows.cbar;
    const s = try f.placed(.volume);
    try testing.expectError(error.NoSuchItem, itemRect(&f, C.id_src + 1)); // no block chosen yet
    try f.click(.{ .part = .block, .lane = s.lane, .block = s.block }, .{}, 1);
    const before = f.block(0).shape;
    const r = try itemRect(&f, C.id_src + 1);
    try f.v.inject(.{ .pointer_move = .{ .x = r.x + 5, .y = r.y + 5 } });
    try f.frame();
    const pv = C.preview(&f.v, &f.p).?;
    try testing.expectEqual(P.curves.Source.lfo, pv.shape.src);
    try testing.expectEqualDeep(before, f.block(0).shape);
    try pick(&f, C.id_src + 1);
    try testing.expectEqual(P.curves.Source.lfo, f.block(0).shape.src);
    try testing.expect(C.preview(&f.v, &f.p) == null); // just clicked
    try pick(&f, C.id_wave + 1);
    try testing.expectEqual(P.curves.Wave.triangle, f.block(0).shape.wave);
    try testing.expectEqual(@as(u8, 3), f.block(0).shape.n);
    // the shape slider moves the top of the triangle; one drag = one undo step
    const sl = try itemRect(&f, C.id_sp);
    try f.drag(sl.x + 20, sl.y + 8, sl.x + 20 + sl.w * 0.25, sl.y + 8, .{});
    try testing.expectApproxEqAbs(@as(f32, 0.74), f.block(0).shape.points[1].x, 0.02);
    try testing.expect(try f.h.undo(f.gpa, &f.p));
    try f.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), f.block(0).shape.points[1].x, 1e-5);
    // free rate: the loop follows
    const hz = try itemRect(&f, C.id_hz);
    const loop0 = f.block(0).loop;
    try f.drag(hz.x + 20, hz.y + 8, hz.x + 40, hz.y + 8, .{});
    try testing.expect(f.block(0).loop < loop0);
    // to points: the same curve, now drawn
    const lfo = f.block(0).shape;
    try pick(&f, C.id_points);
    try testing.expectEqual(P.curves.Source.drawn, f.block(0).shape.src);
    try testing.expectEqualDeep(lfo.points, f.block(0).shape.points);
}

test "D198 bar: a source in a selected span keeps the rest and stays adjustable; presets, saved curves, simplify" {
    var f = try F.init();
    defer f.deinit();
    const C = rows.cbar;
    const s = try f.placed(.volume);
    try f.click(.{ .part = .block, .lane = s.lane, .block = s.block }, .{}, 1);
    const body = try f.hit(.{ .part = .block_body, .lane = s.lane, .block = s.block });
    // ⇧-drag selects beats 2 to 3 of the pass
    try f.drag(f.tx(bar + tpq) + 1, body.y + 60, f.tx(bar + 3 * tpq) - 1, body.y + 30, .{ .shift = true });
    try testing.expectEqualDeep(@as(?[2]f32, .{ 0.25, 0.75 }), f.v.rows.span);
    try pick(&f, C.id_src + 1);
    try testing.expectApproxEqAbs(@as(f32, 0.25), f.block(0).shape.points[1].x, 1e-5);
    const E = P.curves.eval;
    try testing.expectApproxEqAbs(@as(f64, 1), E(&f.block(0).shape, 0.1), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 1), E(&f.block(0).shape, 0.5), 1e-6);
    const n1 = f.block(0).shape.n;
    const cy = try itemRect(&f, C.id_cycles);
    try f.drag(cy.x + 5, cy.y + 8, cy.x + 5 + cy.w / 7, cy.y + 8, .{});
    try testing.expect(f.block(0).shape.n > n1);
    try testing.expectApproxEqAbs(@as(f64, 0), E(&f.block(0).shape, 0.5), 1e-3); // two waves meet
    try testing.expectApproxEqAbs(@as(f64, 1), E(&f.block(0).shape, 0.9), 1e-6);
    // presets by category into the whole curve
    try f.key(.escape, .{});
    try pick(&f, C.id_tray);
    try pick(&f, C.id_cat + 1);
    try pick(&f, C.id_preset + @as(u8, @intCast(P.curvePresetIndex("Pump").?)));
    try testing.expectEqual(@as(u8, 3), f.block(0).shape.n);
    // keep it, name it, put it back over something else
    const kept = f.block(0).shape;
    try pick(&f, C.id_save);
    try testing.expectEqual(@as(usize, 1), f.v.rows.saved.items.len);
    try pick(&f, C.id_rename);
    try f.v.inject(.{ .text = .{ .text = "Duck" } });
    try f.key(.enter, .{});
    try testing.expectEqualStrings("Duck", f.v.rows.saved.items[0].name.slice());
    try pick(&f, C.id_src + 3);
    try testing.expectEqual(P.curves.Source.random, f.block(0).shape.src);
    try pick(&f, C.id_saved);
    try testing.expectEqualDeep(kept.points, f.block(0).shape.points);
}

test "D198 points: box select, segment types, group move, scale, flip, copy to another tool, keys" {
    var f = try F.init();
    defer f.deinit();
    const s = try f.placed(.volume);
    var sh: P.Shape = .{ .n = 5 };
    for (0..5) |i| sh.points[i] = .{ .x = @as(f32, @floatFromInt(i)) / 4, .y = if (i % 2 == 0) 0.3 else 0.7 };
    _ = try f.p.apply(f.gpa, .{ .set_block_shape = .{ .block = s.block, .shape = sh } });
    try f.frame();
    try f.click(.{ .part = .block, .lane = s.lane, .block = s.block }, .{}, 1);
    const body = try f.hit(.{ .part = .block_body, .lane = s.lane, .block = s.block });
    try f.drag(f.tx(bar) + 20, body.y + 1, f.tx(2 * bar) - 20, body.y + body.h - 2, .{ .shift = true });
    try testing.expectEqual(@as(u32, 0b01110), rows.cbar.mask(&f.v));
    try f.key(.digit6, .{});
    try testing.expectEqual(P.curves.Seg.smooth, f.block(0).shape.points[2].seg);
    try f.key(.digit5, .{});
    try testing.expectEqual(P.curves.Seg.hold, f.block(0).shape.points[2].seg);
    try testing.expectEqual(P.curves.Seg.curve, f.block(0).shape.points[4].seg);
    // the group moves together
    const hr = try f.hit(.{ .part = .point, .idx = 2, .lane = s.lane, .block = s.block });
    const y1 = f.block(0).shape.points[1].y;
    const y2 = f.block(0).shape.points[2].y;
    try f.drag(hr.x + 6, hr.y + 6, hr.x + 6, hr.y - 4, .{});
    try testing.expect(f.block(0).shape.points[2].y > y2);
    try testing.expectApproxEqAbs(f.block(0).shape.points[2].y - y2, f.block(0).shape.points[1].y - y1, 1e-5);
    // the box's bottom handle squeezes the values
    const sc = try f.hit(.{ .part = .scale_b, .lane = s.lane, .block = s.block });
    const d0 = f.block(0).shape.points[1].y - f.block(0).shape.points[2].y;
    try f.drag(sc.x + 6, sc.y + 6, sc.x + 6, sc.y - 6, .{});
    try testing.expect(f.block(0).shape.points[1].y - f.block(0).shape.points[2].y < d0);
    // ⇧-click takes one out
    const h2 = try f.hit(.{ .part = .point, .idx = 2, .lane = s.lane, .block = s.block });
    _ = h2;
    try f.click(.{ .part = .point, .idx = 2, .lane = s.lane, .block = s.block }, .{ .shift = true }, 1);
    try testing.expectEqual(@as(u32, 0b01010), rows.cbar.mask(&f.v));
    // ⌘A, flip, copy; another volume tool at half depth keeps the decibels
    try f.key(.a, .{ .cmd = true });
    const a0 = f.block(0).shape.points[0].y;
    try f.key(.f, .{});
    try testing.expectApproxEqAbs(1 - a0, f.block(0).shape.points[0].y, 1e-6);
    try f.key(.c, .{ .cmd = true });
    const other = (try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = f.track } })).created;
    _ = try f.p.apply(f.gpa, .{ .set_shape = .{ .target = other, .shape = .{ .depth = 0.8 } } });
    try f.frame();
    try f.click(.{ .part = .name, .lane = other }, .{}, 1);
    try f.key(.v, .{ .cmd = true });
    const o = f.p.tracks.items[0].lanes.items[1].shape;
    try testing.expectEqual(@as(u8, 5), o.n);
    try testing.expectApproxEqAbs(1 - (1 - f.block(0).shape.points[0].y) / 0.8, o.points[0].y, 1e-3);
    // the bar with the keys: P, right, Enter
    try f.key(.p, .{});
    try testing.expectEqual(@as(?u8, 0), f.v.rows.pick);
    try f.key(.right, .{});
    try testing.expect(rows.cbar.preview(&f.v, &f.p) != null);
    try f.key(.enter, .{});
    try testing.expectEqual(P.curves.Source.lfo, f.p.tracks.items[0].lanes.items[1].shape.src);
    try f.key(.escape, .{});
}

test "D198 spline: a tangent handle sets the slope, double-click makes it automatic; the drawing is the sound's curve" {
    var f = try F.init();
    defer f.deinit();
    const s = try f.placed(.volume);
    var sh: P.Shape = .{ .n = 3 };
    sh.points[0] = .{ .x = 0, .y = 0.2 };
    sh.points[1] = .{ .x = 0.5, .y = 0.5, .seg = .smooth };
    sh.points[2] = .{ .x = 1, .y = 0.8, .seg = .smooth };
    _ = try f.p.apply(f.gpa, .{ .set_block_shape = .{ .block = s.block, .shape = sh } });
    try f.frame();
    try f.click(.{ .part = .block, .lane = s.lane, .block = s.block }, .{}, 1);
    try f.click(.{ .part = .point, .idx = 1, .lane = s.lane, .block = s.block }, .{}, 1);
    const t = try f.hit(.{ .part = .tan_r, .idx = 1, .lane = s.lane, .block = s.block });
    try f.drag(t.x + 6, t.y + 6, t.x + 6, t.y + 46, .{});
    try testing.expect(f.block(0).shape.points[1].tan < 0);
    try testing.expect(P.curves.slopeAt(f.block(0).shape.points[0..3], 1) < 0);
    try f.click(.{ .part = .tan_r, .idx = 1, .lane = s.lane, .block = s.block }, .{}, 2);
    try testing.expectEqual(P.curves.auto_tan, f.block(0).shape.points[1].tan);
    const shp = f.block(0).shape;
    for (0..50) |i| {
        const u = @as(f32, @floatFromInt(i)) / 50;
        try testing.expectApproxEqAbs(@as(f32, @floatCast(P.curves.eval(&shp, u))), @import("shaper_ui.zig").eval(&f.v, &shp, u), 1e-6);
    }
}

const FakeHeard = struct {
    asked: u32 = 0,
    ready: bool = true,
    mg: view.MediaGpu = .{ .sample_rate = 48_000, .hop = 256, .levels = 1, .len = blk: {
        var l: [32]u32 = @splat(0);
        l[0] = 2048;
        break :blk l;
    } },
    orig: view.MediaGpu = .{ .sample_rate = 48_000, .hop = 256, .levels = 1, .len = blk: {
        var l: [32]u32 = @splat(0);
        l[0] = 11250;
        break :blk l;
    } },
    fn heard(ctx: *anyopaque, _: core.Id, k: u32) ?view.MediaGpu {
        const s: *FakeHeard = @ptrCast(@alignCast(ctx));
        s.asked += 1;
        return if (s.ready and k == 0) s.mg else null; // no tool acts in the later pieces
    }
    fn media(ctx: *anyopaque, _: core.MediaId) ?*const view.MediaGpu {
        const s: *FakeHeard = @ptrCast(@alignCast(ctx));
        return &s.orig;
    }
};

test "D192 heard: tools' tracks show the sound after them with the original as an outline; off by the button and Option-O" {
    const flag = @import("heard_ui.zig").outline_flag;
    var f = try F.init();
    defer f.deinit();
    var fake: FakeHeard = .{};
    f.v.media = .{ .ctx = &fake, .get = FakeHeard.media };
    f.v.heard = .{ .ctx = &fake, .piece = 1 << 19, .get = FakeHeard.heard };
    _ = try f.p.apply(f.gpa, .{ .add_clip = .{ .track = f.track, .media = 1, .start = 0, .length = 16 * bar } });
    const Count = struct {
        fn of(v: *const view.View) u32 {
            var n: u32 = 0;
            for (v.instances[0..v.n_instances]) |i| {
                const k = i.kind & 0xff;
                if (k == @intFromEnum(@import("draw.zig").Kind.audio_clip) and i.kind & flag != 0) n += 1;
            }
            return n;
        }
    };
    try f.frame();
    try testing.expectEqual(@as(u32, 0), fake.asked); // no tools: the plain waveform
    const lane = (try f.p.apply(f.gpa, .{ .add_shaper_lane = .{ .track = f.track, .target = .volume } })).created;
    try f.frame();
    try testing.expect(fake.asked > 0);
    try testing.expect(Count.of(&f.v) > 0);
    // not ready: the original, no outline
    fake.ready = false;
    try f.frame();
    try testing.expectEqual(@as(u32, 0), Count.of(&f.v));
    fake.ready = true;
    try f.click(.{ .part = .name, .lane = lane }, .{}, 1);
    try f.click(.{ .part = .heard, .lane = lane }, .{}, 1);
    try testing.expect(!f.v.rows.heard);
    try testing.expectEqual(@as(u32, 0), Count.of(&f.v));
    try f.key(.o, .{ .alt = true });
    try testing.expect(f.v.rows.heard);
    try testing.expect(Count.of(&f.v) > 0);
}

test "D192 settings: the tool's settings and a block's own, one undo step each" {
    var f = try F.init();
    defer f.deinit();
    const s = try f.placed(.drive);
    const cb = @import("rows_curve.zig");
    const two = (try f.p.apply(f.gpa, .{ .add_block = .{ .lane = s.lane, .start = 6 * bar, .length = bar } })).created;
    try f.click(.{ .part = .name, .lane = s.lane }, .{}, 1);
    try f.click(.{ .part = .block, .lane = s.lane, .block = two }, .{}, 1);
    const tool = struct {
        fn of(lane: core.Id, b: core.Id, id: u8) rows.Hit {
            return .{ .part = .tool, .idx = id, .lane = lane, .block = b };
        }
    }.of;
    try f.click(tool(s.lane, two, cb.id_sets), .{}, 1);
    const own = struct {
        fn of(p: *const core.Project, id: core.Id) core.blocks.Block {
            return core.blocks.get(p, id).?.*;
        }
    }.of;
    const lane_p = struct {
        fn of(p: *const core.Project, id: core.Id) [4]f32 {
            const l = p.findLane(id).?;
            return p.tracks.items[l.track].lanes.items[l.lane].shape.p;
        }
    }.of;
    // the tool's own: every block follows
    var r = try f.hit(tool(s.lane, two, cb.id_param));
    try f.drag(r.x + r.w / 2, r.y + 8, r.x + r.w / 2 + 20, r.y + 8, .{});
    try testing.expect(lane_p(&f.p, s.lane)[0] > 18);
    try testing.expect(!own(&f.p, two).own);
    // its own: starts as it sounds, then changes alone
    const was = lane_p(&f.p, s.lane);
    try f.click(tool(s.lane, two, cb.id_own), .{}, 1);
    try testing.expect(own(&f.p, two).own);
    try testing.expectEqual(was, own(&f.p, two).shape.p);
    r = try f.hit(tool(s.lane, two, cb.id_param));
    try f.drag(r.x + r.w / 2, r.y + 8, r.x + r.w / 2 - 30, r.y + 8, .{});
    try testing.expect(own(&f.p, two).shape.p[0] < was[0]);
    try testing.expect(try f.h.undo(f.gpa, &f.p)); // the whole drag
    try testing.expectEqual(was, own(&f.p, two).shape.p);
    try testing.expect(own(&f.p, two).own);
    try testing.expectEqual(was, lane_p(&f.p, s.lane));
    try f.click(tool(s.lane, two, cb.id_param + 1), .{}, 1); // the next kind
    try testing.expectEqual(@as(f32, 1), own(&f.p, two).shape.p[1]);
    try f.click(tool(s.lane, two, cb.id_own), .{}, 1);
    try testing.expect(!own(&f.p, two).own);
}

test "D192 step 4: a parameter's row from the picker, last touched first; blocks, typed values, remove; one undo step each" {
    const autos = rows.autos;
    var f = try F.init();
    defer f.deinit();
    const gpa = f.gpa;
    const eq = (try f.p.apply(gpa, .{ .add_device = .{ .track = f.track, .kind = .eq } })).created;
    const comp = (try f.p.apply(gpa, .{ .add_device = .{ .track = f.track, .kind = .compressor } })).created;
    try f.frame();
    try f.frame();
    const h0 = rows.extraHeight(&f.v, 0);
    try testing.expectEqual(@as(f32, 0), h0);
    // what was moved last comes first
    var band = f.p.tracks.items[0].devices.items[0].eq[1];
    band.gain_db = -3;
    f.v.edit(.{ .set_eq_band = .{ .device = eq, .band = 1, .value = band } }, 0);
    f.v.edit(.{ .set_fx_param = .{ .device = comp, .param = 0, .value = -20 } }, 0);
    var buf: [256]@import("autoedit_ui.zig").Pick = undefined;
    const list = autos.picks(&f.v, &f.p, f.track, &buf);
    try testing.expect(list[0].header);
    try testing.expectEqualStrings("Last touched", list[0].label[0..list[0].len]);
    try testing.expectEqual(comp, list[1].addr.owner);
    try testing.expectEqual(eq, list[2].addr.owner);
    try testing.expect(list[3].header);
    for (list) |it| {
        if (std.mem.eql(u8, it.label[0..it.len], "Threshold")) break;
    } else return error.NoThreshold;
    f.v.requests.clearRetainingCapacity();

    // ⌥P opens the picker; a click makes the row and opens it
    f.v.sel_track = f.track;
    try f.key(.p, .{ .alt = true });
    try testing.expectEqual(f.track, f.v.ae.picker.?);
    const vol = for (autos.picks(&f.v, &f.p, f.track, &buf), 0..) |it, k| {
        if (std.mem.eql(u8, it.label[0..it.len], "Volume")) break k;
    } else return error.NoVolume;
    const n = f.v.findNode(.{ .ae_pick = @intCast(vol) }) orelse return error.NotDrawn;
    try f.down(n.rect.x + 30, n.rect.y + 5, .{}, 1);
    try f.frame();
    try testing.expectEqual(@as(usize, 1), f.tr().auto_lanes.items.len);
    const lane = f.tr().auto_lanes.items[0].id;
    try testing.expectEqual(lane, f.v.rows.open);
    try testing.expect(rows.extraHeight(&f.v, 0) > rows.ribbon_h);

    // a block drawn in it starts flat at the present value
    const strip = try f.hit(.{ .part = .strip, .lane = lane });
    try f.drag(f.tx(bar) + 3, strip.y + 5, f.tx(3 * bar) - 3, strip.y + 5, .{});
    try testing.expectEqual(@as(usize, 1), f.tr().blocks.items.len);
    const b = f.block(0);
    try testing.expectEqual(@as(core.Tick, bar), b.start);
    try testing.expectEqual(@as(core.Tick, 2 * bar), b.length);
    const now = @import("params_ui.zig").current(&f.v, &f.p, f.tr().auto_lanes.items[0].addr).?;
    try testing.expectApproxEqAbs(now, b.shape.points[0].y, 1e-6);
    try testing.expectApproxEqAbs(now, b.shape.points[1].y, 1e-6);

    // type -12 dB at its first point
    try f.click(.{ .part = .point, .lane = lane, .block = b.id, .idx = 0 }, .{}, 1);
    const val = try f.hit(.{ .part = .value, .lane = lane });
    try f.down(val.x + 20, val.y + 8, .{}, 1);
    try f.v.inject(.{ .text = .{ .text = "-12" } });
    try f.key(.enter, .{});
    try testing.expectApproxEqAbs(@as(f32, 48.0 / 66.0), f.block(0).shape.points[0].y, 1e-3);
    _ = try f.h.undo(gpa, &f.p);
    try f.frame();
    try testing.expectApproxEqAbs(now, f.block(0).shape.points[0].y, 1e-6);

    // a source from the bar writes the block's curve
    const src = try f.hit(.{ .part = .tool, .idx = 1, .lane = lane, .block = b.id });
    try f.down(src.x + 5, src.y + 5, .{}, 1);
    try testing.expect(f.block(0).shape.src != .drawn);

    // with blocks the row stays; without them "Remove row" takes the empty lane away
    f.v.rows.sel = b.id;
    f.v.rows.pt = null;
    try f.key(.delete, .{});
    try testing.expectEqual(@as(usize, 0), f.tr().blocks.items.len);
    try testing.expectEqual(lane, f.v.rows.open);
    try f.click(.{ .part = .whole, .lane = lane }, .{}, 1);
    try testing.expectEqual(@as(usize, 0), f.tr().auto_lanes.items.len);
    try testing.expectEqual(@as(f32, 0), rows.extraHeight(&f.v, 0));
}

test "D192 step 4: automation with breakpoints gets no row until it is opened or has blocks; typed values for every device" {
    const prm = @import("params_ui.zig");
    var f = try F.init();
    defer f.deinit();
    const gpa = f.gpa;
    const comp = (try f.p.apply(gpa, .{ .add_device = .{ .track = f.track, .kind = .compressor } })).created;
    const addr: P.ParamAddr = .{ .owner = f.track, .param = P.params.track_gain };
    const lane = (try f.p.apply(gpa, .{ .add_auto_lane = .{ .track = f.track, .addr = addr } })).created;
    _ = try f.p.apply(gpa, .{ .add_auto_points = .{ .lane = lane, .points = &.{ .{ .tick = 0, .value = 0.2 }, .{ .tick = 4 * bar, .value = 0.8 } } } });
    try f.frame();
    try f.frame();
    try testing.expectEqual(@as(f32, 0), rows.extraHeight(&f.v, 0));
    try testing.expectApproxEqAbs(@as(f32, 0.5), rows.autos.restAt(&f.v, &f.p, lane, @floatFromInt(2 * bar)), 1e-4);
    _ = try f.p.apply(gpa, .{ .add_block = .{ .lane = lane, .start = bar, .length = bar } });
    try f.frame();
    try testing.expectEqual(rows.ribbon_h, rows.extraHeight(&f.v, 0));
    // what is typed is what is shown
    var b: [64]u8 = undefined;
    for (0..core.fx.specs(.compressor).len) |i| for ([_]f32{ 0, 0.3, 0.71, 1 }) |u| {
        const a: P.ParamAddr = .{ .owner = comp, .param = @intCast(i) };
        var c: [64]u8 = undefined;
        const s = prm.format(&f.v, &f.p, a, u, &b);
        const x = prm.parse(&f.v, &f.p, a, s) orelse return error.Unread;
        try testing.expectEqualStrings(s, prm.format(&f.v, &f.p, a, x, &c));
    };
    try testing.expect(prm.parse(&f.v, &f.p, addr, "loud") == null);
    try testing.expectApproxEqAbs(prm.fromReal(.pan, -0.5), prm.parse(&f.v, &f.p, .{ .owner = f.track, .param = P.params.track_pan }, "25L").?, 0.01);
}

test "D192 step 5: the handle on a selected range writes one block per drag in the matching row, one undo step each" {
    const grips = rows.grips;
    var f = try F.init();
    defer f.deinit();
    const gpa = f.gpa;
    const media = f.p.media.items[0].id;
    _ = try f.p.apply(gpa, .{ .add_clip = .{ .track = f.track, .media = media, .start = 0, .length = 8 * bar } });
    try f.frame();
    try testing.expect(f.v.findNode(.{ .row = .{ .part = .grip, .lane = f.track } }) == null);
    const sel = struct {
        fn set(g: *F, a: core.Tick, b: core.Tick) !void {
            g.v.arr.on = true;
            g.v.arr.from_clip = false;
            g.v.arr.t0 = a;
            g.v.arr.t1 = b;
            g.v.arr.tr_anchor = g.track;
            g.v.arr.tr_end = g.track;
            try g.frame();
        }
    }.set;
    try sel(&f, bar, 3 * bar);
    const h: rows.Hit = .{ .part = .grip, .lane = f.track };

    // a press without a drag writes nothing
    try f.click(h, .{}, 1);
    try testing.expectEqual(@as(usize, 0), f.tr().lanes.items.len);

    // volume by default: the tool, its block and the value in one undo step
    var r = try f.hit(h);
    try f.drag(r.x + 20, r.y + 8, r.x + 20, r.y + 8 + 65, .{});
    for (0..4) |_| try f.frame();
    try testing.expectEqual(@as(usize, 1), f.tr().lanes.items.len);
    try testing.expectEqual(@as(usize, 1), f.tr().blocks.items.len);
    const b = f.block(0);
    try testing.expectEqual(@as(core.Tick, bar), b.start);
    try testing.expectEqual(@as(core.Tick, 2 * bar), b.length);
    try testing.expectApproxEqAbs(@as(f32, 0.5), b.shape.points[0].y, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.5), b.shape.points[1].y, 0.02);
    try testing.expect(f.v.rows.grip.job == null);
    try testing.expect(f.v.arr.on); // the range is still selected
    var vb: [112]u8 = undefined;
    try testing.expectEqualStrings("-6.0 dB", grips.valueText(&f.v, &f.p, grips.span(&f.v, &f.p).?, &vb));

    // the same range again changes that block; its own undo step
    r = try f.hit(h);
    try f.drag(r.x + 20, r.y + 8, r.x + 20, r.y + 8 - 26, .{});
    for (0..4) |_| try f.frame();
    try testing.expectEqual(@as(usize, 1), f.tr().blocks.items.len);
    try testing.expectApproxEqAbs(@as(f32, 0.7), f.block(0).shape.points[0].y, 0.02);
    _ = try f.h.undo(gpa, &f.p);
    try f.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.5), f.block(0).shape.points[0].y, 0.02);
    _ = try f.h.undo(gpa, &f.p);
    try f.frame();
    try testing.expectEqual(@as(usize, 0), f.tr().lanes.items.len);
    try testing.expectEqual(@as(usize, 0), f.tr().blocks.items.len);

    // everything in one frame (a fast flick) still lands
    r = try f.hit(h);
    try f.v.inject(.{ .pointer_down = .{ .x = r.x + 20, .y = r.y + 8 } });
    try f.v.inject(.{ .pointer_move = .{ .x = r.x + 20, .y = r.y + 34 } });
    try f.v.inject(.{ .pointer_up = .{ .x = r.x + 20, .y = r.y + 34 } });
    for (0..6) |_| try f.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.8), f.block(0).shape.points[0].y, 0.02);

    // pitch from the menu: whole semitones; time: repeats up, slower down
    try f.click(.{ .part = .grip_menu, .lane = f.track }, .{}, 1);
    var buf: [256]@import("autoedit_ui.zig").Pick = undefined;
    const at = for (grips.picks(&f.v, &f.p, f.track, &buf), 0..) |it, k| {
        if (std.mem.eql(u8, it.label[0..it.len], "Pitch")) break k;
    } else return error.NoPitch;
    const n = f.v.findNode(.{ .ae_pick = @intCast(at) }) orelse return error.NotDrawn;
    try f.down(n.rect.x + 30, n.rect.y + 5, .{}, 1);
    r = try f.hit(h);
    try f.drag(r.x + 20, r.y + 8, r.x + 20, r.y + 8 - 32, .{});
    for (0..4) |_| try f.frame();
    const s = grips.span(&f.v, &f.p).?;
    try testing.expectEqualStrings("+6 st", grips.valueText(&f.v, &f.p, s, &vb));
    f.v.rows.grip.tool = .{ .kind = .time };
    f.v.rows.focus = false;
    try f.key(.up, .{ .alt = true });
    for (0..4) |_| try f.frame();
    try testing.expectEqualStrings("Repeat 2 x", grips.valueText(&f.v, &f.p, s, &vb));
    try f.key(.up, .{ .alt = true });
    for (0..4) |_| try f.frame();
    try testing.expectEqualStrings("Repeat 3 x", grips.valueText(&f.v, &f.p, s, &vb));
    for (0..3) |_| {
        try f.key(.down, .{ .alt = true });
        for (0..4) |_| try f.frame();
    }
    try testing.expectEqualStrings("Speed 86 %", grips.valueText(&f.v, &f.p, s, &vb));
    for (0..repeats_n) |i| try testing.expect(grips.timeShape(@as(f64, @floatFromInt(i)) / (repeats_n - 1)).shape.valid());

    // a parameter's row: the block starts at the present value and moves from there
    const lane = (try f.p.apply(gpa, .{ .add_auto_lane = .{ .track = f.track, .addr = .{ .owner = f.track, .param = P.params.track_pan } } })).created;
    f.v.rows.grip.tool = .{ .lane = lane };
    try f.frame();
    r = try f.hit(h);
    try f.drag(r.x + 20, r.y + 8, r.x + 20, r.y + 8 - 26, .{});
    for (0..4) |_| try f.frame();
    const pan = for (f.tr().blocks.items) |x| {
        if (x.lane == lane) break x;
    } else return error.NoBlock;
    try testing.expectApproxEqAbs(@as(f32, 0.7), pan.shape.points[0].y, 0.02);
}
const repeats_n = rows.grips.repeats.len;

test "D192 rows: opening a row low in the arrangement scrolls just enough to show it and its curve bar" {
    var f = try F.init();
    defer f.deinit();
    const gpa = f.gpa;
    var last: [2]core.Id = undefined;
    for (0..16) |_| {
        const t = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T"), .color = 0x4c9bff } })).created;
        last = .{ t, (try f.p.apply(gpa, .{ .add_shaper_lane = .{ .track = t, .target = .volume } })).created };
    }
    try f.frame();
    try f.frame();
    const fits = struct {
        fn check(g: *F) !void {
            const L = g.v.layout();
            const r = rows.openRect(&g.v, L, &g.p) orelse return error.NotOpen;
            const bottom = L.arr.y + L.arr.h - @import("live_hdr_ui.zig").reserve(&g.v, L);
            try testing.expect(r.y >= L.lanes.y - 0.01);
            try testing.expect(r.y + r.h <= bottom + 0.01);
        }
    }.check;
    // the first tool row is in view already: opening it moves nothing
    const first = f.p.tracks.items[1].lanes.items[0].id;
    try f.click(.{ .part = .name, .lane = first }, .{}, 1);
    try testing.expectEqual(@as(f32, 0), f.v.scroll_y);
    try fits(&f);
    // the last one is below the edge
    rows.openLane(&f.v, &f.p, last[1]);
    try f.frame();
    try testing.expect(f.v.scroll_y > 0);
    try fits(&f);
    // its settings make it taller: still all in view
    const y = f.v.scroll_y;
    f.v.rows.sets = true;
    try f.frame();
    try testing.expect(f.v.scroll_y > y);
    try fits(&f);
    // scrolling away afterwards is left alone; opening the first one again comes back up
    f.v.scroll_y = 100;
    try f.frame();
    try testing.expectEqual(@as(f32, 100), f.v.scroll_y);
    f.v.scroll_y = 1e6;
    try f.frame();
    rows.openLane(&f.v, &f.p, first);
    try f.frame();
    try fits(&f);
}

test "D192 rows: a block's last point is reported at the block's end, not at its start" {
    var f = try F.init();
    defer f.deinit();
    const gpa = f.gpa;
    const tr = &f.p.tracks.items[1];
    const lane = tr.lanes.items[0].id;
    const b = (try f.p.apply(gpa, .{ .add_block = .{ .lane = lane, .start = 8 * tpq, .length = 8 * tpq } })).created;
    try f.frame();
    rows.openLane(&f.v, &f.p, lane);
    try f.frame();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try f.v.writeTree(&out.writer, &f.p, .{});
    const n = f.p.tracks.items[1].lanes.items[0].blocks.items[0].shape.n;
    var idb: [120]u8 = undefined;
    var last: f32 = 0;
    for ([_]u8{ 0, n - 1 }, [_]core.Tick{ 8 * tpq, 16 * tpq }) |i, t| {
        const id = try std.fmt.bufPrint(&idb, "\"arrangement.track.{d}.row.{d}.block.{d}.point.{d}\"", .{ f.p.tracks.items[1].id, lane, b, i });
        const at = std.mem.indexOf(u8, out.written(), id) orelse return error.NoPoint;
        const key = "\"bounds\":[";
        const s0 = std.mem.indexOfPos(u8, out.written(), at, key).? + key.len;
        const s1 = std.mem.indexOfScalarPos(u8, out.written(), s0, ',').?;
        const x = try std.fmt.parseFloat(f32, out.written()[s0..s1]);
        try testing.expectApproxEqAbs(f.tx(t) - 4, x, 1.5);
        try testing.expect(x > last);
        last = x;
    }
}
