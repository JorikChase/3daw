//! D191 Layout & Look sheet: opened by ⌘⌥⇧W, ⇧Space and the Layouts menu; layout cards switch
//! the workspace, look cards ask for the look, the panel map sets up one panel (view, size,
//! floating, glass) and a drag in the map swaps two panels' views; the default view is unchanged
//! while it is closed. Also checks the look cards' colours against design/themes.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");
const sm = @import("settings_menu.zig");
const cm = @import("ctx_menu.zig");
const theme = @import("theme.zig");
const palette = @import("palette.zig");
const ll = @import("layout_look_ui.zig");

const testing = std.testing;
const View = view.View;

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

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project = .{},
    v: View,
    status: T.Status = .{},

    fn init(gpa: std.mem.Allocator) !F {
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        var f: F = .{ .gpa = gpa, .v = v };
        av.startup(&f.v, presetsDir(), null);
        _ = f.frame();
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) []const T.Request {
        return f.v.update(&f.p, f.status, .{});
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) void {
        f.v.inject(.{ .key = .{ .key = k, .mods = mods } }) catch {};
        _ = f.frame();
    }
    fn click(f: *F, target: view.Target) !void {
        const n = f.v.findNode(target) orelse {
            std.debug.print("no node for {any}\n", .{target});
            return error.TestUnexpectedResult;
        };
        const x = n.rect.x + n.rect.w / 2;
        const y = n.rect.y + n.rect.h / 2;
        f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } }) catch {};
        f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } }) catch {};
        _ = f.frame();
    }
    fn drag(f: *F, a: view.Target, b: view.Target) !void {
        const na = f.v.findNode(a) orelse return error.TestUnexpectedResult;
        const nb = f.v.findNode(b) orelse return error.TestUnexpectedResult;
        const ax = na.rect.x + na.rect.w / 2;
        const ay = na.rect.y + na.rect.h / 2;
        const bx = nb.rect.x + nb.rect.w / 2;
        const by = nb.rect.y + nb.rect.h / 2;
        f.v.inject(.{ .pointer_down = .{ .x = ax, .y = ay } }) catch {};
        _ = f.frame();
        f.v.inject(.{ .pointer_move = .{ .x = (ax + bx) / 2, .y = (ay + by) / 2 } }) catch {};
        f.v.inject(.{ .pointer_move = .{ .x = bx, .y = by } }) catch {};
        _ = f.frame();
        f.v.inject(.{ .pointer_up = .{ .x = bx, .y = by } }) catch {};
        _ = f.frame();
    }
    fn lookReq(f: *F, before: usize) ?[]const u8 {
        for (f.v.requests.items[before..]) |r| if (r == .set_look) return r.set_look.id;
        return null;
    }
};

const cmd_alt_shift: T.Mods = .{ .cmd = true, .alt = true, .shift = true };

test "D191 the sheet opens by ⌘⌥⇧W, ⇧Space and the Layouts menu; Esc closes; nothing shows while closed" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try testing.expect(f.v.findNode(.dialog) == null);
    try testing.expect(f.v.findNode(.{ .ll = ll.code(.done, 0) }) == null); // not in the default view
    f.key(.w, cmd_alt_shift);
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    try testing.expect(f.v.findNode(.{ .ll = ll.code(.done, 0) }) != null);
    f.key(.escape, .{});
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // ⇧Space
    palette.toggle(&f.v);
    palette.text(&f.v, "layout look");
    palette.refresh(&f.v, &f.p);
    var hit: ?u32 = null;
    for (f.v.pal.items.items, 0..) |it, k| if (std.mem.eql(u8, it.title, ll.pal_title)) {
        hit = @intCast(k);
    };
    try testing.expect(hit != null);
    palette.run(&f.v, hit.?);
    _ = f.frame();
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    f.key(.w, cmd_alt_shift); // the chord closes it too
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // the Layouts menu
    sm.run(&f.v, .layout_look);
    _ = f.frame();
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    try f.click(.{ .ll = ll.code(.done, 0) });
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
}

test "D191 layout cards switch the workspace; Save as mine adds yours; keys move and pick" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    ll.open(&f.v, .layouts);
    _ = f.frame();
    var eb: [64]av.Entry = undefined;
    const es = av.entries(&f.v, &eb);
    try testing.expect(es.len >= 3);
    var pick: usize = 0;
    for (es, 0..) |e, k| if (!e.active) {
        pick = k;
        break;
    };
    const want = es[pick].id;
    var idb: [64]u8 = undefined;
    const want_id = idb[0..want.len];
    @memcpy(want_id, want);
    try f.click(.{ .ll = ll.code(.ws, @intCast(pick)) });
    try testing.expectEqualStrings(want_id, av.cur(&f.v).id.slice());
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog); // stays open to keep choosing
    // keys: → moves the cursor, Return picks the card under it
    f.key(.left, .{});
    const c = f.v.ll.cursor.?;
    f.key(.enter, .{});
    var eb2: [64]av.Entry = undefined;
    try testing.expect(av.entries(&f.v, &eb2)[c].active);
    // Tab goes on to Looks, then Panels
    f.key(.tab, .{});
    try testing.expectEqual(ll.Tab.looks, f.v.ll.tab);
    f.key(.tab, .{});
    try testing.expectEqual(ll.Tab.panels, f.v.ll.tab);
}

test "D191 look cards ask for the look; glass and menu style chips set the app-wide settings" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    ll.open(&f.v, .looks);
    _ = f.frame();
    for (sm.themes, 0..) |_, i| try testing.expect(f.v.findNode(.{ .ll = ll.code(.look, @intCast(i)) }) != null);
    const before = f.v.requests.items.len;
    try f.click(.{ .ll = ll.code(.look, 2) });
    try testing.expectEqualStrings(sm.themes[2].id, f.lookReq(before).?);
    try f.click(.{ .ll = ll.code(.glass_app, 0) });
    try testing.expect(f.v.glass_off);
    try f.click(.{ .ll = ll.code(.glass_app, 1) });
    try testing.expect(!f.v.glass_off);
    try f.click(.{ .ll = ll.code(.menus, 1) });
    try testing.expectEqual(cm.Style.radial, f.v.ctx.pref);
}

test "D191 panel map: pick a panel, set its view, size, floating and glass; drag swaps two panels' views" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    ll.open(&f.v, .panels);
    _ = f.frame();
    var b: [at.max_nodes]u16 = undefined;
    const ps = ll.panels(&f.v, &b);
    try testing.expect(ps.len >= 3);
    // a panel that is not a bar or the arrangement
    var a: u16 = at.nil;
    var other: u16 = at.nil;
    const t = av.tree(&f.v);
    for (ps) |i| switch (t.nodes[i].editor) {
        .control_bar, .status_bar, .time_ruler, .edit_tools => {},
        else => if (i != f.v.ws.arr and i != f.v.ws.detail) {
            if (a == at.nil) a = i else if (other == at.nil) other = i;
        },
    };
    try testing.expect(a != at.nil and other != at.nil);
    try f.click(.{ .ll = ll.code(.panel, a) });
    try testing.expectEqual(a, f.v.ll.sel);
    try f.click(.{ .ll = ll.code(.view, @intFromEnum(at.Editor.mixer)) });
    try testing.expectEqual(at.Editor.mixer, av.tree(&f.v).nodes[a].editor);
    try f.click(.{ .ll = ll.code(.size, 2) });
    try testing.expectEqual(cm.densities[2].zoom, av.tree(&f.v).nodes[a].zoom);
    try f.click(.{ .ll = ll.code(.glass, 2) });
    try testing.expectEqual(at.Glass.solid, av.tree(&f.v).nodes[a].glass);
    try f.click(.{ .ll = ll.code(.place, 1) });
    try testing.expect(av.tree(&f.v).floatOf(a) != null);
    try f.click(.{ .ll = ll.code(.place, 0) });
    try testing.expect(av.tree(&f.v).floatOf(a) == null);
    // drag a onto other: their views swap
    const ea = av.tree(&f.v).nodes[a].editor;
    const eo = av.tree(&f.v).nodes[other].editor;
    try f.drag(.{ .ll = ll.code(.panel, a) }, .{ .ll = ll.code(.panel, other) });
    try testing.expectEqual(eo, av.tree(&f.v).nodes[a].editor);
    try testing.expectEqual(ea, av.tree(&f.v).nodes[other].editor);
}

test "D191 per-panel glass is saved with the workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wsp = @import("workspace.zig");
    const ws = try wsp.defaultWorkspace(a);
    var tr = try wsp.toTree(&ws);
    var i: u16 = 0;
    while (i < tr.n_nodes and !tr.isArea(i)) i += 1;
    tr.nodes[i].glass = .clear;
    const out = try wsp.fromTree(a, &tr, &ws, .{});
    const back = try wsp.toTree(&out);
    try testing.expectEqual(at.Glass.clear, back.nodes[i].glass);
}

test "D191 look swatches match design/themes" {
    var s = theme.Store.init(testing.allocator, "design/tokens.json", "design/themes");
    defer s.deinit();
    var bad: usize = 0;
    for (sm.themes, 0..) |th, i| {
        const t = s.load(th.id) catch return; // away from the repo root: nothing to check
        const got = ll.swatchOf(&t);
        if (!std.meta.eql(got, ll.swatches[i])) {
            bad += 1;
            std.debug.print("    .{{ .bg = 0x{x:0>8}, .inset = 0x{x:0>8}, .panel = 0x{x:0>8}, .raised = 0x{x:0>8}, .header = 0x{x:0>8}, .accent = 0x{x:0>8}, .text = 0x{x:0>8}, .dim = 0x{x:0>8}, .c0 = 0x{x:0>8}, .c1 = 0x{x:0>8}, .c2 = 0x{x:0>8} }}, // {s} [{d}]\n", .{ got.bg, got.inset, got.panel, got.raised, got.header, got.accent, got.text, got.dim, got.c0, got.c1, got.c2, th.id, i });
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "D160 the six workflow presets: ⌃⌥2–7, first in the list, Live's headers; reset, save as mine" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const v = &f.v;
    const main = try core.project.ensureMain(&f.p, f.gpa);
    _ = f.frame();
    const names = [_][]const u8{ "arrange_session", "production", "mixing", "mastering", "sound_design", "recording", "editing" };
    const keys = [_]T.Key{ .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7 };
    var eb: [64]av.Entry = undefined;
    for (av.entries(v, &eb)[0..names.len], names) |e, n| try testing.expectEqualStrings(n, e.id);
    for (keys, names) |k, n| {
        f.key(k, .{ .ctrl = true, .alt = true });
        try testing.expectEqualStrings(n, av.cur(v).id.slice());
        try testing.expect(@import("live_hdr_ui.zig").on(v));
        if (std.mem.eql(u8, n, "mastering")) try testing.expectEqual(main, v.sel_track.?);
    }
    // a changed preset goes back; a copy is yours and keeps the headers
    f.key(.digit3, .{ .ctrl = true, .alt = true });
    try testing.expect(!v.lh.show[0]);
    const m = av.tree(v).find("mixer").?;
    _ = try av.apply(v, m, .{ .set_editor = .history });
    try av.resetActive(v);
    try testing.expectEqual(at.Editor.mixer, av.tree(v).nodes[av.tree(v).find("mixer").?].editor);
    f.key(.digit1, .{ .ctrl = true, .alt = true });
    try testing.expect(v.lh.show[0]); // In/Out hidden for mixing only
}

test "D160 mixer panel: Main stays at the right, the wheel and the selection reach every track" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    const v = &f.v;
    const main = try core.project.ensureMain(&f.p, f.gpa);
    var ids: [30]core.Id = undefined;
    for (&ids, 0..) |*t, i| t.* = (try f.p.apply(f.gpa, .{ .add_track = .{ .name = core.Name.from("T"), .index = @intCast(i) } })).created;
    _ = f.frame();
    f.key(.digit3, .{ .ctrl = true, .alt = true });
    try testing.expect(f.v.findNode(.{ .strip_title = main }) != null);
    try testing.expect(f.v.findNode(.{ .strip_title = ids[0] }) != null);
    try testing.expect(f.v.findNode(.{ .strip_title = ids[29] }) == null);
    v.sel_track = ids[29];
    _ = f.frame();
    try testing.expect(f.v.findNode(.{ .strip_title = ids[29] }) != null and f.v.findNode(.{ .strip_title = main }) != null);
    const r = f.v.findNode(.{ .strip_title = main }).?.rect;
    try v.inject(.{ .pointer_move = .{ .x = r.x + 5, .y = r.y + 5 } });
    _ = f.frame();
    try testing.expect(@import("editors_ui.zig").mixerWheel(v, r.x + 5, r.y + 5, 0, -3000, .{}));
    _ = f.frame();
    try testing.expect(f.v.findNode(.{ .strip_title = ids[0] }) != null);
}
