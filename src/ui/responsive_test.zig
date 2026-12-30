//! D96 size and resize tests: every shipped workspace preset (its panels and tools) laid out
//! headless at a ladder of window sizes, and through a live-resize drag, checked on the MCP tree:
//!   - no visible node of size 0, none outside the window;
//!   - no two interactive nodes of one panel covering each other;
//!   - no interactive node under 12 pt (the hit-target floor used since the UX audit; how many
//!     are under 24 pt is printed as a metric);
//!   - text ellipsizes instead of spilling (the kit clips; nodes outside the window catch spills);
//!   - a resize drag ends where it started: the tree after going 1440 → 800 → 1440 in steps equals
//!     the tree before (no layout jumps that stick, no stale state).
//! Golden snapshots: `docs/ux/responsive/golden/<preset>-<w>x<h>.txt` hold each area's and each
//! top-level control's rect at the key sizes; a run compares against them and
//! `RESPONSIVE_GOLDEN=1 zig build test-ui` rewrites them.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;

pub const Size = struct { w: f32, h: f32, name: []const u8 };

/// min, narrow, default, wide, very wide, tall, short
pub const ladder = [_]Size{
    .{ .w = 800, .h = 500, .name = "min" },
    .{ .w = 1024, .h = 640, .name = "narrow" },
    .{ .w = 1440, .h = 900, .name = "default" },
    .{ .w = 1920, .h = 1080, .name = "wide" },
    .{ .w = 2560, .h = 1440, .name = "xl" },
    .{ .w = 1024, .h = 1400, .name = "tall" },
    .{ .w = 1600, .h = 560, .name = "short" },
};
/// Sizes with golden snapshots.
const golden_sizes = [_]usize{ 1, 2, 4 };

const CONTAINERS = [_][]const u8{ "panel", "lane", "grid", "scroll_area", "track", "track_header", "ruler", "region", "window", "toolbar", "area", "group", "list", "editor" };
const SMALL_OK = [_][]const u8{ "handle", "separator", "meter" };

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    track: core.Id = 0,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        var f: F = .{ .gpa = gpa, .p = p, .v = undefined };
        const names = [_][]const u8{ "Drums", "Bass", "Vox with a rather long track name", "Pad" };
        for (names, 0..) |nm, i| {
            const t = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(nm), .color = 0x4c9bff } })).created;
            _ = try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = core.Name.from("a") } });
            _ = try f.p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 8 * tpq, .offset = 48_000, .name = core.Name.from("b") } });
            if (i == 2) {
                f.track = t;
                for ([_]core.project.DeviceKind{ .eq, .compressor, .reverb, .tune }) |k|
                    _ = try f.p.apply(gpa, .{ .add_device = .{ .track = t, .kind = k } });
            }
        }
        const m = (try f.p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .color = 0xffd23f, .kind = .midi } })).created;
        _ = try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 0, .length = 8 * tpq, .name = core.Name.from("Keys 1") } });
        f.v = try View.init(gpa, tk.defaults());
        f.v.resize(1440, 900, 2);
        return f;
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
    fn settle(f: *F) !void {
        for (0..3) |_| try f.frame();
    }
    fn tree(f: *F) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(f.gpa);
        errdefer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{});
        return aw.toOwnedSlice();
    }
};

fn presetsDir() ?[]const u8 {
    for ([_][]const u8{ "design/presets", "../../design/presets" }) |d| {
        var b: [256]u8 = undefined;
        const z = std.fmt.bufPrint(&b, "{s}/edit-mix.zon", .{d}) catch continue;
        if (av.readFileZ(testing.allocator, z)) |src| {
            testing.allocator.free(src);
            return d;
        } else |_| {}
    }
    return null;
}

fn isAny(s: []const u8, set: []const []const u8) bool {
    for (set) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

fn num(v: std.json.Value) f32 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |x| @floatCast(x),
        else => 0,
    };
}

pub const Report = struct {
    zero: usize = 0,
    outside: usize = 0,
    tiny: usize = 0,
    under24: usize = 0,
    overlap: usize = 0,
    /// D167: value controls drawn as a glyph (too narrow for their value); each still a ≥ 12 pt
    /// target (`tiny` counts the ones that are not).
    collapsed: usize = 0,
    first: [4][160]u8 = undefined,
    first_len: [4]usize = .{ 0, 0, 0, 0 },

    fn note(r: *Report, which: usize, comptime fmt: []const u8, args: anytype) void {
        if (r.first_len[which] > 0) return;
        const s = std.fmt.bufPrint(&r.first[which], fmt, args) catch return;
        r.first_len[which] = s.len;
    }
    pub fn msg(r: *const Report, which: usize) []const u8 {
        return r.first[which][0..r.first_len[which]];
    }
};

/// The looks-pass checks on one tree.
pub fn check(gpa: std.mem.Allocator, tree_json: []const u8) !Report {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, tree_json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const win = root.get("window").?.object;
    const W = num(win.get("w").?);
    const H = num(win.get("h").?);
    var r: Report = .{};
    var acts_buf: [4096]struct { id: []const u8, b: [4]f32 } = undefined;
    var n_acts: usize = 0;
    for (root.get("nodes").?.array.items) |nv| {
        const n = nv.object;
        const st = n.get("states") orelse continue;
        const vis = st.object.get("visible") orelse continue;
        if (vis != .bool or !vis.bool) continue;
        if (st.object.get("glyph")) |cv| if (cv == .bool and cv.bool) {
            r.collapsed += 1;
        };
        const id = n.get("id").?.string;
        const b = n.get("bounds").?.array.items;
        const x = num(b[0]);
        const y = num(b[1]);
        const w = num(b[2]);
        const h = num(b[3]);
        if (w <= 0 or h <= 0) {
            r.zero += 1;
            r.note(0, "{s}", .{id});
            continue;
        }
        // devices scrolled past the end of the rack (a horizontal scroller that clips them) are
        // exempt; the rack itself is checked
        const in_rack = std.mem.startsWith(u8, id, "device_panel.device.");
        if (!in_rack and (x < -1 or y < -1 or x + w > W + 1 or y + h > H + 1)) {
            r.outside += 1;
            r.note(1, "{s} [{d:.0},{d:.0},{d:.0},{d:.0}]", .{ id, x, y, w, h });
        }
        const role = if (n.get("role")) |rv| rv.string else "";
        const acts = n.get("actions") orelse continue;
        if (acts != .array or acts.array.items.len == 0 or isAny(role, &CONTAINERS) or isAny(role, &SMALL_OK)) continue;
        // 3MAGIC map tiles are drawn content (isometric tiles overlap by design and scale with
        // the grid), not controls; the grid area itself is checked
        if (std.mem.startsWith(u8, id, "magic.tile.")) continue;
        if (n_acts < acts_buf.len and !in_rack) {
            acts_buf[n_acts] = .{ .id = id, .b = .{ x, y, w, h } };
            n_acts += 1;
        }
        if (@min(w, h) < 12) {
            r.tiny += 1;
            r.note(2, "{s} {d:.0}x{d:.0}", .{ id, w, h });
        } else if (@min(w, h) < 24) r.under24 += 1;
    }
        // interactive nodes covering each other (more than 4 pt², not parent / child)
        for (acts_buf[0..n_acts], 0..) |a, i| for (acts_buf[i + 1 .. n_acts]) |c| {
            if (std.mem.startsWith(u8, a.id, c.id) or std.mem.startsWith(u8, c.id, a.id)) continue;
            // within one panel only (same first id segment): across panels it is layering (⌘K,
            // dialogs, menus and floats over the panels below), not a layout fault
            const pa = a.id[0 .. std.mem.indexOfScalar(u8, a.id, '.') orelse a.id.len];
            const pc = c.id[0 .. std.mem.indexOfScalar(u8, c.id, '.') orelse c.id.len];
            if (!std.mem.eql(u8, pa, pc)) continue;
            // the clip-gain line lies on its clip by design (Edit + Mix)
            if (std.mem.endsWith(u8, a.id, ".gain") or std.mem.endsWith(u8, c.id, ".gain")) continue;
            const ix = @max(0, @min(a.b[0] + a.b[2], c.b[0] + c.b[2]) - @max(a.b[0], c.b[0]));
            const iy = @max(0, @min(a.b[1] + a.b[3], c.b[1] + c.b[3]) - @max(a.b[1], c.b[1]));
            if (ix * iy > 4) {
                r.overlap += 1;
                r.note(3, "{s} x {s}", .{ a.id, c.id });
            }
        };
    return r;
}

/// Areas and top-level controls (ids with at most one dot), one per line: the golden snapshot.
fn summary(gpa: std.mem.Allocator, tree_json: []const u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, tree_json, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (parsed.value.object.get("nodes").?.array.items) |nv| {
        const n = nv.object;
        const id = n.get("id").?.string;
        const role = if (n.get("role")) |rv| rv.string else "";
        const top = std.mem.count(u8, id, ".") <= 1;
        if (!(std.mem.eql(u8, role, "area") or (top and (std.mem.startsWith(u8, id, "transport.") or std.mem.startsWith(u8, id, "workspace."))))) continue;
        const st = n.get("states").?.object.get("visible").?;
        if (st != .bool or !st.bool) continue;
        const b = n.get("bounds").?.array.items;
        try out.writer.print("{s} {d:.0} {d:.0} {d:.0} {d:.0}\n", .{ id, num(b[0]), num(b[1]), num(b[2]), num(b[3]) });
    }
    return out.toOwnedSlice();
}

fn goldenPath(buf: []u8, dir: []const u8, preset: []const u8, s: Size) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}-{d:.0}x{d:.0}.txt", .{ dir, preset, s.w, s.h });
}

fn writeFile(path: []const u8, data: []const u8) !void {
    var pb: [512]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&pb, "{s}", .{path});
    const fd = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    if (std.c.write(fd, data.ptr, data.len) != @as(isize, @intCast(data.len))) return error.WriteFailed;
}

fn goldenDir() ?[]const u8 {
    for ([_][]const u8{ "docs/ux/responsive/golden", "../../docs/ux/responsive/golden" }) |d| {
        var b: [256]u8 = undefined;
        const z = std.fmt.bufPrintZ(&b, "{s}", .{d}) catch continue;
        if (std.c.access(z, 0) == 0) return d;
    }
    return null;
}

test "D96 every shipped preset at every ladder size: nothing outside, nothing of size 0, targets ≥ 12 pt; goldens" {
    const pd = presetsDir() orelse return error.SkipZigTest;
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.setDirs(&f.v, pd, null);
    av.openShipped(&f.v);
    try f.frame();
    const rewrite = std.c.getenv("RESPONSIVE_GOLDEN") != null;
    const gdir = goldenDir();
    var fails: usize = 0;
    for (0..f.v.ws.list.items.len) |k| {
        av.switchTo(&f.v, k);
        f.v.sel_track = f.track;
        const pname = f.v.ws.list.items[k].id.slice();
        for (ladder, 0..) |s, si| {
            f.v.resize(s.w, s.h, 2);
            try f.settle();
            const tr = try f.tree();
            defer testing.allocator.free(tr);
            const r = try check(testing.allocator, tr);
            std.debug.print("[responsive] {s:<22} {s:<8} {d:>4.0}x{d:<4.0} zero {d} outside {d} tiny {d} (<24 pt {d}) overlap {d} glyphs {d} {s} {s} {s} {s}\n", .{ pname, s.name, s.w, s.h, r.zero, r.outside, r.tiny, r.under24, r.overlap, r.collapsed, r.msg(0), r.msg(1), r.msg(2), r.msg(3) });
            if (r.zero + r.outside + r.tiny + r.overlap > 0) fails += 1;
            if (gdir) |gd| if (std.mem.indexOfScalar(usize, &golden_sizes, si) != null) {
                const sum = try summary(testing.allocator, tr);
                defer testing.allocator.free(sum);
                var pb: [512]u8 = undefined;
                var nb: [64]u8 = undefined;
                const slug = std.fmt.bufPrint(&nb, "{s}", .{pname}) catch pname;
                for (@constCast(slug)) |*c| c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toLower(c.*) else '-';
                const path = try goldenPath(&pb, gd, slug, s);
                if (rewrite) try writeFile(path, sum) else if (av.readFileZ(testing.allocator, @ptrCast(try std.fmt.bufPrintZ(&nb, "{s}", .{path})))) |old| {
                    defer testing.allocator.free(old);
                    if (!std.mem.eql(u8, old, sum)) {
                        std.debug.print("[responsive] golden differs: {s} (RESPONSIVE_GOLDEN=1 rewrites)\n", .{path});
                        fails += 1;
                    }
                } else |_| {}
            };
        }
    }
    try testing.expectEqual(@as(usize, 0), fails);
}

test "D96 live resize: dragging the window 1440 → 800 → 1440 in steps leaves every preset as it was" {
    const pd = presetsDir() orelse return error.SkipZigTest;
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.setDirs(&f.v, pd, null);
    av.openShipped(&f.v);
    try f.frame();
    for (0..f.v.ws.list.items.len) |k| {
        av.switchTo(&f.v, k);
        f.v.sel_track = f.track;
        f.v.resize(1440, 900, 2);
        try f.settle();
        const before = try f.tree();
        defer testing.allocator.free(before);
        const steps = 16;
        for (0..2 * steps + 1) |i| {
            const u: f32 = @as(f32, @floatFromInt(if (i <= steps) i else 2 * steps - i)) / steps;
            const w = 1440 - u * (1440 - 800);
            const h = 900 - u * (900 - 500);
            f.v.resize(@round(w), @round(h), 2);
            try f.frame();
            const tr = try f.tree();
            defer testing.allocator.free(tr);
            const r = try check(testing.allocator, tr);
            if (r.zero + r.outside > 0) {
                std.debug.print("[responsive] {s} at {d:.0}x{d:.0} mid-drag: zero {d} outside {d} {s} {s}\n", .{ f.v.ws.list.items[k].id.slice(), w, h, r.zero, r.outside, r.msg(0), r.msg(1) });
                return error.TestUnexpectedResult;
            }
        }
        try f.settle();
        const after = try f.tree();
        defer testing.allocator.free(after);
        const sb = try summary(testing.allocator, before);
        defer testing.allocator.free(sb);
        const sa = try summary(testing.allocator, after);
        defer testing.allocator.free(sa);
        if (!std.mem.eql(u8, sb, sa)) {
            std.debug.print("[responsive] {s}: layout after the resize drag differs\n--- before\n{s}--- after\n{s}", .{ f.v.ws.list.items[k].id.slice(), sb, sa });
            return error.TestUnexpectedResult;
        }
    }
}

/// Panels and tools that are not a preset's default state, each opened in the default
/// workspace (and the instruments on their own tracks), checked at every ladder size.
const State = enum { piano, palette, collab, settings, session, mixer, drums, sampler, specimen, clip_view, clip_view_midi };

fn openState(f: *F, st: State, midi: core.Id, mclip: core.Id, inst: core.Id) !void {
    switch (st) {
        .piano => @import("piano_ui.zig").open(&f.v, &f.p, mclip),
        .palette => try f.v.inject(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } }),
        .collab => f.v.dialog = .collab,
        .settings => @import("presence_ui.zig").pointerDown(&f.v, .settings_button),
        .session, .mixer => {
            const t = av.tree(&f.v);
            const main = t.find("main") orelse return error.SkipZigTest;
            _ = try av.apply(&f.v, main, .{ .set_editor = if (st == .session) .session else .mixer });
        },
        .drums, .sampler, .specimen => f.v.sel_track = inst,
        .clip_view => { // a warped audio clip in the Clip View, gain envelope shown
            const c = f.p.tracks.items[0].clips.items[0].id;
            _ = try f.p.apply(f.gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .complex } });
            @import("clip_view_ui.zig").open(&f.v, &f.p, c);
            f.v.cv.env = .gain;
        },
        .clip_view_midi => { // a session MIDI clip: Clip / Notes (expanded) / Envelopes / Launch
            const scene = (try f.p.apply(f.gpa, .{ .add_scene = .{} })).created;
            const ct = (try f.p.apply(f.gpa, .{ .add_track = .{ .name = core.Name.from("Chords"), .kind = .midi } })).created;
            const sc = (try f.p.apply(f.gpa, .{ .add_session_clip = .{ .track = ct, .scene = scene, .name = core.Name.from("Chords") } })).created;
            _ = try f.p.apply(f.gpa, .{ .add_note = .{ .clip = sc, .tick = 0, .length = tpq, .key = 60 } });
            @import("piano_ui.zig").open(&f.v, &f.p, sc);
            f.v.cvm.expanded = true;
            f.v.pr.lane = .param;
            f.v.pr.param = .{ .owner = ct, .param = core.project.params.track_gain };
        },
    }
    _ = midi;

}

test "D96 panels and tools at every ladder size: piano roll, ⌘K, Collab, Settings, Session, Mixer, instruments, Clip View" {
    const pd = presetsDir() orelse return error.SkipZigTest;
    var fails: usize = 0;
    for (std.enums.values(State)) |st| {
        var f = try F.init(testing.allocator);
        defer f.deinit();
        av.setDirs(&f.v, pd, null);
        av.openShipped(&f.v);
        try f.frame();
        av.switchTo(&f.v, 0);
        f.v.sel_track = f.track;
        const midi = (try f.p.apply(f.gpa, .{ .add_track = .{ .name = core.Name.from("Inst"), .color = 0xff9f43, .kind = .midi } })).created;
        const mclip = (try f.p.apply(f.gpa, .{ .add_midi_clip = .{ .track = midi, .start = 0, .length = 8 * tpq, .name = core.Name.from("Inst 1") } })).created;
        switch (st) {
            .drums, .sampler, .specimen => _ = try f.p.apply(f.gpa, .{ .add_device = .{ .track = midi, .kind = switch (st) {
                .drums => .drums,
                .sampler => .sampler,
                else => .specimen,
            } } }),
            else => {},
        }
        try f.settle();
        try openState(&f, st, midi, mclip, midi);
        for (ladder) |s| {
            f.v.resize(s.w, s.h, 2);
            try f.settle();
            const tr = try f.tree();
            defer testing.allocator.free(tr);
            const r = try check(testing.allocator, tr);
            std.debug.print("[responsive] {s:<22} {s:<8} {d:>4.0}x{d:<4.0} zero {d} outside {d} tiny {d} (<24 pt {d}) overlap {d} glyphs {d} {s} {s} {s} {s}\n", .{ @tagName(st), s.name, s.w, s.h, r.zero, r.outside, r.tiny, r.under24, r.overlap, r.collapsed, r.msg(0), r.msg(1), r.msg(2), r.msg(3) });
            if (r.zero + r.outside + r.tiny + r.overlap > 0) fails += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), fails);
}

test "D96 dwell tooltip: a still pointer shows the control's name (MCP node \"tooltip\"); moving hides it; keyboard focus shows it too" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    f.v.project = &f.p;
    try f.frame();
    const play = f.v.findNode(.play) orelse return error.NotDrawn;
    const x = play.rect.x + play.rect.w / 2;
    const y = play.rect.y + play.rect.h / 2;
    try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
    for (0..10) |_| try f.frame();
    var tr = try f.tree();
    try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"tooltip\"") == null); // not yet
    testing.allocator.free(tr);
    for (0..20) |_| try f.frame();
    tr = try f.tree();
    try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"tooltip\",\"parent\":\"app\",\"role\":\"tooltip\",\"name\":\"Play\"") != null);
    testing.allocator.free(tr);
    // a move hides it
    try f.v.inject(.{ .pointer_move = .{ .x = x + 3, .y = y } });
    try f.frame();
    tr = try f.tree();
    try testing.expect(std.mem.indexOf(u8, tr, "\"id\":\"tooltip\"") == null);
    testing.allocator.free(tr);
    // keyboard: Tab walks the focus; on a control the tip follows it
    var shown = false;
    for (0..12) |_| {
        try f.v.inject(.{ .key = .{ .key = .tab, .mods = .{} } });
        for (0..30) |_| try f.frame();
        if (f.v.dwell.len > 0 and f.v.dwell.rect.w > 0) {
            shown = true;
            break;
        }
    }
    try testing.expect(shown);
    tr = try f.tree();
    defer testing.allocator.free(tr);
    try testing.expect(std.mem.indexOf(u8, tr, "\"role\":\"tooltip\"") != null);
    try testing.expect(std.mem.indexOf(u8, tr, "\"keyboard\":true") != null);
}

test "D168 the Export Audio dialog at every ladder size (one chooser open): inside the window, no tiny or overlapping controls; two columns from 660 pt" {
    const render = @import("render_ui.zig");
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try f.frame();
    var fails: usize = 0;
    for (ladder) |s| {
        f.v.resize(s.w, s.h, 2);
        try f.settle();
        render.open(&f.v, &f.p);
        f.v.render.menu = .rate; // the tallest pop-up
        try f.settle();
        const tr = try f.tree();
        defer testing.allocator.free(tr);
        const r = try check(testing.allocator, tr);
        const two = std.mem.indexOf(u8, tr, "\"columns\":2") != null;
        std.debug.print("[responsive] export-dialog          {s:<8} {d:>4.0}x{d:<4.0} zero {d} outside {d} tiny {d} overlap {d} columns {d} {s} {s} {s} {s}\n", .{ s.name, s.w, s.h, r.zero, r.outside, r.tiny, r.overlap, @as(u8, if (two) 2 else 1), r.msg(0), r.msg(1), r.msg(2), r.msg(3) });
        if (r.zero + r.outside + r.tiny + r.overlap > 0 or two != (s.w - 40 >= 620)) fails += 1;
        f.v.dialog = .none;
    }
    try testing.expectEqual(@as(usize, 0), fails);
}

test "D96 extreme resize (640x400, 720x900) and native window snap shortcuts + Alien Studio all-bubbles" {
    const pd = presetsDir() orelse return error.SkipZigTest;
    var f = try F.init(testing.allocator);
    defer f.deinit();
    av.setDirs(&f.v, pd, null);
    av.openShipped(&f.v);
    try f.frame();
    const extremes = [_]Size{
        .{ .w = 640, .h = 400, .name = "min-win" },
        .{ .w = 720, .h = 900, .name = "half-scr" },
        .{ .w = 1440, .h = 400, .name = "wide-flat" },
    };
    for (extremes) |s| {
        f.v.resize(s.w, s.h, 2);
        try f.settle();
        const tr = try f.tree();
        defer testing.allocator.free(tr);
        const r = try check(testing.allocator, tr);
        std.debug.print("[responsive] extreme {s:<9} {d:>4.0}x{d:<4.0} zero {d} outside {d} tiny {d} overlap {d} {s} {s} {s} {s}\n", .{ s.name, s.w, s.h, r.zero, r.outside, r.tiny, r.overlap, r.msg(0), r.msg(1), r.msg(2), r.msg(3) });
        try testing.expectEqual(@as(usize, 0), r.zero + r.outside + r.tiny + r.overlap);
    }
    // Window snap keyboard shortcuts: ⌃⌥← (left_half), ⌃⌥→ (right_half), ⌃⌥↩ (fill_toggle)
    const cases = [_]struct { key: T.Key, want: T.WindowSnap }{
        .{ .key = .left, .want = .left_half },
        .{ .key = .right, .want = .right_half },
        .{ .key = .enter, .want = .fill_toggle },
    };
    for (cases) |c| {
        try f.v.inject(.{ .key = .{ .key = c.key, .mods = .{ .ctrl = true, .alt = true } } });
        const reqs = f.v.update(&f.p, .{}, .{});
        var got: ?T.WindowSnap = null;
        for (reqs) |req| switch (req) {
            .window_snap => |ws| got = ws,
            else => {},
        };
        try testing.expectEqual(@as(?T.WindowSnap, c.want), got);
    }
    // Alien Studio emits aero_bubble_flag on controls/value fields; Studio Dark emits 0
    const draw = @import("draw.zig");
    const theme = @import("theme.zig");
    var store = theme.Store.init(testing.allocator, "design/tokens.json", "design/themes");
    defer store.deinit();
    f.v.resize(1440, 900, 2);
    try f.settle();
    var studio_bubbles: usize = 0;
    for (f.v.drawList()) |it| if ((it.kind & draw.aero_bubble_flag) != 0) {
        studio_bubbles += 1;
    };
    try testing.expectEqual(@as(usize, 0), studio_bubbles);
    if (store.load("alien-studio")) |alien_tok| {
        f.v.tok = alien_tok;
        try f.settle();
        var alien_bubbles: usize = 0;
        for (f.v.drawList()) |it| if ((it.kind & draw.aero_bubble_flag) != 0) {
            alien_bubbles += 1;
        };
        try testing.expect(alien_bubbles > 20);
    } else |_| {}
}
