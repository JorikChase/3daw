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

// ------------------------------------------------------------------ top-bar dropdowns

/// A top-bar dropdown sits under its button: touching the bar, its left edge on the button's
/// (or its right edge on the button's when it would leave the window), inside the window.
fn expectUnder(f: *F, r: Rect, d: Rect, what: []const u8) !void {
    const L = f.v.layout();
    const bar = L.top.y + L.top.h;
    const W = f.v.w;
    const H = f.v.h;
    const left = @abs(d.x - r.x) < 0.5;
    const right = @abs(d.x + d.w - (r.x + r.w)) < 0.5;
    const fits = d.h + bar + 4 <= H; // else the list is lifted to stay inside the window
    const top_ok = !fits or @abs(d.y - bar) < 0.5;
    const inside = d.x >= 0 and d.y >= 0 and d.x + d.w <= W + 0.5 and d.y + d.h <= H + 0.5;
    // left-aligned unless that would leave the window
    const align_ok = if (r.x + d.w <= W - 4) left else right or d.x <= 4.5;
    if (!(top_ok and align_ok and inside)) {
        std.debug.print("{s} at {d}x{d}: button {any} list {any} bar {d}\n", .{ what, W, H, r, d, bar });
        return error.TestUnexpectedResult;
    }
}

test "navbar dropdowns open under their button at every window size; cascades flip at the edge" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    var right_aligned = false;
    for ([_][2]f32{ .{ 1440, 900 }, .{ 1100, 700 }, .{ 800, 560 }, .{ 640, 480 } }) |size| {
        f.v.resize(size[0], size[1], 2);
        try f.frame();
        for ([_]view.Target{ .settings_button, .layouts_button }) |tg| {
            const n = f.v.findNode(tg) orelse return error.NoButton;
            const r = n.rect;
            try f.click(r.x + r.w / 2, r.y + r.h / 2);
            try testing.expect(f.v.ctx.open and f.v.ctx.style == .list);
            const d0 = cm.levelRect(&f.v, 0);
            try expectUnder(&f, r, d0, @tagName(tg));
            right_aligned = right_aligned or @abs(d0.x + d0.w - (r.x + r.w)) < 0.5;
            // a sub-level cascades beside it, flipping to the left at the window's right edge
            var buf: [cm.max_items]u8 = undefined;
            const kids = cm.children(&f.v.ctx, cm.nil, &buf);
            for (kids) |k| if (f.v.ctx.items[k].isSub() and cm.countChildren(&f.v.ctx, k) > 0) {
                cm.choose(&f.v, k);
                break;
            };
            if (f.v.ctx.depth > 0) {
                const d1 = cm.levelRect(&f.v, 1);
                try testing.expect(d1.x >= 0 and d1.x + d1.w <= f.v.w + 0.5 and d1.y >= 0 and d1.y + d1.h <= f.v.h + 0.5);
                try testing.expect(d1.x >= d0.x + d0.w - 2.5 or d1.x + d1.w <= d0.x + 2.5); // beside, not over it
            }
            cm.close(&f.v);
            try f.frame();
        }
        // the Collaborate popup (D103) follows the same rule
        const cn = f.v.findNode(.collab_button) orelse return error.NoButton;
        try f.click(cn.rect.x + cn.rect.w / 2, cn.rect.y + cn.rect.h / 2);
        try testing.expectEqual(view.Dialog.collab, f.v.dialog);
        const el = f.v.lk.byId("dialog.collab", null) orelse return error.NoDialog;
        try expectUnder(&f, cn.rect, view.LK.rectOf(el), "collab");
        f.v.dialog = .none;
        try f.frame();
    }
    try testing.expect(right_aligned); // the Layouts menu at the right edge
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
    try testing.expect(top.len <= 5); // uncluttered: a few actions + Customize (+ D157 Report)
    try testing.expectEqualStrings("Customize", f.v.ctx.items[top[top.len - 2]].text());
    try testing.expectEqualStrings(cm.report_label, f.v.ctx.items[top[top.len - 1]].text());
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
    try testing.expectEqual(cm.Style.list, f.v.ctx.pref); // the default (D172)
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
    try testing.expectEqual(@as(f32, 261), f.v.layout().lanes.x);
    const pt = f.emptyLane();
    try f.rightClick(pt[0], pt[1]);
    try f.clickItem("Customize");
    try f.clickItem("Show");
    try testing.expect(f.v.ctx.items[f.item("Browser")].checked.?);
    try f.clickItem("Browser");
    try testing.expectEqual(@as(f32, 0), f.v.layout().lanes.x); // the browser column is hidden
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
    // prefs round trip (radial, since the list is the default, D172)
    try av.mcp(&f.v, .{ .op = "menu_style", .name = "radial" }, &aw.writer);
    aw.clearRetainingCapacity();
    try av.writePrefs(&f.v, &aw.writer);
    const src = try testing.allocator.dupeZ(u8, aw.written());
    defer testing.allocator.free(src);
    var g = try F.init(testing.allocator, 1);
    defer g.deinit();
    try testing.expectEqual(cm.Style.list, g.v.ctx.style);
    try testing.expect(av.readPrefs(&g.v, src));
    try testing.expectEqual(cm.Style.radial, g.v.ctx.style); // chosen since D172: kept
    // D172: a file from before D172 saved "radial" because it was the default: it opens as a list
    const rev = try std.fmt.allocPrint(testing.allocator, ".default_rev = {d}", .{wsp.default_rev});
    defer testing.allocator.free(rev);
    const old = try std.mem.replaceOwned(u8, testing.allocator, src, rev, ".default_rev = 122");
    defer testing.allocator.free(old);
    try testing.expect(std.mem.indexOf(u8, old, ".default_rev = 122") != null);
    const oz = try testing.allocator.dupeZ(u8, old);
    defer testing.allocator.free(oz);
    var h = try F.init(testing.allocator, 1);
    defer h.deinit();
    try testing.expect(av.readPrefs(&h.v, oz));
    try testing.expectEqual(cm.Style.list, h.v.ctx.style);
}

// ------------------------------------------------------------------ radial fan-out (docs/ux/radial)

fn openHeaders(f: *F, x: f32, y: f32) void {
    f.v.sel_track = f.p.tracks.items[0].id;
    cm.open(&f.v, .headers, at.nil, x, y);
}

fn chooseLabel(f: *F, label: []const u8) void {
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), label)) return cm.choose(&f.v, @intCast(k));
    std.debug.panic("no item {s}", .{label});
}

fn indexOf(f: *F, label: []const u8) u8 {
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), label)) return @intCast(k);
    std.debug.panic("no item {s}", .{label});
}

/// Every shown item inside the window, none covering another (same ring or across rings).
fn expectClean(f: *F, g: *const cm.Geo) !void {
    var all: [cm.max_items]Rect = undefined;
    var n: usize = 0;
    for (g.rings[0..g.n]) |*R| for (R.rects[0..R.n], 0..) |r, j| {
        if (!R.shown(j)) continue;
        try testing.expect(r.x >= 0 and r.y >= 0 and r.x + r.w <= f.v.w and r.y + r.h <= f.v.h);
        for (all[0..n]) |o| try testing.expect(!(r.x < o.x + o.w and o.x < r.x + r.w and r.y < o.y + o.h and o.y < r.y + r.h));
        all[n] = r;
        n += 1;
    };
}

fn dist(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
}

/// A stroke keeps going outwards: every leg turns less than a right angle from the one before and
/// ends further from the centre.
fn expectOutward(st: []const [2]f32) !void {
    for (1..st.len) |i| try testing.expect(dist(st[i], st[0]) > dist(st[i - 1], st[0]));
    for (2..st.len) |i| {
        const ax = st[i - 1][0] - st[i - 2][0];
        const ay = st[i - 1][1] - st[i - 2][1];
        const bx = st[i][0] - st[i - 1][0];
        const by = st[i][1] - st[i - 1][1];
        try testing.expect(ax * bx + ay * by > 0);
    }
}

test "radial branches: sub-levels grow out of the open item along the stroke, ids nest" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    try f.frame();
    openHeaders(&f, 720, 450);
    chooseLabel(&f, "Track colour");
    var g = cm.geo(&f.v);
    try testing.expectEqual(@as(u8, 2), g.n);
    const R0 = &g.rings[0];
    const R1 = &g.rings[1];
    try testing.expectEqual(@as(u8, 16), R1.n); // all 16 swatches as branches
    // the branches fork at Track colour, centred on its direction (nothing to dodge mid-window)
    const pj = std.mem.indexOfScalar(u8, R0.items[0..R0.n], R1.parent).?;
    const pa = g.anchor(R1.parent).?;
    try testing.expectApproxEqAbs(pa[0], R1.o[0], 0.01);
    try testing.expectApproxEqAbs(pa[1], R1.o[1], 0.01);
    try testing.expectApproxEqAbs(R0.ang[pj], R1.dir, 0.0001);
    try testing.expectEqual(@as(f32, 0), R1.turn);
    try testing.expectApproxEqAbs(R1.dir, R1.mid, 0.05);
    try testing.expect(R1.r >= cm.branch_r and 2 * R1.half <= cm.max_spread + 0.001);
    for (1..R1.n) |j| try testing.expect(R1.ang[j] > R1.ang[j - 1]); // in order, never re-sorted
    try testing.expectEqual(@as(u64, 0), R0.hidden); // mid-window every sibling stays in view
    try expectClean(&f, g);
    // every colour is one outward stroke: centre → Track colour → the swatch
    var buf: [cm.max_depth + 2][2]f32 = undefined;
    for (R1.items[0..R1.n]) |k| try expectOutward(cm.strokeTo(&f.v, k, &buf));
    // the nested MCP id carries its parent's: Track colour (3) ▸ Orange (5)
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("ctx_menu.item.3", cm.itemId(&f.v.ctx, indexOf(&f, "Track colour"), &b));
    try testing.expectEqualStrings("ctx_menu.item.3.5", cm.itemId(&f.v.ctx, indexOf(&f, "Orange"), &b));
    try f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "ctx_menu" });
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"ctx_menu.item.3.5\"") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"ctx_menu.item.0\"") != null); // top level unchanged
    // two levels: Customize ▸ Look grows out of Look, further out again
    cm.close(&f.v);
    openHeaders(&f, 720, 450);
    chooseLabel(&f, "Customize");
    chooseLabel(&f, "Look");
    g = cm.geo(&f.v);
    try testing.expectEqual(@as(u8, 3), g.n);
    try expectClean(&f, g);
    for (g.rings[2].items[0..g.rings[2].n]) |k| try expectOutward(cm.strokeTo(&f.v, k, &buf));
    // angles are stable across opens
    const a0 = g.rings[2].ang;
    cm.close(&f.v);
    openHeaders(&f, 720, 450);
    chooseLabel(&f, "Customize");
    chooseLabel(&f, "Look");
    g = cm.geo(&f.v);
    for (0..g.rings[2].n) |j| try testing.expectEqual(a0[j], g.rings[2].ang[j]);
}

test "radial branches: at the window edges and corners they turn inwards, never shrink" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    var turned = false;
    for ([_][2]f32{ .{ 1440, 900 }, .{ 800, 500 } }) |size| {
        f.v.resize(size[0], size[1], 2);
        try f.frame();
        const w = f.v.w;
        const h = f.v.h;
        for ([_][2]f32{ .{ 4, 4 }, .{ w - 4, 4 }, .{ 4, h - 4 }, .{ w - 4, h - 4 }, .{ w / 2, 4 }, .{ w / 2, h - 4 }, .{ 4, h / 2 }, .{ w - 4, h / 2 } }) |pt| {
            for ([_][]const []const u8{ &.{"Track colour"}, &.{ "Customize", "Look" }, &.{ "Customize", "Show" } }) |route| {
                openHeaders(&f, pt[0], pt[1]);
                for (route) |l| chooseLabel(&f, l);
                const g = cm.geo(&f.v);
                try testing.expectEqual(@as(u8, @intCast(route.len + 1)), g.n);
                for (1..g.n) |d| {
                    try testing.expect(g.rings[d].r >= cm.branch_r);
                    turned = turned or g.rings[d].turn != 0;
                }
                try expectClean(&f, g);
                cm.close(&f.v);
            }
        }
    }
    try testing.expect(turned);
}

/// Press the right button on `at` (which opens a menu), move through `pts` without a frame in
/// between, release on the last point, and only then run one frame: a flick done before the
/// menu has ever been drawn.
fn flick(f: *F, at_: [2]f32, pts: []const [2]f32) !void {
    try f.v.inject(.{ .pointer_down = .{ .x = at_[0], .y = at_[1], .button = .right } });
    for (pts) |p| try f.v.inject(.{ .pointer_move = .{ .x = p[0], .y = p[1] } });
    const e = pts[pts.len - 1];
    try f.v.inject(.{ .pointer_up = .{ .x = e[0], .y = e[1] } });
    try f.frame();
}

test "radial gestures: a flick through Track colour ▸ Green before the menu draws colours the track" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    try f.frame();
    const hn = f.v.findNode(.{ .track_header = f.p.tracks.items[1].id }).?.rect;
    const at_ = [2]f32{ hn.x + 4, hn.y + 4 };
    // learn the stroke once (the shape is the same every time the menu opens there)
    try f.rightClick(at_[0], at_[1]);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .headers);
    var buf: [cm.max_depth + 2][2]f32 = undefined;
    const st = cm.strokeTo(&f.v, indexOf(&f, "Green"), &buf);
    try testing.expectEqual(@as(usize, 3), st.len); // centre → Track colour → Green
    var pts: [3][2]f32 = undefined;
    @memcpy(pts[0..3], st);
    try f.key(.escape, .{});
    try testing.expect(!f.v.ctx.open);
    // sparse samples, all queued before any frame: centre, the parent, the leaf
    try flick(&f, at_, &pts);
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqual(cm.colourRgb(&f.v, 4), f.p.tracks.items[1].color);
    // releasing on a sub-level commits nothing; the menu stays open with that fan out
    try flick(&f, at_, pts[0..2]);
    try testing.expect(f.v.ctx.open);
    try testing.expectEqual(@as(u8, 1), f.v.ctx.depth);
    try f.key(.escape, .{});
    try f.key(.escape, .{});
}

test "radial gestures: clip Colour ▸ Mint, and a slow stroke two levels deep (Customize ▸ Look ▸ Console)" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    try f.frame();
    const clip = f.p.tracks.items[0].clips.items[0];
    const n = f.v.findNode(.{ .clip = clip.id }).?.rect;
    const at_ = [2]f32{ n.x + 10, n.y + n.h / 2 };
    try f.rightClick(at_[0], at_[1]);
    try testing.expect(f.v.ctx.panel == .clip);
    var buf: [cm.max_depth + 2][2]f32 = undefined;
    const st = cm.strokeTo(&f.v, indexOf(&f, "Mint"), &buf);
    var pts: [3][2]f32 = undefined;
    @memcpy(pts[0..3], st);
    try f.key(.escape, .{});
    try f.key(.escape, .{});
    try flick(&f, at_, &pts);
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqual(cm.colourRgb(&f.v, 5), f.p.tracks.items[0].clips.items[0].color);
    // a slow mark (a frame after every sample) through two fans
    const pt = f.emptyLane();
    try f.rightClick(pt[0], pt[1]);
    const st2 = cm.strokeTo(&f.v, indexOf(&f, "Console"), &buf);
    try testing.expectEqual(@as(usize, 4), st2.len); // centre → Customize → Look → Console
    try expectOutward(st2);
    var pts2: [4][2]f32 = undefined;
    @memcpy(pts2[0..4], st2);
    try f.key(.escape, .{});
    try f.v.inject(.{ .pointer_down = .{ .x = pt[0], .y = pt[1], .button = .right } });
    try f.frame();
    for (pts2[0..3]) |p| {
        try f.v.inject(.{ .pointer_move = .{ .x = p[0], .y = p[1] } });
        try f.frame();
    }
    try testing.expectEqual(@as(u8, 2), f.v.ctx.depth); // Customize and Look taken on the way
    try testing.expectEqual(indexOf(&f, "Look"), f.v.ctx.path[1]);
    try f.v.inject(.{ .pointer_move = .{ .x = pts2[3][0], .y = pts2[3][1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = pts2[3][0], .y = pts2[3][1] } });
    try f.frame();
    try testing.expect(!f.v.ctx.open);
    try testing.expectEqualStrings("console", f.lookRequested().?);
}

test "D130: track header menu — Freeze Track on a normal track; a frozen one offers Unfreeze Track and Flatten and draws iced" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .list);
    try f.frame();
    const tid = f.p.tracks.items[1].id;
    const Has = struct {
        fn shown(fx: *F, label: []const u8) bool {
            const s = &fx.v.ctx;
            for (s.items[0..s.n]) |*it| if (it.parent == cm.nil and std.mem.eql(u8, it.text(), label)) return true;
            return false;
        }
    };
    var hn = f.v.findNode(.{ .track_header = tid }).?.rect;
    try f.rightClick(hn.x + 4, hn.y + 4);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .headers);
    try testing.expect(!Has.shown(&f, "Unfreeze Track") and !Has.shown(&f, "Flatten"));
    try f.clickItem("Freeze Track");
    try testing.expect(!f.v.ctx.open);
    var got: ?T.Request = null;
    for (f.reqs.items) |r| if (r == .track_render) {
        got = r;
    };
    try testing.expectEqual(tid, got.?.track_render.track);
    try testing.expect(got.?.track_render.op == .freeze);
    try testing.expect(f.v.findNode(.{ .frozen = tid }) == null);

    // the app renders and applies the freeze; the lane is drawn iced over the frozen audio's span
    _ = try f.p.apply(f.gpa, .{ .set_track_freeze = .{ .track = tid, .media = 1, .start = 0 } });
    try f.frame();
    const fz = f.v.findNode(.{ .frozen = tid }) orelse return error.NotDrawn;
    const lane = f.v.findNode(.{ .lane = tid }).?.rect;
    try testing.expectEqual(lane.y, fz.rect.y);
    try testing.expect(fz.rect.w > 0);
    // a marker only: clicks still reach the clips and the lane under it
    const c = f.p.tracks.items[1].clips.items[0].id;
    const cr = f.v.findNode(.{ .clip = c }).?.rect;
    try testing.expect(f.v.hitTest(cr.x + cr.w / 2, cr.y + cr.h / 2) != .frozen);

    hn = f.v.findNode(.{ .track_header = tid }).?.rect;
    try f.rightClick(hn.x + 4, hn.y + 4);
    try testing.expect(!Has.shown(&f, "Freeze Track"));
    try f.clickItem("Flatten");
    for (f.reqs.items) |r| if (r == .track_render) {
        got = r;
    };
    try testing.expect(got.?.track_render.op == .flatten);
    try f.rightClick(hn.x + 4, hn.y + 4);
    try f.clickItem("Unfreeze Track");
    for (f.reqs.items) |r| if (r == .track_render) {
        got = r;
    };
    try testing.expect(got.?.track_render.op == .unfreeze);
}

// ------------------------------------------------------------------ D170

test "D170: mid-window the top ring sits close round the pointer, the hub on the press" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    try f.frame();
    openHeaders(&f, 720, 450);
    const g = cm.geo(&f.v);
    const R0 = &g.rings[0];
    try testing.expect(!R0.arc);
    try testing.expectEqual(@as(f32, 720), g.c[0]);
    try testing.expectEqual(@as(f32, 450), g.c[1]);
    // closer than the pre-D170 fixed ring (92 / 108 pt)
    try testing.expect(R0.r < cm.topRadius(R0.n));
    try testing.expect(R0.r >= cm.ring_min);
    try expectClean(&f, g);
}

test "D170: at edges and corners the menu stays on the pointer and fans away from the edges, nested branches too" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    cm.setStyle(&f.v, .radial);
    var arcs: usize = 0;
    for ([_][2]f32{ .{ 1440, 900 }, .{ 1100, 700 }, .{ 800, 500 } }) |size| {
        f.v.resize(size[0], size[1], 2);
        try f.frame();
        const w = f.v.w;
        const h = f.v.h;
        const pts = [_][2]f32{
            .{ 12, 12 },     .{ w - 12, 12 },    .{ 12, h - 12 },    .{ w - 12, h - 12 },
            .{ w / 2, 12 },  .{ w / 2, h - 12 }, .{ 12, h / 2 },     .{ w - 12, h / 2 },
            .{ 90, h / 2 },  .{ w / 2, h - 70 }, .{ w / 2, h / 2 },
        };
        for (pts) |pt| {
            for ([_][]const []const u8{ &.{}, &.{"Track colour"}, &.{ "Customize", "Look" }, &.{ "Customize", "Show" } }) |route| {
                openHeaders(&f, pt[0], pt[1]);
                for (route) |l| chooseLabel(&f, l);
                const g = cm.geo(&f.v);
                const R0 = &g.rings[0];
                try testing.expectEqual(@as(u8, @intCast(route.len + 1)), g.n);
                // the hub stays on the press, give or take keeping its own disc and chip inside
                try testing.expect(@abs(g.c[0] - pt[0]) <= 50 and @abs(g.c[1] - pt[1]) <= 50);
                try expectClean(&f, g);
                if (R0.arc) {
                    arcs += 1;
                    // the arc faces away from every edge the press is near
                    const mx = @cos(R0.mid);
                    const my = @sin(R0.mid);
                    if (pt[0] < 100) try testing.expect(mx > 0);
                    if (pt[0] > w - 100) try testing.expect(mx < 0);
                    if (pt[1] < 100) try testing.expect(my > 0);
                    if (pt[1] > h - 100) try testing.expect(my < 0);
                    // the hub stays on the press wherever its disc fits (only the arc moved)
                    try testing.expect(@abs(g.c[0] - pt[0]) <= 45 and @abs(g.c[1] - pt[1]) <= 45);
                }
                // every leaf is still one outward stroke
                if (g.n > 1) {
                    var buf: [cm.max_depth + 2][2]f32 = undefined;
                    const D = &g.rings[g.n - 1];
                    const leaves = D.items;
                    const nl = D.n;
                    for (leaves[0..nl]) |k| try expectOutward(cm.strokeTo(&f.v, k, &buf));
                }
                cm.close(&f.v);
            }
        }
    }
    try testing.expect(arcs > 20);
}
