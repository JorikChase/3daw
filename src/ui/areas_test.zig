//! Headless tests for the D27/D68 area model in the view (areas_view.zig, editors_ui.zig):
//! the built-in default keeps the M1–M5 layout, the Arrange + Session preset (R18 sizes, keys),
//! corner split/join, float/dock, detached areas in their virtual region, prefs round trip,
//! MCP operations, ⌘K actions and the D67 tool editor.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Rect = @import("draw.zig").Rect;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,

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
        v.resize(1512, 982, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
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
    fn click(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn area(f: *F, name: []const u8) Rect {
        var s: at.Solution = .{};
        av.solve(&f.v, &s);
        return s.rect[av.tree(&f.v).find(name).?];
    }
    /// Load the shipped presets from design/presets (tests run from the repo root).
    fn presets(f: *F) void {
        av.setDirs(&f.v, presetsDir(), null);
        av.openShipped(&f.v);
    }
};

fn presetsDir() []const u8 {
    const P = struct {
        var buf: [512]u8 = undefined;
    };
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        const z = std.fmt.bufPrintZ(&P.buf, "{s}/3daw-default.zon", .{d}) catch continue;
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return "design/presets";
}

test "areas: the built-in 3DAW Default keeps the M1–M5 layout" {
    var f = try F.init(testing.allocator, 3);
    defer f.deinit();
    f.v.resize(1440, 900, 2);
    try f.frame();
    const L = f.v.layout();
    const old = view.Layout.computeFull(1440, 900, f.v.bottomH(), f.v.header_w, f.v.trackHDefault(), &f.v.tok);
    try testing.expectEqual(old.top, L.top);
    try testing.expectEqual(old.ruler, L.ruler);
    try testing.expectEqual(old.arr, L.arr);
    try testing.expectEqual(old.headers, L.headers);
    try testing.expectEqual(old.lanes, L.lanes);
    try testing.expectEqual(old.panel, L.panel);
    // one workspace tab, a tab in the control bar, area nodes in the MCP tree
    try testing.expectEqual(@as(usize, 1), f.v.ws.list.items.len);
    try testing.expect(f.v.findNode(.{ .ws_tab = 0 }) != null);
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "area" });
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"id\":\"area.main\"") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"id\":\"area.detail\"") != null);
}

test "areas: Arrange + Session preset — R18 topology, sizes, show/hide and focus keys" {
    var f = try F.init(testing.allocator, 4);
    defer f.deinit();
    f.presets();
    try testing.expect(f.v.ws.library.items.len >= 2);
    _ = try av.openPreset(&f.v, "arrange_session");
    try f.frame();
    try testing.expectEqualStrings("Arrange + Session", av.cur(&f.v).label.slice());
    const L = f.v.layout();
    // control bar 56 (D117: a 26 pt title row over Live's 30 pt control row), browser column
    // 260 on the left, overview 16, detail 230, status 20; the track headers on the right
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1512, .h = 26 }, L.top);
    try testing.expectEqual(Rect{ .x = 0, .y = 26, .w = 1512, .h = 30 }, L.live_bar);
    try testing.expectEqual(@as(f32, 260), f.area("left").w);
    try testing.expectEqual(@as(f32, 261), L.ruler.x);
    try testing.expectEqual(@as(f32, 261), L.lanes.x);
    try testing.expect(L.hdr_right);
    try testing.expectEqual(@as(f32, 1512), L.headers.x + L.headers.w);
    try testing.expectEqual(L.headers.x, L.lanes.x + L.lanes.w);
    try testing.expectEqual(@as(f32, 56 + 16), L.ruler.y);
    try testing.expectEqual(@as(f32, 56 + 16 + 22), L.locators.y);
    try testing.expectEqual(@as(f32, 230), L.panel.h);
    try testing.expectEqual(@as(f32, 261), L.panel.x);
    try testing.expectEqual(@as(f32, 20), f.area("status_bar").h);
    try testing.expectEqual(@as(f32, 982 - 20), f.area("status_bar").y);
    // the arrangement's lane height comes from the preset's measured 68 pt
    try testing.expectEqual(@as(f32, 68), f.v.trackHDefault());
    // editors drew: browser rows, overview, info
    try testing.expect(f.v.findNode(.{ .live_br = .{ .kind = .cat, .k = @intFromEnum(@import("live_browser_ui.zig").Cat.all) } }) != null); // D117 Live browser
    try testing.expect(f.v.findNode(.overview) != null);
    // ⌘⌥B hides the browser column: the arrangement takes its space
    try f.key(.b, .{ .cmd = true, .alt = true });
    try testing.expectEqual(@as(f32, 0), f.v.layout().lanes.x);
    try f.key(.b, .{ .cmd = true, .alt = true });
    try testing.expectEqual(@as(f32, 261), f.v.layout().lanes.x);
    // ⌥5 focuses the browser, ⌥2 the arrangement
    try f.key(.digit5, .{ .alt = true });
    try testing.expectEqual(av.tree(&f.v).find("browser").?, av.tree(&f.v).focus);
    try f.key(.digit2, .{ .alt = true });
    try testing.expectEqual(av.tree(&f.v).find("main").?, av.tree(&f.v).focus);
    // ⌥3 = clip (piano roll in the detail area), ⌥4 = devices
    try f.key(.digit3, .{ .alt = true });
    try testing.expectEqual(view.Bottom.piano, f.v.bottom);
    try testing.expectEqual(at.Editor.clip, av.tree(&f.v).nodes[av.tree(&f.v).find("detail").?].editor);
    try f.key(.digit4, .{ .alt = true });
    try testing.expectEqual(view.Bottom.devices, f.v.bottom);
    // Tab swaps the main view to Session (placeholder, D75) and back
    try f.key(.tab, .{});
    try testing.expectEqual(at.Editor.session, av.tree(&f.v).nodes[av.tree(&f.v).find("main").?].editor);
    try testing.expectEqual(@as(f32, 0), f.v.layout().arr.w);
    try testing.expect(f.v.findNode(.{ .session_slot = av.tree(&f.v).find("main").? }) != null);
    try f.key(.tab, .{});
    try testing.expect(f.v.layout().arr.w > 0);
    // Shift+Tab swaps the detail view (devices ⇄ clip)
    try f.key(.tab, .{ .shift = true });
    try testing.expectEqual(view.Bottom.piano, f.v.bottom);
    // switching back to the default tab restores its own sizes
    av.switchTo(&f.v, 0);
    try f.frame();
    try testing.expectEqual(@as(f32, 40), f.v.layout().top.h);
    try testing.expectEqual(@as(f32, 0), f.v.layout().headers.x);
}

test "areas: corner drag splits an area, dragging into the neighbour joins" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    f.v.resize(1440, 900, 2);
    try f.frame();
    const t = av.tree(&f.v);
    const main = t.find("main").?;
    const r0 = f.area("main");
    try testing.expectEqual(@as(usize, 2), t.countAreas());
    // top-right corner of the arrangement area, dragged left into it: vertical split
    const cn = f.v.findNode(.{ .area_corner = av.cornerId(main, 1) }).?;
    try f.drag(cn.rect.x + 4, cn.rect.y + 4, r0.x + r0.w - 400, r0.y + 120, .{});
    try testing.expectEqual(@as(usize, 3), t.countAreas());
    try testing.expect(t.validate());
    const new = blk: {
        for (t.nodes[0..t.n_nodes], 0..) |*n, i| if (n.live and n.kind == .area and i != main and n.editor == .browser) break :blk @as(u16, @intCast(i));
        return error.TestUnexpectedResult;
    };
    const rn = f.area(t.nodes[new].name.slice());
    try testing.expectApproxEqAbs(@as(f32, 400), rn.w, 3);
    try testing.expect(f.v.layout().lanes.w < r0.w - 300); // the arrangement gave its space
    // drag the new area's top-left corner into the arrangement: join (the new area keeps it)
    const c2 = f.v.findNode(.{ .area_corner = av.cornerId(new, 0) }).?;
    try f.drag(c2.rect.x + 4, c2.rect.y + 4, r0.x + 100, r0.y + 200, .{});
    try testing.expectEqual(@as(usize, 2), t.countAreas());
    try testing.expect(t.validate());
    // a plain click on a corner opens the area menu; "Close area" is in it
    const c3 = f.v.findNode(.{ .area_corner = av.cornerId(new, 0) }).?;
    try f.click(c3.rect.x + 4, c3.rect.y + 4);
    try testing.expect(f.v.ws.menu.open);
    try f.key(.escape, .{});
    try testing.expect(!f.v.ws.menu.open);
}

test "areas: float, move, dock by dragging onto an edge; generic divider drag" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    f.v.resize(1440, 900, 2);
    try f.frame();
    const t = av.tree(&f.v);
    const main = t.find("main").?;
    const b = try av.apply(&f.v, main, .{ .split = .{ .dir = .vertical, .frac = 0.25, .editor = .info } });
    try f.frame();
    // generic divider between the arrangement and the new area
    const dv = f.v.findNode(.{ .area_split = av.splitId(main, b, true) }).?;
    const w0 = f.area(t.nodes[b].name.slice()).w;
    try f.drag(dv.rect.x + dv.rect.w / 2, dv.rect.y + 100, dv.rect.x + dv.rect.w / 2 - 80, dv.rect.y + 100, .{});
    try testing.expectApproxEqAbs(w0 + 80, f.area(t.nodes[b].name.slice()).w, 2);
    // float it (header drag out of the area)
    const hd = f.v.findNode(.{ .area_header = b }).?;
    try f.drag(hd.rect.x + 200, hd.rect.y + 8, 700, 400, .{}); // the middle of an area: stays floating
    try testing.expect(t.floatOf(b) != null);
    try testing.expectEqual(@as(usize, 2), t.countAreas());
    const fr = f.area(t.nodes[b].name.slice());
    try testing.expect(fr.contains(700, 400));
    // drag its header onto the left edge of the arrangement: docks there
    const fh = f.v.findNode(.{ .float_header = b }).?;
    const L = f.v.layout();
    try f.drag(fh.rect.x + 30, fh.rect.y + 8, L.headers.x + 20, L.arr.y + L.arr.h / 2, .{});
    try testing.expect(t.floatOf(b) == null);
    try testing.expect(t.validate());
    try testing.expectEqual(@as(f32, 0), f.area(t.nodes[b].name.slice()).x);
}

test "areas: a detached area lives in its virtual window region; clicks there hit it" {
    var f = try F.init(testing.allocator, 3);
    defer f.deinit();
    try f.frame();
    const t = av.tree(&f.v);
    const b = try av.apply(&f.v, t.find("main").?, .{ .split = .{ .dir = .vertical, .frac = 0.3, .editor = .browser } });
    _ = try av.apply(&f.v, b, .{ .detach = .{ .w = 400, .h = 500 } });
    try f.frame();
    var d: [4]av.Detached = undefined;
    const ds = av.detached(&f.v, &d);
    try testing.expectEqual(@as(usize, 1), ds.len);
    try testing.expectEqual(at.virt_base, ds[0].x);
    // the main window's arrangement has the whole width again
    try testing.expectEqual(@as(f32, 0), f.v.layout().headers.x);
    try testing.expectEqual(@as(f32, 1512), f.v.layout().arr.w);
    // the browser folder rows are drawn in the virtual region and react to clicks
    const fold = f.v.findNode(.{ .browser_folder = 2 }).?;
    try testing.expect(fold.rect.x >= at.virt_base);
    const was = f.v.ws.browser.open[2];
    try f.click(fold.rect.x + 30, fold.rect.y + 5);
    try testing.expect(f.v.ws.browser.open[2] != was);
    // the OS window closes: the area docks back next to where it came from
    av.osWindowClosed(&f.v, b);
    try f.frame();
    try testing.expect(t.floatOf(b) == null);
    try testing.expect(t.validate());
}

test "areas: prefs round trip keeps tabs, trees, floats and sizes" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    f.presets();
    _ = try av.openPreset(&f.v, "arrange_session");
    try f.frame();
    const t = av.tree(&f.v);
    const inf = t.find("info").?;
    _ = try av.apply(&f.v, inf, .{ .float = .{ .x = 500, .y = 300, .w = 320, .h = 200 } });
    f.v.header_w = 300;
    try f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try av.writePrefs(&f.v, &aw.writer);
    const src = try testing.allocator.dupeZ(u8, aw.written());
    defer testing.allocator.free(src);

    var g = try F.init(testing.allocator, 2);
    defer g.deinit();
    try testing.expect(av.readPrefs(&g.v, src));
    try g.frame();
    try testing.expectEqual(f.v.ws.list.items.len, g.v.ws.list.items.len);
    try testing.expectEqualStrings("arrange_session", av.cur(&g.v).id.slice());
    try testing.expectEqual(@as(f32, 300), g.v.header_w);
    const t2 = av.tree(&g.v);
    try testing.expect(t2.floatOf(t2.find("info").?) != null);
    try testing.expectEqual(f.v.layout().panel, g.v.layout().panel);
    try testing.expectEqual(f.v.layout().ruler, g.v.layout().ruler);
    try testing.expectEqual(@as(f32, 68), g.v.trackHDefault());
    // the keymap came along (⌥5 focuses the browser)
    try g.key(.digit5, .{ .alt = true });
    try testing.expectEqual(t2.find("browser").?, t2.focus);
}

test "areas: MCP area_* and workspace_* operations" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    f.presets();
    try f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try av.mcp(&f.v, .{ .op = "workspace_list" }, &aw.writer);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "arrange_session") != null);
    aw.clearRetainingCapacity();
    try av.mcp(&f.v, .{ .op = "workspace_switch", .name = "Arrange + Session" }, &aw.writer);
    try testing.expectEqualStrings("arrange_session", av.cur(&f.v).id.slice());
    aw.clearRetainingCapacity();
    try av.mcp(&f.v, .{ .op = "area_split", .area = "area.main", .dir = "horizontal", .frac = 0.3, .editor = "mixer" }, &aw.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    const new_id = parsed.value.object.get("area").?.string;
    try testing.expect(std.mem.startsWith(u8, new_id, "area.mixer"));
    try f.frame();
    aw.clearRetainingCapacity();
    try av.mcp(&f.v, .{ .op = "area_set", .area = new_id, .editor = "tool" }, &aw.writer);
    aw.clearRetainingCapacity();
    try av.mcp(&f.v, .{ .op = "area_float", .area = new_id, .name = "detach" }, &aw.writer);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"detached\":true") != null);
    aw.clearRetainingCapacity();
    try av.mcp(&f.v, .{ .op = "area_float", .area = new_id, .name = "dock" }, &aw.writer);
    try testing.expect(av.tree(&f.v).validate());
    aw.clearRetainingCapacity();
    try av.mcp(&f.v, .{ .op = "area_set", .area = "left", .visible = false }, &aw.writer);
    try av.mcp(&f.v, .{ .op = "area_close", .area = new_id }, &aw.writer);
    try testing.expectError(error.NotFound, av.mcp(&f.v, .{ .op = "area_close", .area = "area.nope" }, &aw.writer));
}

test "areas: ⌘K lists area and workspace actions and runs them in the view" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    f.presets();
    f.v.pointer = .{ 700, 300 };
    try f.frame();
    try f.key(.k, .{ .cmd = true });
    try f.v.inject(.{ .text = .{ .text = "split left" } });
    try f.frame();
    var found: ?u32 = null;
    for (f.v.pal.items.items, 0..) |it, k| if (std.mem.indexOf(u8, it.title, "split left") != null) {
        found = @intCast(k);
    };
    try testing.expect(found != null);
    f.v.pal.sel = found.?;
    try f.key(.enter, .{});
    try testing.expectEqual(@as(usize, 3), av.tree(&f.v).countAreas());
    try testing.expect(!f.v.pal.open);
}

test "areas: tool editor shows one device full size, the rack shows a summary (D67)" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    f.v.resize(1440, 900, 2);
    const tr = f.p.tracks.items[0].id;
    const dev = (try f.p.apply(f.gpa, .{ .add_device = .{ .track = tr, .kind = .eq } })).created;
    f.v.sel_track = tr;
    f.v.sel_device = dev;
    try f.frame();
    const t = av.tree(&f.v);
    const ta = try av.apply(&f.v, t.find("main").?, .{ .split = .{ .dir = .vertical, .frac = 0.5, .editor = .tool } });
    try f.frame();
    try testing.expectEqual(dev, t.nodes[ta].tool_dev);
    try testing.expect(f.v.lk.byId("device_panel.summary", null) == null); // ids with idx are formatted
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    var sb: [64]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, aw.written(), try std.fmt.bufPrint(&sb, "\"device_panel.summary.{d}\"", .{dev})) != null);
    // the EQ body is inside the tool area
    const ar = f.area(t.nodes[ta].name.slice());
    const n = f.v.findNode(.{ .device_body = dev }).?;
    try testing.expect(n.rect.x >= ar.x and n.rect.x + n.rect.w <= ar.x + ar.w + 0.5);
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}

test "areas: dragging a detached window's header back over the main window docks it" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    f.v.resize(1440, 900, 2);
    try f.frame();
    const t = av.tree(&f.v);
    const b = try av.apply(&f.v, t.find("main").?, .{ .split = .{ .dir = .vertical, .frac = 0.3, .editor = .mixer } });
    _ = try av.apply(&f.v, b, .{ .detach = .{ .w = 500, .h = 300 } });
    // the OS windows: main content at (100, 100) on screen, the detached one at (1700, 200)
    f.v.ws.main_screen = .{ 100, 100 };
    av.setDetachedFrame(&f.v, b, 500, 300, .{ 1700, 200 });
    try f.frame();
    const hd = f.v.findNode(.{ .float_header = b }).?;
    try testing.expect(hd.rect.x >= at.virt_base);
    // drop onto the left edge of the arrangement: main-window (40, 400) = screen (140, 500)
    // = detached-window local (140 - 1700, 500 - 200) → virtual x + that
    const tx = at.virt_base + (140 - 1700);
    const ty: f32 = 500 - 200;
    try f.drag(hd.rect.x + 40, hd.rect.y + 8, tx, ty, .{});
    try testing.expect(t.floatOf(b) == null);
    try testing.expect(t.validate());
    try testing.expectEqual(@as(f32, 0), f.area(t.nodes[b].name.slice()).x);
    var d: [4]av.Detached = undefined;
    try testing.expectEqual(@as(usize, 0), av.detached(&f.v, &d).len);
}

test "polish: an area's corner handle takes the press at its centre (split by drag)" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    try f.frame();
    var seen: usize = 0;
    for (f.v.nodes.items) |n| if (n.target == .area_corner) {
        seen += 1;
        const c = [2]f32{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
        const hit = f.v.hitTest(c[0], c[1]);
        if (hit != .area_corner) std.debug.print("[corner] {any} at {any}: hit {any}\n", .{ n.rect, c, hit });
        try testing.expect(hit == .area_corner);
    };
    try testing.expect(seen >= 2);
}

test "polish: on a narrow window the workspace tabs shrink instead of covering the transport" {
    var f = try F.init(testing.allocator, 2);
    defer f.deinit();
    f.presets();
    _ = try av.openPreset(&f.v, "arrange_session");
    _ = try av.openPreset(&f.v, "alien_studio");
    av.switchTo(&f.v, 0);
    f.v.resize(1024, 640, 2);
    try f.frame();
    const L = f.v.layout();
    const R = view.transportRects(L);
    const tabs = av.tabsRect(&f.v, L);
    try testing.expect(tabs.x >= R.auto.x + R.auto.w);
    if (L.theme_toggle) try testing.expect(R.theme.x >= R.auto.x + R.auto.w);
    var shown: usize = 0;
    for (f.v.nodes.items) |n| if (n.target == .ws_tab) {
        shown += 1;
        try testing.expect(n.rect.x >= tabs.x - 0.01 and n.rect.x + n.rect.w <= tabs.x + tabs.w + 0.01);
    };
    try testing.expect(shown >= 1);
    // 1024 pt: the rest sit behind the "+N" chip (fl-pt), whose menu reaches every tab
    var shown_b: [32]bool = undefined;
    if (av.shownTabs(&f.v, &shown_b) > 0) {
        var chip = false;
        for (f.v.nodes.items) |n| if (n.target == .ws_more) {
            chip = true;
            try testing.expect(n.rect.x >= tabs.x - 0.01 and n.rect.x + n.rect.w <= tabs.x + tabs.w + 0.01);
        };
        try testing.expect(chip);
    }
    // at 1440 every open tab shows (full or shrunk labels), none behind the chip
    f.v.resize(1440, 900, 2);
    try f.frame();
    const m = av.tabsMode(&f.v, f.v.layout());
    try testing.expect(m == .full or m == .shrink);
    try testing.expectEqual(@as(usize, 0), av.shownTabs(&f.v, &shown_b));
}

test "Tune graph editor (D82/D67): notes as blobs; drag = target, edge = span, double-click = split, scroll = amount, Delete; draw a note; buttons ask the app" {
    var f = try F.init(testing.allocator, 1);
    defer f.deinit();
    f.v.resize(1440, 900, 2);
    const tr = f.p.tracks.items[0].id;
    const clip = f.p.tracks.items[0].clips.items[0].id;
    const dev = (try f.p.apply(f.gpa, .{ .add_device = .{ .track = tr, .kind = .tune } })).created;
    // two analysed notes: A3 (57.3) for 0.2–0.6 s, C4 (60.1) for 0.7–1.2 s (source frames, 48 kHz)
    const n1 = (try f.p.apply(f.gpa, .{ .add_tune_note = .{ .device = dev, .clip = clip, .start = 9_600, .end = 28_800, .centre = 57.3 } })).created;
    _ = try f.p.apply(f.gpa, .{ .add_tune_note = .{ .device = dev, .clip = clip, .start = 33_600, .end = 57_600, .centre = 60.1 } });
    f.v.sel_track = tr;
    f.v.sel_device = dev;
    try f.frame();
    const t = av.tree(&f.v);
    _ = try av.apply(&f.v, t.find("main").?, .{ .split = .{ .dir = .vertical, .frac = 0.35, .editor = .tool } });
    try f.frame();
    try f.frame();
    const g = f.v.findNode(.{ .tune_grid = .{ .dev = dev, .clip = clip } }) orelse return error.NoGraph;
    try testing.expect(g.rect.w > 300 and g.rect.h > 120);
    const body = f.v.findNode(.{ .device_body = dev }).?.rect;
    try testing.expect(g.rect.y + g.rect.h <= body.y + body.h + 0.5); // the graph fits its area
    try testing.expect(g.rect.x + g.rect.w <= body.x + body.w + 0.5);
    const nn = f.v.findNode(.{ .tune_note = .{ .dev = dev, .note = n1, .part = 0 } }) orelse return error.NoNote;
    try testing.expect(nn.rect.x >= g.rect.x and nn.rect.x + nn.rect.w <= g.rect.x + g.rect.w + 0.5);
    const tr0 = &f.p.tracks.items[0];
    // drag the first note up by two semitones → target 59 (from its key/scale snap, 57)
    const geo = f.v.tune_geo.?;
    const st = g.rect.h / (geo.hi - geo.lo);
    const cx = nn.rect.x + nn.rect.w / 2;
    const cy = nn.rect.y + nn.rect.h / 2;
    try f.drag(cx, cy, cx, cy - 2 * st, .{});
    try testing.expectEqual(@as(f32, 59), tr0.tune_notes.items[0].target);
    // scroll on it: amount 100 % → 90 %
    try f.v.inject(.{ .scroll = .{ .x = cx, .y = cy, .dx = 0, .dy = 1 } });
    try f.frame();
    try f.v.inject(.{ .scroll = .{ .x = cx, .y = cy, .dx = 0, .dy = 1 } });
    try f.frame();
    try testing.expectApproxEqAbs(@as(f32, 0.9), tr0.tune_notes.items[0].amount, 1e-4);
    // drag its end edge right: the span grows
    const ne = f.v.findNode(.{ .tune_note = .{ .dev = dev, .note = n1, .part = 2 } }).?;
    try f.drag(ne.rect.x + 3, ne.rect.y + ne.rect.h / 2, ne.rect.x + 3 + 40, ne.rect.y + ne.rect.h / 2, .{});
    try testing.expect(tr0.tune_notes.items[0].end > 28_800);
    // double-click in the middle: split in two
    const nb = f.v.findNode(.{ .tune_note = .{ .dev = dev, .note = n1, .part = 0 } }).?;
    const mx = nb.rect.x + nb.rect.w / 2;
    const my = nb.rect.y + nb.rect.h / 2;
    try f.v.inject(.{ .pointer_down = .{ .x = mx, .y = my } });
    try f.v.inject(.{ .pointer_up = .{ .x = mx, .y = my } });
    try f.v.inject(.{ .pointer_down = .{ .x = mx, .y = my, .clicks = 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = mx, .y = my } });
    try f.frame();
    try testing.expectEqual(@as(usize, 3), tr0.tune_notes.items.len);
    // Delete removes the selected note
    try f.key(.delete, .{});
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].tune_notes.items.len);
    // draw a new note in empty space (right part of the graph, low)
    try f.frame();
    const g2 = f.v.findNode(.{ .tune_grid = .{ .dev = dev, .clip = clip } }).?;
    const y_low = g2.rect.y + g2.rect.h - 6;
    try f.drag(g2.rect.x + g2.rect.w * 0.8, y_low, g2.rect.x + g2.rect.w * 0.95, y_low, .{});
    try testing.expectEqual(@as(usize, 3), f.p.tracks.items[0].tune_notes.items.len);
    // the buttons become app requests
    const ab = f.v.findNode(.{ .tune_btn = .{ .dev = dev, .op = 0 } }) orelse return error.NoButton;
    try f.v.inject(.{ .pointer_down = .{ .x = ab.rect.x + 4, .y = ab.rect.y + 4 } });
    try f.v.inject(.{ .pointer_up = .{ .x = ab.rect.x + 4, .y = ab.rect.y + 4 } });
    const reqs = f.v.update(&f.p, .{}, .{});
    var asked = false;
    for (reqs) |r| switch (r) {
        .tune_analyse => |a| asked = a.device == dev,
        else => {},
    };
    try testing.expect(asked);
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}
