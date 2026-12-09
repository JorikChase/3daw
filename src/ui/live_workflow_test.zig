//! docs/live-workflow.md: Live-style arrangement editing driven like a user (pointer + keys),
//! with every `arrange` request applied through core.arrange as one undo step.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const av = @import("areas_view.zig");
const wsp = @import("workspace.zig");
const arrsel = @import("arrsel_ui.zig");

const testing = std.testing;
const View = view.View;
const Name = core.Name;
const Tick = core.Tick;
const Id = core.Id;
const tpq = core.time.ticks_per_quarter;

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
    status: T.Status = .{},
    steps: u64 = 0,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        for (0..3) |i| {
            var b: [8]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})) } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq } });
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 8 * tpq, .offset = 48_000 } });
        }
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        v.arr.body_selects = true; // Live's clip grammar (on by default in the Arrange + Session layout)
        return .{ .gpa = gpa, .p = p, .v = v };
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const reqs = f.v.update(&f.p, f.status, .{});
        const out = try f.gpa.dupe(T.Request, reqs);
        defer f.gpa.free(out);
        for (out) |r| switch (r) {
            .edit => |e| {
                f.steps += 1;
                _ = try f.h.do(f.gpa, &f.p, e.cmd, 0);
            },
            .arrange => |a| {
                f.steps += 1;
                _ = try core.arrange.run(Applier{ .gpa = f.gpa, .p = &f.p, .h = &f.h, .key = 0xA000 + f.steps }, f.gpa, a);
            },
            .transport => |t| switch (t) {
                .set_loop => |l| {
                    f.status.loop_start = l.start;
                    f.status.loop_end = l.end;
                },
                .toggle_loop => f.status.loop_on = !f.status.loop_on,
                .locate => |x| f.status.playhead = x,
                else => {},
            },
            else => {},
        };
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn xy(f: *F, track: usize, t: Tick) [2]f32 {
        const L = f.v.layout();
        const row = f.v.trackRow(L, track);
        return .{ f.v.tickToX(L, t), row.y + row.h / 2 };
    }
    /// Press at (track a, time ta), drag to (track b, time tb), release.
    fn dragSel(f: *F, a: usize, ta: Tick, b: usize, tb: Tick, mods: T.Mods) !void {
        try f.frame(); // hit nodes of the current model (a user never clicks within one frame of an edit)
        const p0 = f.xy(a, ta);
        const p1 = f.xy(b, tb);
        try f.v.inject(.{ .pointer_down = .{ .x = p0[0], .y = p0[1], .mods = mods } });
        try f.v.inject(.{ .pointer_move = .{ .x = p1[0], .y = p1[1], .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = p1[0], .y = p1[1], .mods = mods } });
        try f.frame();
    }
    fn clickAt(f: *F, track: usize, t: Tick, mods: T.Mods) !void {
        try f.frame();
        const c = f.xy(track, t);
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.frame();
    }
    /// Click a clip's title bar (selects the clip, as in Live).
    fn clickTitle(f: *F, track: usize, t: Tick, mods: T.Mods) !void {
        try f.frame();
        const L = f.v.layout();
        const row = f.v.trackRow(L, track);
        const c = [2]f32{ f.v.tickToX(L, t), row.y + 6 };
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.frame();
    }
    fn clipsOn(f: *F, track: usize) usize {
        return f.p.tracks.items[track].clips.items.len;
    }
    fn endOf(f: *F, track: usize) Tick {
        var e: Tick = 0;
        for (f.p.tracks.items[track].clips.items) |c| e = @max(e, c.start + c.length);
        return e;
    }
};

const cmd: T.Mods = .{ .cmd = true };
const cmd_shift: T.Mods = .{ .cmd = true, .shift = true };

test "Live workflow: lane drag selects time over tracks; ⌘E splits there; ⌘Z undoes it in one step" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    // pointer on the lanes for the arrangement keys
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.dragSel(0, 2 * tpq, 1, 12 * tpq, .{});
    const r = arrsel.range(&f.v);
    try testing.expect(f.v.arr.on);
    try testing.expectEqual(@as(Tick, 2 * tpq), r.start);
    try testing.expectEqual(@as(Tick, 12 * tpq), r.end);
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    try arrsel.tracks(&f.v, &f.p, &ids, gpa);
    try testing.expectEqual(@as(usize, 2), ids.items.len);
    try f.key(.e, cmd);
    try testing.expectEqual(@as(usize, 4), f.clipsOn(0)); // 0..2 | 2..4 · 8..12 | 12..16
    try testing.expectEqual(@as(usize, 4), f.clipsOn(1));
    try testing.expectEqual(@as(usize, 2), f.clipsOn(2)); // not selected
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try testing.expectEqual(@as(usize, 2), f.clipsOn(1));
}

test "Live workflow: ⌘D duplicates the selection after itself and moves the selection; ⌘⇧D / ⌘I / ⌘⇧⌫ time" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.dragSel(0, 9 * tpq, 0, 15 * tpq, .{});
    try f.key(.d, cmd);
    try testing.expectEqual(@as(Tick, 21 * tpq), f.endOf(0)); // copy at 15..21 replaced 15..16
    try testing.expectEqual(@as(Tick, 15 * tpq), arrsel.range(&f.v).start); // on the copy
    // ⌘I: 4 beats of silence at 16 q → everything from 16 q moves right
    try f.dragSel(0, 16 * tpq, 0, 20 * tpq, .{});
    try f.key(.i, cmd);
    try testing.expectEqual(@as(Tick, 25 * tpq), f.endOf(0));
    // ⌘⇧⌫: delete it again
    try f.key(.delete, cmd_shift);
    try testing.expectEqual(@as(Tick, 21 * tpq), f.endOf(0));
    // ⌘⇧D: duplicate 1..3 q in time (later material pushed by 2 q)
    try f.dragSel(0, 1 * tpq, 0, 3 * tpq, .{});
    try f.key(.d, cmd_shift);
    try testing.expectEqual(@as(Tick, 23 * tpq), f.endOf(0));
}

test "Live workflow: clip click, ⌘C, click elsewhere (insert marker), ⌘V; ⌘X then ⌘V moves it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const c0 = f.p.tracks.items[0].clips.items[0].id;
    try f.clickTitle(0, 2 * tpq, .{}); // on clip "0..4 q"
    try testing.expectEqual(@as(?Id, c0), f.v.sel_clip);
    f.v.pointer = f.xy(0, 2 * tpq);
    try f.key(.c, cmd);
    try testing.expectEqual(@as(usize, 1), f.v.arr.board.len);
    try f.clickAt(2, 20 * tpq, .{}); // insert marker on T2 at 20 q
    try testing.expect(f.v.arr.on and arrsel.range(&f.v).start == arrsel.range(&f.v).end);
    try testing.expectEqual(@as(Tick, 20 * tpq), f.status.playhead); // the click located while stopped
    try f.key(.v, cmd);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(2));
    try testing.expectEqual(@as(Tick, 24 * tpq), f.endOf(2));
    // ⌘X the original, paste it at 30 q on T0
    try f.clickTitle(0, 2 * tpq, .{});
    try f.key(.x, cmd);
    try testing.expectEqual(@as(usize, 1), f.clipsOn(0));
    try f.clickAt(0, 30 * tpq, .{});
    try f.key(.v, cmd);
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try testing.expectEqual(@as(Tick, 34 * tpq), f.endOf(0));
}

test "Live workflow: Cmd-click multi-selection, ←/→ nudge by the grid, ⌘⌥F fades, ⌫ deletes all of them" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickTitle(0, 2 * tpq, .{});
    try f.clickTitle(1, 10 * tpq, cmd);
    var sel: std.ArrayList(Id) = .empty;
    defer sel.deinit(gpa);
    try arrsel.selectedClips(&f.v, &f.p, &sel, gpa);
    try testing.expectEqual(@as(usize, 2), sel.items.len);
    f.v.pointer = f.xy(0, 6 * tpq);
    const g = arrsel.gridTicks(&f.v, f.p.beats_per_bar);
    try f.key(.right, .{});
    try testing.expectEqual(g, f.p.tracks.items[0].clips.items[0].start);
    try f.key(.f, .{ .cmd = true, .alt = true });
    try testing.expect(f.p.tracks.items[0].clips.items[0].fade_in > 0);
    try f.key(.delete, .{});
    try testing.expectEqual(@as(usize, 1), f.clipsOn(0));
    try testing.expectEqual(@as(usize, 1), f.clipsOn(1));
}

test "Live workflow: grid ⌘1/⌘2/⌘3/⌘4/⌘5, ⌘L loops the selection, track keys S C 0 F1" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    // ⌘L with a selection: loop it and switch the loop on
    try f.dragSel(0, 5 * tpq, 0, 7 * tpq, .{});
    try f.key(.l, cmd);
    try testing.expect(f.status.loop_on);
    try testing.expectEqual(@as(Tick, 5 * tpq), f.status.loop_start);
    try testing.expectEqual(@as(Tick, 7 * tpq), f.status.loop_end);
    const g0 = arrsel.gridTicks(&f.v, 4);
    try f.key(.digit1, cmd);
    try testing.expectEqual(@divTrunc(g0, 2), arrsel.gridTicks(&f.v, 4));
    try f.key(.digit2, cmd);
    try f.key(.digit2, cmd);
    try testing.expectEqual(g0 * 2, arrsel.gridTicks(&f.v, 4));
    try f.key(.digit3, cmd);
    try testing.expectEqual(@divTrunc(g0 * 4, 3), arrsel.gridTicks(&f.v, 4));
    try f.key(.digit3, cmd);
    try f.key(.digit5, cmd); // fixed: zooming no longer changes it
    const fixed = arrsel.gridTicks(&f.v, 4);
    f.v.ppq *= 8;
    try testing.expectEqual(fixed, arrsel.gridTicks(&f.v, 4));
    try f.key(.digit4, cmd); // snap off: positions pass through
    try testing.expectEqual(@as(Tick, 12345), f.v.snap(12345, .{}));
    try f.key(.digit4, cmd);
    // track keys act on the selected track (T0)
    try f.key(.s, .{});
    try f.key(.c, .{});
    try f.key(.digit0, .{});
    try testing.expect(f.p.tracks.items[0].solo and f.p.tracks.items[0].arm and f.p.tracks.items[0].mute);
    try f.key(.f2, .{}); // F2: the second track's activator
    try testing.expect(f.p.tracks.items[1].mute);
}

test "Live workflow: a preset rebinding wins over the default chord" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const w = av.cur(&f.v);
    const old = w.keys;
    w.keys = try gpa.dupe(wsp.Binding, &.{.{ .key = .k, .mods = .{ .cmd = true, .alt = true }, .kind = .mode, .action = .from("arr.split"), .target = .{} }});
    gpa.free(old);
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.dragSel(0, 2 * tpq, 0, 12 * tpq, .{});
    try f.key(.e, cmd); // the default is gone: no split
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try f.key(.k, .{ .cmd = true, .alt = true });
    try testing.expectEqual(@as(usize, 4), f.clipsOn(0));
}

const theme = @import("theme.zig");

// Integrator bug report (2026-12-09): "the top bar shows Share and Join twice". Guard: in every
// shipped look × every shipped layout, the window has exactly one Share and one Join control
// (hit node and MCP tree entry), also with the help overlay open and while sharing.
test "top bar: exactly one Share and one Join in every look and layout" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    av.setDirs(&f.v, "design/presets", null);
    const looks = [_][]const u8{ "", "console", "terminal", "field", "minimal", "3die", "alien-studio" };
    const layouts = [_][]const u8{ "3daw_default", "arrange_session", "edit_mix", "patterns_playlist", "alien_studio" };
    var store = theme.Store.init(gpa, "design/tokens.json", "design/themes");
    defer store.deinit();
    var checked: usize = 0;
    for (looks) |look| {
        const tok = if (look.len == 0) tk.defaults() else store.load(look) catch continue; // away from the repo: skip
        f.v.setTokens(tok);
        for (layouts) |lay| {
            _ = av.openPreset(&f.v, lay) catch continue;
            for ([_]bool{ false, true }) |sharing| {
                f.v.presence.sharing = sharing;
                try f.frame();
                try f.frame();
                var share: usize = 0;
                var join: usize = 0;
                for (f.v.nodes.items) |n| switch (n.target) {
                    .share_button => share += 1,
                    .join_button => join += 1,
                    else => {},
                };
                if (share != 1 or join != 1) std.debug.print("look '{s}' layout {s} sharing {}: {d} Share, {d} Join\n", .{ look, lay, sharing, share, join });
                try testing.expectEqual(@as(usize, 1), share);
                try testing.expectEqual(@as(usize, 1), join);
                var aw: std.Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                try f.v.writeTree(&aw.writer, &f.p, .{});
                const tree = aw.written();
                try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tree, "\"id\":\"transport.share\""));
                try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tree, "\"id\":\"transport.join\""));
                checked += 1;
            }
        }
    }
    try testing.expect(checked >= 2);
}

test "Live workflow: ⌘R renames the selected track inline (Tab = next track), A shows automation lanes, exclusive solo" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.clickAt(0, 6 * tpq, .{}); // empty lane: selects T0
    try f.key(.r, cmd);
    try testing.expect(f.v.arr.rename != null);
    try f.key(.backspace, cmd); // clear
    try f.v.inject(.{ .text = .{ .text = "Kick" } });
    try f.key(.tab, .{}); // commit, go on with T1
    try f.v.inject(.{ .text = .{ .text = "x" } });
    try f.key(.enter, .{});
    try testing.expectEqualStrings("Kick", f.p.tracks.items[0].name.slice());
    try testing.expectEqualStrings("T1x", f.p.tracks.items[1].name.slice());
    try testing.expect(f.v.arr.rename == null);
    try f.key(.a, .{});
    try testing.expect(f.v.auto_open.contains(f.p.tracks.items[0].id));
    try f.key(.a, .{});
    try testing.expect(!f.v.auto_open.contains(f.p.tracks.items[0].id));
    // exclusive solo (Live layout grammar): S on T0, then a click on T1's solo replaces it
    try f.key(.s, .{});
    try testing.expect(f.p.tracks.items[0].solo);
    const L = f.v.layout();
    const sr = view.headerParts(f.v.trackRow(L, 1), L.headers.w).solo;
    try f.frame();
    try f.v.inject(.{ .pointer_down = .{ .x = sr.x + 5, .y = sr.y + 5 } });
    try f.v.inject(.{ .pointer_up = .{ .x = sr.x + 5, .y = sr.y + 5 } });
    try f.frame();
    try testing.expect(f.p.tracks.items[1].solo and !f.p.tracks.items[0].solo);
}
