//! Headless Clay checks (no window): layout bounds, MCP tree, hit-testing, ZON reflow, ids.
const std = @import("std");
const ui = @import("ui");
const clay = @import("clay.zig");
const kit_mod = @import("kit.zig");
const screens = @import("screens.zig");
const zon = @import("zon_panel.zig");
const testing = std.testing;
const Rect = ui.draw.Rect;

var kit: ?*kit_mod.Kit = null;
fn k() !*kit_mod.Kit {
    if (kit == null) kit = try kit_mod.Kit.init(std.heap.c_allocator, ui.tokens.defaults(), 1440, 900, 16384);
    kit_mod.Kit.quiet = true;
    return kit.?;
}

fn state() screens.State {
    const t = ui.tokens.defaults();
    const S = struct {
        const items = [_]screens.Item{
            .{ .section = "TRACKS", .title = "001 Kick" }, .{ .section = "ACTIONS", .title = "Add track" },
            .{ .section = "ACTIONS", .title = "Toggle loop" }, .{ .section = "CLIPS", .title = "Kick 12" },
            .{ .section = "DEVICES", .title = "EQ" },          .{ .section = "SAMPLES", .title = "kick.wav", .dur = "0:01" },
        } ++ [_]screens.Item{.{ .section = "SAMPLES", .title = "more.wav" }} ** 12;
    };
    return .{ .bands = screens.defaultBands(&t), .items = &S.items };
}

fn layoutMain(kk: *kit_mod.Kit, st: *const screens.State, w: f32, h: f32, ptr: [2]f32) void {
    kk.begin(w, h, ptr, false);
    screens.mainScreen(kk, st);
    _ = kk.end();
}

fn isParent(kk: *const kit_mod.Kit, id: []const u8) bool {
    for (kk.nodes.items) |n| if (std.mem.eql(u8, n.parent, id)) return true;
    return false;
}

test "anonymous Clay ids collide in a 6.5k tree; explicit indexed ids do not" {
    const kk = try k();
    for ([_]bool{ false, true }) |ex| {
        screens.synthetic_explicit_ids = ex;
        kit_mod.Kit.errors = 0;
        kk.begin(1440, 900, .{ -1, -1 }, false);
        const n = screens.synthetic(kk, 250, 20);
        _ = kk.end();
        try testing.expectEqual(@as(usize, 6501), n);
        if (ex) try testing.expectEqual(@as(usize, 0), kit_mod.Kit.errors) else try testing.expect(kit_mod.Kit.errors > 0);
    }
}

test "main screen: transport at (0,0) full width, device panel flush with the bottom, at 3 sizes" {
    const kk = try k();
    var st = state();
    for ([_][2]f32{ .{ 1440, 900 }, .{ 2000, 1260 }, .{ 1100, 700 } }) |sz| {
        layoutMain(kk, &st, sz[0], sz[1], .{ -1, -1 });
        const tb = kk.bounds("transport").?;
        try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = sz[0], .h = 39 }, tb);
        const dp = kk.bounds("device_panel").?;
        try testing.expectEqual(sz[1], dp.y + dp.h);
        const curve = kk.bounds("device_panel.device.1.curve").?;
        try testing.expect(curve.y > dp.y and curve.x + curve.w < sz[0] - 300);
        try testing.expectEqual(@as(f32, 84), kk.bounds("transport.play").?.x); // clears the traffic lights
    }
}

test "hit-testing: every leaf resolves to its MCP id; the floating palette captures what it covers" {
    const kk = try k();
    var st = state();
    // palette closed
    layoutMain(kk, &st, 1440, 900, .{ -1, -1 });
    var ids: [128][]const u8 = undefined;
    var rects: [128]Rect = undefined;
    var n: usize = 0;
    for (kk.nodes.items) |nd| if (!isParent(kk, nd.id)) {
        ids[n] = nd.id;
        rects[n] = kk.bounds(nd.id).?;
        n += 1;
    };
    try testing.expect(n >= 20);
    for (ids[0..n], rects[0..n]) |id, r| {
        layoutMain(kk, &st, 1440, 900, .{ r.x + r.w / 2, r.y + r.h / 2 });
        try testing.expectEqualStrings(id, kk.hit().?);
    }
    // palette open: visible rows hit themselves; rows scrolled out of the list do not exist for
    // the pointer; the arrangement under the overlay is captured by the palette
    st.palette_open = true;
    layoutMain(kk, &st, 1440, 900, .{ -1, -1 });
    const list = kk.bounds("palette.list").?;
    var visible: usize = 0;
    for (0..st.items.len) |i| {
        var b: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&b, "palette.item.{d}", .{i});
        const r = kk.bounds(id).?;
        const cy = r.y + r.h / 2;
        if (cy < list.y or cy >= list.y + list.h) continue;
        visible += 1;
        const idc = try std.heap.c_allocator.dupe(u8, id);
        defer std.heap.c_allocator.free(idc);
        layoutMain(kk, &st, 1440, 900, .{ r.x + r.w / 2, cy });
        try testing.expectEqualStrings(idc, kk.hit().?);
    }
    try testing.expect(visible >= 8 and visible < st.items.len); // the list clips (12 rows max)
    const P = kk.bounds("palette").?;
    layoutMain(kk, &st, 1440, 900, .{ P.x + P.w / 2, P.y + P.h - 3 });
    const h = kk.hit().?;
    try testing.expect(std.mem.startsWith(u8, h, "palette"));
}

test "MCP tree from Clay: valid JSON, unique ids, parents exist" {
    const kk = try k();
    var st = state();
    st.palette_open = true;
    layoutMain(kk, &st, 1440, 900, .{ -1, -1 });
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try kk.writeTree(&aw.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    var seen = std.StringHashMap(void).init(testing.allocator);
    defer seen.deinit();
    for (nodes) |nd| {
        const id = nd.object.get("id").?.string;
        try testing.expect(!seen.contains(id));
        try seen.put(id, {});
        const parent = nd.object.get("parent").?.string;
        if (parent.len > 0) try testing.expect(seen.contains(parent));
    }
    try testing.expect(seen.contains("transport.play") and seen.contains("palette.chip.online") and seen.contains("device_panel.device.1.band.7.toggle"));
}

test "ZON panel (D53): parses; sections side by side when wide, stacked when narrow" {
    const gpa = testing.allocator;
    const p = try zon.parse(gpa, zon.example, null);
    defer zon.free(gpa, p);
    try testing.expectEqualStrings("com.xfer.serum2", p.plugin);
    try testing.expectEqual(@as(usize, 2), p.sections.len);
    try testing.expectEqual(@as(u32, 413), p.sections[0].widgets[1].knob.param);
    const kk = try k();
    for ([_][2]f32{ .{ 900, 520 }, .{ 480, 620 } }) |sz| {
        kk.begin(sz[0], sz[1], .{ -1, -1 }, false);
        screens.zonScreen(kk, &p, sz[0]);
        _ = kk.end();
        const a = kk.bounds("panel.section.0").?;
        const b = kk.bounds("panel.section.1").?;
        if (sz[0] >= 560) {
            try testing.expectEqual(a.y, b.y);
            try testing.expect(b.x > a.x + a.w);
        } else {
            try testing.expectEqual(a.x, b.x);
            try testing.expect(b.y > a.y + a.h);
        }
        // knobs keep their fixed 44 pt; xy pad and envelope take the rest
        try testing.expect(kk.bounds("panel.section.0.widget.2").?.w > 44);
    }
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    try testing.expectError(error.ParseZon, zon.parse(gpa, ".{ .plugin = 1 }", &diag));
}
