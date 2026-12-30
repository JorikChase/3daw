//! Headless tests for the R27 H3 History panel (history_ui.zig) against a real core.History:
//! closed by default, ⇧⌘H / the workspace menu, milestones vs folded actions (unfold by click or
//! zoom), click = jump (⌘Z jumps back), branch chips (switch, rename), Fork / Name through the
//! field, ⌥⌘Z requests, hover tooltip; text goldens in docs/tests/history-panel/golden/
//! (HISTORY_GOLDEN=1 rewrites them). R27 H4: B selection, Compare (mini arrangement, list),
//! Merge with per-conflict Mine / Theirs, Pick, ⌘Z after each.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const Rect = @import("draw.zig").Rect;
const av = @import("areas_view.zig");
const sm = @import("settings_menu.zig");
const hu = @import("history_ui.zig");
const View = view.View;
const testing = std.testing;
const G = core.history.graph;

const Clock = struct {
    var now: i64 = 1_765_450_000_000; // 2025-12-11 10:46:40 UTC
    fn f() i64 {
        now += 1500;
        return now;
    }
};

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History,
    v: View,
    g: ?G.Graph = null,
    reqs: std.ArrayList(T.Request) = .empty,
    arena: std.heap.ArenaAllocator,
    cmp: ?core.history.merge.Diff = null,
    plan: ?core.history.merge.Plan = null,

    fn init(gpa: std.mem.Allocator) !F {
        Clock.now = 1_765_450_000_000;
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        v.hist.tz_offset_ms = 0;
        return .{ .gpa = gpa, .p = p, .h = .{ .clock = Clock.f }, .v = v, .arena = std.heap.ArenaAllocator.init(gpa) };
    }
    fn closeCmp(f: *F) void {
        if (f.cmp) |*d| d.deinit();
        f.cmp = null;
        if (f.plan) |*x| x.deinit();
        f.plan = null;
    }
    fn deinit(f: *F) void {
        f.closeCmp();
        if (f.g) |*g| g.deinit();
        f.reqs.deinit(f.gpa);
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
        f.arena.deinit();
    }
    fn sync(f: *F) !void {
        f.v.hist.cmp = if (f.cmp) |*d| d else null;
        f.v.hist.plan = if (f.plan) |*x| x else null;
        if (f.g) |*g| if (g.gen == f.h.gen and g.nodes.len == f.h.nodeCount()) {
            f.v.hist.graph = if (f.h.tree != null) g else null;
            return;
        };
        if (f.g) |*g| g.deinit();
        f.g = try G.build(f.gpa, &f.h);
        f.v.hist.graph = if (f.h.tree != null) &f.g.? else null;
    }
    /// One frame; history requests run on the history like the shell's Core.historyNav.
    fn frame(f: *F) !void {
        try f.sync();
        f.reqs.clearRetainingCapacity();
        const a = f.arena.allocator();
        const reqs = f.v.update(&f.p, .{}, .{});
        for (reqs) |r| switch (r) {
            .edit => |e| _ = try f.h.do(f.gpa, &f.p, e.cmd, 0),
            .undo => _ = try f.h.undo(f.gpa, &f.p),
            .redo => _ = try f.h.redo(f.gpa, &f.p),
            .history => |x| {
                try f.reqs.append(f.gpa, .{ .history = .{ .op = x.op, .node = x.node, .node_b = x.node_b, .branch = x.branch, .name = try a.dupe(u8, x.name), .choices = try a.dupe(u8, x.choices) } });
                try f.nav(x);
            },
            else => try f.reqs.append(f.gpa, r),
        };
        try f.sync();
    }
    fn nav(f: *F, x: T.HistoryReq) !void {
        const h = &f.h;
        const head_or = struct {
            fn g(hh: *core.History, n: u32) u32 {
                return if (n == std.math.maxInt(u32)) hh.headNode() else n;
            }
        }.g;
        switch (x.op) {
            .jump => try h.jumpTo(f.gpa, &f.p, x.node),
            .chrono_back => _ = try h.chrono(f.gpa, &f.p, true),
            .chrono_fwd => _ = try h.chrono(f.gpa, &f.p, false),
            .switch_branch => try h.switchBranch(f.gpa, &f.p, x.branch),
            .fork => _ = try h.forkAt(f.gpa, &f.p, head_or(h, x.node), x.name),
            .name => try h.nameNode(f.gpa, &f.p, head_or(h, x.node), x.name),
            .rename_branch => try h.renameBranch(f.gpa, x.branch, x.name),
            .open_link, .locate_link, .search_link => {}, // the shell's (app/links_ctl.zig): recorded in `reqs`
            .compare => {
                f.closeCmp();
                f.cmp = try h.compare(f.gpa, &f.p, head_or(h, x.node), x.node_b);
            },
            .merge_plan => {
                if (f.plan) |*o| o.deinit();
                f.plan = try h.mergePlan(f.gpa, &f.p, x.node_b);
            },
            .pick_plan => {
                if (f.plan) |*o| o.deinit();
                f.plan = try h.pickPlan(f.gpa, &f.p, if (x.node == std.math.maxInt(u32)) h.parentOf(x.node_b) else x.node, x.node_b);
            },
            .apply_plan => {
                const pl = &f.plan.?;
                const take = try f.gpa.alloc(bool, pl.conflicts.len);
                defer f.gpa.free(take);
                for (take, 0..) |*t, i| t.* = i < x.choices.len and x.choices[i] == 't';
                _ = try h.applyPlan(f.gpa, &f.p, pl, take);
                f.closeCmp();
            },
            .close_compare => f.closeCmp(),
            .ab_render, .ab_select, .ab_play, .ab_stop => {},
        }
    }
    fn edits(f: *F, n: usize) !void {
        for (0..n) |i| {
            if (f.p.tracks.items.len < 2) {
                _ = try f.h.do(f.gpa, &f.p, .{ .add_track = .{ .name = core.Name.from("T") } }, 0);
                continue;
            }
            _ = try f.h.do(f.gpa, &f.p, .{ .set_track_gain = .{ .track = f.p.tracks.items[i % 2].id, .db = -@as(f32, @floatFromInt(i % 20)) } }, 0);
        }
    }
    fn rectOf(f: *F, id: []const u8) ?Rect {
        const el = f.v.lk.byId(id, null) orelse return null;
        return view.LK.rectOf(el);
    }
    fn rectIdx(f: *F, id: []const u8, idx: u32) ?Rect {
        const el = f.v.lk.byId(id, idx) orelse return null;
        return view.LK.rectOf(el);
    }
    fn clickAt(f: *F, x: f32, y: f32, clicks: u8) !void {
        try f.v.inject(.{ .pointer_move = .{ .x = x, .y = y } });
        try f.v.inject(.{ .pointer_down = .{ .x = x, .y = y, .clicks = clicks } });
        try f.v.inject(.{ .pointer_up = .{ .x = x, .y = y } });
        try f.frame();
    }
    fn click(f: *F, id: []const u8, idx: ?u32) !void {
        const r = (if (idx) |i| f.rectIdx(id, i) else f.rectOf(id)) orelse {
            std.debug.print("no element {s} {?d}\n", .{ id, idx });
            return error.NoElement;
        };
        try f.clickAt(r.x + r.w / 2, r.y + r.h / 2, 1);
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    fn typeText(f: *F, s: []const u8) !void {
        try f.v.inject(.{ .text = .{ .text = s } });
        try f.frame();
    }
    fn open(f: *F) !void {
        sm.showHistory(&f.v);
        try f.frame();
        try f.frame();
    }
    fn golden(f: *F, name: []const u8) !void {
        var aw: std.Io.Writer.Allocating = .init(f.gpa);
        defer aw.deinit();
        try hu.goldenText(&f.v, &aw.writer);
        const got = aw.written();
        var pb: [256]u8 = undefined;
        const dir = goldenDir() orelse return;
        const path = try std.fmt.bufPrintZ(&pb, "{s}/{s}.txt", .{ dir, name });
        const rewrite = std.c.getenv("HISTORY_GOLDEN") != null;
        if (!rewrite) if (av.readFileZ(f.gpa, path)) |old| {
            defer f.gpa.free(old);
            if (!std.mem.eql(u8, old, got)) {
                std.debug.print("[history] golden differs: {s} (HISTORY_GOLDEN=1 rewrites)\n--- want\n{s}--- got\n{s}", .{ path, old, got });
                return error.GoldenDiffers;
            }
            return;
        } else |_| {};
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = got });
    }
};

fn goldenDir() ?[]const u8 {
    for ([_][]const u8{ "docs/tests/history-panel/golden", "../../docs/tests/history-panel/golden" }) |d| {
        var b: [256]u8 = undefined;
        const z = std.fmt.bufPrintZ(&b, "{s}", .{d}) catch continue;
        if (std.c.access(z, 0) == 0) return d;
    }
    return null;
}

fn setup(f: *F) !void {
    av.startup(&f.v, "design/presets", null);
    try f.frame();
}

fn shown(f: *F) bool {
    return f.rectOf("history") != null;
}

test "history panel: closed by default in Arrange and Session; ⇧⌘H and the workspace menu show / hide it" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.edits(3);
    try f.frame();
    // every workspace starts without it (Live has no history view, D122)
    for (0..f.v.ws.list.items.len) |k| {
        av.switchTo(&f.v, k);
        try f.frame();
        try testing.expect(!shown(&f));
        try testing.expect(!sm.historyShown(&f.v));
    }
    av.switchTo(&f.v, 0);
    try f.frame();
    try f.key(.h, .{ .cmd = true, .shift = true });
    try f.frame();
    try testing.expect(shown(&f));
    // a strip under the main area, wide (a timeline)
    const r = f.rectOf("history").?;
    try testing.expect(r.w > 600 and r.h > 120);
    try f.key(.h, .{ .cmd = true, .shift = true });
    try f.frame();
    try testing.expect(!shown(&f));
    // the workspace menu's item does the same
    sm.run(&f.v, .history);
    try f.frame();
    try f.frame();
    try testing.expect(shown(&f));
    const n0 = av.tree(&f.v).n_nodes;
    hu.showPanel(&f.v); // ⇧Space "History": already shown → focused, not split again
    try f.frame();
    try testing.expectEqual(n0, av.tree(&f.v).n_nodes);
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}

test "history panel: milestones are large, actions fold into +n and unfold on a click; zoom out folds again" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.edits(30);
    try f.h.markSaved(f.gpa, &f.p); // a milestone at 30
    try f.edits(30);
    try f.open();
    const g = f.v.hist.graph.?;
    try testing.expectEqual(@as(usize, 61), g.nodes.len);
    // fit: 60 actions in ~1400 pt: 2 segments; at fit they are dots (≈ 22 pt apart)? or folded
    try testing.expect(g.segments.len == 2);
    // zoom out far: both fold
    var nfold: usize = 0;
    for (0..12) |_| {
        try f.click("history.zoom_out", null);
        nfold = 0;
        for (g.segments) |sg| nfold += @intFromBool(hu.folded(&f.v.hist, g, sg));
        if (nfold == 2) break;
    }
    try testing.expectEqual(@as(usize, 2), nfold);
    try testing.expect(f.rectIdx("history.seg", 0) != null);
    try testing.expect(f.rectIdx("history.node", 30) != null); // the save: a milestone, still a target
    try testing.expect(f.rectIdx("history.node", 12) == null); // an action inside a fold: none
    // click the first pill: it unfolds (its steps get targets)
    try f.click("history.seg", 0);
    try testing.expect(!hu.folded(&f.v.hist, g, g.segments[0]));
    try testing.expect(f.rectIdx("history.node", 12) != null);
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}

test "history panel: click a step = jump; ⌘Z jumps back; hover shows the action and its time" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.edits(8);
    try f.open();
    const gain_at_8 = f.p.tracks.items[1].gain_db;
    try f.click("history.node", 4);
    try testing.expectEqual(@as(u32, 4), f.h.headNode());
    try testing.expect(f.reqs.items.len > 0 and f.reqs.items[0] == .history);
    try testing.expectEqual(T.HistoryOp.jump, f.reqs.items[0].history.op);
    // the head marker moved: node 4 is a milestone now (the head)
    try testing.expect(f.v.hist.graph.?.nodes[4].flags & G.Flag.head != 0);
    try f.key(.z, .{ .cmd = true });
    try testing.expectEqual(@as(u32, 8), f.h.headNode());
    try testing.expectEqual(gain_at_8, f.p.tracks.items[1].gain_db);
    // hover: a tooltip with the action name and the clock time
    const r = f.rectIdx("history.node", 5).?;
    try f.v.inject(.{ .pointer_move = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } });
    try f.frame();
    try f.frame();
    const tip = f.v.lk.byId("history.tip", null) orelse return error.NoTooltip;
    try testing.expect(std.mem.indexOf(u8, tip.o.name, "Set track gain") != null);
    try testing.expect(std.mem.indexOf(u8, tip.o.name, ":") != null);
}

test "history panel: Save As and copy branches as chips; switch; Fork and Name through the field; ⌥⌘Z; golden" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    f.h.setProjectName("Song");
    try f.edits(5);
    try f.h.markSaved(f.gpa, &f.p);
    _ = try f.h.saveAsBranch(f.gpa, &f.p, "Song v2");
    try f.edits(4);
    _ = try f.h.copyBranch(f.gpa, &f.p, "Song v2 copy");
    Clock.now += 3 * 3600 * 1000; // a long pause: a break on the axis
    try f.edits(3);
    try f.open();
    try testing.expect(f.rectIdx("history.branch", 0) != null);
    try testing.expect(f.rectIdx("history.branch", 1) != null);
    try testing.expect(f.rectIdx("history.branch", 2) != null);
    try testing.expectEqual(@as(usize, 1), f.v.hist.graph.?.breaks.len);
    try f.golden("save-as-copy");
    // switch to Song (chip 0): the head goes to its tip
    try f.click("history.branch", 0);
    try testing.expectEqual(@as(u32, 0), f.h.meta.cur);
    try testing.expectEqual(f.h.meta.branches.items[0].tip, f.h.headNode());
    // fork at the selected step 2 named "Idea"
    try f.click("history.node", 2);
    try f.click("history.fork", null);
    try testing.expect(hu.hasFocus(&f.v));
    try f.typeText("Idea");
    try f.key(.enter, .{});
    try testing.expect(!hu.hasFocus(&f.v));
    try testing.expectEqualStrings("Idea", f.h.meta.branches.items[f.h.meta.cur].name.slice());
    try testing.expectEqual(@as(u32, 2), f.h.headNode());
    try f.edits(2); // the fork grows
    try testing.expectEqual(f.h.headNode(), f.h.meta.branches.items[f.h.meta.cur].tip);
    // name the head "Rough"
    try f.click("history.name", null);
    try f.typeText("Rough");
    try f.key(.enter, .{});
    try testing.expect(f.h.meta.markAt(f.h.headNode(), .named) != null);
    // rename a branch by double-clicking its chip; Escape cancels, Enter keeps
    const cr = f.rectIdx("history.branch", 1).?;
    try f.clickAt(cr.x + cr.w / 2, cr.y + cr.h / 2, 2);
    try testing.expect(hu.hasFocus(&f.v));
    for (0..2) |_| try f.key(.backspace, .{});
    try f.typeText("Mix");
    try f.key(.enter, .{});
    try testing.expectEqualStrings("Song Mix", f.h.meta.branches.items[1].name.slice());
    // ⌥⌘Z: the state recorded just before (a request the shell runs)
    const head = f.h.headNode();
    try f.key(.z, .{ .cmd = true, .alt = true });
    try testing.expectEqual(T.HistoryOp.chrono_back, f.reqs.items[0].history.op);
    try testing.expectEqual(head - 1, f.h.headNode());
    try f.key(.z, .{ .cmd = true, .alt = true, .shift = true });
    try testing.expectEqual(head, f.h.headNode());
    try f.click("history.fit", null);
    try f.golden("fork-named");
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}

test "history panel: an empty project says so; a 3000-step history stays within the hit budget" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    try f.open();
    try testing.expect(shown(&f));
    try testing.expect(f.v.hist.graph == null);
    try f.edits(3000);
    try f.frame();
    var n: usize = 0;
    for (f.v.lk.elems.items) |el| if (el.o.id) |id| {
        if (std.mem.eql(u8, id, "history.node") or std.mem.eql(u8, id, "history.seg")) n += 1;
    };
    try testing.expect(n > 0 and n <= 700);
    // fit: every step is inside the canvas width
    const g = f.v.hist.graph.?;
    try testing.expect(hu.xOf(&f.v.hist, g.x_max_ms) <= f.v.hist.canvas_w);
}

test "history panel H4: B selection, Compare (mini arrangement + list), Merge with Mine / Theirs, Pick; ⌘Z; golden" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    f.h.setProjectName("Song");
    const gpa = f.gpa;
    const bass = (try f.h.do(gpa, &f.p, .{ .add_track = .{ .name = core.Name.from("Bass") } }, 0)).created;
    const drums = (try f.h.do(gpa, &f.p, .{ .add_track = .{ .name = core.Name.from("Drums") } }, 0)).created;
    const clip = (try f.h.do(gpa, &f.p, .{ .add_clip = .{ .track = bass, .media = 1, .start = 0, .length = 705_600, .name = core.Name.from("Verse") } }, 0)).created;
    const base = f.h.headNode();
    _ = try f.h.do(gpa, &f.p, .{ .set_track_gain = .{ .track = bass, .db = -6 } }, 0);
    _ = try f.h.do(gpa, &f.p, .{ .set_clip_gain = .{ .clip = clip, .db = -3 } }, 0);
    // a fork "Idea" from base: two conflicting edits, a rename and an EQ
    _ = try f.h.forkAt(gpa, &f.p, base, "Idea");
    f.h.clearPanelUndo(gpa);
    _ = try f.h.do(gpa, &f.p, .{ .set_track_gain = .{ .track = bass, .db = -2 } }, 0);
    _ = try f.h.do(gpa, &f.p, .{ .rename_track = .{ .track = drums, .name = core.Name.from("Perc") } }, 0);
    const rename_step = f.h.headNode();
    _ = try f.h.do(gpa, &f.p, .{ .set_clip_gain = .{ .clip = clip, .db = -9 } }, 0);
    _ = try f.h.do(gpa, &f.p, .{ .move_clip = .{ .clip = clip, .track = bass, .start = 705_600 } }, 0);
    _ = try f.h.do(gpa, &f.p, .{ .add_device = .{ .track = drums, .kind = .eq } }, 0);
    const idea_tip = f.h.headNode();
    try f.h.switchBranch(gpa, &f.p, 0);
    f.h.clearPanelUndo(gpa);
    try f.open();
    const main_tip = f.h.headNode();
    // Compare is disabled until B is chosen
    try testing.expect(std.mem.indexOf(u8, f.v.lk.byId("history.compare", null).?.o.states, "disabled") != null);
    // "B", then a click on the fork's tip: B, no jump
    try f.click("history.set_b", null);
    try f.click("history.node", idea_tip);
    try testing.expectEqual(main_tip, f.h.headNode());
    try testing.expectEqual(idea_tip, f.v.hist.sel_b);
    try f.click("history.compare", null);
    try f.frame();
    try testing.expect(f.cmp != null);
    try testing.expect(f.rectOf("history.compare_view") != null);
    try testing.expect(f.rectOf("history.mini") != null);
    try testing.expect(f.rectIdx("history.change", 0) != null);
    try testing.expect(f.rectOf("history.ab.render") != null);
    try f.golden("compare");
    // Merge: two conflicts; take theirs for the first (the clip gain), mine for the track gain
    try f.click("history.merge", null);
    try f.frame();
    try testing.expect(f.plan != null);
    try testing.expectEqual(@as(usize, 2), f.plan.?.conflicts.len);
    try f.click("history.conflict.theirs", 0);
    try testing.expect(f.v.hist.take[0] and !f.v.hist.take[1]);
    try f.golden("merge-plan");
    try f.click("history.plan.apply", null);
    try f.frame();
    try testing.expect(f.plan == null);
    const m = f.h.headNode();
    try testing.expectEqual(idea_tip, f.h.tree.?.nodes.items[m].merge);
    try testing.expectEqualStrings("Perc", f.p.tracks.items[f.p.trackIndex(drums).?].name.slice());
    try testing.expectEqual(@as(f32, -6), f.p.tracks.items[f.p.trackIndex(bass).?].gain_db);
    const tr = &f.p.tracks.items[f.p.trackIndex(bass).?];
    try testing.expectEqual(@as(f32, -9), tr.clips.items[0].gain_db);
    try testing.expectEqual(@as(i64, 705_600), tr.clips.items[0].start);
    try testing.expect(f.v.hist.graph.?.nodes[m].flags & G.Flag.merge != 0);
    // ⌘Z: the whole merge
    try f.key(.z, .{ .cmd = true });
    try testing.expectEqual(main_tip, f.h.headNode());
    try testing.expectEqualStrings("Drums", f.p.tracks.items[f.p.trackIndex(drums).?].name.slice());
    // Pick one action (B = the rename, an action inside the fork: its own change only)
    try f.click("history.fit", null);
    try f.click("history.set_b", null); // the next click is B (replacing the old one)
    try f.click("history.node", rename_step);
    try testing.expectEqual(rename_step, f.v.hist.sel_b);
    try f.click("history.pick", null);
    try f.frame();
    try testing.expectEqual(core.history.merge.Mode.pick, f.plan.?.mode);
    try testing.expectEqual(@as(usize, 0), f.plan.?.conflicts.len);
    try f.click("history.plan.apply", null);
    try testing.expectEqualStrings("Perc", f.p.tracks.items[f.p.trackIndex(drums).?].name.slice());
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[f.p.trackIndex(drums).?].devices.items.len);
    try testing.expectEqual(@as(f32, -6), f.p.tracks.items[f.p.trackIndex(bass).?].gain_db);
    try f.key(.z, .{ .cmd = true });
    try testing.expectEqualStrings("Drums", f.p.tracks.items[f.p.trackIndex(drums).?].name.slice());
    // B = the fork's tip (a milestone): Pick takes its segment (the actions since the milestone
    // before it on that line: here the branch's first step)
    try f.click("history.set_b", null);
    try f.click("history.set_b", null); // pressed again: no B (and not armed)
    try testing.expect(f.v.hist.sel_b == std.math.maxInt(u32) and !f.v.hist.picking_b);
    try f.click("history.set_b", null);
    try f.click("history.node", idea_tip);
    try f.click("history.pick", null);
    try f.frame();
    try testing.expectEqual(hu.pickFrom(f.v.hist.graph.?, idea_tip), f.plan.?.base);
    try testing.expect(f.plan.?.base != f.h.parentOf(idea_tip));
    try testing.expectEqual(@as(usize, 1), f.plan.?.conflicts.len); // the clip gain (Bass −2 is before the segment)
    try f.click("history.plan.cancel", null);
    try testing.expect(f.plan == null);
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}

test "history panel D132: a link to a copy is a marker named after it; a click opens it, a missing one offers Locate" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    f.h.setProjectName("Song");
    try f.edits(4);
    _ = try f.h.copyBranch(f.gpa, &f.p, "Song copy");
    const at = f.h.headNode();
    _ = try f.h.addLink(f.gpa, .{ .kind = .copy, .other = core.history.meta.makeId("copy"), .node = at, .other_node = at, .name = .from("Song copy"), .path = .from("/x/Song copy.3daw") });
    try f.edits(2);
    try f.open();
    const g = f.v.hist.graph.?;
    try testing.expectEqual(@as(usize, 1), g.links.len);
    try testing.expect(g.nodes[at].flags & core.history.graph.Flag.link != 0);
    try testing.expect(f.rectIdx("history.link", 0) != null);
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try hu.goldenText(&f.v, &aw.writer);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "link 0 copy \"Song copy\"") != null);
    try f.click("history.link", 0);
    try testing.expectEqual(T.HistoryOp.open_link, f.reqs.items[f.reqs.items.len - 1].history.op);
    // the shell found it missing: greyed, and a click asks to Locate it
    f.v.hist.link_ok = 0;
    try f.frame();
    var b: [96]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, hu.linkLabel(&g.links[0], false, &b), "Locate") != null);
    try f.click("history.link", 0);
    try testing.expectEqual(T.HistoryOp.locate_link, f.reqs.items[f.reqs.items.len - 1].history.op);
    try testing.expectEqual(@as(u32, 0), f.reqs.items[f.reqs.items.len - 1].history.branch);
}

test "history panel save timeline: Prev/Next Save jump, Save checkpoint button, drag-pan, File menu toggle" {
    var f = try F.init(testing.allocator);
    defer f.deinit();
    try setup(&f);
    // File ▸ Version History… toggles the panel directly
    try testing.expect(!shown(&f));
    @import("file_menu_ui.zig").act(&f.v, @intFromEnum(@import("file_menu_ui.zig").Act.history));
    try f.frame();
    try f.frame();
    try testing.expect(shown(&f));
    // Create edits with 2 save checkpoints + unsaved edits after save 2
    try f.edits(4);
    try f.h.markSaved(f.gpa, &f.p);
    const save1 = f.h.headNode();
    try f.edits(5);
    try f.h.markSaved(f.gpa, &f.p);
    const save2 = f.h.headNode();
    try f.edits(3);
    try f.frame();
    try f.frame();
    // Prev Save jumps back to save2, then save1; Next Save jumps forward to save2
    try testing.expect(f.rectOf("history.prev_save") != null);
    try f.click("history.prev_save", null);
    try testing.expectEqual(save2, f.h.headNode());
    try f.frame();
    try f.click("history.prev_save", null);
    try testing.expectEqual(save1, f.h.headNode());
    try f.frame();
    try f.click("history.next_save", null);
    try testing.expectEqual(save2, f.h.headNode());
    // Save button emits file_action = .save
    try f.click("history.save_now", null);
    var saw_save = false;
    for (f.reqs.items) |req| if (req == .file_action and req.file_action == .save) {
        saw_save = true;
    };
    try testing.expect(saw_save);
    // Drag-to-pan on the timeline canvas moves scroll_x
    try f.click("history.zoom_in", null);
    try f.click("history.zoom_in", null);
    const sx0 = f.v.hist.scroll_x;
    const gr = f.rectOf("history.graph").?;
    try f.v.inject(.{ .pointer_move = .{ .x = gr.x + gr.w - 20, .y = gr.y + gr.h - 20 } });
    try f.v.inject(.{ .pointer_down = .{ .x = gr.x + gr.w - 20, .y = gr.y + gr.h - 20, .clicks = 1 } });
    try f.v.inject(.{ .pointer_move = .{ .x = gr.x + gr.w - 100, .y = gr.y + gr.h - 20 } });
    try f.v.inject(.{ .pointer_up = .{ .x = gr.x + gr.w - 100, .y = gr.y + gr.h - 20 } });
    try f.frame();
    try testing.expect(f.v.hist.scroll_x != sx0);
    // Narrow width compaction (640x400) produces zero duplicate IDs
    f.v.resize(640, 400, 2);
    try f.frame();
    try testing.expectEqual(@as(u32, 0), f.v.lk.duplicates);
}
