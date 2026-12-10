//! D121: track reordering and group tracks as in Live, driven like a user (pointer drags on
//! track titles, ⌘G / ⇧⌘G, the fold triangle) in several workspaces: 3DAW Default (headers on
//! the left), Arrange + Session (D117, headers on the right; its Session view), Edit + Mix (its
//! mixer). Edits go through a History with the UI's coalesce keys, ⌘G through core.tracks.group
//! as appcore does, so "one undo step" is checked as the app would see it.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const lh = @import("live_hdr_ui.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Id = core.Id;
const TR = core.tracks;

const Applier = struct {
    gpa: std.mem.Allocator,
    p: *core.Project,
    h: *core.History,
    key: u64,
    pub fn apply(s: Applier, c: core.Command) !core.project.Applied {
        return s.h.do(s.gpa, s.p, c, s.key);
    }
    pub fn project(s: Applier) *const core.Project {
        return s.p;
    }
};

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History = .{},
    v: View,
    st: T.Status = .{},
    t: [5]Id = undefined,
    ret: Id = 0,
    main: Id = 0,
    steps: u64 = 0,
    at: [2]f32 = .{ 0, 0 },

    fn init(gpa: std.mem.Allocator, preset: []const u8, n_extra: usize) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        var f: F = .{ .gpa = gpa, .p = undefined, .v = undefined };
        f.main = try core.project.ensureMain(&p, gpa);
        for (0..5 + n_extra) |i| {
            var b: [16]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0x3a7af2 + @as(u32, @intCast(i)) * 0x101000, .index = @intCast(i) } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = @as(core.Tick, @intCast(i)) * tpq, .length = 4 * tpq, .name = core.Name.from("Audio") } });
            if (i < 5) f.t[i] = t;
        }
        f.ret = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A Reverb"), .index = @intCast(5 + n_extra) } })).created;
        _ = try p.apply(gpa, .{ .set_track_role = .{ .track = f.ret, .role = .ret } });
        var v = try View.init(gpa, tk.defaults());
        v.resize(1512, 982, 2);
        av.setDirs(&v, presetsDir(), null);
        av.openShipped(&v);
        _ = try av.openPreset(&v, preset);
        f.p = p;
        f.v = v;
        return f;
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, f.st, .{});
        const out = try f.gpa.alloc(T.Request, reqs.len);
        defer f.gpa.free(out);
        @memcpy(out, reqs);
        // group_track carries a slice into View memory: copy it before the next update
        var ids: std.ArrayList(Id) = .empty;
        defer ids.deinit(f.gpa);
        for (out) |r| if (r == .group_track) try ids.appendSlice(f.gpa, r.group_track.tracks);
        f.v.requests.clearRetainingCapacity();
        var last: u64 = 0;
        for (out) |r| switch (r) {
            .edit => |e| {
                if (e.coalesce == 0 or e.coalesce != last) f.steps += 1;
                last = e.coalesce;
                _ = try f.h.do(f.gpa, &f.p, e.cmd, e.coalesce);
            },
            .group_track => {
                f.steps += 1;
                _ = try TR.group(Applier{ .gpa = f.gpa, .p = &f.p, .h = &f.h, .key = 0x4d34_0000 + f.steps }, f.gpa, ids.items);
            },
            .undo => _ = try f.h.undo(f.gpa, &f.p),
            else => {},
        };
    }
    fn centre(f: *F, t: view.Target) ?[2]f32 {
        const n = f.v.findNode(t) orelse return null;
        const r = n.rect.intersect(n.clip);
        if (r.w <= 0 or r.h <= 0) return null;
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn click(f: *F, t: view.Target, mods: T.Mods) !void {
        try f.frame();
        const c = f.centre(t) orelse return error.NoNode;
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    /// Press `from`'s title, move to (x, y) in steps (a frame between), check, release.
    fn dragTo(f: *F, from: view.Target, x: f32, y: f32) !void {
        try f.press(from);
        try f.moveTo(x, y);
        try f.release(x, y);
    }
    fn press(f: *F, from: view.Target) !void {
        try f.frame();
        const c = f.centre(from) orelse return error.NoNode;
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
        try f.frame();
        f.at = c;
    }
    fn moveTo(f: *F, x: f32, y: f32) !void {
        for (1..6) |k| {
            const u: f32 = @as(f32, @floatFromInt(k)) / 5;
            try f.v.inject(.{ .pointer_move = .{ .x = f.at[0] + (x - f.at[0]) * u, .y = f.at[1] + (y - f.at[1]) * u } });
            try f.frame();
        }
        f.at = .{ x, y };
    }
    fn release(f: *F, x: f32, y: f32) !void {
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
        try f.frame();
    }
    /// y in the arrangement row of `id` at fraction `u` (0 top … 1 bottom); x on its header.
    fn rowAt(f: *F, id: Id, u: f32) [2]f32 {
        const L = f.v.layout();
        const r = f.v.trackRow(L, f.p.trackIndex(id).?);
        const c = f.centre(.{ .track_header = id }) orelse .{ L.headers.x + 20, r.y };
        return .{ c[0], r.y + r.h * u };
    }
    fn names(f: *F, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (f.p.tracks.items, 0..) |t, k| {
            if (k > 0) w.writeAll(" ") catch {};
            for (0..f.p.trackDepth(t.id)) |_| w.writeAll(">") catch {};
            w.writeAll(t.name.slice()) catch {};
        }
        return w.buffered();
    }
    fn swapMain(f: *F) !void {
        const t = av.tree(&f.v);
        _ = try av.apply(&f.v, t.find("main").?, .swap);
        try f.frame();
        try f.frame();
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

test "D121 drag a track header (3DAW Default, headers left): drop line, reorder, one undo step" {
    var f = F.init(testing.allocator, "3daw_default", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("T0 T1 T2 T3 T4 A Reverb Main", f.names(&b));
    try testing.expect(!f.v.layout().hdr_right);
    try f.press(.{ .track_header = f.t[0] });
    const to = f.rowAt(f.t[2], 0.85);
    try f.moveTo(to[0], to[1]);
    try testing.expect(f.v.drag == .track_move);
    try testing.expect(f.v.tm.line.h > 0 and f.v.tm.line.w > 100); // the drop line
    try testing.expectEqual(@as(usize, f.p.trackIndex(f.t[3]).?), f.v.tm.drop.?.gap);
    const steps0 = f.h.undo_stack.items.len;
    try f.release(to[0], to[1]);
    try testing.expectEqualStrings("T1 T2 T0 T3 T4 A Reverb Main", f.names(&b));
    try testing.expectEqual(steps0 + 1, f.h.undo_stack.items.len); // one undo step
    try testing.expect(f.v.tm.line.h == 0); // gone after the drop
    try f.key(.z, .{ .cmd = true });
    try testing.expectEqualStrings("T0 T1 T2 T3 T4 A Reverb Main", f.names(&b));
    // a click without a drag only selects
    try f.click(.{ .track_header = f.t[3] }, .{});
    try testing.expectEqual(f.t[3], f.v.sel_track.?);
    try testing.expectEqualStrings("T0 T1 T2 T3 T4 A Reverb Main", f.names(&b));
}

test "D121 several selected tracks (Arrange + Session, headers right): non-adjacent close up (Live §18.2)" {
    var f = F.init(testing.allocator, "arrange_session", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    try testing.expect(f.v.layout().hdr_right);
    var b: [256]u8 = undefined;
    try f.click(.{ .track_header = f.t[0] }, .{});
    try f.click(.{ .track_header = f.t[3] }, .{ .cmd = true });
    try testing.expectEqual(@as(u8, 2), f.v.lh.sel_n);
    // pressing a selected title keeps both selected; drag them above T2
    const to = f.rowAt(f.t[2], 0.1);
    try f.dragTo(.{ .track_header = f.t[3] }, to[0], to[1]);
    try testing.expectEqualStrings("T1 T0 T3 T2 T4 A Reverb Main", f.names(&b));
    try testing.expectEqual(@as(u8, 2), f.v.lh.sel_n); // the selection stays
    // pressing a selected title without dragging selects just that one
    try f.click(.{ .track_header = f.t[0] }, .{});
    try testing.expectEqual(@as(u8, 1), f.v.lh.sel_n);
}

test "D121 returns stay among returns, tracks above them, Main never moves" {
    var f = F.init(testing.allocator, "arrange_session", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    var b: [256]u8 = undefined;
    const r2 = (try f.p.apply(f.gpa, .{ .add_track = .{ .name = core.Name.from("B Delay"), .index = 6 } })).created;
    _ = try f.p.apply(f.gpa, .{ .set_track_role = .{ .track = r2, .role = .ret } });
    try f.frame();
    try testing.expectEqualStrings("T0 T1 T2 T3 T4 A Reverb B Delay Main", f.names(&b));
    // a track dropped on a return lands at the end of the tracks
    var to = f.rowAt(f.ret, 0.5);
    try f.dragTo(.{ .track_header = f.t[0] }, to[0], to[1]);
    try testing.expectEqualStrings("T1 T2 T3 T4 T0 A Reverb B Delay Main", f.names(&b));
    // a return dropped among the tracks lands first among the returns
    to = f.rowAt(f.t[1], 0.2);
    try f.dragTo(.{ .track_header = r2 }, to[0], to[1]);
    try testing.expectEqualStrings("T1 T2 T3 T4 T0 B Delay A Reverb Main", f.names(&b));
    // Main does not drag
    to = f.rowAt(f.t[1], 0.2);
    try f.dragTo(.{ .track_header = f.main }, to[0], to[1]);
    try testing.expectEqualStrings("T1 T2 T3 T4 T0 B Delay A Reverb Main", f.names(&b));
}

test "D121 ⌘G groups the selection where the topmost track was, ⇧⌘G ungroups (Live §18.3)" {
    var f = F.init(testing.allocator, "3daw_default", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    var b: [256]u8 = undefined;
    try f.click(.{ .track_header = f.t[1] }, .{});
    try f.click(.{ .track_header = f.t[3] }, .{ .cmd = true });
    const s0 = f.h.undo_stack.items.len;
    try f.key(.g, .{ .cmd = true });
    try testing.expectEqualStrings("T0 Group >T1 >T3 T2 T4 A Reverb Main", f.names(&b));
    try testing.expectEqual(s0 + 1, f.h.undo_stack.items.len); // one undo step
    const g = f.p.tracks.items[1].id;
    try testing.expectEqual(core.project.TrackRole.group, f.p.tracks.items[1].role);
    // the group's header has its own controls (mute / activator, solo, volume, pan) and a fold triangle
    try f.frame();
    for ([_]view.Target{ .{ .mute = g }, .{ .solo = g }, .{ .gain = g }, .{ .pan = g }, .{ .fold = g } }) |tg| try testing.expect(f.v.findNode(tg) != null);
    // nest: group the group and T0
    try f.click(.{ .track_header = f.t[0] }, .{});
    try f.click(.{ .track_header = g }, .{ .cmd = true });
    try f.key(.g, .{ .cmd = true });
    try testing.expectEqualStrings("Group >T0 >Group >>T1 >>T3 T2 T4 A Reverb Main", f.names(&b));
    // ⇧⌘G on the outer group: members stay in place, one level up
    const outer = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = outer }, .{});
    try f.key(.g, .{ .cmd = true, .shift = true });
    try testing.expectEqualStrings("T0 Group >T1 >T3 T2 T4 A Reverb Main", f.names(&b));
    // ⇧⌘G on a member: out of its group, after it
    try f.click(.{ .track_header = f.t[1] }, .{});
    try f.key(.g, .{ .cmd = true, .shift = true });
    try testing.expectEqualStrings("T0 Group >T3 T1 T2 T4 A Reverb Main", f.names(&b));
    // returns and Main cannot be grouped
    try f.click(.{ .track_header = f.ret }, .{});
    const n = f.p.tracks.items.len;
    try f.key(.g, .{ .cmd = true });
    try testing.expectEqual(n, f.p.tracks.items.len);
}

test "D121 drag into a group (onto its title), inside it, out of it; a group moves with its members" {
    var f = F.init(testing.allocator, "arrange_session", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    var b: [256]u8 = undefined;
    try f.click(.{ .track_header = f.t[1] }, .{});
    try f.click(.{ .track_header = f.t[2] }, .{ .shift = true });
    try f.key(.g, .{ .cmd = true });
    try testing.expectEqualStrings("T0 Group >T1 >T2 T3 T4 A Reverb Main", f.names(&b));
    const g = f.p.tracks.items[1].id;
    // onto the middle of the group's title: into it (the group is outlined), at its end
    try f.press(.{ .track_header = f.t[4] });
    var to = f.rowAt(g, 0.5);
    try f.moveTo(to[0], to[1]);
    try testing.expectEqual(g, f.v.tm.into);
    try f.release(to[0], to[1]);
    try testing.expectEqualStrings("T0 Group >T1 >T2 >T4 T3 A Reverb Main", f.names(&b));
    // between two members: inside, there (the line is indented)
    try f.press(.{ .track_header = f.t[0] });
    to = f.rowAt(f.t[2], 0.2);
    try f.moveTo(to[0], to[1]);
    try testing.expect(f.v.tm.drop.?.parent == g);
    const indented = f.v.tm.line.x;
    try f.release(to[0], to[1]);
    try testing.expectEqualStrings("Group >T1 >T0 >T2 >T4 T3 A Reverb Main", f.names(&b));
    // out: above the top-level T3
    try f.press(.{ .track_header = f.t[0] });
    to = f.rowAt(f.t[3], 0.2);
    try f.moveTo(to[0], to[1]);
    try testing.expect(f.v.tm.drop.?.parent == core.project.none);
    try testing.expect(f.v.tm.line.x < indented);
    try f.release(to[0], to[1]);
    try testing.expectEqualStrings("Group >T1 >T2 >T4 T0 T3 A Reverb Main", f.names(&b));
    // the group with its members, below T3
    to = f.rowAt(f.t[3], 0.9);
    try f.dragTo(.{ .track_header = g }, to[0], to[1]);
    try testing.expectEqualStrings("T0 T3 Group >T1 >T2 >T4 A Reverb Main", f.names(&b));
    // a group is not dropped into itself
    try f.press(.{ .track_header = g });
    to = f.rowAt(f.t[2], 0.2);
    try f.moveTo(to[0], to[1]);
    try testing.expect(f.v.tm.drop == null);
    try f.release(to[0], to[1]);
    try testing.expectEqualStrings("T0 T3 Group >T1 >T2 >T4 A Reverb Main", f.names(&b));
}

test "D121 fold a group: members hidden, the group lane shows their clips; half-lit solo" {
    var f = F.init(testing.allocator, "arrange_session", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    try f.click(.{ .track_header = f.t[1] }, .{});
    try f.click(.{ .track_header = f.t[2] }, .{ .shift = true });
    try f.key(.g, .{ .cmd = true });
    const g = f.p.tracks.items[1].id;
    try f.frame();
    try testing.expectEqual(@as(u32, 2), f.v.tm.overview_bars); // open: the overview too (§18.3)
    try f.click(.{ .fold = g }, .{});
    try f.frame();
    try testing.expect(f.v.findNode(.{ .track_header = f.t[1] }) == null);
    try testing.expectEqual(@as(u32, 2), f.v.tm.overview_bars); // folded: the members' clips in its lane
    // dropping onto a folded group lands after its (hidden) members
    try f.press(.{ .track_header = f.t[0] });
    const to = f.rowAt(g, 0.9);
    try f.moveTo(to[0], to[1]);
    try testing.expectEqual(@as(usize, 4), f.v.tm.drop.?.gap);
    try f.release(to[0], to[1]);
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("Group >T1 >T2 T0 T3 T4 A Reverb Main", f.names(&b));
    try f.click(.{ .fold = g }, .{});
    try testing.expect(f.v.findNode(.{ .track_header = f.t[1] }) != null);
    // a soloed member: the group's Solo shows half lit (the engine keeps the group audible)
    _ = try f.p.apply(f.gpa, .{ .set_track_solo = .{ .track = f.t[1], .on = true } });
    try testing.expect(@import("trackorg_ui.zig").soloInside(&f.p, &f.p.tracks.items[0]));
    try testing.expect(!@import("trackorg_ui.zig").soloInside(&f.p, &f.p.tracks.items[3]));
}

test "D121 mixer (Edit + Mix): drag strip titles, into a group; folded members hide" {
    var f = F.init(testing.allocator, "edit_mix", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    try f.click(.{ .track_header = f.t[3] }, .{});
    try f.click(.{ .track_header = f.t[4] }, .{ .shift = true });
    try f.key(.g, .{ .cmd = true });
    const g = f.p.tracks.items[3].id;
    try f.swapMain();
    var b: [256]u8 = undefined;
    try testing.expectEqualStrings("T0 T1 T2 Group >T3 >T4 A Reverb Main", f.names(&b));
    try testing.expect(f.v.findNode(.{ .strip_title = f.t[0] }) != null);
    // T2 to the left of T0
    const t0 = f.v.findNode(.{ .strip_title = f.t[0] }).?.rect;
    try f.dragTo(.{ .strip_title = f.t[2] }, t0.x + 5, t0.y + t0.h / 2);
    try testing.expectEqualStrings("T2 T0 T1 Group >T3 >T4 A Reverb Main", f.names(&b));
    // T1 onto the group's strip title: into the group
    const gr = f.v.findNode(.{ .strip_title = g }).?.rect;
    try f.dragTo(.{ .strip_title = f.t[1] }, gr.x + gr.w / 2, gr.y + gr.h / 2);
    try testing.expectEqualStrings("T2 T0 Group >T3 >T4 >T1 A Reverb Main", f.names(&b));
    // folded in the arrangement: the members' strips go from the mixer too
    _ = try f.v.folded.put(f.gpa, g, {});
    try f.frame();
    try f.frame();
    try testing.expect(f.v.findNode(.{ .strip_title = f.t[3] }) == null);
    try testing.expect(f.v.findNode(.{ .strip_title = g }) != null);
}

test "D121 Session view (Arrange + Session, Tab): drag column titles" {
    var f = F.init(testing.allocator, "arrange_session", 0) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    try f.swapMain();
    var b: [256]u8 = undefined;
    const t0 = (f.v.findNode(.{ .strip_title = f.t[0] }) orelse return error.NoSessionTitle).rect;
    try f.dragTo(.{ .strip_title = f.t[4] }, t0.x + 4, t0.y + t0.h / 2);
    try testing.expectEqualStrings("T4 T0 T1 T2 T3 A Reverb Main", f.names(&b));
}

test "D121 dragging near the bottom edge scrolls the arrangement" {
    var f = F.init(testing.allocator, "3daw_default", 30) catch return error.SkipZigTest;
    defer f.deinit();
    try f.frame();
    const L = f.v.layout();
    try testing.expectEqual(@as(f32, 0), f.v.scroll_y);
    const c = lh.scrollL(&f.v, L).headers;
    try f.press(.{ .track_header = f.t[0] });
    try f.moveTo(c.x + 30, c.y + c.h - 4);
    for (0..20) |_| try f.frame(); // resting at the edge keeps scrolling
    try testing.expect(f.v.scroll_y > 100);
    try testing.expect(f.v.tm.drop != null);
    try f.release(c.x + 30, c.y + c.h - 4);
    try testing.expect(f.p.trackIndex(f.t[0]).? > 5); // dropped further down the list
}
