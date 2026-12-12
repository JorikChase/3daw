//! D117 leftovers (docs/live-layout-target.md): the browser's Collections, Places tree, column
//! menu and sorting, the per-user prefs file (read back as on the next launch), the workspace's
//! own view mode, and the control bar's Session Record / Nudge requests — driven like a user.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const lu = @import("live_ui.zig");
const lb = @import("live_browser_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    st: T.Status = .{},
    other: std.ArrayList(T.Request) = .empty,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        _ = try core.project.ensureMain(&p, gpa);
        const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Drums"), .color = 0xf2a33a, .index = 0 } })).created;
        _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 8 * tpq, .name = core.Name.from("Loop") } });
        var v = try View.init(gpa, tk.defaults());
        v.resize(1512, 982, 2);
        av.setDirs(&v, presetsDir() orelse return error.SkipZigTest, null);
        av.openShipped(&v);
        _ = av.openPreset(&v, "arrange_session") catch return error.SkipZigTest;
        return .{ .gpa = gpa, .p = p, .v = v };
    }
    fn deinit(f: *F) void {
        f.other.deinit(f.gpa);
        f.v.deinit();
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        // keep hand-fed browser items: the refresh key follows the provider + project revision
        f.v.ws.browser.key = 0 *% 31 +% f.p.revision +% 1;
        const reqs = f.v.update(&f.p, f.st, .{});
        const out = try f.gpa.dupe(T.Request, reqs);
        defer f.gpa.free(out);
        f.v.requests.clearRetainingCapacity();
        for (out) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => try f.other.append(f.gpa, r),
        };
    }
    fn centre(f: *F, t: view.Target) ?[2]f32 {
        const n = f.v.findNode(t) orelse return null;
        const r = n.rect.intersect(n.clip);
        if (r.w <= 0 or r.h <= 0) return null;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn clickN(f: *F, t: view.Target, n: u8, right: bool) !void {
        try f.frame();
        const c = f.centre(t) orelse return error.NoNode;
        for (0..n) |k| {
            try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = @intCast(k + 1), .button = if (right) .right else .left } });
            try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
        }
        try f.frame();
    }
    fn click(f: *F, t: view.Target) !void {
        return f.clickN(t, 1, false);
    }
    fn br(kind: lb.Kind, k: u16) view.Target {
        return .{ .live_br = .{ .kind = kind, .k = k } };
    }
    fn key(f: *F, k: T.Key) !void {
        try f.v.inject(.{ .key = .{ .key = k } });
        try f.frame();
    }
    fn menuItem(f: *F, label: []const u8) !void {
        const s = &f.v.ctx;
        try testing.expect(s.open);
        for (s.items[0..s.n], 0..) |*it, k| if (std.mem.startsWith(u8, it.text(), label)) {
            const c = f.centre(.{ .ctx_item = @intCast(k) }) orelse return error.NotDrawn;
            try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
            try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
            try f.frame();
            return;
        };
        return error.NoItem;
    }
    fn item(f: *F, section: T.PaletteSection, key_: u64, title: []const u8, detail: []const u8, size: u64, dir: bool) !void {
        const b = &f.v.ws.browser;
        const a = b.arena.allocator();
        try b.items.append(f.gpa, .{ .folder = 3, .section = section, .key = key_, .title = try a.dupe(u8, title), .detail = try a.dupe(u8, detail), .size = size, .mtime_s = 1_765_000_000 + @as(i64, @intCast(size)), .is_dir = dir });
    }
    fn indexOf(f: *F, title: []const u8) ?u32 {
        for (f.v.ws.browser.items.items, 0..) |it, k| if (std.mem.eql(u8, it.title, title)) return @intCast(k);
        return null;
    }
    /// The titles of the rows the browser draws, top to bottom.
    fn titles(f: *F, buf: [][]const u8) [][]const u8 {
        var rb: [256]lb.Row = undefined;
        const rs = lb.rows(&f.v, .{ .w = 100, .h = 400 }, 18, &rb);
        var n: usize = 0;
        for (rs) |r| if (r.item) |k| {
            buf[n] = f.v.ws.browser.items.items[k].title;
            n += 1;
        };
        return buf[0..n];
    }
};

fn presetsDir() ?[]const u8 {
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        var b: [256]u8 = undefined;
        const z = std.fmt.bufPrintZ(&b, "{s}/3daw-default.zon", .{d}) catch continue;
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return null;
}

/// Hand-fed browser items: a device, a preset, and a Places folder with a subfolder.
fn feed(f: *F) !void {
    try f.item(.device, 11, "Reverb", "algorithmic", 0, false);
    try f.item(.device, 9_100, "Glass Keys", "Preset \u{00b7} sampler \u{00b7} Keys", 0, false);
    try f.item(.sample, T.place_key + 0, "Loops", "/tmp/My Sounds/Loops", 0, true);
    try f.item(.sample, T.place_key + 1, "kick.wav", "/tmp/My Sounds/Loops/kick.wav", 300, false);
    try f.item(.sample, T.place_key + 2, "big.wav", "/tmp/My Sounds/Loops/big.wav", 9000, false);
    try f.item(.sample, T.place_key + 3, "notes.mid", "/tmp/My Sounds/notes.mid", 40, false);
    try f.item(.sample, T.place_key + 4, "elsewhere.wav", "/tmp/Other/elsewhere.wav", 10, false);
}

test "D117 leftovers: Collections by key and menu, on devices and files; Sounds lists presets" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try feed(&f);
    try f.frame();
    // Sounds = presets; a preset is not an audio effect
    try testing.expectEqual(lb.Cat.sounds, lb.catOf(f.v.ws.browser.items.items[f.indexOf("Glass Keys").?]).?);
    try testing.expectEqual(lb.Cat.audio_effects, lb.catOf(f.v.ws.browser.items.items[f.indexOf("Reverb").?]).?);
    // select the Reverb (Audio Effects), then 1 and 5: Favorites and Blue
    try f.click(F.br(.cat, @intFromEnum(lb.Cat.audio_effects)));
    try f.click(.{ .browser_row = f.indexOf("Reverb").? });
    try f.key(.digit1);
    try f.key(.digit5);
    const rev = f.v.ws.browser.items.items[f.indexOf("Reverb").?];
    try testing.expect(lb.tagged(&f.v.lv_br, 0, lb.itemId(rev)) and lb.tagged(&f.v.lv_br, 4, lb.itemId(rev)));
    // Add… ▸ Green; 5 again takes Blue away
    try f.click(F.br(.tag_add, 0));
    try f.menuItem("Green");
    try f.key(.digit5);
    try testing.expect(lb.tagged(&f.v.lv_br, 3, lb.itemId(rev)) and !lb.tagged(&f.v.lv_br, 4, lb.itemId(rev)));
    // Green now shows in the sidebar; Orange (unused) does not
    try testing.expect(f.v.findNode(F.br(.cat, @intFromEnum(lb.Cat.green))) != null);
    try testing.expect(f.v.findNode(F.br(.cat, @intFromEnum(lb.Cat.orange))) == null);
    try f.click(F.br(.cat, @intFromEnum(lb.Cat.favorites)));
    var tb: [16][]const u8 = undefined;
    const fav = f.titles(&tb);
    try testing.expectEqual(@as(usize, 1), fav.len);
    try testing.expectEqualStrings("Reverb", fav[0]);
    // 0 clears every collection
    try f.click(.{ .browser_row = f.indexOf("Reverb").? });
    try f.key(.digit0);
    try testing.expect(!lb.tagged(&f.v.lv_br, 0, lb.itemId(rev)) and !lb.tagged(&f.v.lv_br, 3, lb.itemId(rev)));
}

test "D117 leftovers: Places folder is a tree; columns menu; sort by a column" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try feed(&f);
    lb.addFolder(&f.v, "/tmp/My Sounds/");
    try testing.expectEqual(lb.Cat.folder, f.v.lv_br.cat);
    try f.frame();
    try testing.expect(f.v.findNode(F.br(.place, 0)) != null);
    var tb: [16][]const u8 = undefined;
    // the folder's own entries: the subfolder first, its files hidden until it opens
    var ts = f.titles(&tb);
    try testing.expectEqual(@as(usize, 2), ts.len);
    try testing.expectEqualStrings("Loops", ts[0]);
    try testing.expectEqualStrings("notes.mid", ts[1]);
    try f.click(.{ .browser_row = f.indexOf("Loops").? });
    ts = f.titles(&tb);
    try testing.expectEqual(@as(usize, 4), ts.len);
    try testing.expectEqualStrings("big.wav", ts[1]); // A–Z inside the folder
    try testing.expectEqualStrings("kick.wav", ts[2]);
    // "…" ▸ Size: the column appears; a click on its header sorts by size, again descending
    try f.click(F.br(.cols, 0));
    try f.menuItem("Size");
    try testing.expect(f.v.findNode(F.br(.sort, @intFromEnum(lb.Col.size))) != null);
    try f.click(F.br(.sort, @intFromEnum(lb.Col.size)));
    ts = f.titles(&tb);
    try testing.expectEqualStrings("kick.wav", ts[1]);
    try testing.expectEqualStrings("big.wav", ts[2]);
    try f.click(F.br(.sort, @intFromEnum(lb.Col.size)));
    try testing.expect(f.v.lv_br.desc);
    ts = f.titles(&tb);
    try testing.expectEqualStrings("big.wav", ts[1]);
    // a file outside the folder is not listed
    for (ts) |x| try testing.expect(!std.mem.eql(u8, x, "elsewhere.wav"));
    // right-click ▸ Remove from Sidebar
    try f.clickN(F.br(.place, 0), 1, true);
    try f.menuItem("Remove from Sidebar");
    try testing.expectEqual(@as(usize, 0), f.v.lv_br.folders.items.len);
    try testing.expect(f.v.lv_br.cat != .folder);
}

test "D117 leftovers: browser prefs are written and read back (the next launch)" {
    const gpa = testing.allocator;
    // a scratch prefs folder (never the user's): $TMPDIR/3daw-lb-prefs-<clock>
    var pb: [512]u8 = undefined;
    const base = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    const dir = try std.fmt.bufPrint(&pb, "{s}/3daw-lb-prefs-{d}", .{ std.mem.trimEnd(u8, base, "/"), core.rt.clockNs(8) });
    var fb: [600]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&fb, "{s}/browser.zon", .{dir});
    var db: [520]u8 = undefined;
    const dirz = try std.fmt.bufPrintZ(&db, "{s}", .{dir});
    defer {
        _ = std.c.unlink(file.ptr);
        _ = std.c.rmdir(dirz.ptr);
    }
    {
        var f = F.init(gpa) catch return error.SkipZigTest;
        defer f.deinit();
        lb.loadPrefs(&f.v, dir); // nothing there yet
        try feed(&f);
        lb.addFolder(&f.v, "/tmp/My Sounds");
        try f.frame();
        lb.toggleTag(&f.v, f.v.ws.browser.items.items[f.indexOf("kick.wav").?], 1); // Orange
        lb.toggleTag(&f.v, f.v.ws.browser.items.items[f.indexOf("Glass Keys").?], 0); // Favorites
        f.v.lv_br.cols = 0b1010; // Type, Size
        f.v.lv_br.sort = .size;
        f.v.lv_br.desc = true;
        lb.setPlugGroup(&f.v, .kind); // D156: remembered too
        lb.autosave(&f.v, true);
    }
    var f = F.init(gpa) catch return error.SkipZigTest;
    defer f.deinit();
    lb.loadPrefs(&f.v, dir);
    try feed(&f);
    const s = &f.v.lv_br;
    try testing.expectEqual(@as(usize, 1), s.folders.items.len);
    try testing.expectEqualStrings("/tmp/My Sounds", s.folders.items[0]);
    try testing.expectEqual(@as(u8, 0b1010), s.cols);
    try testing.expectEqual(lb.Col.size, s.sort);
    try testing.expect(s.desc);
    try testing.expectEqual(lb.PlugGroup.kind, s.plug_group);
    try testing.expect(lb.tagged(s, 1, lb.itemId(f.v.ws.browser.items.items[f.indexOf("kick.wav").?])));
    try testing.expect(lb.tagged(s, 0, lb.itemId(f.v.ws.browser.items.items[f.indexOf("Glass Keys").?])));
    try testing.expect(!lb.tagged(s, 0, lb.itemId(f.v.ws.browser.items.items[f.indexOf("Reverb").?])));
}

test "D117 leftovers: clip colour view mode of its own; Session Record and Nudge requests" {
    var f = F.init(testing.allocator) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const tr = &f.p.tracks.items[0];
    const c = &tr.clips.items[0];
    try testing.expectEqual(core.ViewMode.clip_colour, f.v.clipMode(&f.p, tr, c));
    const pm = f.p.view_mode;
    try f.key(.v);
    try testing.expectEqual(core.ViewMode.rainbow, f.v.clipMode(&f.p, tr, c));
    try testing.expectEqual(pm, f.p.view_mode); // the project's mode is the other workspaces'
    // Session Record: one request, for the selected scene (none selected = the first)
    f.other.clearRetainingCapacity();
    try f.click(.{ .live = .{ .kind = .session_rec } });
    try testing.expect(for (f.other.items) |r| {
        if (r == .session and r.session == .session_record) break true;
    } else false);
    // Back to Arrangement lights while a track plays the session
    var meters = [_]T.Meter{.{ .sess = .{ .on = true } }};
    f.st.meters = &meters;
    try f.frame();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var first = true;
    try lu.writeTree(&f.v, &aw.writer, &first, .{}, f.v.layout(), &f.p);
    const at = std.mem.indexOf(u8, aw.written(), "\"transport.back_to_arr\"") orelse return error.NoNode;
    const rest = aw.written()[at..@min(aw.written().len, at + 400)];
    try testing.expect(std.mem.indexOf(u8, rest, "\"checked\":true") != null);
}
