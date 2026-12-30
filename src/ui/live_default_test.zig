//! D122: the faithful Live setup is the default; every other workspace and look is in one menu
//! (the grid button by the Settings gear) and in ⇧Space. Driven like a user: clicks on the top
//! bar, menu items, keys, palette text; the saved-prefs upgrade path through `readPrefs`.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const cm = @import("ctx_menu.zig");
const sm = @import("settings_menu.zig");
const presence = @import("presence_ui.zig");
const palette = @import("palette.zig");
const states = @import("states_ui.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");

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
        v.resize(1512, 982, 2);
        return .{ .gpa = gpa, .v = v };
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) []const T.Request {
        return f.v.update(&f.p, f.status, .{});
    }
    fn find(f: *const F, parent: u8, label: []const u8) ?u8 {
        for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (it.parent == parent and std.mem.eql(u8, it.text(), label)) return @intCast(k);
        return null;
    }
    fn findPrefix(f: *const F, parent: u8, prefix: []const u8) ?u8 {
        for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (it.parent == parent and std.mem.startsWith(u8, it.text(), prefix)) return @intCast(k);
        return null;
    }
    fn choose(f: *F, path: []const []const u8) ![]const T.Request {
        var parent: u8 = cm.nil;
        for (path) |l| parent = f.find(parent, l) orelse f.findPrefix(parent, l) orelse {
            std.debug.print("menu item not found: {s}\n", .{l});
            return error.TestUnexpectedResult;
        };
        const before = f.v.requests.items.len;
        cm.choose(&f.v, parent);
        return f.v.requests.items[before..];
    }
    fn active(f: *const F) []const u8 {
        return av.cur(&f.v).id.slice();
    }
    fn rclick(f: *F, target: view.Target) !void {
        const n = f.v.findNode(target) orelse return error.NoTarget;
        const x = n.rect.x + n.rect.w / 2;
        const y = n.rect.y + n.rect.h / 2;
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .button = .right } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        _ = f.frame();
    }
    fn click(f: *F, target: view.Target) !void {
        const n = f.v.findNode(target) orelse return error.NoTarget;
        const x = n.rect.x + n.rect.w / 2;
        const y = n.rect.y + n.rect.h / 2;
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        _ = f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) void {
        f.v.inject(.{ .key = .{ .key = k, .mods = mods } }) catch {};
        _ = f.frame();
    }
    fn tree(f: *F, root: []const u8) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(f.gpa);
        errdefer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{ .root = root });
        return aw.toOwnedSlice();
    }
    /// Type `q` into a fresh ⇧Space palette.
    fn pal(f: *F, q: []const u8) void {
        if (f.v.pal.open) palette.close(&f.v);
        palette.toggle(&f.v);
        palette.text(&f.v, q);
        palette.refresh(&f.v, &f.p);
    }
    fn palIndex(f: *const F, title: []const u8) ?u32 {
        for (f.v.pal.items.items, 0..) |it, k| if (std.mem.eql(u8, it.title, title)) return @intCast(k);
        return null;
    }
};

test "D122 fresh start: the shipped workspaces open and Arrange + Session is shown" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, presetsDir(), null);
    _ = f.frame();
    try testing.expectEqualStrings(wsp.live_default_id, f.active());
    try testing.expectEqualStrings("Arrange + Session", av.cur(&f.v).label.slice());
    // every built-in workspace is still there, one click away in the menu
    for ([_][]const u8{ "3daw_default", "3magic", "alien_studio", "edit_mix", "patterns_playlist" }) |id|
        try testing.expect(av.findWs(&f.v, id) != null);
    // the Live layout is what draws (headers right, the D117 title + control rows)
    const L = f.v.layout();
    try testing.expect(L.hdr_right and L.live_bar.h > 0);
    // the look the app starts in is the Live-closest one, and it is in the look list
    try testing.expectEqualStrings("classic", wsp.live_default_look);
    try testing.expect(blk: {
        for (sm.themes) |t| if (std.mem.eql(u8, t.id, wsp.live_default_look)) break :blk true;
        break :blk false;
    });
}

test "D122 upgrade: the old default moves to Arrange + Session once; any other saved choice is kept" {
    const cases = [_]struct { active: []const u8, rev: u32, want: []const u8 }{
        .{ .active = "3daw_default", .rev = 0, .want = "arrange_session" }, // before D122, old default
        .{ .active = "edit_mix", .rev = 0, .want = "edit_mix" }, // before D122, a choice
        .{ .active = "3daw_default", .rev = wsp.default_rev, .want = "3daw_default" }, // chosen since
        .{ .active = "alien_studio", .rev = wsp.default_rev, .want = "alien_studio" },
    };
    for (cases) |c| {
        // a prefs file as the app writes it: every shipped workspace open, `c.active` shown
        var src_f = try F.init(testing.allocator);
        defer src_f.deinit();
        av.setDirs(&src_f.v, presetsDir(), null);
        av.openShipped(&src_f.v);
        av.switchTo(&src_f.v, av.findWs(&src_f.v, c.active).?);
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        try av.writePrefs(&src_f.v, &aw.writer);
        try testing.expect(std.mem.indexOf(u8, aw.written(), ".default_rev = 172") != null);
        // the file an older build wrote has no default_rev (0)
        const text = if (c.rev == 0) try std.mem.replaceOwned(u8, testing.allocator, aw.written(), ".default_rev = 172", ".default_rev = 0") else try testing.allocator.dupe(u8, aw.written());
        defer testing.allocator.free(text);
        const z = try testing.allocator.dupeZ(u8, text);
        defer testing.allocator.free(z);

        var f = try F.init(testing.allocator);
        defer f.deinit();
        av.setDirs(&f.v, presetsDir(), null);
        try testing.expect(av.readPrefs(&f.v, z));
        _ = f.frame();
        testing.expectEqualStrings(c.want, f.active()) catch |e| {
            std.debug.print("saved active {s}, rev {d}\n", .{ c.active, c.rev });
            return e;
        };
    }
    // a pre-D122 file that never had Arrange + Session open: it is opened from the presets
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.setDirs(&f.v, presetsDir(), null);
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try av.writePrefs(&f.v, &aw.writer); // only the built-in 3DAW Default
    const old = try std.mem.replaceOwned(u8, testing.allocator, aw.written(), ".default_rev = 172", ".default_rev = 0");
    defer testing.allocator.free(old);
    const z = try testing.allocator.dupeZ(u8, old);
    defer testing.allocator.free(z);
    try testing.expect(av.readPrefs(&f.v, z));
    try testing.expectEqualStrings("arrange_session", f.active());
}

test "D122 top bar: no workspace tabs and no look toggle; one workspace menu right of Settings" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, presetsDir(), null);
    for ([_]f32{ 1512, 1024, 800 }) |w| {
        f.v.resize(w, 700, 2);
        _ = f.frame();
        const L = f.v.layout();
        const tr = try f.tree("app");
        defer testing.allocator.free(tr);
        try testing.expect(std.mem.indexOf(u8, tr, "\"role\":\"tab\"") == null);
        try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"transport.theme\"") == null);
        try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"workspace.more\"") == null);
        // the menu button: drawn, a hit target, right of the gear and clear of it
        const n = f.v.findNode(.layouts_button) orelse return error.NoMenuButton;
        const g = f.v.findNode(.settings_button) orelse return error.NoGear;
        try testing.expect(n.rect.x >= g.rect.x + g.rect.w and n.rect.x - (g.rect.x + g.rect.w) <= 8);
        try testing.expect(n.rect.x + n.rect.w <= L.top.x + L.top.w);
        const tt = try f.tree("transport");
        defer testing.allocator.free(tt);
        try testing.expect(std.mem.indexOf(u8, tt, "\"id\":\"transport.layouts\"") != null);
        try testing.expect(std.mem.indexOf(u8, tt, "\"id\":\"transport.theme\"") == null);
    }
    // every workspace is listed in the tree as an entry of the menu, the shown one selected
    const tr = try f.tree("workspace");
    defer testing.allocator.free(tr);
    try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"workspace.tab.arrange_session\"") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "\"role\":\"menuitemradio\"") != null);
}

test "D122 workspace menu: left-click opens Layout & Look Studio; right-click opens every workspace and look" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, presetsDir(), null);
    _ = f.frame();
    // Left-click on unified layouts_button toggles the visual Layout & Look Studio directly
    try f.click(.layouts_button);
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    try f.click(.layouts_button);
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // Right-click on layouts_button opens the quick .layouts dropdown menu
    try f.rclick(.layouts_button);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .layouts and f.v.ctx.style == .list);
    // the Live default first, then the others; built-in and library presets at the top level
    var eb: [64]av.Entry = undefined;
    const es = av.entries(&f.v, &eb);
    try testing.expectEqualStrings("Arrange + Session", es[0].label);
    try testing.expect(es.len >= 6);
    for (es) |e| {
        const k = f.find(cm.nil, e.label) orelse return error.WorkspaceMissing;
        try testing.expectEqual(@as(?bool, e.active), f.v.ctx.items[k].checked);
    }
    try testing.expectEqual(@as(?bool, true), f.v.ctx.items[f.find(cm.nil, "Arrange + Session").?].checked);
    // every look in categorized submenus headed by the current one
    const lk = f.findPrefix(cm.nil, "Look: ").?;
    const ll = @import("layout_look_ui.zig");
    for (sm.themes) |t| {
        const cat = f.find(lk, ll.categoryOf(t.id).label()) orelse return error.CategoryMissing;
        try testing.expect(f.find(cat, t.label) != null);
    }
    // workspace actions as before (save, reset) plus rename and reset-all
    const wm = f.find(cm.nil, "Workspace").?;
    for ([_][]const u8{ "Save as a new workspace", "Reset to its preset", "Reset all to the default setup" }) |l| try testing.expect(f.find(wm, l) != null);
    try testing.expect(f.findPrefix(wm, "Rename ") != null);
    try testing.expect(f.findPrefix(wm, "Delete ") == null); // a built-in one cannot be deleted
    // one click switches
    _ = try f.choose(&.{"Edit + Mix"});
    try testing.expectEqualStrings("edit_mix", f.active());
    try testing.expect(!f.v.ctx.open);
    _ = f.frame();
    // the look: chosen in the categorized submenu, asked of the shell
    try f.rclick(.layouts_button);
    const r = try f.choose(&.{ "Look: ", "Hardware", "Console" });
    try testing.expectEqualStrings("console", r[r.len - 1].set_look.id);
}

test "D122 workspace menu by keyboard: ⌘⌥W or Tab to the button, Return; arrows, Return" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, presetsDir(), null);
    _ = f.frame();
    var eb: [64]av.Entry = undefined;
    var idb: [64]u8 = undefined;
    // ⌘⌥W anywhere (in Arrange + Session Tab is Live's view swap): the menu opens on the shown
    // workspace; Down, Return = the next one
    f.key(.w, .{ .cmd = true, .alt = true });
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .layouts);
    try testing.expectEqualStrings("Arrange + Session", f.v.ctx.items[f.v.ctx.hot].text());
    const next_id = av.entries(&f.v, &eb)[1].id;
    const want = idb[0..next_id.len];
    @memcpy(want, next_id);
    f.key(.down, .{});
    f.key(.enter, .{});
    try testing.expectEqualStrings(want, f.active());
    try testing.expect(!f.v.ctx.open);
    // where Tab walks the controls (3DAW Default), it reaches layouts_button; Return opens Layout & Look Studio
    av.switchTo(&f.v, av.findWs(&f.v, "3daw_default").?);
    _ = f.frame();
    var tabs: usize = 0;
    while (f.v.focus != .layouts_button and tabs < 400) : (tabs += 1) f.key(.tab, .{});
    try testing.expect(f.v.focus == .layouts_button);
    f.key(.enter, .{});
    try testing.expectEqual(view.Dialog.layout_look, f.v.dialog);
    f.key(.escape, .{});
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // ⌘⌥W opens the quick .layouts dropdown on 3DAW Default too
    f.key(.w, .{ .cmd = true, .alt = true });
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .layouts);
    try testing.expectEqualStrings("3DAW Default", f.v.ctx.items[f.v.ctx.hot].text());
    for (0..1 + av.n_workflows) |_| f.key(.up, .{}); // Arrange + Session is first, then the workflow presets
    f.key(.enter, .{});
    try testing.expectEqualStrings(wsp.live_default_id, f.active());
}

test "D122 palette: Workspace: and Look: rows for each, fuzzy; running one switches" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, presetsDir(), null);
    _ = f.frame();
    // every workspace has its row (the opening list shows them; looks only once typed)
    f.pal("");
    var eb: [64]av.Entry = undefined;
    for (av.entries(&f.v, &eb)) |e| {
        var b: [80]u8 = undefined;
        try testing.expect(f.palIndex(try std.fmt.bufPrint(&b, "Workspace: {s}", .{e.label})) != null);
    }
    f.pal("look");
    for (sm.themes) |t| {
        var b: [80]u8 = undefined;
        try testing.expect(f.palIndex(try std.fmt.bufPrint(&b, "Look: {s}", .{t.label})) != null);
    }
    // fuzzy: word starts and letters in order
    f.pal("pat play");
    try testing.expect(f.palIndex("Workspace: Patterns + Playlist") != null);
    f.pal("edmx");
    try testing.expect(f.palIndex("Workspace: Edit + Mix") != null);
    f.pal("clsc");
    try testing.expect(f.palIndex("Look: Classic") != null);
    try testing.expect(f.palIndex("Workspace: Edit + Mix") == null);
    f.pal("theme nocturne"); // the old "Theme:" word still finds looks
    try testing.expect(f.palIndex("Look: Nocturne") != null);
    // running a row: Workspace switches here, Look asks the shell
    f.pal("edmx");
    palette.run(&f.v, f.palIndex("Workspace: Edit + Mix").?);
    try testing.expectEqualStrings("edit_mix", f.active());
    const before = f.v.requests.items.len;
    f.pal("soft cons");
    palette.run(&f.v, f.palIndex("Look: Soft Console").?);
    var asked = false;
    for (f.v.requests.items[before..]) |r| if (r == .set_look and std.mem.eql(u8, r.set_look.id, "soft-console")) {
        asked = true;
    };
    try testing.expect(asked);
}

test "D122 save, rename, delete (user workspaces) and reset all to the default setup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ub: [128]u8 = undefined;
    const user_dir = try std.fmt.bufPrint(&ub, ".zig-cache/tmp/{s}/workspaces", .{tmp.sub_path});
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.setDirs(&f.v, presetsDir(), user_dir);
    av.openShipped(&f.v);
    try testing.expect(av.openDefault(&f.v));
    _ = f.frame();
    // Save as a new workspace (the menu's Workspace ▸ Save …): it is the user's and shown
    av.openWorkspaceMenu(&f.v);
    _ = try f.choose(&.{ "Workspace", "Save as a new workspace" });
    try testing.expect(av.cur(&f.v).user);
    try testing.expectEqualStrings("user_arrange___session", f.active());
    // Rename …: the palette opens on "rename workspace "; typing the name and Return renames
    av.openWorkspaceMenu(&f.v);
    _ = try f.choose(&.{ "Workspace", "Rename " });
    try testing.expect(f.v.pal.open);
    try testing.expectEqualStrings(av.rename_prefix, f.v.pal.query());
    palette.text(&f.v, "My Live");
    palette.refresh(&f.v, &f.p);
    const row = f.palIndex("Workspace: rename \u{201c}Arrange + Session\u{201d} to \u{201c}My Live\u{201d}") orelse return error.NoRenameRow;
    palette.run(&f.v, row);
    try testing.expectEqualStrings("My Live", av.cur(&f.v).label.slice());
    try testing.expect(av.findWs(&f.v, "user_arrange___session") == null); // the old one went
    var eb: [64]av.Entry = undefined;
    var mine: usize = 0;
    for (av.entries(&f.v, &eb)) |e| mine += @intFromBool(e.user);
    try testing.expectEqual(@as(usize, 1), mine);
    // Delete (only offered for the user's own): back to the Live default, file kept aside
    av.openWorkspaceMenu(&f.v);
    _ = try f.choose(&.{ "Workspace", "Delete " });
    try testing.expectEqualStrings(wsp.live_default_id, f.active());
    for (av.entries(&f.v, &eb)) |e| try testing.expect(!e.user);
    var pb: [160]u8 = undefined;
    const kept = try std.fmt.bufPrint(&pb, "{s}/user_my_live.zon.deleted", .{user_dir});
    const src = try av.readFileZ(testing.allocator, kept);
    testing.allocator.free(src);
    // Reset all: every workspace back to its preset, Arrange + Session, the Live look asked for
    av.switchTo(&f.v, av.findWs(&f.v, "3magic").?);
    av.openWorkspaceMenu(&f.v);
    const r = try f.choose(&.{ "Workspace", "Reset all to the default setup" });
    try testing.expectEqualStrings(wsp.live_default_id, f.active());
    var looked = false;
    for (r) |q| looked = looked or (q == .set_look and std.mem.eql(u8, q.set_look.id, wsp.live_default_look));
    try testing.expect(looked);
}

test "3MAGIC's R (rotate) stays in 3MAGIC: no chords, nothing after switching back (⇧⌘R opened no Render)" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.startup(&f.v, presetsDir(), null);
    av.switchTo(&f.v, av.findWs(&f.v, "3magic").?);
    _ = f.frame();
    _ = f.frame();
    if (f.v.magic.map == null) return error.SkipZigTest;
    const r = f.v.magic.rect;
    f.v.pointer = .{ r.x + r.w / 2, r.y + r.h / 2 };
    const d0 = f.v.magic.dir;
    f.key(.r, .{});
    try testing.expect(f.v.magic.dir != d0); // R rotates in 3MAGIC
    const d1 = f.v.magic.dir;
    f.key(.r, .{ .cmd = true, .shift = true }); // a chord is not R
    try testing.expectEqual(d1, f.v.magic.dir);
    av.switchTo(&f.v, av.findWs(&f.v, wsp.live_default_id).?);
    _ = f.frame();
    f.v.pointer = .{ r.x + r.w / 2, r.y + r.h / 2 }; // where the 3MAGIC grid was drawn
    f.key(.r, .{});
    try testing.expectEqual(d1, f.v.magic.dir);
}
