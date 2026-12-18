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
        return f.apply(f.v.update(&f.p, f.status, .{}));
    }
    /// Apply the requests queued outside a frame (e.g. a menu item chosen directly).
    fn flush(f: *F) !void {
        return f.apply(f.v.requests.items);
    }
    fn apply(f: *F, reqs: []const T.Request) !void {
        const out = try f.gpa.dupe(T.Request, reqs);
        f.v.requests.clearRetainingCapacity();
        defer f.gpa.free(out);
        for (out) |r| switch (r) {
            .edit => |e| {
                f.steps += 1;
                _ = try f.h.do(f.gpa, &f.p, e.cmd, e.coalesce); // a drag's edits are one step (as the app)
            },
            .arrange => |a| { // as appcore Core.arrange
                f.steps += 1;
                const k = if (a.group != 0) a.group else 0xA000 + f.steps;
                _ = try core.arrange.run(Applier{ .gpa = f.gpa, .p = &f.p, .h = &f.h, .key = k }, f.gpa, a);
                if (core.arrange.stepLabel(a.op)) |l| f.h.labelLast(k, l);
            },
            .reverse => |x| { // as appcore Core.reverse + the shell's swap (a stand-in reversed file)
                const rev = f.p.findMedia(2) orelse blk: {
                    _ = try f.p.addMedia(f.gpa, "media/0002-R.wav", 48_000, 2, 48_000 * 60);
                    break :blk f.p.findMedia(2).?;
                };
                var ids: []core.Id = try f.gpa.dupe(core.Id, x.clips);
                defer f.gpa.free(ids);
                if (x.range.valid()) {
                    f.steps += 1;
                    _ = try core.arrange.run(Applier{ .gpa = f.gpa, .p = &f.p, .h = &f.h, .key = 0xA000 + f.steps }, f.gpa, .{ .op = .split, .tracks = x.tracks, .range = x.range });
                    var midi = false;
                    f.gpa.free(ids);
                    ids = try core.arrange.audioInside(f.gpa, &f.p, x.tracks, x.range, &midi);
                }
                for (ids) |id| {
                    f.steps += 1;
                    _ = try core.arrange.reverseClip(Applier{ .gpa = f.gpa, .p = &f.p, .h = &f.h, .key = 0xA000 + f.steps }, f.gpa, id, rev.id, rev.frames);
                }
            },
            .transport => |t| switch (t) { // D162: as appcore, the loop is a project command
                .set_loop => |l| {
                    f.steps += 1;
                    _ = try f.h.do(f.gpa, &f.p, .{ .set_loop = .{ .start = l.start, .end = l.end, .on = l.on orelse f.p.loop_on } }, l.coalesce);
                    f.syncLoop();
                },
                .toggle_loop => {
                    f.steps += 1;
                    const none_yet = f.p.loop_end <= f.p.loop_start;
                    _ = try f.h.do(f.gpa, &f.p, .{ .set_loop = .{ .start = if (none_yet) 0 else f.p.loop_start, .end = if (none_yet) 16 * tpq else f.p.loop_end, .on = !f.p.loop_on } }, 0);
                    f.syncLoop();
                },
                .locate => |x| f.status.playhead = x,
                else => {},
            },
            else => {},
        };
    }
    fn syncLoop(f: *F) void {
        f.status.loop_on = f.p.loop_on;
        f.status.loop_start = f.p.loop_start;
        f.status.loop_end = f.p.loop_end;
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
    // ⌘I: 4 beats of silence at 16 q → everything from 16 q moves right (a click outside the
    // selection first: a drag inside it would move its material, as in Live; seldrag_ui)
    try f.clickAt(0, 30 * tpq, .{});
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

test "Live workflow: ⌘D on a clicked clip selects the copy, so ⌘D again continues the row (Live)" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickTitle(0, 2 * tpq, .{}); // clip "0..4 q" (the track's 8..16 q clip gets overwritten)
    const c0 = f.v.sel_clip.?;
    for (0..3) |_| try f.key(.d, cmd);
    // a row: 0, 4, 8, 12 q (before the fix every ⌘D rewrote the copy at 4 q)
    try testing.expectEqual(@as(usize, 4), f.clipsOn(0));
    for (f.p.tracks.items[0].clips.items) |c| try testing.expectEqual(@as(Tick, 4 * tpq), c.length);
    // after a frame the selection is the last copy (12..16 q), not the original
    try f.frame();
    try testing.expect(f.v.sel_clip != null and f.v.sel_clip.? != c0);
    try testing.expectEqual(@as(Tick, 12 * tpq), arrsel.range(&f.v).start);
    try testing.expectEqual(@as(Tick, 16 * tpq), arrsel.range(&f.v).end);
}

test "Live workflow: ⌘D, ⌘Z, ⌘D: the undo hands the selection back to the original, the next ⌘D copies it again" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickTitle(0, 2 * tpq, .{}); // clip "0..4 q"
    const c0 = f.v.sel_clip.?;
    const n0 = f.clipsOn(0);
    try f.key(.d, cmd);
    try f.frame();
    try testing.expect(f.v.sel_clip.? != c0); // the copy is selected
    try testing.expect(try f.h.undo(gpa, &f.p));
    try f.frame();
    try testing.expectEqual(n0, f.clipsOn(0));
    try testing.expectEqual(@as(?Id, c0), f.v.sel_clip); // back on the original (before: nothing selected)
    try f.key(.d, cmd); // before the fix this was a no-op, so a later ⌘Z took more than the copy away
    try testing.expectEqual(n0 + 1, f.clipsOn(0));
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
    // D115: ⌘R renames (Live); F1–F8 are the activators
    try f.key(.r, cmd);
    try testing.expect(f.v.arr.rename != null and f.v.arr.rename.?.what == .track);
    try f.key(.escape, .{});
    try f.key(.f3, .{}); // F3: the third track's activator
    try testing.expect(f.p.tracks.items[2].mute);
}

test "D115 F-keys: F1–F8 toggle tracks 1–8's activators; ⌘R renames; ⇧⌘R is the render dialog, never a rename" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    for (3..8) |i| { // eight tracks
        var b: [8]u8 = undefined;
        _ = try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})) } });
    }
    try f.frame();
    const keys = [_]T.Key{ .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8 };
    for (keys, 0..) |k, n| {
        try f.key(k, .{});
        for (f.p.tracks.items[0..8], 0..) |t, i| try testing.expectEqual(i == n, t.mute);
        try f.key(k, .{}); // again: back on
        try testing.expect(!f.p.tracks.items[n].mute);
    }
    // ⌘R: the selected track's name field, and no activator change anywhere
    f.v.sel_track = f.p.tracks.items[1].id;
    f.v.sel_clip = null;
    try f.key(.r, cmd);
    for (f.p.tracks.items) |t| try testing.expect(!t.mute);
    try testing.expect(f.v.arr.rename != null and f.v.arr.rename.?.what == .track and f.v.arr.rename.?.id == f.p.tracks.items[1].id);
    try f.key(.backspace, .{ .cmd = true }); // clear the old name
    try f.v.inject(.{ .text = .{ .text = "Bass" } });
    try f.key(.enter, .{});
    try testing.expect(f.v.arr.rename == null);
    try testing.expectEqualStrings("Bass", f.p.tracks.items[1].name.slice());
    // ⇧⌘R: the render dialog, not a rename
    _ = try keyReqs(&f, .r, .{ .cmd = true, .shift = true });
    try testing.expect(f.v.arr.rename == null);
    try testing.expectEqual(view.Dialog.render, f.v.dialog);
}

/// One key, then the frame's requests (not applied).
fn keyReqs(f: *F, k: T.Key, mods: T.Mods) ![]const T.Request {
    try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
    return f.v.update(&f.p, f.status, .{});
}

test "D111/D115 ⇧⌘R: the render dialog opens on the time selection over two tracks; loop; end marker; ⌘⇧R; double-click renames" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const render = @import("render_ui.zig");
    try f.frame();
    // a time selection over T0 and T1, bars 2–4
    f.v.arr.on = true;
    f.v.arr.t0 = 4 * tpq;
    f.v.arr.t1 = 12 * tpq;
    f.v.arr.tr_anchor = f.p.tracks.items[0].id;
    f.v.arr.tr_end = f.p.tracks.items[1].id;
    try f.frame();
    const reqs = try keyReqs(&f, .r, .{ .cmd = true, .shift = true });
    try testing.expectEqual(view.Dialog.render, f.v.dialog);
    var asked = false;
    for (reqs) |r| asked = asked or (r == .render_dialog and r.render_dialog == .load);
    try testing.expect(asked);
    try testing.expectEqual(@as(Tick, 4 * tpq), f.v.render.start);
    try testing.expectEqual(@as(Tick, 8 * tpq), f.v.render.len);
    try testing.expectEqual(core.render_opts.Mode.main, f.v.render.s.mode); // D163: Main by default
    try testing.expectEqual(@as(usize, 2), f.v.render.n_tracks);
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.mode), .val = 2 } });
    try testing.expectEqual(core.render_opts.Mode.selected, f.v.render.s.mode);
    try testing.expectEqual(f.p.tracks.items[0].id, f.v.render.tracks[0]);
    try testing.expectEqual(f.p.tracks.items[1].id, f.v.render.tracks[1]);
    // the sheet is in the tree with the prefilled values
    try f.frame();
    try testing.expect(f.v.findNode(.{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.export_), .val = 0 } }) != null);
    // Enter = Export…: one go request with the range and tracks
    const go = try keyReqs(&f, .enter, .{});
    var got: ?core.render_opts.Request = null;
    for (go) |r| if (r == .render_dialog and r.render_dialog == .go) {
        got = r.render_dialog.go;
    };
    try testing.expect(got != null);
    try testing.expectEqual(@as(Tick, 12 * tpq), got.?.end);
    try testing.expectEqual(@as(usize, 2), got.?.tracks.len);
    try testing.expect(f.v.render.rendering);
    render.finished(&f.v, true);
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // no selection, loop on: the loop brace; mode falls back to Main
    f.v.arr.on = false;
    f.status.loop_on = true;
    f.status.loop_start = 16 * tpq;
    f.status.loop_end = 24 * tpq;
    try f.frame();
    _ = try keyReqs(&f, .r, .{ .cmd = true, .shift = true });
    try testing.expectEqual(view.Dialog.render, f.v.dialog);
    try testing.expectEqual(@as(Tick, 16 * tpq), f.v.render.start);
    try testing.expectEqual(core.render_opts.Mode.main, f.v.render.s.mode);
    try f.key(.escape, .{});
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    // no loop: the song start to the end marker
    f.status.loop_on = false;
    f.v.arr.end_marker = 10 * tpq;
    try f.frame();
    _ = try keyReqs(&f, .r, .{ .cmd = true, .shift = true });
    try testing.expectEqual(@as(Tick, 0), f.v.render.start);
    try testing.expectEqual(@as(Tick, 10 * tpq), f.v.render.len);
    // the steppers move by a bar / a beat
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.len), .val = 3 } });
    try testing.expectEqual(@as(Tick, 14 * tpq), f.v.render.len);
    try f.key(.escape, .{});
    // double-click a track name: rename that track
    try f.frame();
    const hdr = f.v.findNode(.{ .track_header = f.p.tracks.items[1].id }) orelse return error.SkipZigTest;
    try f.v.inject(.{ .pointer_down = .{ .x = hdr.rect.x + 30, .y = hdr.rect.y + 8, .clicks = 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = hdr.rect.x + 30, .y = hdr.rect.y + 8 } });
    try f.frame();
    try testing.expect(f.v.arr.rename != null and f.v.arr.rename.?.id == f.p.tracks.items[1].id);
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

// D103 + D106: the top bar has exactly one Collab control (share + join in one dialog) and one
// Settings dropdown in every shipped look × layout, connected or not (hit node and MCP tree entry).
test "top bar: exactly one Collab and one Settings control in every look and layout" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    av.setDirs(&f.v, "design/presets", null);
    const looks = [_][]const u8{ "", "console", "terminal", "field", "minimal", "3die", "alien-studio" };
    const layouts = [_][]const u8{ "3daw_default", "arrange_session", "edit_mix", "patterns_playlist", "alien_studio" };
    var store = theme.Store.init(gpa, "design/tokens.json", "design/themes");
    defer store.deinit();
    var checked: usize = 0;
    const peers = [_]T.Peer{.{ .id = 7, .name = "Ana", .color = 2 }};
    for (looks) |look| {
        const tok = if (look.len == 0) tk.defaults() else store.load(look) catch continue; // away from the repo: skip
        f.v.setTokens(tok);
        for (layouts) |lay| {
            _ = av.openPreset(&f.v, lay) catch continue;
            for ([_]bool{ false, true }) |sharing| {
                const pres: T.Presence = if (sharing) .{ .sharing = true, .peers = &peers, .ticket = "3daw:t" } else .{};
                _ = f.v.update(&f.p, f.status, pres);
                _ = f.v.update(&f.p, f.status, pres);
                var collab: usize = 0;
                var settings: usize = 0;
                for (f.v.nodes.items) |n| switch (n.target) {
                    .collab_button => collab += 1,
                    .settings_button => settings += 1,
                    else => {},
                };
                if (collab != 1 or settings != 1) std.debug.print("look '{s}' layout {s} sharing {}: {d} Collab, {d} Settings\n", .{ look, lay, sharing, collab, settings });
                try testing.expectEqual(@as(usize, 1), collab);
                try testing.expectEqual(@as(usize, 1), settings);
                var aw: std.Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                try f.v.writeTree(&aw.writer, &f.p, .{});
                const tree = aw.written();
                try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tree, "\"id\":\"transport.collab\""));
                try testing.expectEqual(@as(usize, 1), std.mem.count(u8, tree, "\"id\":\"transport.settings\""));
                try testing.expectEqual(@as(usize, 0), std.mem.count(u8, tree, "\"id\":\"transport.share\""));
                try testing.expectEqual(@as(usize, 0), std.mem.count(u8, tree, "\"id\":\"transport.join\""));
                checked += 1;
            }
        }
    }
    try testing.expect(checked >= 2);
}

test "D106 Settings dropdown: a list with the right-click menu style; choosing Radial / List sets it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const ctx = @import("ctx_menu.zig");
    const n = f.v.findNode(.settings_button).?;
    try f.v.inject(.{ .pointer_down = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
    try f.v.inject(.{ .pointer_up = .{ .x = n.rect.x + 5, .y = n.rect.y + 5 } });
    try f.frame();
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .settings);
    try testing.expectEqual(ctx.Style.list, f.v.ctx.style); // always a list, whatever the setting
    var found: ?u8 = null;
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), "List")) {
        found = @intCast(k);
    };
    try testing.expect(found != null);
    ctx.setStyle(&f.v, .list);
    try testing.expectEqual(ctx.Style.list, f.v.ctx.pref);
    ctx.close(&f.v);
    // the Customize ▸ Look sub-level no longer carries the menu style (it moved to Settings)
    ctx.open(&f.v, .arrangement, @import("area_tree.zig").nil, 300, 300);
    for (f.v.ctx.items[0..f.v.ctx.n]) |it| try testing.expect(!std.mem.endsWith(u8, it.text(), "menus"));
    try testing.expectEqual(ctx.Style.list, f.v.ctx.style); // right-click menus now use the list
}

test "metronome: O toggles it (a transport request), Settings ▸ Metronome sets on/off and the level" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.v.inject(.{ .key = .{ .key = .o } });
    const reqs = f.v.update(&f.p, f.status, .{});
    var seen = false;
    for (reqs) |r| if (r == .transport and r.transport == .metronome) {
        seen = r.transport.metronome == null; // toggle
    };
    try testing.expect(seen);
    const ctx = @import("ctx_menu.zig");
    f.status.metronome = true;
    f.status.metronome_db = -12;
    try f.frame();
    ctx.open(&f.v, .settings, @import("area_tree.zig").nil, 100, 40);
    var on_checked = false;
    var lvl_checked = false;
    for (f.v.ctx.items[0..f.v.ctx.n]) |it| {
        if (std.mem.eql(u8, it.text(), "On (O)")) on_checked = it.checked == true;
        if (std.mem.eql(u8, it.text(), "Level -12 dB")) lvl_checked = it.checked == true;
    }
    try testing.expect(on_checked and lvl_checked);
}

test "clip context menu: right-click a clip → colour, split here, warp, rename, duplicate, delete" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const ctx = @import("ctx_menu.zig");
    const c0 = f.p.tracks.items[0].clips.items[1].id; // 8..16 q
    const pick = struct {
        fn go(ff: *F, label: []const u8) !void {
            for (ff.v.ctx.items[0..ff.v.ctx.n], 0..) |it, k| if (std.mem.startsWith(u8, it.text(), label)) {
                ctx.choose(&ff.v, @intCast(k));
                try ff.flush();
                return;
            };
            return error.NoSuchItem;
        }
    }.go;
    const rclick = struct {
        fn go(ff: *F, t: Tick) !void {
            try ff.frame();
            const c = ff.xy(0, t);
            try ff.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .button = .right } });
            try ff.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
            _ = ff.v.update(&ff.p, ff.status, .{});
        }
    }.go;
    try rclick(&f, 12 * tpq);
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .clip and f.v.ctx.clip == c0);
    try testing.expectEqual(ctx.Style.list, f.v.ctx.style); // D172 default
    try pick(&f, "Colour");
    try pick(&f, "Blue");
    try f.frame();
    const blue = ctx.colourRgb(&f.v, 7);
    try testing.expectEqual(blue, f.p.tracks.items[0].clips.items[1].color);
    try rclick(&f, 12 * tpq);
    try pick(&f, "Warp");
    try f.frame();
    try testing.expect(f.p.tracks.items[0].clips.items[1].warp.on);
    try rclick(&f, 12 * tpq);
    try pick(&f, "Split here");
    try f.frame();
    try testing.expectEqual(@as(usize, 3), f.clipsOn(0));
    try rclick(&f, 14 * tpq); // the right piece (12..16)
    try pick(&f, "Duplicate");
    try f.frame();
    try testing.expectEqual(@as(Tick, 20 * tpq), f.endOf(0));
    try rclick(&f, 18 * tpq);
    try pick(&f, "Delete");
    try f.frame();
    try testing.expectEqual(@as(Tick, 16 * tpq), f.endOf(0));
    try rclick(&f, 2 * tpq);
    // the hint is the key that renames (click-through 2026-12-18: it said F2, track 2's activator)
    try testing.expect(for (f.v.ctx.items[0..f.v.ctx.n]) |it| {
        if (std.mem.eql(u8, it.text(), "Rename  ⌘R")) break true;
    } else false);
    try pick(&f, "Rename");
    try testing.expect(f.v.arr.rename != null and f.v.arr.rename.?.what == .clip);
    f.v.arr.rename = null;
    try f.frame();
    try f.v.inject(.{ .key = .{ .key = .r, .mods = .{ .cmd = true } } }); // the clip is still selected
    try f.frame();
    try testing.expect(f.v.arr.rename != null and f.v.arr.rename.?.what == .clip);
}

test "loop brace: click it, then ←/→ nudge, ↑/↓ move by its length, ⌘↑/⌘↓ double/halve, ⌘←/⌘→; ⌘F10/⌘F11; start marker + Space" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    f.status.loop_on = true;
    f.status.loop_start = 4 * tpq;
    f.status.loop_end = 8 * tpq;
    try f.frame();
    try f.frame();
    const g = arrsel.gridTicks(&f.v, 4);
    const lb = f.v.findNode(.loop_body) orelse return error.SkipZigTest;
    try f.v.inject(.{ .pointer_down = .{ .x = lb.rect.x + lb.rect.w / 2, .y = lb.rect.y + 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = lb.rect.x + lb.rect.w / 2, .y = lb.rect.y + 2 } });
    try f.frame();
    f.status.loop_start = 4 * tpq; // the click on the brace may have dragged it by 0
    f.status.loop_end = 8 * tpq;
    try testing.expect(f.v.arr.loop_sel);
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.key(.right, .{});
    try testing.expectEqual(4 * tpq + g, f.status.loop_start);
    try f.key(.left, .{});
    try f.key(.up, .{});
    try testing.expectEqual(@as(Tick, 8 * tpq), f.status.loop_start);
    try testing.expectEqual(@as(Tick, 12 * tpq), f.status.loop_end);
    try f.key(.up, cmd); // double
    try testing.expectEqual(@as(Tick, 16 * tpq), f.status.loop_end);
    try f.key(.down, cmd); // halve
    try testing.expectEqual(@as(Tick, 12 * tpq), f.status.loop_end);
    try f.key(.right, cmd); // lengthen by the grid
    try testing.expectEqual(12 * tpq + g, f.status.loop_end);
    try f.key(.left, cmd);
    try testing.expectEqual(@as(Tick, 12 * tpq), f.status.loop_end);
    // a click elsewhere: arrows go back to clips / the insert marker
    try f.clickAt(2, 20 * tpq, .{});
    try testing.expect(!f.v.arr.loop_sel);
    try testing.expectEqual(@as(?Tick, 20 * tpq), f.v.arr.start_marker); // the click set the start marker
    try f.key(.f10, cmd); // loop start at the insert marker
    try testing.expectEqual(@as(Tick, 20 * tpq), f.status.loop_start);
    try f.clickAt(2, 28 * tpq, .{});
    try f.key(.f11, cmd);
    try testing.expectEqual(@as(Tick, 28 * tpq), f.status.loop_end);
    // Space plays from the start marker (locate first)
    f.status.playhead = 0;
    try f.v.inject(.{ .key = .{ .key = .space } });
    const reqs = f.v.update(&f.p, f.status, .{});
    var located: ?Tick = null;
    var played = false;
    for (reqs) |r| if (r == .transport) switch (r.transport) {
        .locate => |t| located = t,
        .toggle_play => played = true,
        else => {},
    };
    try testing.expectEqual(@as(?Tick, 28 * tpq), located);
    try testing.expect(played);
}

test "zoom: Z to the time selection, X back; W fits the song, H fits the tracks; track colour from the header menu" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    const ppq0 = f.v.ppq;
    try f.dragSel(0, 5 * tpq, 0, 7 * tpq, .{});
    try f.key(.z, .{});
    try testing.expect(f.v.ppq > ppq0 * 3); // 2 beats now fill the lanes
    try f.key(.x, .{});
    try testing.expectEqual(ppq0, f.v.ppq);
    try f.key(.w, .{});
    const L = f.v.layout();
    try testing.expect(f.v.tickToX(L, 16 * tpq) <= L.lanes.x + L.lanes.w + 1); // the song end is in view
    try f.key(.h, .{});
    var total: f32 = 0;
    for (f.p.tracks.items, 0..) |_, i| total += f.v.trackRow(L, i).h;
    try testing.expect(total <= L.arr.h);
    // right-click T1's header: Track colour ▸ Green
    const ctx = @import("ctx_menu.zig");
    try f.frame();
    const hn = f.v.findNode(.{ .track_header = f.p.tracks.items[1].id }).?;
    try f.v.inject(.{ .pointer_down = .{ .x = hn.rect.x + 4, .y = hn.rect.y + 4, .button = .right } });
    try f.v.inject(.{ .pointer_up = .{ .x = hn.rect.x + 4, .y = hn.rect.y + 4 } });
    _ = f.v.update(&f.p, f.status, .{});
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .headers);
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), "Track colour")) ctx.choose(&f.v, @intCast(k));
    for (f.v.ctx.items[0..f.v.ctx.n], 0..) |it, k| if (std.mem.eql(u8, it.text(), "Green")) ctx.choose(&f.v, @intCast(k));
    try f.flush();
    try testing.expectEqual(ctx.colourRgb(&f.v, 4), f.p.tracks.items[1].color);
}

// ------------------------------------------------------------------ live-selection pass

test "insert marker: a click on one track, ⌘E splits only there; Space plays from it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickAt(1, 10 * tpq, .{}); // inside T1's 8..16 clip body
    try testing.expect(f.v.arr.on);
    try testing.expectEqual(arrsel.range(&f.v).start, arrsel.range(&f.v).end); // a marker, no range
    try testing.expectEqual(@as(?Tick, 10 * tpq), f.v.arr.start_marker);
    try f.key(.e, cmd);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(1)); // 0..4 · 8..10 | 10..16
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try testing.expectEqual(@as(usize, 2), f.clipsOn(2));
    f.status.playhead = 0;
    try f.key(.space, .{});
    try testing.expectEqual(@as(Tick, 10 * tpq), f.status.playhead); // located to the marker first
}

test "time selection: ⇧←/⇧→ move its end by the grid, ⇧↓ adds a track, ↑/↓ move it with its material (D118); ⌘D on 2 tracks" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const g = arrsel.gridTicks(&f.v, 4);
    try f.dragSel(0, 9 * tpq, 0, 12 * tpq, .{});
    try f.key(.right, .{ .shift = true });
    try testing.expectEqual(12 * tpq + g, arrsel.range(&f.v).end);
    try f.key(.left, .{ .shift = true });
    try testing.expectEqual(@as(Tick, 12 * tpq), arrsel.range(&f.v).end);
    try f.key(.down, .{ .shift = true });
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    try arrsel.tracks(&f.v, &f.p, &ids, gpa);
    try testing.expectEqual(@as(usize, 2), ids.items.len);
    try f.key(.down, .{}); // T1–T2 now, and the 9..12 material of T0–T1 went with it (D118)
    try testing.expectEqual(@as(usize, 4), f.clipsOn(2)); // 0..4 · 8..9 · moved 9..12 · 12..16
    try testing.expectEqual(@as(usize, 3), f.clipsOn(0)); // 0..4 · 8..9 · 12..16: a hole at 9..12
    ids.clearRetainingCapacity();
    try arrsel.tracks(&f.v, &f.p, &ids, gpa);
    try testing.expectEqual(f.p.tracks.items[1].id, ids.items[0]);
    try testing.expectEqual(f.p.tracks.items[2].id, ids.items[1]);
    try f.key(.up, .{}); // back to T0–T1 (T2 keeps the hole its own 9..12 left)
    try testing.expectEqual(@as(usize, 3), f.clipsOn(2));
    try f.key(.d, cmd);
    try testing.expectEqual(@as(Tick, 16 * tpq), f.endOf(0)); // 12..15 copy inside the clip span
    try testing.expectEqual(@as(Tick, 12 * tpq), arrsel.range(&f.v).start);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(2)); // ⌘D left it alone
}

test "⌘0 deactivates MIDI clips in the selection; ⌘⇧M inserts a MIDI clip on an empty MIDI track" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const mt = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("M"), .kind = .midi } })).created;
    _ = try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = mt, .start = 0, .length = 8 * tpq } });
    try f.frame();
    const mi = f.p.trackIndex(mt).?;
    try f.dragSel(mi, 2 * tpq, mi, 4 * tpq, .{});
    try f.key(.digit0, cmd);
    const mc = f.p.tracks.items[mi].midi_clips.items;
    try testing.expectEqual(@as(usize, 3), mc.len); // split at both edges
    var muted: usize = 0;
    for (mc) |c| muted += @intFromBool(c.mute);
    try testing.expectEqual(@as(usize, 1), muted);
    try f.dragSel(mi, 12 * tpq, mi, 16 * tpq, .{});
    try f.key(.m, cmd_shift);
    try testing.expectEqual(@as(usize, 4), f.p.tracks.items[mi].midi_clips.items.len);
}

test "panel focus: a click focuses its area, keys go there; the browser's arrows move its highlight" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    av.setDirs(&f.v, "design/presets", null);
    _ = av.openPreset(&f.v, "arrange_session") catch return error.SkipZigTest; // away from the repo
    try f.frame();
    try f.frame();
    try f.dragSel(0, 9 * tpq, 0, 12 * tpq, .{});
    try testing.expectEqual(arrsel.Panel.arrangement, arrsel.keyPanel(&f.v));
    // pointer over another panel: the focused arrangement still takes ⌘D
    const t = av.tree(&f.v);
    const bi = t.find("browser") orelse return error.SkipZigTest;
    var s: @import("area_tree.zig").Solution = .{};
    av.solve(&f.v, &s);
    const br = s.rect[bi];
    f.v.pointer = .{ br.x + br.w / 2, br.y + br.h / 2 };
    try f.key(.d, cmd);
    try testing.expectEqual(@as(Tick, 12 * tpq), arrsel.range(&f.v).start); // moved onto the copy
    // a click in the browser focuses it and keeps the arrangement selection
    try f.v.inject(.{ .pointer_down = .{ .x = br.x + br.w / 2, .y = br.y + br.h - 4 } });
    try f.v.inject(.{ .pointer_up = .{ .x = br.x + br.w / 2, .y = br.y + br.h - 4 } });
    try f.frame();
    try testing.expectEqual(arrsel.Panel.browser, arrsel.keyPanel(&f.v));
    try testing.expect(f.v.arr.on);
    if (f.v.ws.browser.items.items.len > 0) {
        f.v.ws.browser.open[f.v.ws.browser.items.items[0].folder] = true;
        f.v.lv_br.cat = .current_project; // D117: the Live browser walks its own rows (tracks are here)
        f.v.ws.browser.sel = null;
        try f.key(.down, .{});
        try testing.expect(f.v.ws.browser.sel != null);
    }
    const before = f.endOf(0);
    try f.key(.d, cmd); // not the arrangement's now
    try testing.expectEqual(before, f.endOf(0));
    // Esc deselects
    try f.key(.escape, .{});
    try testing.expect(!f.v.arr.on);
}

test "clip gain shows in the title bar and scales the waveform; fades shape it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const c0 = f.p.tracks.items[0].clips.items[1].id;
    _ = try f.p.apply(gpa, .{ .set_clip_gain = .{ .clip = c0, .db = -6 } });
    var c = f.p.tracks.items[0].clips.items[1];
    var buf: [512]@import("draw.zig").Instance = undefined;
    var e: @import("draw.zig").Emitter = .{ .out = &buf, .s = 1 };
    const body = @import("draw.zig").Rect{ .x = 0, .y = 0, .w = 400, .h = 40 };
    View.shapedAudio(&f.v, &e, body, .{ 0, 100, 0, 100 }, body, 0xffffffff, .audio_clip, 1, false, &c);
    try testing.expectEqual(@as(usize, 1), e.n);
    try testing.expect(buf[0].kind & (1 << 9) != 0);
    const amp: f32 = @as(f32, @floatFromInt(buf[0].kind >> 16)) / 4096;
    try testing.expectApproxEqAbs(@as(f32, 0.501), amp, 0.01);
    // a fade-in over a quarter of the clip: slices rise from near 0 to the gain
    c.fade_in = @divTrunc(c.length, 4);
    c.gain_db = 0;
    e.n = 0;
    View.shapedAudio(&f.v, &e, body, .{ 0, 100, 0, 100 }, body, 0xffffffff, .audio_clip, 1, false, &c);
    try testing.expect(e.n > 10);
    const a0: f32 = @as(f32, @floatFromInt(buf[0].kind >> 16)) / 4096;
    const al: f32 = @as(f32, @floatFromInt(buf[e.n - 1].kind >> 16)) / 4096;
    try testing.expect(a0 < 0.1);
    try testing.expectApproxEqAbs(@as(f32, 1), al, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 100), buf[e.n - 1].uv[1], 0.01); // slices tile the source span
    // the clip bar edits the gain (±1 dB)
    f.v.sel_clip = c0;
    try f.frame();
    try f.frame();
    if (f.v.findNode(.{ .clip_gain_step = .{ .clip = c0, .delta = 1 } })) |n| {
        try f.v.inject(.{ .pointer_down = .{ .x = n.rect.x + 4, .y = n.rect.y + 4 } });
        try f.v.inject(.{ .pointer_up = .{ .x = n.rect.x + 4, .y = n.rect.y + 4 } });
        try f.frame();
        try testing.expectEqual(@as(f32, -5), f.p.tracks.items[0].clips.items[1].gain_db);
    }
}

// ------------------------------------------------------------------ clip loop + right-click

const cm = @import("ctx_menu.zig");

fn menuHas(v: *const View, label: []const u8) ?u8 {
    for (v.ctx.items[0..v.ctx.n], 0..) |*it, k| if (std.mem.startsWith(u8, it.text(), label)) return @intCast(k);
    return null;
}

test "clip loop: the menu's Loop switches it, a looped clip's right edge extends past its media and repeats with seams" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const c0 = f.p.tracks.items[0].clips.items[0].id; // 0..4 q, media 60 s
    // right-click in the waveform body → the clip menu, Loop on
    const n = f.v.findNode(.{ .clip = c0 }).?;
    try f.v.inject(.{ .pointer_down = .{ .x = n.rect.x + n.rect.w / 2, .y = n.rect.y + n.rect.h - 6, .button = .right } });
    try f.v.inject(.{ .pointer_up = .{ .x = n.rect.x + n.rect.w / 2, .y = n.rect.y + n.rect.h - 6 } });
    try f.frame();
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .clip and f.v.ctx.clip == c0);
    cm.choose(&f.v, menuHas(&f.v, "Loop").?);
    try f.flush();
    try f.frame();
    const lp = f.p.tracks.items[0].clips.items[0].loop;
    try testing.expect(lp.on and lp.start == 0 and lp.end > 0);
    // the length is now free: extend to 12 q (the media alone would allow it too; the loop repeats)
    _ = try f.p.apply(gpa, .{ .trim_clip = .{ .clip = c0, .start = 0, .length = 8 * tpq, .offset = 0 } });
    try f.frame();
    try f.frame();
    var seams: usize = 0;
    for (f.v.nodes.items) |nd| seams += @intFromBool(nd.target == .loop_seam);
    try testing.expectEqual(@as(usize, 1), seams); // 0..4 | 4..8
    // the clip bar: LOOP toggles, Loop end +1 beat
    f.v.sel_clip = c0;
    f.v.bottom = .devices;
    try f.frame();
    try f.frame();
    if (f.v.findNode(.{ .clip_loop_step = .{ .clip = c0, .what = 2, .delta = 1 } })) |b| {
        const e0 = f.p.tracks.items[0].clips.items[0].loop.end;
        try f.v.inject(.{ .pointer_down = .{ .x = b.rect.x + 4, .y = b.rect.y + 4 } });
        try f.v.inject(.{ .pointer_up = .{ .x = b.rect.x + 4, .y = b.rect.y + 4 } });
        try f.frame();
        try testing.expectEqual(e0 + 24_000, f.p.tracks.items[0].clips.items[0].loop.end); // a beat at 120 bpm, 48 kHz
    }
}

test "right-click: empty lane → Live's selection menu (insert marker moves there); inside a selection it stays; Control-click is a right-click" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const pt = f.xy(1, 20 * tpq);
    try f.v.inject(.{ .pointer_down = .{ .x = pt[0], .y = pt[1], .button = .right } });
    try f.v.inject(.{ .pointer_up = .{ .x = pt[0], .y = pt[1] } });
    try f.frame();
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .selection);
    try testing.expect(menuHas(&f.v, "Paste") != null and menuHas(&f.v, "Insert silence") != null and menuHas(&f.v, "Duplicate time") != null);
    try testing.expectEqual(@as(Tick, 20 * tpq), arrsel.range(&f.v).start); // the marker moved there
    try f.key(.escape, .{});
    // a selection 9..12 on T0, Control-click inside it: the menu opens, the selection stays
    try f.dragSel(0, 9 * tpq, 0, 12 * tpq, .{});
    const q = f.xy(0, 10 * tpq);
    try f.v.inject(.{ .pointer_down = .{ .x = q[0], .y = q[1], .mods = .{ .ctrl = true } } });
    try f.v.inject(.{ .pointer_up = .{ .x = q[0], .y = q[1] } });
    try f.frame();
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .selection);
    try testing.expectEqual(@as(Tick, 9 * tpq), arrsel.range(&f.v).start);
    try testing.expectEqual(@as(Tick, 12 * tpq), arrsel.range(&f.v).end);
    // Duplicate time from the menu: later material moves right by 3 q
    const before = f.endOf(0);
    cm.choose(&f.v, menuHas(&f.v, "Duplicate time").?);
    try f.flush();
    try testing.expectEqual(before + 3 * tpq, f.endOf(0));
}

test "Space plays from the selection's start, as in Live: a range (either direction), a clip, ⌘-clicked clips" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    // a time selection dragged right to left in the gap between T0's clips: from its left edge
    f.status.playhead = 0;
    try f.dragSel(0, 7 * tpq, 0, 5 * tpq, .{});
    try f.key(.space, .{});
    try testing.expectEqual(@as(Tick, 5 * tpq), f.status.playhead);
    try testing.expectEqual(@as(?Tick, 5 * tpq), f.v.arr.start_marker);
    // while playing, Space only stops (no jump)
    f.status.playing = true;
    f.status.playhead = 6 * tpq;
    try f.key(.space, .{});
    try testing.expectEqual(@as(Tick, 6 * tpq), f.status.playhead);
    f.status.playing = false;
    // a clip selected by its title bar: from the clip's start, not where it was clicked
    try f.clickTitle(1, 12 * tpq, .{});
    try f.key(.space, .{});
    try testing.expectEqual(@as(Tick, 8 * tpq), f.status.playhead);
    // ⌘-click a second clip: from the earliest selected clip
    try f.clickTitle(2, 2 * tpq, cmd);
    f.status.playhead = 3 * tpq;
    try f.key(.space, .{});
    try testing.expectEqual(@as(Tick, 0), f.status.playhead);
}


// ------------------------------------------------------------------ D118: Live-compliant edits

fn clipAt(f: *F, track: usize, start: Tick) ?core.Clip {
    for (f.p.tracks.items[track].clips.items) |c| if (c.start == start) return c;
    return null;
}

test "D118 ←/→ move a two-track time selection's material by the grid (cut at its edges); ⌘Z undoes it in one step" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    const g = arrsel.gridTicks(&f.v, 4);
    try f.dragSel(0, 1 * tpq, 1, 3 * tpq, .{});
    try f.key(.right, .{});
    for (0..2) |ti| {
        const moved = clipAt(&f, ti, 1 * tpq + g) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(Tick, 2 * tpq), moved.length);
        try testing.expectEqual(@as(u64, 24_000), moved.offset); // still plays the source from 1 q (½ s)
        try testing.expect(clipAt(&f, ti, 1 * tpq) == null); // the gap it left
    }
    try testing.expectEqual(@as(usize, 2), f.clipsOn(2)); // T2 was not selected
    try testing.expectEqual(1 * tpq + g, arrsel.range(&f.v).start); // the selection follows
    try f.key(.left, .{});
    try f.key(.left, .{});
    try testing.expectEqual(1 * tpq - g, arrsel.range(&f.v).start);
    try testing.expect(clipAt(&f, 0, 1 * tpq - g) != null);
    for (0..3) |_| try testing.expect(try f.h.undo(gpa, &f.p)); // three presses, three steps
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try testing.expectEqual(@as(Tick, 4 * tpq), f.p.tracks.items[0].clips.items[0].length);
}

test "D118 ↑/↓ move a selected clip to the next track (replacing what it lands on); ⌘→ nudges off the grid; ⌥→ marker to the next clip edge" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const c0 = f.p.tracks.items[0].clips.items[0].id;
    try f.clickTitle(0, 2 * tpq, .{});
    f.v.pointer = f.xy(0, 2 * tpq);
    try f.key(.down, .{});
    try testing.expectEqual(@as(usize, 1), f.p.findClip(c0).?.track); // same clip, on T1
    try testing.expectEqual(@as(usize, 2), f.clipsOn(1)); // T1's own 0..4 was replaced
    try testing.expectEqual(@as(usize, 1), f.clipsOn(0));
    try testing.expectEqual(f.p.tracks.items[1].id, f.v.sel_track.?);
    try f.key(.right, cmd); // fine: one point of time
    const c = f.p.tracks.items[1].clips.items[f.p.findClip(c0).?.clip];
    try testing.expect(c.start > 0 and c.start < arrsel.gridTicks(&f.v, 4));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(@as(usize, 0), f.p.findClip(c0).?.track);
    // ⌥→ from an insert marker between clips: the next clip edge (Live 12 manual §6.9)
    try f.clickAt(2, 5 * tpq, .{});
    f.v.pointer = f.xy(2, 5 * tpq);
    try f.key(.right, .{ .alt = true });
    try testing.expectEqual(@as(Tick, 8 * tpq), arrsel.range(&f.v).start);
    try f.key(.left, .{ .alt = true });
    try testing.expectEqual(@as(Tick, 4 * tpq), arrsel.range(&f.v).start);
}

test "D118 R reverses the audio inside a time selection (cut at its edges, position kept); a range with MIDI is left alone" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 6 * tpq);
    try f.dragSel(0, 1 * tpq, 0, 3 * tpq, .{});
    try f.key(.r, .{});
    try testing.expectEqual(@as(usize, 4), f.clipsOn(0)); // 0..1 · reversed 1..3 · 3..4 · 8..16
    const r = clipAt(&f, 0, 1 * tpq).?;
    try testing.expectEqual(@as(core.MediaId, 2), r.media); // the reversed sample
    try testing.expectEqual(@as(Tick, 2 * tpq), r.length);
    try testing.expectEqual(@as(u64, 48_000 * 60 - 72_000), r.offset); // source 1.5 s … 0.5 s backwards
    try testing.expectEqual(@as(core.MediaId, 1), clipAt(&f, 0, 0).?.media);
    // a MIDI clip in the range: nothing happens (Live 12 manual §6.9)
    const mt = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("M"), .kind = .midi } })).created;
    _ = try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = mt, .start = 0, .length = 8 * tpq } });
    try f.frame();
    const mi = f.p.trackIndex(mt).?;
    try f.dragSel(2, 1 * tpq, mi, 3 * tpq, .{});
    const before = f.steps;
    try f.key(.r, .{});
    try testing.expectEqual(before, f.steps);
    try testing.expectEqual(@as(usize, 2), f.clipsOn(2));
}

test "D118 ⌘D on two selected clips: copies right after them, the copies become the selection, ⌘D again continues" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickTitle(0, 2 * tpq, cmd);
    try f.clickTitle(1, 2 * tpq, cmd);
    f.v.pointer = f.xy(0, 2 * tpq);
    try f.key(.d, cmd);
    try f.frame();
    for (0..2) |ti| try testing.expect(clipAt(&f, ti, 4 * tpq) != null);
    var sel: std.ArrayList(Id) = .empty;
    defer sel.deinit(gpa);
    try arrsel.selectedClips(&f.v, &f.p, &sel, gpa);
    try testing.expectEqual(@as(usize, 2), sel.items.len);
    for (sel.items) |id| try testing.expectEqual(@as(Tick, 4 * tpq), f.p.tracks.items[f.p.findClip(id).?.track].clips.items[f.p.findClip(id).?.clip].start);
    try f.key(.d, cmd);
    try f.frame();
    for (0..2) |ti| try testing.expectEqual(@as(Tick, 4 * tpq), clipAt(&f, ti, 8 * tpq).?.length); // replaced 8..12 of the long clip
}

test "D118 Shift-drag near a clip's right edge stretches it (warped, not trimmed), with the stretch cursor; several selected clips stretch together" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const shift: T.Mods = .{ .shift = true };
    const L = f.v.layout();
    const row = f.v.trackRow(L, 0);
    const x_edge = f.v.tickToX(L, 4 * tpq) - 2;
    const y = row.y + row.h / 2;
    try f.v.inject(.{ .pointer_move = .{ .x = x_edge, .y = y, .mods = shift } });
    try f.frame();
    try testing.expectEqual(T.Cursor.stretch, f.v.cursor());
    try f.v.inject(.{ .pointer_down = .{ .x = x_edge, .y = y, .mods = shift } });
    try f.v.inject(.{ .pointer_move = .{ .x = f.v.tickToX(L, 8 * tpq), .y = y, .mods = shift } });
    try testing.expectEqual(T.Cursor.stretch, f.v.cursor());
    try f.v.inject(.{ .pointer_up = .{ .x = f.v.tickToX(L, 8 * tpq), .y = y, .mods = shift } });
    try f.frame();
    const c = clipAt(&f, 0, 0).?;
    try testing.expectEqual(@as(Tick, 8 * tpq), c.length);
    try testing.expect(c.warp.on);
    // the end of the clip still plays the source frame it did (2 s at 120 BPM): slowed down
    const end = core.arrange.frameAt(gpa, &f.p, 0, &c, 8 * tpq);
    try testing.expect(end >= 95_990 and end <= 96_010);
    try testing.expect(try f.h.undo(gpa, &f.p)); // one step
    try testing.expectEqual(@as(Tick, 4 * tpq), clipAt(&f, 0, 0).?.length);
    // two selected clips, Shift-drag the left edge of one: both shrink toward their joint end
    try f.clickAt(2, 5 * tpq, .{}); // (a plain click elsewhere clears the clip selection)
    try f.clickTitle(0, 2 * tpq, cmd);
    try f.clickTitle(1, 2 * tpq, cmd);
    const r1 = f.v.trackRow(f.v.layout(), 1);
    const xl = f.v.tickToX(f.v.layout(), 0) + 2;
    try f.v.inject(.{ .pointer_down = .{ .x = xl, .y = r1.y + r1.h / 2, .mods = shift } });
    try f.v.inject(.{ .pointer_move = .{ .x = f.v.tickToX(f.v.layout(), 2 * tpq), .y = r1.y + r1.h / 2, .mods = shift } });
    try f.v.inject(.{ .pointer_up = .{ .x = f.v.tickToX(f.v.layout(), 2 * tpq), .y = r1.y + r1.h / 2, .mods = shift } });
    try f.frame();
    for (0..2) |ti| {
        const s = clipAt(&f, ti, 2 * tpq) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(Tick, 2 * tpq), s.length);
        try testing.expect(s.warp.on);
    }
}

// ------------------------------------------------------------------ ⌥-drag copies (seldrag_ui)

const alt: T.Mods = .{ .alt = true };

/// Title-bar point of track `ti` at time `t` (where a press grabs the clip).
fn titleXY(f: *F, ti: usize, t: Tick) [2]f32 {
    const L = f.v.layout();
    return .{ f.v.tickToX(L, t), f.v.trackRow(L, ti).y + 6 };
}

/// A pointer gesture in frames, as a user's: press, each move in its own frame, release.
fn gesture(f: *F, pts: []const [2]f32, mods: []const T.Mods) !void {
    try f.frame();
    try f.v.inject(.{ .pointer_down = .{ .x = pts[0][0], .y = pts[0][1], .mods = mods[0] } });
    try f.frame();
    for (pts[1..], mods[1..]) |q, m| {
        try f.v.inject(.{ .pointer_move = .{ .x = q[0], .y = q[1], .mods = m } });
        try f.frame();
    }
    const last = pts[pts.len - 1];
    try f.v.inject(.{ .pointer_up = .{ .x = last[0], .y = last[1], .mods = mods[mods.len - 1] } });
    try f.frame();
}

fn headLabel(f: *F) []const u8 {
    const t = f.h.tree orelse return "";
    return t.nodes.items[t.head].labelSlice();
}

test "⌥-drag a clip: a copy lands where it is released (another track), the original stays, the copy is selected; one undo step \"duplicate clips\"" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const a = titleXY(&f, 0, 1 * tpq);
    const mid = titleXY(&f, 1, 12 * tpq);
    const b = titleXY(&f, 2, 21 * tpq);
    try f.frame();
    try f.v.inject(.{ .pointer_down = .{ .x = a[0], .y = a[1], .mods = alt } });
    try f.v.inject(.{ .pointer_move = .{ .x = mid[0], .y = mid[1], .mods = alt } });
    try f.frame();
    try testing.expectEqual(T.Cursor.copy, f.v.cursor()); // the copy cursor while copying
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0)); // nothing changes before the release
    try f.v.inject(.{ .pointer_move = .{ .x = b[0], .y = b[1], .mods = alt } });
    try f.v.inject(.{ .pointer_up = .{ .x = b[0], .y = b[1], .mods = alt } });
    try f.frame();
    try f.frame();
    try testing.expect(clipAt(&f, 0, 0) != null); // the original stays
    const c = clipAt(&f, 2, 20 * tpq) orelse return error.TestUnexpectedResult; // the copy: 20..24 on T2
    try testing.expectEqual(@as(Tick, 4 * tpq), c.length);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(2));
    try testing.expectEqual(c.id, f.v.sel_clip.?); // Live: the copy is selected
    try testing.expectEqualStrings("duplicate_clips", headLabel(&f));
    try testing.expect(try f.h.undo(gpa, &f.p)); // one step
    try testing.expectEqual(@as(usize, 2), f.clipsOn(2));
    try testing.expect(clipAt(&f, 0, 0) != null);
}

test "⌥ pressed during a clip drag switches it to a copy, let go again to a move; one undo step either way" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    // plain drag (the clip moves live), ⌥ pressed on the way: the clip goes back, a copy lands
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), titleXY(&f, 0, 21 * tpq), titleXY(&f, 0, 25 * tpq) }, &.{ .{}, .{}, alt });
    try f.frame();
    try testing.expect(clipAt(&f, 0, 0) != null); // back where it was
    try testing.expect(clipAt(&f, 0, 20 * tpq) == null); // the live move was taken back
    try testing.expect(clipAt(&f, 0, 24 * tpq) != null); // the copy
    try testing.expectEqualStrings("duplicate_clips", headLabel(&f));
    try testing.expect(try f.h.undo(gpa, &f.p)); // move + copy = one step
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try testing.expect(clipAt(&f, 0, 0) != null);
    try testing.expect(!(try f.h.undo(gpa, &f.p))); // and nothing before it
    // ⌥ at the press, let go before the release: a move
    try gesture(&f, &.{ titleXY(&f, 1, 1 * tpq), titleXY(&f, 1, 21 * tpq), titleXY(&f, 1, 25 * tpq) }, &.{ alt, alt, .{} });
    try f.frame();
    try testing.expect(clipAt(&f, 1, 0) == null);
    try testing.expect(clipAt(&f, 1, 24 * tpq) != null);
    try testing.expectEqual(@as(usize, 2), f.clipsOn(1));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expect(clipAt(&f, 1, 0) != null);
}

test "drag one of several selected clips: they all move (across tracks); ⌥: copied; a click without a drag selects just it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickTitle(0, 2 * tpq, cmd);
    try f.clickTitle(1, 2 * tpq, cmd);
    // ⌥-drag one of them a track down and 20 beats later: both are copied, one row down
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), titleXY(&f, 1, 11 * tpq), titleXY(&f, 1, 21 * tpq) }, &.{ alt, alt, alt });
    try f.frame();
    try testing.expect(clipAt(&f, 0, 0) != null and clipAt(&f, 1, 0) != null); // originals stay
    try testing.expect(clipAt(&f, 1, 20 * tpq) != null and clipAt(&f, 2, 20 * tpq) != null);
    try testing.expectEqualStrings("duplicate_clips", headLabel(&f));
    var sel: std.ArrayList(Id) = .empty;
    defer sel.deinit(gpa);
    try arrsel.selectedClips(&f.v, &f.p, &sel, gpa);
    try testing.expectEqual(@as(usize, 2), sel.items.len); // the copies are the selection now
    for (sel.items) |id| try testing.expectEqual(@as(Tick, 20 * tpq), f.p.tracks.items[f.p.findClip(id).?.track].clips.items[f.p.findClip(id).?.clip].start);
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expect(clipAt(&f, 2, 20 * tpq) == null);
    // a plain drag moves both (ids kept)
    try f.clickAt(2, 5 * tpq, .{});
    try f.clickTitle(0, 2 * tpq, cmd);
    try f.clickTitle(1, 2 * tpq, cmd);
    const id0 = clipAt(&f, 0, 0).?.id;
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), titleXY(&f, 0, 21 * tpq) }, &.{ .{}, .{} });
    try testing.expectEqual(@as(Tick, 20 * tpq), clipAt(&f, 0, 20 * tpq).?.start);
    try testing.expectEqual(id0, clipAt(&f, 0, 20 * tpq).?.id);
    try testing.expect(clipAt(&f, 1, 20 * tpq) != null and clipAt(&f, 1, 0) == null);
    // a click on one of them (no drag): just it
    try f.clickTitle(0, 21 * tpq, .{});
    sel.clearRetainingCapacity();
    try arrsel.selectedClips(&f.v, &f.p, &sel, gpa);
    try testing.expectEqual(@as(usize, 1), sel.items.len);
}

test "drag inside a time selection moves its material, ⌥ copies it (originals untouched); a click there sets the insert marker" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.dragSel(0, 9 * tpq, 1, 11 * tpq, .{}); // 9..11 on T0 + T1 (inside the long clips' bodies)
    try gesture(&f, &.{ f.xy(0, 10 * tpq), f.xy(0, 15 * tpq), f.xy(0, 20 * tpq) }, &.{ alt, alt, alt });
    try f.frame();
    for (0..2) |ti| {
        try testing.expectEqual(@as(Tick, 8 * tpq), clipAt(&f, ti, 8 * tpq).?.length); // not split
        const c = clipAt(&f, ti, 19 * tpq) orelse return error.TestUnexpectedResult; // copy 19..21
        try testing.expectEqual(@as(Tick, 2 * tpq), c.length);
    }
    try testing.expectEqual(@as(Tick, 19 * tpq), arrsel.range(&f.v).start); // the selection is on the copy
    try testing.expectEqualStrings("duplicate_clips", headLabel(&f));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expect(clipAt(&f, 0, 19 * tpq) == null);
    // without ⌥: the material moves (cut at the selection's edges)
    try f.dragSel(0, 9 * tpq, 1, 11 * tpq, .{});
    try gesture(&f, &.{ f.xy(0, 10 * tpq), f.xy(0, 20 * tpq) }, &.{ .{}, .{} });
    for (0..2) |ti| {
        try testing.expect(clipAt(&f, ti, 19 * tpq) != null);
        try testing.expect(clipAt(&f, ti, 8 * tpq).?.length == 1 * tpq); // 8..9 left, 9..11 gone
    }
    // a click inside the selection: the insert marker there
    try f.dragSel(0, 12 * tpq, 1, 14 * tpq, .{});
    try f.clickAt(0, 13 * tpq, .{});
    try testing.expectEqual(@as(Tick, 13 * tpq), arrsel.range(&f.v).start);
    try testing.expectEqual(@as(Tick, 13 * tpq), arrsel.range(&f.v).end);
}

test "⌥-drag snaps like a move (the grid), ⌘ held during the drag bypasses it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const g = arrsel.gridTicks(&f.v, 4);
    const L = f.v.layout();
    const a = titleXY(&f, 0, 1 * tpq);
    // release a third of a grid step past 20 beats
    const off = f.v.tickToX(L, 21 * tpq + @divTrunc(g, 3)) - f.v.tickToX(L, 21 * tpq);
    const b = [2]f32{ titleXY(&f, 2, 21 * tpq)[0] + off, titleXY(&f, 2, 21 * tpq)[1] };
    try gesture(&f, &.{ a, b }, &.{ alt, alt });
    try f.frame();
    try testing.expect(clipAt(&f, 2, 20 * tpq) != null); // snapped back onto the grid
    // ⌘ held during the drag (at the press it would be Live's ⌘-click: add to the selection)
    const altcmd: T.Mods = .{ .alt = true, .cmd = true };
    try gesture(&f, &.{ a, b }, &.{ alt, altcmd });
    try f.frame();
    var off_grid = false;
    for (f.p.tracks.items[2].clips.items) |c| off_grid = off_grid or (c.start > 20 * tpq and c.start < 20 * tpq + g);
    try testing.expect(off_grid);
}

// ------------------------------------------------------------------ D151–D153 moving material

/// Order-independent fingerprint of everything a move can touch (clips, MIDI clips, notes,
/// automation), ids left out (a redo may re-create pieces).
fn stateHash(p: *const core.Project) u64 {
    var sum: u64 = 0;
    const H = std.hash.Wyhash;
    for (p.tracks.items, 0..) |t, ti| {
        for (t.clips.items) |c| sum +%= H.hash(1, std.mem.asBytes(&[_]i64{ @intCast(ti), c.start, c.length, @intCast(c.offset), @intCast(c.media), c.fade_in, c.fade_out }));
        for (t.midi_clips.items) |c| sum +%= H.hash(2, std.mem.asBytes(&[_]i64{ @intCast(ti), c.start, c.length, c.offset }));
        for (t.notes.items) |n| sum +%= H.hash(3, std.mem.asBytes(&[_]i64{ @intCast(ti), n.tick, n.length, n.key }));
        for (t.auto_points.items) |q| sum +%= H.hash(4, std.mem.asBytes(&[_]i64{ @intCast(ti), q.tick, @intFromFloat(q.value * 1e6), @intFromFloat(q.bend * 1e6) }));
        sum +%= H.hash(5, std.mem.asBytes(&[_]i64{ @intCast(ti), @intCast(t.auto_lanes.items.len) }));
    }
    return sum;
}

const autoAt = core.arrange.auto.valueAt;

/// Where a MIDI note plays on the timeline (its clip's start + note − start marker), for the
/// main-playlist clips of track `ti` whose window holds the note's start.
fn notePlays(p: *const core.Project, ti: usize, key: u7) ?Tick {
    const t = &p.tracks.items[ti];
    for (t.midi_clips.items) |c| for (t.notes.items) |n| if (n.clip == c.id and n.key == key and n.tick >= c.offset and n.tick < c.offset + c.length)
        return c.start + n.tick - c.offset;
    return null;
}

/// T0..T2 audio (0..4 and 8..16 beats), T3 MIDI 0..16 beats (notes at 8.5, 9.5, 15.5 beats),
/// T0 volume automation: a ramp 0.1 → 0.9 over 0..16 beats.
fn movesFixture(f: *F) !struct { mt: Id, mc: Id, lane: Id } {
    const gpa = f.gpa;
    const mt = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("M"), .kind = .midi } })).created;
    const mc = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = mt, .start = 0, .length = 16 * tpq } })).created;
    _ = try f.p.apply(gpa, .{ .add_notes = .{ .clip = mc, .notes = &.{
        .{ .tick = 8 * tpq + tpq / 2, .length = tpq / 4, .key = 60 }, .{ .tick = 9 * tpq + tpq / 2, .length = tpq / 4, .key = 62 }, .{ .tick = 15 * tpq + tpq / 2, .length = tpq / 4, .key = 64 },
    } } });
    const t0 = f.p.tracks.items[0].id;
    const lane = (try f.p.apply(gpa, .{ .add_auto_lane = .{ .track = t0, .addr = .{ .owner = t0, .param = core.project.params.track_gain } } })).created;
    _ = try f.p.apply(gpa, .{ .add_auto_points = .{ .lane = lane, .points = &.{ .{ .tick = 0, .value = 0.1 }, .{ .tick = 16 * tpq, .value = 0.9 } } } });
    return .{ .mt = mt, .mc = mc, .lane = lane };
}

fn ramp16(t: Tick) f32 {
    return 0.1 + 0.8 * @as(f32, @floatFromInt(@min(t, 16 * tpq))) / @as(f32, 16 * tpq);
}

test "D151 →×3 on a range over audio, MIDI and automation sticking out both sides: cut at the edges, only the inside moves, selection follows; one step per press; redo exact" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const x = try movesFixture(&f);
    try f.frame();
    f.v.pointer = f.xy(0, 12 * tpq);
    const g = arrsel.gridTicks(&f.v, 4);
    try testing.expectEqual(@as(Tick, tpq), g); // the beat grid at this zoom
    const h0 = stateHash(&f.p);
    try f.dragSel(0, 9 * tpq, 3, 11 * tpq, .{}); // 9..11 beats over T0..T3, inside the 8..16 clips
    var st: std.ArrayList(Id) = .empty;
    defer st.deinit(gpa);
    try arrsel.tracks(&f.v, &f.p, &st, gpa);
    try testing.expectEqual(@as(usize, 4), st.items.len);
    var hs: [3]u64 = undefined;
    for (&hs) |*h| {
        try f.key(.right, .{});
        h.* = stateHash(&f.p);
    }
    const d = 3 * g;
    try testing.expectEqual(9 * tpq + d, arrsel.range(&f.v).start); // the selection follows
    try testing.expectEqual(11 * tpq + d, arrsel.range(&f.v).end);
    for (0..3) |ti| {
        // left of the range: as it was (8..9, offset 1 s)
        const left = clipAt(&f, ti, 8 * tpq) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(Tick, tpq), left.length);
        try testing.expectEqual(@as(u64, 48_000), left.offset);
        // the inside moved 3 beats and still plays the source from beat 9 (clip offset 1 s + ½ s)
        const moved = clipAt(&f, ti, 12 * tpq) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(Tick, 2 * tpq), moved.length);
        try testing.expectEqual(@as(u64, 72_000), moved.offset);
        // right of it: what the moved part did not cover, its own audio (offset at beat 14)
        const right = clipAt(&f, ti, 14 * tpq) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(Tick, 2 * tpq), right.length);
        try testing.expectEqual(@as(u64, 48_000 + 6 * 24_000), right.offset);
        for (f.p.tracks.items[ti].clips.items) |c| try testing.expect(c.start + c.length <= 9 * tpq or c.start >= 12 * tpq); // 9..12: left empty
        try testing.expect(clipAt(&f, ti, 0) != null); // the 0..4 clip: untouched
    }
    // MIDI: the note at 9.5 beats moved with its piece, those outside stayed
    try testing.expectEqual(9 * tpq + tpq / 2 + d, notePlays(&f.p, 3, 62).?);
    try testing.expectEqual(8 * tpq + tpq / 2, notePlays(&f.p, 3, 60).?);
    try testing.expectEqual(15 * tpq + tpq / 2, notePlays(&f.p, 3, 64).?);
    // automation: the ramp's 9..11 beats now at 12..14; before 9 and from 14 beats on as before
    for ([_]Tick{ 0, 4 * tpq, 9 * tpq - 1 }) |t| try testing.expect(@abs(autoAt(&f.p, x.lane, t) - ramp16(t)) < 1e-4);
    for ([_]Tick{ 9 * tpq, 10 * tpq, 11 * tpq - 1 }) |t| try testing.expect(@abs(autoAt(&f.p, x.lane, t + d) - ramp16(t)) < 1e-4);
    for ([_]Tick{ 14 * tpq, 15 * tpq, 17 * tpq }) |t| try testing.expect(@abs(autoAt(&f.p, x.lane, t) - ramp16(t)) < 1e-4);
    // one undo step per press; redo restores each exactly
    for (0..3) |k| {
        try testing.expect(try f.h.undo(gpa, &f.p));
        try testing.expectEqual(if (k == 2) h0 else hs[1 - k], stateHash(&f.p));
    }
    for (hs) |h| {
        try testing.expect(try f.h.redo(gpa, &f.p));
        try testing.expectEqual(h, stateHash(&f.p));
    }
}

test "D151 ↓ moves the range with its automation onto the next track's volume; its own volume outside the range stays" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const x = try movesFixture(&f);
    const t1 = f.p.tracks.items[1].id;
    _ = try f.p.apply(gpa, .{ .set_track_gain = .{ .track = t1, .db = -6 } });
    try f.frame();
    try f.dragSel(0, 1 * tpq, 0, 3 * tpq, .{});
    f.v.pointer = f.xy(0, 2 * tpq);
    try f.key(.down, .{});
    const l1 = core.arrange.auto.laneOf(&f.p, .{ .owner = t1, .param = core.project.params.track_gain }) orelse return error.TestUnexpectedResult;
    const base: f32 = (-6.0 + 60.0) / 66.0;
    for ([_]Tick{ 1 * tpq, 2 * tpq, 3 * tpq - 1 }) |t| try testing.expect(@abs(autoAt(&f.p, l1, t) - ramp16(t)) < 1e-4);
    for ([_]Tick{ 0, 2 * tpq, 5 * tpq }) |t| try testing.expect(@abs(autoAt(&f.p, x.lane, t) - ramp16(t)) < 1e-4); // T0: the gap a line on the same ramp
    try testing.expect(@abs(autoAt(&f.p, l1, 2 * tpq) - ramp16(2 * tpq)) < 1e-4); // T0's value landed on T1
    for ([_]Tick{ 0, tpq / 2, 3 * tpq, 10 * tpq }) |t| try testing.expect(@abs(autoAt(&f.p, l1, t) - base) < 1e-4);
    // the audio went too (T0's 1..3 piece now on T1, T1's 1..3 replaced)
    try testing.expectEqual(@as(Tick, 2 * tpq), clipAt(&f, 1, 1 * tpq).?.length);
    try testing.expect(clipAt(&f, 0, 1 * tpq) == null);
    try testing.expect(try f.h.undo(gpa, &f.p)); // one step: the lane it made goes too
    try testing.expect(core.arrange.auto.laneOf(&f.p, .{ .owner = t1, .param = core.project.params.track_gain }) == null);
}

test "D152 a clip dragged partly / fully over another wins; moving it away does not restore; ⌘Z does (one step per drag)" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    // T0: A = 0..4, B = 8..16. Drag A (title) 6 beats later: 6..10 covers B's 8..10
    const a_id = clipAt(&f, 0, 0).?.id;
    const h0 = stateHash(&f.p);
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), titleXY(&f, 0, 4 * tpq), titleXY(&f, 0, 7 * tpq) }, &.{ .{}, .{}, .{} });
    try testing.expectEqual(@as(Tick, 6 * tpq), f.p.tracks.items[0].clips.items[f.p.findClip(a_id).?.clip].start);
    const b_rest = clipAt(&f, 0, 10 * tpq) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(Tick, 6 * tpq), b_rest.length); // 10..16 stays
    try testing.expectEqual(@as(u64, 48_000 + 48_000), b_rest.offset); // still plays its own audio from there
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    const h1 = stateHash(&f.p);
    // drag A away again (to 20 beats): B's covered 8..10 does not come back
    try gesture(&f, &.{ titleXY(&f, 0, 7 * tpq), titleXY(&f, 0, 21 * tpq) }, &.{ .{}, .{} });
    try testing.expect(clipAt(&f, 0, 8 * tpq) == null);
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h1, stateHash(&f.p));
    try testing.expect(try f.h.undo(gpa, &f.p)); // the first drag, move + cut, in one step
    try testing.expectEqual(h0, stateHash(&f.p));
    // fully inside: A (4 beats) dropped onto 10..14 of B (8..16): B → 8..10 and 14..16
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), titleXY(&f, 0, 11 * tpq) }, &.{ .{}, .{} });
    try testing.expectEqual(@as(Tick, 2 * tpq), clipAt(&f, 0, 8 * tpq).?.length);
    const tail = clipAt(&f, 0, 14 * tpq) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(Tick, 2 * tpq), tail.length);
    try testing.expectEqual(@as(u64, 48_000 + 6 * 24_000), tail.offset);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(0));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
    // fully covering: B (8 beats) dragged onto A (0..4) at 0: A is gone, nothing left of it
    try gesture(&f, &.{ titleXY(&f, 0, 9 * tpq), titleXY(&f, 0, 1 * tpq) }, &.{ .{}, .{} });
    try testing.expect(f.p.findClip(a_id) == null);
    try testing.expectEqual(@as(usize, 1), f.clipsOn(0));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
}

test "D31 by keys: → on a selected clip moves its automation with it, as a drag does; one undo step per press" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const t0 = f.p.tracks.items[0].id;
    const lane = (try f.p.apply(gpa, .{ .add_auto_lane = .{ .track = t0, .addr = .{ .owner = t0, .param = core.project.params.track_gain } } })).created;
    _ = try f.p.apply(gpa, .{ .add_auto_points = .{ .lane = lane, .points = &.{ .{ .tick = 1 * tpq, .value = 0.2 }, .{ .tick = 3 * tpq, .value = 0.6 }, .{ .tick = 12 * tpq, .value = 0.9 } } } });
    try f.frame();
    const h0 = stateHash(&f.p);
    try f.clickTitle(0, 2 * tpq, .{}); // A = 0..4
    f.v.pointer = f.xy(0, 2 * tpq);
    const g = arrsel.gridTicks(&f.v, 4);
    try f.key(.right, .{});
    try testing.expect(clipAt(&f, 0, g) != null);
    var ticks: [3]Tick = undefined;
    for (f.p.tracks.items[0].auto_points.items, 0..) |q, k| ticks[k] = q.tick;
    std.mem.sort(Tick, &ticks, {}, std.sort.asc(Tick));
    try testing.expectEqualSlices(Tick, &.{ 1 * tpq + g, 3 * tpq + g, 12 * tpq }, &ticks); // the point outside stays
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
}

test "D152 a clip moved with the arrows onto another cuts it; ⌥-drag copies win the same way (D144)" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const h0 = stateHash(&f.p);
    // select A (0..4 on T0), → until it overlaps B (8..16): 6 presses of the beat grid → 6..10
    try f.clickTitle(0, 2 * tpq, .{});
    f.v.pointer = f.xy(0, 2 * tpq);
    const g = arrsel.gridTicks(&f.v, 4);
    const n: usize = @intCast(@divTrunc(6 * tpq, g));
    for (0..n) |_| try f.key(.right, .{});
    try testing.expect(clipAt(&f, 0, 6 * tpq) != null);
    try testing.expect(clipAt(&f, 0, 8 * tpq) == null);
    try testing.expectEqual(@as(Tick, 6 * tpq), clipAt(&f, 0, 10 * tpq).?.length);
    // ← back: nothing comes back
    for (0..n) |_| try f.key(.left, .{});
    try testing.expect(clipAt(&f, 0, 0) != null and clipAt(&f, 0, 8 * tpq) == null);
    for (0..2 * n) |_| try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
    // ⌥-drag A's copy onto 10..14 of B: B splits around it, A stays
    try f.clickAt(2, 5 * tpq, .{});
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), titleXY(&f, 0, 11 * tpq) }, &.{ alt, alt });
    try testing.expect(clipAt(&f, 0, 0) != null);
    try testing.expectEqual(@as(Tick, 2 * tpq), clipAt(&f, 0, 8 * tpq).?.length);
    try testing.expectEqual(@as(Tick, 4 * tpq), clipAt(&f, 0, 10 * tpq).?.length);
    try testing.expectEqual(@as(Tick, 2 * tpq), clipAt(&f, 0, 14 * tpq).?.length);
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
}

test "D153 a partly empty range moved onto clips replaces only where its material lands (keys and drag)" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    f.v.pointer = f.xy(0, 4 * tpq);
    try testing.expectEqual(@as(Tick, tpq), arrsel.gridTicks(&f.v, 4));
    const h0 = stateHash(&f.p);
    // 3..8 beats on T0: 3..4 is material, 4..8 empty. → once: the material lands on 4..5 (empty),
    // the empty part over 8..9 of the 8..16 clip, which must stay whole
    try f.dragSel(0, 3 * tpq, 0, 8 * tpq, .{});
    try f.key(.right, .{});
    try testing.expectEqual(@as(Tick, tpq), clipAt(&f, 0, 4 * tpq).?.length);
    const b = clipAt(&f, 0, 8 * tpq) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(Tick, 8 * tpq), b.length);
    try testing.expectEqual(@as(u64, 48_000), b.offset);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(0)); // 0..3, the moved 4..5, B whole
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
    // the same with a drag of the range: 2..6 (2..4 material) dragged 4 beats later in one gesture
    try f.dragSel(0, 2 * tpq, 0, 6 * tpq, .{});
    try gesture(&f, &.{ f.xy(0, 3 * tpq), f.xy(0, 5 * tpq), f.xy(0, 7 * tpq) }, &.{ .{}, .{}, .{} });
    try testing.expectEqual(@as(Tick, 2 * tpq), clipAt(&f, 0, 6 * tpq).?.length);
    try testing.expectEqual(@as(Tick, 8 * tpq), clipAt(&f, 0, 8 * tpq).?.length);
    try testing.expectEqual(@as(usize, 3), f.clipsOn(0));
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(h0, stateHash(&f.p));
}

// ------------------------------------------------------------------ D154 mouse / wheel (draft B, H)

test "D154 B.16 a clip dropped on the empty space below the last track lands on a new track of its kind; one undo step" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const n0 = f.p.tracks.items.len;
    const c0 = clipAt(&f, 0, 0).?.id;
    const L = f.v.layout();
    const below_y = f.v.trackRow(L, 2).y + f.v.trackRow(L, 2).h + 30; // under T2, the last track
    try testing.expect(f.v.belowTracks(L, &f.p, below_y));
    try gesture(&f, &.{ titleXY(&f, 0, 1 * tpq), .{ titleXY(&f, 0, 3 * tpq)[0], below_y } }, &.{ .{}, .{} });
    try testing.expectEqual(n0 + 1, f.p.tracks.items.len);
    const l = f.p.findClip(c0).?;
    const nt = &f.p.tracks.items[l.track];
    try testing.expectEqual(core.TrackKind.audio, nt.kind);
    try testing.expectEqual(@as(usize, 1), nt.clips.items.len);
    try testing.expectEqual(2 * tpq, nt.clips.items[0].start); // moved 2 beats as well
    try testing.expectEqual(@as(usize, 1), f.clipsOn(0)); // gone from T0
    try testing.expect(try f.h.undo(gpa, &f.p)); // move + new track: one step
    try testing.expectEqual(n0, f.p.tracks.items.len);
    try testing.expectEqual(@as(usize, 0), f.p.findClip(c0).?.track);
    // a time selection dragged there: its material goes onto a new track too (⌥: a copy)
    try f.dragSel(0, 1 * tpq, 0, 3 * tpq, .{});
    try gesture(&f, &.{ f.xy(0, 2 * tpq), .{ f.xy(0, 2 * tpq)[0], below_y } }, &.{ alt, alt });
    try testing.expectEqual(n0 + 1, f.p.tracks.items.len);
    try testing.expectEqual(@as(usize, 2), f.clipsOn(0)); // a copy: the source untouched
    var found = false;
    for (f.p.tracks.items) |t| for (t.clips.items) |c| {
        found = found or (t.clips.items.len == 1 and c.start == 1 * tpq and c.length == 2 * tpq and c.offset == 24_000);
    };
    try testing.expect(found);
}

test "D154 H.47/H.48 wheel scrolls the tracks, Shift+wheel the timeline, ⌘+wheel and pinch zoom around the pointer" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    for (0..12) |i| {
        var b: [8]u8 = undefined;
        _ = try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "X{d}", .{i})) } });
    }
    try f.frame();
    const L = f.v.layout();
    const at = f.xy(1, 6 * tpq);
    const sx0 = f.v.scroll_x;
    try f.v.inject(.{ .scroll = .{ .x = at[0], .y = at[1], .dx = 0, .dy = 40, .mods = .{} } });
    try f.frame();
    try testing.expect(f.v.scroll_y > 0); // vertical
    try testing.expectEqual(sx0, f.v.scroll_x);
    const sy = f.v.scroll_y;
    try f.v.inject(.{ .scroll = .{ .x = at[0], .y = at[1], .dx = 0, .dy = 40, .mods = .{ .shift = true } } });
    try f.frame();
    try testing.expectEqual(sy, f.v.scroll_y); // Shift: sideways, not down
    try testing.expect(f.v.scroll_x > sx0);
    // ⌘+wheel: zoom, the time under the pointer stays under it
    const t_at = f.v.xToTick(L, at[0]);
    const ppq0 = f.v.tickToX(L, t_at + tpq) - f.v.tickToX(L, t_at);
    try f.v.inject(.{ .scroll = .{ .x = at[0], .y = at[1], .dx = 0, .dy = -60, .mods = .{ .cmd = true } } });
    try f.frame();
    const ppq1 = f.v.tickToX(f.v.layout(), t_at + tpq) - f.v.tickToX(f.v.layout(), t_at);
    try testing.expect(ppq1 > ppq0 * 1.2);
    try testing.expect(@abs(f.v.tickToX(f.v.layout(), t_at) - at[0]) < 2);
    // pinch (magnify) zooms out around the pointer too
    try f.v.inject(.{ .magnify = .{ .x = at[0], .y = at[1], .amount = -0.3 } });
    try f.frame();
    const ppq2 = f.v.tickToX(f.v.layout(), t_at + tpq) - f.v.tickToX(f.v.layout(), t_at);
    try testing.expect(ppq2 < ppq1);
    try testing.expect(@abs(f.v.tickToX(f.v.layout(), t_at) - at[0]) < 2);
}

test "D154 edge drag trims, Shift at the edge stretches; ⌘ while trimming bypasses the grid" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const L = f.v.layout();
    const row = f.v.trackRow(L, 0);
    const edge = f.v.tickToX(L, 4 * tpq) - 1; // the 0..4 clip's right edge handle
    const y = row.y + row.h / 2;
    const per_q = f.v.tickToX(L, tpq) - f.v.tickToX(L, 0);
    // a plain edge drag 1.3 beats left: trimmed to the beat grid, same audio offset
    try gesture(&f, &.{ .{ edge, y }, .{ edge - per_q * 1.3, y } }, &.{ .{}, .{} });
    var c = clipAt(&f, 0, 0).?;
    try testing.expectEqual(3 * tpq, c.length);
    try testing.expect(!c.warp.on);
    try testing.expect(try f.h.undo(gpa, &f.p));
    // ⌘ held: off the grid
    try gesture(&f, &.{ .{ edge, y }, .{ edge - per_q * 1.3, y } }, &.{ cmd, cmd });
    c = clipAt(&f, 0, 0).?;
    try testing.expect(c.length != 3 * tpq and c.length != 2 * tpq and c.length < 3 * tpq);
    try testing.expect(try f.h.undo(gpa, &f.p));
    // Shift at the edge: stretched (warped), the whole source still plays
    try gesture(&f, &.{ .{ edge, y }, .{ edge + per_q * 4, y } }, &.{ .{ .shift = true }, .{ .shift = true } });
    c = clipAt(&f, 0, 0).?;
    try testing.expect(c.warp.on);
    try testing.expect(c.length > 6 * tpq);
}

test "D162 ⌘L loops the time selection or the selected clips' span and switches the loop on; one undo step" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    // a time range 1..3 over T0..T1
    try f.dragSel(0, 1 * tpq, 1, 3 * tpq, .{});
    const n0 = f.steps;
    try f.key(.l, cmd);
    try testing.expectEqual(n0 + 1, f.steps); // one request
    try testing.expect(f.p.loop_on);
    try testing.expectEqual(@as(Tick, 1 * tpq), f.p.loop_start);
    try testing.expectEqual(@as(Tick, 3 * tpq), f.p.loop_end);
    try testing.expect(try f.h.undo(gpa, &f.p)); // one step: back to no loop at all
    try testing.expect(!f.p.loop_on);
    try testing.expectEqual(@as(Tick, 0), f.p.loop_end);
    // two ⌘-clicked clips: T0 0..4 and T1 8..16 → 0..16
    try f.clickAt(2, 5 * tpq, .{});
    try f.clickTitle(0, 2 * tpq, cmd);
    try f.clickTitle(1, 10 * tpq, cmd);
    try f.key(.l, cmd);
    try testing.expect(f.p.loop_on);
    try testing.expectEqual(@as(Tick, 0), f.p.loop_start);
    try testing.expectEqual(@as(Tick, 16 * tpq), f.p.loop_end);
    // one clicked clip: exactly its span (the loop stays on)
    try f.clickTitle(1, 10 * tpq, .{});
    try f.key(.l, cmd);
    try testing.expect(f.p.loop_on);
    try testing.expectEqual(@as(Tick, 8 * tpq), f.p.loop_start);
    try testing.expectEqual(@as(Tick, 16 * tpq), f.p.loop_end);
    try testing.expect(try f.h.undo(gpa, &f.p));
    try testing.expectEqual(@as(Tick, 0), f.p.loop_start); // back to the two-clip span
    try testing.expectEqual(@as(Tick, 16 * tpq), f.p.loop_end);
}

test "D163 Export Audio: Render Range picks the time selection, the loop or the whole song; Rendered Track Main / all / selected" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const render = @import("render_ui.zig");
    const RO = core.render_opts;
    try f.frame();
    // a loop brace 12..20 (switched off) and a time selection 2..6 over T1 and T2
    f.status.loop_start = 12 * tpq;
    f.status.loop_end = 20 * tpq;
    try f.dragSel(1, 2 * tpq, 2, 6 * tpq, .{});
    _ = try keyReqs(&f, .r, .{ .cmd = true, .shift = true });
    try testing.expectEqual(view.Dialog.render, f.v.dialog);
    const st = &f.v.render;
    try testing.expectEqual(RO.Mode.main, st.s.mode);
    try testing.expectEqual(@as(Tick, 2 * tpq), st.start); // opens on the selection
    try testing.expectEqual(@as(Tick, 4 * tpq), st.len);
    try testing.expectEqual(@as(usize, 2), st.n_tracks);
    try f.frame();
    // D168: the range options sit in the Render Range chooser
    try testing.expect(f.v.findNode(.{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.range), .val = 0 } }) == null);
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.menu), .val = @intFromEnum(render.Menu.range) } });
    try f.frame();
    for (0..3) |i| try testing.expect(f.v.findNode(.{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.range), .val = @intCast(i) } }) != null);
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.range), .val = 1 } });
    try testing.expectEqual(@as(Tick, 12 * tpq), st.start);
    try testing.expectEqual(@as(Tick, 8 * tpq), st.len);
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.range), .val = 2 } });
    try testing.expectEqual(@as(Tick, 0), st.start);
    try testing.expectEqual(@as(Tick, 16 * tpq), st.len); // the song's last clip ends at 16
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.range), .val = 0 } });
    try testing.expectEqual(@as(Tick, 2 * tpq), st.start);
    // what: all tracks / the selected ones, each to its own file
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.mode), .val = 1 } });
    try testing.expectEqual(RO.Mode.all, st.s.mode);
    render.pointerDown(&f.v, .{ .render_ctl = .{ .ctl = @intFromEnum(render.Ctl.mode), .val = 2 } });
    const go = try keyReqs(&f, .enter, .{});
    var got: ?RO.Request = null;
    for (go) |r| if (r == .render_dialog and r.render_dialog == .go) {
        got = r.render_dialog.go;
    };
    try testing.expectEqual(RO.Mode.selected, got.?.settings.mode);
    try testing.expectEqual(@as(Tick, 2 * tpq), got.?.start);
    try testing.expectEqual(@as(Tick, 6 * tpq), got.?.end);
    try testing.expectEqual(f.p.tracks.items[1].id, got.?.tracks[0]);
    render.finished(&f.v, true);
    // no time selection: the selected track alone is "Selected Tracks Only"; the range row has no selection
    f.v.arr.on = false;
    f.v.sel_track = f.p.tracks.items[0].id;
    _ = try keyReqs(&f, .r, .{ .cmd = true, .shift = true });
    try testing.expectEqual(@as(usize, 1), f.v.render.n_tracks);
    try testing.expect(f.v.render.ranges[0] == null);
}

test "D154 H.52 track volume / pan: a click types a value (Return), a double-click too, Delete with nothing typed resets, Esc cancels" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const tid = f.p.tracks.items[1].id;
    const gn = f.v.findNode(.{ .gain = tid }) orelse return error.SkipZigTest; // header mixer shown
    const g = [2]f32{ gn.rect.x + gn.rect.w / 2, gn.rect.y + gn.rect.h / 2 };
    // click, type -6, Return
    try f.v.inject(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = g[0], .y = g[1] } });
    try f.frame();
    try testing.expect(f.v.num_edit != null);
    try f.v.inject(.{ .text = .{ .text = "-6" } });
    try f.key(.enter, .{});
    try testing.expectEqual(@as(f32, -6), f.p.tracks.items[1].gain_db);
    try testing.expect(f.v.num_edit == null);
    // click, Delete with nothing typed: back to 0 dB
    try f.v.inject(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = g[0], .y = g[1] } });
    try f.frame();
    try f.key(.delete, .{});
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[1].gain_db);
    // pan: double-click, 25L, Return; Esc while typing changes nothing
    try f.frame();
    const pn = f.v.findNode(.{ .pan = tid }).?;
    const pc = [2]f32{ pn.rect.x + pn.rect.w / 2, pn.rect.y + pn.rect.h / 2 };
    try f.v.inject(.{ .pointer_down = .{ .x = pc[0], .y = pc[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = pc[0], .y = pc[1] } });
    try f.v.inject(.{ .pointer_down = .{ .x = pc[0], .y = pc[1], .clicks = 2 } });
    try f.v.inject(.{ .pointer_up = .{ .x = pc[0], .y = pc[1] } });
    try f.frame();
    try f.v.inject(.{ .text = .{ .text = "25l" } });
    try f.key(.enter, .{});
    try testing.expectEqual(@as(f32, -0.5), f.p.tracks.items[1].pan);
    try f.v.inject(.{ .pointer_down = .{ .x = pc[0], .y = pc[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = pc[0], .y = pc[1] } });
    try f.frame();
    try f.v.inject(.{ .text = .{ .text = "10R" } });
    try f.key(.escape, .{});
    try testing.expectEqual(@as(f32, -0.5), f.p.tracks.items[1].pan);
    // a drag still drags (no typing afterwards)
    try f.v.inject(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    try f.v.inject(.{ .pointer_move = .{ .x = g[0], .y = g[1] - 30 } });
    try f.v.inject(.{ .pointer_up = .{ .x = g[0], .y = g[1] - 30 } });
    try f.frame();
    try testing.expect(f.v.num_edit == null);
    try testing.expect(f.p.tracks.items[1].gain_db != 0);
}

test "D167 a value field too narrow for its value collapses to a glyph: drag ↔ fine, ↕ coarse; click types; Delete resets; the tree and hint say so" {
    const gpa = testing.allocator;
    const wg = @import("layout/widgets.zig");
    var f = try F.init(gpa);
    defer f.deinit();
    f.v.header_w = 100; // a narrow header: Pan gets 13 pt, Volume 39 pt
    try f.frame();
    try f.frame();
    const tid = f.p.tracks.items[1].id;
    const pn = f.v.findNode(.{ .pan = tid }) orelse return error.SkipZigTest;
    const gn = f.v.findNode(.{ .gain = tid }).?;
    try testing.expect(wg.collapsed(pn.rect));
    try testing.expect(!wg.collapsed(gn.rect));
    // the tree marks it
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    var idb: [96]u8 = undefined;
    const pid = try std.fmt.bufPrint(&idb, "\"arrangement.track.{d}.header.pan\"", .{tid});
    const at = std.mem.indexOf(u8, aw.written(), pid).?;
    const end = std.mem.indexOfPos(u8, aw.written(), at, "\"actions\"").?;
    try testing.expect(std.mem.indexOf(u8, aw.written()[at..end], "\"glyph\":true") != null);
    const c = [2]f32{ pn.rect.x + pn.rect.w / 2, pn.rect.y + pn.rect.h / 2 };
    // 10 pt to the right: fine (a fifth of a normal drag)
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.v.inject(.{ .pointer_move = .{ .x = c[0] + 10, .y = c[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0] + 10, .y = c[1] } });
    try f.frame();
    const fine = f.p.tracks.items[1].pan;
    try testing.expect(fine > 0);
    _ = try f.p.apply(gpa, .{ .set_track_pan = .{ .track = tid, .pan = 0 } });
    try f.frame();
    // 10 pt up: coarse
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.v.inject(.{ .pointer_move = .{ .x = c[0], .y = c[1] - 10 } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] - 10 } });
    try f.frame();
    const coarse = f.p.tracks.items[1].pan;
    try testing.expect(@abs(coarse / fine - wg.glyph_coarse / wg.glyph_fine) < 0.6); // 5× (pan rounds to 0.01)
    // a click types, Delete resets
    try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    try f.frame();
    try testing.expect(f.v.num_edit != null);
    try f.key(.delete, .{});
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[1].pan);
}

test "D173 ⌘J on ⌘-clicked clips asks to consolidate exactly them; on a time range, the range" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    try f.clickTitle(0, 2 * tpq, cmd);
    try f.clickTitle(0, 10 * tpq, cmd);
    const r1 = try keyReqs(&f, .j, cmd);
    var got: ?core.arrange.Request = null;
    for (r1) |r| if (r == .arrange and r.arrange.op == .consolidate) {
        got = r.arrange;
    };
    try testing.expectEqual(@as(usize, 2), got.?.clips.len);
    try testing.expect(!got.?.range.valid());
    try f.dragSel(0, 1 * tpq, 1, 3 * tpq, .{});
    const r2 = try keyReqs(&f, .j, cmd);
    got = null;
    for (r2) |r| if (r == .arrange and r.arrange.op == .consolidate) {
        got = r.arrange;
    };
    try testing.expectEqual(@as(Tick, 1 * tpq), got.?.range.start);
    try testing.expectEqual(@as(usize, 2), got.?.tracks.len);
}
