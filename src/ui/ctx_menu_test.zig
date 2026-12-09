//! Headless tests for D80 (Shift+Space opens the command palette, ⌘K alias, rebindable per
//! workspace) and D81 (panel context menus with a Customize sub-level, list and radial).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");
const cm = @import("ctx_menu.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Rect = @import("draw.zig").Rect;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    reqs: std.ArrayList(T.Request) = .empty,

    fn init(gpa: std.mem.Allocator, n: usize) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        for (0..n) |i| {
            var b: [16]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0x4c9bff } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = core.Name.from("a") } });
        }
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
    }
    fn deinit(f: *F) void {
        f.reqs.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    /// One frame; edits applied, other requests kept in `reqs` (cleared each frame).
    fn frame(f: *F) !void {
        f.reqs.clearRetainingCapacity();
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => try f.reqs.append(f.gpa, r),
        };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    /// The OS sends a key and then its text (Shift+Space types " ").
    fn keyText(f: *F, k: T.Key, mods: T.Mods, text: []const u8) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.v.inject(.{ .text = .{ .text = text } });
        try f.frame();
    }
    fn click(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn rightClick(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .button = .right } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn hover(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
        try f.frame();
    }
    /// The menu item labelled `label` at the open levels (its index).
    fn item(f: *F, label: []const u8) u8 {
        const s = &f.v.ctx;
        for (s.items[0..s.n], 0..) |*it, k| if (std.mem.eql(u8, it.text(), label)) {
            // only items on a shown level count
            const d = cm.levelOf(s, @intCast(k));
            const par = it.parent;
            if (d == 0 or (d <= s.depth and s.path[d - 1] == par)) return @intCast(k);
        };
        std.debug.panic("menu item {s} not shown", .{label});
    }
    fn clickItem(f: *F, label: []const u8) !void {
        const n = f.v.findNode(.{ .ctx_item = f.item(label) }) orelse return error.NotDrawn;
        try f.click(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2);
    }
    fn hoverItem(f: *F, label: []const u8) !void {
        const n = f.v.findNode(.{ .ctx_item = f.item(label) }) orelse return error.NotDrawn;
        try f.hover(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2);
    }
    fn lookRequested(f: *F) ?[]const u8 {
        for (f.reqs.items) |r| if (r == .set_look) return r.set_look.id;
        return null;
    }
    /// An empty spot in the arrangement lanes (below the last track).
    fn emptyLane(f: *F) [2]f32 {
        const L = f.v.layout();
        return .{ L.lanes.x + 300, L.arr.y + L.arr.h - 40 };
    }
};

fn presetsDir() []const u8 {
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        var b: [256]u8 = undefined;
        const z = std.fmt.bufPrint(&b, "{s}/arrange-session.zon", .{d}) catch continue;
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return "design/presets";
}

// ------------------------------------------------------------------ D80

test "D80: Shift+Space opens the palette (the typed space is dropped), Cmd+K stays, Space still plays" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    try f.frame();
    try f.keyText(.space, .{ .shift = true }, " ");
    try testing.expect(f.v.pal.open);
    try testing.expectEqual(@as(usize, 0), f.v.pal.len); // no leading space in the query
    // inside the palette, Shift+Space types a space (a query like "Kick Drum")
    try f.v.inject(.{ .text = .{ .text = "Kick" } });
    try f.keyText(.space, .{ .shift = true }, " ");
    try testing.expect(f.v.pal.open);
    try testing.expectEqualStrings("Kick ", f.v.pal.query());
    try f.key(.escape, .{});
    try testing.expect(!f.v.pal.open);
    // Cmd+K is an alias (toggles)
    try f.key(.k, .{ .cmd = true });
    try testing.expect(f.v.pal.open);
    try f.key(.k, .{ .cmd = true });
    try testing.expect(!f.v.pal.open);
    // plain Space keeps play/stop
    try f.keyText(.space, .{}, " ");
    try testing.expect(!f.v.pal.open);
    var play = false;
    for (f.reqs.items) |r| if (r == .transport and r.transport == .toggle_play) {
        play = true;
    };
    try testing.expect(play);
}

test "D80: rebindable per workspace — a preset can give Shift+Space another action" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\.{ .id = "x", .label = "X", .root = .{ .id = "window", .kind = .column, .children = .{
        \\  .{ .id = "control_bar", .kind = .bar, .size = 40, .editor = "control_bar" },
        \\  .{ .id = "main", .kind = .area, .editor = "arrangement" } } },
        \\  .toggles = .{
        \\    .{ .action = "transport.continue", .mac = "Shift+Space" },
        \\    .{ .action = "palette.open", .mac = "Ctrl+P", .kind = .mode } } }
    ;
    const ws = try wsp.parse(arena.allocator(), src, null);
    const w = try av.newWs(testing.allocator, &ws, true);
    try f.v.ws.list.append(testing.allocator, w);
    av.switchTo(&f.v, f.v.ws.list.items.len - 1);
    try f.frame();
    try f.keyText(.space, .{ .shift = true }, " ");
    try testing.expect(!f.v.pal.open);
    var play = false;
    for (f.reqs.items) |r| if (r == .transport and r.transport == .toggle_play) {
        play = true;
    };
    try testing.expect(play);
    try f.key(.p, .{ .ctrl = true });
    try testing.expect(f.v.pal.open);
    try f.key(.escape, .{});
    try f.key(.k, .{ .cmd = true }); // the alias always works
    try testing.expect(f.v.pal.open);
}

test "D80: Arrange + Session moves Live's Shift+Space continue-play to Opt+Space" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    av.setDirs(&f.v, presetsDir(), null);
    _ = try av.openPreset(&f.v, "arrange_session");
    try f.frame();
    try f.keyText(.space, .{ .shift = true }, " ");
    try testing.expect(f.v.pal.open);
    try f.key(.escape, .{});
    try f.key(.space, .{ .alt = true });
    try testing.expect(!f.v.pal.open);
    var play = false;
    for (f.reqs.items) |r| if (r == .transport and r.transport == .toggle_play) {
        play = true;
    };
    try testing.expect(play);
}

test "polish-2: a radial menu opened at a window edge keeps every pill inside the window" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    try f.frame();
    const L = f.v.layout();
    const y = L.arr.y + L.arr.h - 40;
    for ([_][2]f32{ .{ L.lanes.x + L.lanes.w - 20, y }, .{ L.lanes.x + 300, y }, .{ L.lanes.x + L.lanes.w - 20, L.arr.y + 30 } }) |pt| {
        try f.rightClick(pt[0], pt[1]);
        try testing.expect(f.v.ctx.open);
        var buf: [cm.max_items]u8 = undefined;
        const kids = cm.children(&f.v.ctx, cm.currentParent(&f.v.ctx), &buf);
        for (kids, 0..) |k, j| {
            const r = cm.pillRect(&f.v, f.v.ctx.items[k].text(), j, kids.len);
            try testing.expect(r.x >= 0 and r.x + r.w <= f.v.w and r.y >= 0 and r.y + r.h <= f.v.h);
        }
        try f.key(.escape, .{});
    }
}

// ------------------------------------------------------------------ D81 list

test "D81: right-click on an empty lane opens the arrangement menu; on a clip it does not" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    try f.frame();
    const pt = f.emptyLane();
    try f.rightClick(pt[0], pt[1]);
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(cm.Panel.arrangement, f.v.ctx.panel);
    var buf: [cm.max_items]u8 = undefined;
    const top = cm.children(&f.v.ctx, 0xff, &buf);
    try testing.expect(top.len <= 5); // uncluttered: a few actions + Customize
    try testing.expectEqualStrings("Customize", f.v.ctx.items[top[top.len - 1]].text());
    try f.key(.escape, .{});
    try testing.expect(!f.v.ctx.open);
    // a clip opens its own clip menu (Live workflow), not the panel menu
    const clip = f.p.tracks.items[0].clips.items[0].id;
    const n = f.v.findNode(.{ .clip = clip }).?;
    try f.rightClick(n.rect.x + 10, n.rect.y + n.rect.h / 2);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .clip and f.v.ctx.clip == clip);
    try f.key(.escape, .{});
    // headers column (below the tracks) is its own panel
    const L = f.v.layout();
    try f.rightClick(L.headers.x + 60, L.arr.y + L.arr.h - 30);
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(cm.Panel.headers, f.v.ctx.panel);
}

test "D81: list menu — Add audio track, Customize ▸ Look ▸ Console, Density, Escape walks back" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    cm.setStyle(&f.v, .list); // radial is the default (D89)
    try f.frame();
    const pt = f.emptyLane();
    const n0 = f.p.tracks.items.len;
    try f.rightClick(pt[0], pt[1]);
    try f.clickItem("Add audio track");
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqual(n0 + 1, f.p.tracks.items.len);
    // Customize cascades on hover; Look on hover; a click runs and closes
    try f.rightClick(pt[0], pt[1]);
    try f.hoverItem("Customize");
    try testing.expectEqual(@as(u8, 1), f.v.ctx.depth);
    try f.hoverItem("Look");
    try testing.expectEqual(@as(u8, 2), f.v.ctx.depth);
    try f.clickItem("Console");
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqualStrings("console", f.lookRequested().?);
    // Density ▸ Roomy on the arrangement = taller tracks
    try f.rightClick(pt[0], pt[1]);
    try f.clickItem("Customize");
    try f.clickItem("Density");
    try f.clickItem("Roomy");
    try testing.expectEqual(@as(f32, 1.5), f.v.track_scale);
    // keyboard: Escape goes up one level at a time, then closes
    try f.rightClick(pt[0], pt[1]);
    try f.clickItem("Customize");
    try f.clickItem("Layout");
    try testing.expectEqual(@as(u8, 2), f.v.ctx.depth);
    try f.key(.escape, .{});
    try testing.expectEqual(@as(u8, 1), f.v.ctx.depth);
    try f.key(.escape, .{});
    try f.key(.escape, .{});
    try testing.expect(!f.v.ctx.open);
    // a click outside closes it
    try f.rightClick(pt[0], pt[1]);
    try f.click(5, 890);
    try testing.expect(!f.v.ctx.open);
}

test "D81: Customize ▸ Show and ▸ Layout act on the panel's area (Arrange + Session)" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    av.setDirs(&f.v, presetsDir(), null);
    _ = try av.openPreset(&f.v, "arrange_session");
    try f.frame();
    try testing.expectEqual(@as(f32, 261), f.v.layout().headers.x);
    const pt = f.emptyLane();
    try f.rightClick(pt[0], pt[1]);
    try f.clickItem("Customize");
    try f.clickItem("Show");
    try testing.expect(f.v.ctx.items[f.item("Browser")].checked.?);
    try f.clickItem("Browser");
    try testing.expectEqual(@as(f32, 0), f.v.layout().headers.x); // the browser column is hidden
    // Show ▸ Detail view collapses the bottom area to its strip
    try f.rightClick(f.emptyLane()[0], f.emptyLane()[1]);
    try f.clickItem("Customize");
    try f.clickItem("Show");
    try f.clickItem("Detail view");
    try testing.expect(f.v.bottom_collapsed);
    // Layout ▸ Split right on the browser area adds an area next to it
    try f.key(.b, .{ .cmd = true, .alt = true });
    const t = av.tree(&f.v);
    const areas0 = t.countAreas();
    const br = f.v.findNode(.{ .area_body = t.find("browser").? }).?;
    try f.rightClick(br.rect.x + br.rect.w / 2, br.rect.y + br.rect.h - 20);
    try testing.expectEqual(cm.Panel.browser, f.v.ctx.panel);
    try f.clickItem("Customize");
    try f.clickItem("Layout");
    try f.clickItem("Split below");
    try testing.expectEqual(areas0 + 1, t.countAreas());
    try testing.expect(t.validate());
}

test "D81: rack and piano roll menus" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    f.v.sel_track = tr;
    try f.frame();
    const L = f.v.layout();
    try f.rightClick(L.panel.x + L.panel.w - 40, L.panel.y + L.panel.h - 30);
    try testing.expectEqual(cm.Panel.devices, f.v.ctx.panel);
    try f.clickItem("Add EQ");
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[0].devices.items.len);
    // piano roll: the tool radio
    f.v.bottom = .piano;
    try f.frame();
    const g = f.v.findNode(.piano_area) orelse f.v.findNode(.piano_grid).?;
    try f.rightClick(g.rect.x + g.rect.w - 30, g.rect.y + g.rect.h - 30);
    try testing.expectEqual(cm.Panel.piano, f.v.ctx.panel);
    try f.clickItem("Select tool");
    try testing.expectEqual(view.PrTool.select, f.v.pr.tool);
}

// ------------------------------------------------------------------ D81 radial

test "D81: radial — wedges select, sub-levels drill in, the centre goes back, marking gesture" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    try f.frame();
    cm.setStyle(&f.v, .radial);
    const pt = f.emptyLane();
    try f.rightClick(pt[0], pt[1]);
    try testing.expect(f.v.ctx.open);
    // the whole wedge is the target: a point far out along Customize's direction selects it
    var buf: [cm.max_items]u8 = undefined;
    const top = cm.children(&f.v.ctx, 0xff, &buf);
    const cz = f.item("Customize");
    const slot = std.mem.indexOfScalar(u8, top, cz).?;
    const c = cm.centre(&f.v);
    const a = cm.slotAngle(slot, top.len);
    try f.click(c[0] + 200 * @cos(a), c[1] + 200 * @sin(a));
    try testing.expectEqual(@as(u8, 1), f.v.ctx.depth); // drilled into Customize
    try testing.expect(f.v.findNode(.{ .ctx_item = f.item("Look") }) != null);
    // the centre goes back
    try f.click(c[0], c[1]);
    try testing.expectEqual(@as(u8, 0), f.v.ctx.depth);
    try f.click(c[0], c[1]);
    try testing.expect(!f.v.ctx.open);
    // marking: press right, drag toward "Add audio track", release = run it
    const n0 = f.p.tracks.items.len;
    try f.v.inject(.{ .pointer_down = .{ .x = pt[0], .y = pt[1], .button = .right } });
    try f.frame();
    const top2 = cm.children(&f.v.ctx, 0xff, &buf);
    const add = std.mem.indexOfScalar(u8, top2, f.item("Add audio track")).?;
    const c2 = cm.centre(&f.v);
    const a2 = cm.slotAngle(add, top2.len);
    for (1..6) |k| {
        const r = @as(f32, @floatFromInt(k)) * 14;
        try f.v.inject(.{ .pointer_move = .{ .x = c2[0] + r * @cos(a2), .y = c2[1] + r * @sin(a2) } });
        try f.frame();
    }
    try f.v.inject(.{ .pointer_up = .{ .x = c2[0] + 70 * @cos(a2), .y = c2[1] + 70 * @sin(a2) } });
    try f.frame();
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqual(n0 + 1, f.p.tracks.items.len);
    // D106: the style moved to the top bar's Settings dropdown (a list even while radial is set)
    const sb = f.v.findNode(.settings_button).?.rect;
    try f.v.inject(.{ .pointer_down = .{ .x = sb.x + 5, .y = sb.y + 5 } });
    try f.v.inject(.{ .pointer_up = .{ .x = sb.x + 5, .y = sb.y + 5 } });
    try f.frame();
    try testing.expectEqual(cm.Style.list, f.v.ctx.style);
    try f.clickItem("Right-click menus");
    try f.clickItem("List");
    try testing.expectEqual(cm.Style.list, f.v.ctx.pref);
    try f.rightClick(pt[0], pt[1]);
    try testing.expectEqual(cm.Style.list, f.v.ctx.style);
}

// ------------------------------------------------------------------ MCP + prefs

test "D81: MCP — menu_style op, ctx_menu nodes in ui_get_tree, style kept in prefs" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    try f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try av.mcp(&f.v, .{ .op = "menu_style", .name = "radial" }, &aw.writer);
    try testing.expectEqual(cm.Style.radial, f.v.ctx.style);
    try testing.expectError(error.BadStyle, av.mcp(&f.v, .{ .op = "menu_style", .name = "pie" }, &aw.writer));
    const pt = f.emptyLane();
    try f.rightClick(pt[0], pt[1]);
    aw.clearRetainingCapacity();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "ctx_menu" });
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    try testing.expect(nodes.len >= 3);
    try testing.expectEqualStrings("radial", nodes[0].object.get("value").?.object.get("style").?.string);
    var has_customize = false;
    for (nodes) |n| if (std.mem.eql(u8, n.object.get("name").?.string, "Customize")) {
        has_customize = true;
    };
    try testing.expect(has_customize);
    // prefs round trip (list, since radial is the default, D89)
    try av.mcp(&f.v, .{ .op = "menu_style", .name = "list" }, &aw.writer);
    aw.clearRetainingCapacity();
    try av.writePrefs(&f.v, &aw.writer);
    const src = try testing.allocator.dupeZ(u8, aw.written());
    defer testing.allocator.free(src);
    var g = try F.init(testing.allocator, 1);
    defer g.deinit();
    try testing.expectEqual(cm.Style.radial, g.v.ctx.style);
    try testing.expect(av.readPrefs(&g.v, src));
    try testing.expectEqual(cm.Style.list, g.v.ctx.style);
}
