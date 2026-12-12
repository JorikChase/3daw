//! R27 H3 / D131: the History panel's requests, the branches Save As and Save a Copy make, and
//! the MCP history tools.
//!
//! - Save As (a save to another folder): the project continues under the new name as a new
//!   branch of the same history (the history moves with it, so the new file holds every branch;
//!   the old file keeps its own copy as it was). A first save of an Untitled project only names
//!   the main branch.
//! - Save a Copy (D132): a complete project of its own is written to another folder (project,
//!   every media file the history uses, plug-in states, and its own history up to the copy
//!   point); it is recorded as a branch stub here, and both histories link to each other
//!   (links_ctl.zig). Nothing is shared by reference: either can be moved, deleted or edited.
//! - While a project is shared (collab), the panel shows the local graph but its actions are
//!   refused: the session has its own (Loro) history (R27 §5.6 is still open).
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const mcp = @import("mcp");
const io_mod = @import("io");
const App = @import("app.zig").App;
const links_ctl = @import("links_ctl.zig");
const G = core.history.graph;
const Io = std.Io;
const Stringify = std.json.Stringify;
const nil = core.history.nil;

/// "…/Song v2.3daw/" → "Song v2".
pub fn stem(path: []const u8) []const u8 {
    const b = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
    return if (std.ascii.endsWithIgnoreCase(b, ".3daw")) b[0 .. b.len - 5] else b;
}

/// A History panel request (the UI, ⌥⌘Z, the palette).
pub fn uiRequest(app: *App, r: ui.types.HistoryReq) !void {
    switch (r.op) {
        .open_link, .locate_link, .search_link => return links_ctl.request(app, r.op, r.branch, r.name, false),
        else => {},
    }
    if (app.session != null) {
        app.sayWarn("History: not while the project is shared (the session keeps its own history)", .{});
        return error.Shared;
    }
    switch (r.op) {
        .ab_render, .ab_select, .ab_play, .ab_stop => return abRequest(app, r) catch |e| {
            app.sayWarn("A/B: {t}", .{e});
            return e;
        },
        .close_compare => {
            app.hist_ab.stop(app);
            app.hist_ab.deinit(app.gpa);
        },
        else => {},
    }
    app.core.historyNav(r) catch |e| {
        switch (e) {
            error.NothingThere => app.say("History: {s}", .{if (r.op == .chrono_back) "nothing older" else "nothing newer"}),
            error.Exists => app.sayWarn("History: a branch has that name already", .{}),
            error.AlreadyMerged => app.say("History: that branch is already part of this one (nothing to merge)", .{}),
            error.NothingToApply => app.say("History: nothing to pick (those changes are already here)", .{}),
            error.BadValue => if (r.op == .pick_plan) app.sayWarn("History: pick needs a step on another line (its change from the step before it)", .{}) else app.sayWarn("History: {t}", .{e}),
            else => app.sayWarn("History: {t}", .{e}),
        }
        return e;
    };
    const h = &app.history;
    var lb: [32]u8 = undefined;
    switch (r.op) {
        .jump, .chrono_back, .chrono_fwd => {
            const t = h.tree orelse return;
            const n = t.nodes.items[t.head];
            app.say("History: step {d} — {s} (⌘Z goes back)", .{ t.head, if (t.head == 0) "start" else ui.view.history_ui.prettyLabel(n.labelSlice(), &lb) });
        },
        .switch_branch => if (h.meta.current()) |b| app.say("History: on {s}", .{b.name.slice()}),
        .fork => if (h.meta.current()) |b| app.say("History: new branch {s}; the next edit grows it", .{b.name.slice()}),
        .name => app.say("History: version named", .{}),
        .rename_branch => app.say("History: branch renamed", .{}),
        .open_link, .locate_link, .search_link => {},
        .compare => if (app.core.historyCompare()) |d| app.say("Compare: {d} differences between step {d} (A) and step {d} (B)", .{ d.total(), d.a, d.b }),
        .merge_plan, .pick_plan => if (app.core.historyPlan()) |pl| app.say("{s}: {d} changes apply automatically, {d} conflict{s} (mine kept unless you pick theirs)", .{ if (pl.mode == .merge) "Merge" else "Pick", pl.auto_count, pl.conflicts.len, if (pl.conflicts.len == 1) "" else "s" }),
        .apply_plan => app.say("History: applied as one step (Cmd-Z undoes it)", .{}),
        .close_compare, .ab_render, .ab_select, .ab_play, .ab_stop => {},
    }
}

/// After a successful save to `path` (finishLong / saveProject): Save As is a branch.
pub fn afterSave(app: *App, path: []const u8, same_folder: bool, was_untitled: bool) void {
    if (same_folder or app.session != null) return;
    if (was_untitled) return app.history.setProjectName(stem(path));
    _ = app.history.saveAsBranch(app.gpa, &app.project, stem(path)) catch |e| std.log.warn("history: Save As branch not recorded ({t})", .{e});
}

/// Save a Copy (D132): a complete, self-contained project at `path` (a new name.3daw folder),
/// with its own history up to now; both projects record the link.
pub fn saveCopy(app: *App, path_in: []const u8) !void {
    const gpa = app.gpa;
    // resolved once the folder exists (symlinked parents such as /var → /private/var)
    Io.Dir.cwd().createDirPath(app.io, std.mem.trimEnd(u8, path_in, "/")) catch {};
    const path = try links_ctl.absPath(gpa, app.io, path_in);
    defer gpa.free(path);
    const here = try links_ctl.absPath(gpa, app.io, app.folder);
    defer gpa.free(here);
    if (std.mem.eql(u8, path, here)) return error.SameFolder;
    const cwd = Io.Dir.cwd();
    var copy = try app.project.clone(gpa);
    defer copy.deinit(gpa);
    // plug-in states into the copy's own plugins/ (the copy is complete on its own)
    var changes: std.ArrayList(@import("plugin_ctl.zig").PluginCtl.StateChange) = .empty;
    defer changes.deinit(gpa);
    app.plugs.saveStates(app.engine, &copy, path, &changes) catch |e| std.log.warn("save copy: plugin states not saved: {t}", .{e});
    for (changes.items) |c| _ = copy.apply(gpa, .{ .set_plugin_state = .{ .device = c.device, .state_path = c.path } }) catch {};
    // every media file a step of the history uses (the copy's own undo needs them), else the
    // current ones
    const with_history = app.session == null and app.history.tree != null;
    const ever = if (with_history) try app.history.mediaEver(gpa) else try gpa.dupe(core.project.Media, copy.media.items);
    defer gpa.free(ever);
    var copied: usize = 0;
    for ([2][]const core.project.Media{ copy.media.items, ever }) |list| for (list) |m| {
        const src = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ app.folder, m.path.slice() });
        defer gpa.free(src);
        const dst = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, m.path.slice() });
        defer gpa.free(dst);
        if (cwd.access(app.io, dst, .{})) |_| continue else |_| {}
        cwd.copyFile(src, cwd, dst, app.io, .{ .make_path = true, .replace = true }) catch |e| switch (e) {
            error.FileNotFound => {
                std.log.warn("save copy: media file missing, not copied: {s}", .{src});
                continue;
            },
            else => return e,
        };
        copied += 1;
    };
    io_mod.media_search.fingerprintAll(path, &copy);
    try io_mod.project_file.save(gpa, app.io, cwd, path, &copy);
    if (!with_history) {
        app.say("Saved a copy: {s} (without history: the project is shared)", .{stem(path)});
        return;
    }
    const h = &app.history;
    const bi = try h.copyBranch(gpa, &app.project, stem(path));
    const t = h.tree.?;
    const node = t.head;
    const now = if (h.clock) |c| c() else 0;
    // the copy's history: all of this one up to now, its own id, the copy's branch current,
    // and one link: its origin
    var cm = try h.meta.clone(gpa);
    defer cm.deinit(gpa);
    var seed: [128]u8 = undefined;
    cm.id = core.history.meta.makeId(std.fmt.bufPrint(&seed, "{s}:{d}:{d}", .{ path[0..@min(path.len, 80)], now, node }) catch path);
    cm.cur = bi;
    cm.links.clearRetainingCapacity();
    try cm.links.append(gpa, .{ .kind = .origin, .other = h.meta.id, .node = node, .other_node = node, .time_ms = now, .name = h.project_name, .path = .from(here) });
    const refs: core.history.persist.Refs = .{
        .head = node,
        .undo = h.undo_stack.items,
        .redo = h.redo_stack.items,
        .saved = node,
        .saved_undo = h.undo_stack.items,
        .saved_redo = h.redo_stack.items,
        .sealed_upto = t.sealed_upto,
        .meta = cm,
    };
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const hdir = try std.fmt.bufPrint(&hb, "{s}/{s}", .{ path, @import("recovery.zig").history_dir });
    if (core.history.persist.exists(hdir)) core.history.persist.removeDir(gpa, hdir); // an older copy written there
    core.history.persist.writeCopy(gpa, hdir, h, &refs) catch |e| {
        std.log.warn("save copy: history not written ({t}); the copy starts a new one", .{e});
        core.history.persist.removeDir(gpa, hdir);
    };
    _ = try h.addLink(gpa, .{ .kind = .copy, .other = cm.id, .node = node, .other_node = node, .time_ms = now, .name = .from(stem(path)), .path = .from(path) });
    links_ctl.refresh(app, true);
    std.log.info("save copy: {s} ({d} media files, {d} history steps), linked both ways", .{ path, copied, t.nodes.items.len });
    app.say("Saved a copy: {s} (its own project and history; linked in both History panels)", .{stem(path)});
}

fn branchIndex(h: *const core.History, s: ?[]const u8) !u32 {
    const b = s orelse return error.BadValue;
    if (std.fmt.parseInt(u32, b, 10)) |i| {
        if (i < h.meta.branches.items.len) return i;
    } else |_| {}
    return h.meta.findBranch(b) orelse error.NotFound;
}

fn linkIndex(app: *App, r: mcp.HistoryRequest) !u32 {
    const b = r.branch orelse return 0;
    if (std.fmt.parseInt(u32, b, 10)) |i| {
        if (i < app.history.meta.links.items.len) return i;
        return error.NotFound;
    } else |_| {}
    for (app.history.meta.links.items, 0..) |l, i| if (std.ascii.eqlIgnoreCase(l.name.slice(), b)) return @intCast(i);
    return error.NotFound;
}

/// MCP history_* and project_save_copy.
pub fn mcpRequest(app: *App, r: mcp.HistoryRequest, s: *Stringify) !void {
    const node: u32 = r.node orelse nil;
    switch (r.op) {
        .get => {},
        .jump => try uiRequest(app, .{ .op = .jump, .node = node }),
        .back => try uiRequest(app, .{ .op = .chrono_back }),
        .forward => try uiRequest(app, .{ .op = .chrono_fwd }),
        .switch_branch => try uiRequest(app, .{ .op = .switch_branch, .branch = try branchIndex(&app.history, r.branch) }),
        .rename_branch => try uiRequest(app, .{ .op = .rename_branch, .branch = try branchIndex(&app.history, r.branch), .name = r.name }),
        .fork => try uiRequest(app, .{ .op = .fork, .node = node, .name = r.name }),
        .name => try uiRequest(app, .{ .op = .name, .node = node, .name = r.name }),
        .save_copy => try saveCopy(app, r.path),
        .open_link => {
            try links_ctl.request(app, .open_link, try linkIndex(app, r), "", true);
            app.uiStep();
            try writeGraph(app, s, r.all);
            return;
        },
        .locate_link => try links_ctl.request(app, .locate_link, try linkIndex(app, r), if (r.path.len > 0) r.path else return error.MissingField, true),
        .search_link => try links_ctl.request(app, .search_link, try linkIndex(app, r), "", true),
        .compare => {
            try uiRequest(app, .{ .op = .compare, .node = node, .node_b = r.node_b orelse return error.BadValue });
            app.uiStep();
            return writeDiff(app.core.historyCompare().?, s, r.limit);
        },
        .merge, .pick => {
            const nb: u32 = if (r.op == .merge) (r.node_b orelse blk: {
                const bi = try branchIndex(&app.history, r.branch);
                break :blk app.history.meta.branches.items[bi].tip;
            }) else (r.node_b orelse return error.BadValue);
            try uiRequest(app, .{ .op = if (r.op == .merge) .merge_plan else .pick_plan, .node = node, .node_b = nb });
            const pl = app.core.historyPlan() orelse return error.NoPlan;
            // the plan as JSON first (applying closes it)
            var aw: std.Io.Writer.Allocating = .init(app.gpa);
            defer aw.deinit();
            var ps: Stringify = .{ .writer = &aw.writer };
            try writePlan(pl, &ps);
            if (r.dry_run) {
                app.uiStep();
                try s.beginWriteRaw();
                try s.writer.writeAll(aw.written());
                s.endWriteRaw();
                return;
            }
            const choices = try app.gpa.alloc(u8, pl.conflicts.len);
            defer app.gpa.free(choices);
            @memset(choices, 'm');
            for (r.theirs) |i| if (i < choices.len) {
                choices[i] = 't';
            } else return error.BadValue;
            if (r.all_theirs) @memset(choices, 't');
            var k: usize = 0;
            for (choices) |c| k += @intFromBool(c == 't');
            try uiRequest(app, .{ .op = .apply_plan, .choices = choices });
            app.uiStep();
            try s.beginObject();
            try s.objectField("ok");
            try s.write(true);
            try s.objectField("node");
            try s.write(app.history.headNode());
            try s.objectField("theirs_taken");
            try s.write(k);
            try s.objectField("undo_steps");
            try s.write(app.history.undo_stack.items.len);
            try s.objectField("plan");
            try s.beginWriteRaw();
            try s.writer.writeAll(aw.written());
            s.endWriteRaw();
            try s.endObject();
            return;
        },
        .ab => return abMcp(app, r, s),
        .panel => {
            const w = app.win orelse return error.Unsupported;
            const hu = ui.view.history_ui;
            const shown = hu.panelShown(&w.view);
            const want = r.show orelse !shown;
            if (want != shown) hu.togglePanel(&w.view);
            app.uiStep();
            app.uiStep();
            try s.write(.{ .ok = true, .shown = hu.panelShown(&w.view) });
            return;
        },
    }
    app.uiStep(); // the panel shows the result before the call returns (screenshots)
    try writeGraph(app, s, r.all);
}

fn flagNames(f: u16, buf: *[13][]const u8) []const []const u8 {
    const F = G.Flag;
    var n: usize = 0;
    inline for (.{ .{ F.root, "root" }, .{ F.head, "head" }, .{ F.save, "save" }, .{ F.named, "named" }, .{ F.session, "session" }, .{ F.save_as, "save_as" }, .{ F.copy, "copy" }, .{ F.recovered, "recovered" }, .{ F.fork, "fork" }, .{ F.merge, "merge" }, .{ F.tip, "tip" }, .{ F.base, "base" }, .{ F.link, "link" } }) |x| {
        if (f & x[0] != 0) {
            buf[n] = x[1];
            n += 1;
        }
    }
    return buf[0..n];
}

/// The graph as the panel draws it (Core keeps it current).
pub fn writeGraph(app: *App, s: *Stringify, all: bool) !void {
    const g_opt = app.core.historyGraph();
    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    const g = g_opt orelse {
        try s.objectField("steps");
        try s.write(0);
        try s.endObject();
        return;
    };
    try s.objectField("head");
    try s.write(g.head);
    try s.objectField("current");
    try s.write(g.cur);
    try s.objectField("current_name");
    try s.write(if (g.cur < g.branches.len) g.branches[g.cur].name.slice() else "");
    try s.objectField("saved");
    try s.write(if (g.saved == nil) null else @as(?u32, g.saved));
    try s.objectField("steps");
    try s.write(g.stepCount());
    try s.objectField("nodes_total");
    try s.write(g.nodes.len);
    try s.objectField("undo_steps");
    try s.write(app.history.undo_stack.items.len);
    try s.objectField("redo_steps");
    try s.write(app.history.redo_stack.items.len);
    try s.objectField("branches");
    try s.beginArray();
    for (g.branches, 0..) |b, i| try s.write(.{ .index = i, .name = b.name.slice(), .kind = @tagName(b.kind), .base = b.base, .tip = b.tip, .time_ms = b.time_ms, .current = i == g.cur });
    try s.endArray();
    try s.objectField("marks");
    try s.beginArray();
    for (g.marks) |m| try s.write(.{ .node = m.node, .kind = @tagName(m.kind), .name = m.name.slice(), .time_ms = m.time_ms });
    try s.endArray();
    try s.objectField("project_id");
    try s.write(&core.history.meta.idHex(app.history.meta.id));
    try s.objectField("links");
    try s.beginArray();
    links_ctl.refresh(app, false);
    for (g.links, 0..) |l, i| try s.write(.{
        .index = i,
        .kind = @tagName(l.kind),
        .name = l.name.slice(),
        .node = l.node,
        .other_node = l.other_node,
        .other_id = &core.history.meta.idHex(l.other),
        .path = l.path.slice(),
        .missing = !links_ctl.isOk(app, i),
        .time_ms = l.time_ms,
    });
    try s.endArray();
    try s.objectField("lanes");
    try s.beginArray();
    for (g.lanes) |l| try s.write(.{
        .branch = if (l.branch == nil) null else @as(?u32, l.branch),
        .name = if (l.branch != nil and l.branch < g.branches.len) g.branches[l.branch].name.slice() else "",
        .from = if (l.from == nil) null else @as(?u32, l.from),
        .row = l.row,
        .steps = l.nodes.len,
        .first = if (l.nodes.len > 0) @as(?u32, l.nodes[0]) else null,
        .last = if (l.nodes.len > 0) @as(?u32, l.nodes[l.nodes.len - 1]) else null,
    });
    try s.endArray();
    var lb: [32]u8 = undefined;
    var fb: [13][]const u8 = undefined;
    try s.objectField("milestones");
    try s.beginArray();
    for (g.nodes, 0..) |n, i| if (n.milestone() and !n.silent) try s.write(.{
        .id = i,
        .lane = n.lane,
        .kinds = flagNames(n.flags, &fb),
        .label = if (i == 0) "start" else ui.view.history_ui.prettyLabel(n.labelSlice(), &lb),
        .name = if (n.mark != nil and n.mark < g.marks.len) g.marks[n.mark].name.slice() else "",
        .time_ms = n.time_ms,
    });
    try s.endArray();
    try s.objectField("segments");
    try s.beginArray();
    for (g.segments) |sg| try s.write(.{ .lane = sg.lane, .actions = sg.actions, .first = sg.first, .last = sg.last });
    try s.endArray();
    if (all) {
        try s.objectField("nodes");
        try s.beginArray();
        for (g.nodes, 0..) |n, i| try s.write(.{
            .id = i,
            .parent = if (n.parent == nil) null else @as(?u32, n.parent),
            .lane = n.lane,
            .label = n.labelSlice(),
            .time_ms = n.time_ms,
            .silent = n.silent,
            .milestone = n.milestone(),
        });
        try s.endArray();
    }
    try s.endObject();
}

// ------------------------------------------------------------------ R27 H4: compare, plans

fn writeDiff(d: *const core.history.merge.Diff, s: *Stringify, limit: u32) !void {
    const M = core.history.merge;
    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("a");
    try s.write(d.a);
    try s.objectField("b");
    try s.write(d.b);
    try s.objectField("total");
    try s.write(d.total());
    try s.objectField("counts");
    try s.beginObject();
    for (d.counts, 0..) |c, ci| {
        if (c[0] + c[1] + c[2] == 0) continue;
        try s.objectField(@tagName(@as(M.Cat, @enumFromInt(ci))));
        try s.write(.{ .added = c[0], .removed = c[1], .changed = c[2] });
    }
    try s.endObject();
    try s.objectField("items");
    try s.beginArray();
    for (d.items[0..@min(d.items.len, limit)]) |it| try s.write(.{ .change = @tagName(it.change), .cat = @tagName(it.cat), .entity = it.map, .label = it.label, .track = it.track, .detail = it.detail });
    try s.endArray();
    try s.objectField("listed");
    try s.write(@min(d.items.len, limit));
    try s.objectField("rows");
    try s.beginArray();
    for (d.rows) |r| try s.write(.{ .track = r.id, .name = r.name, .change = if (r.change) |c| @tagName(c) else "same", .devices = r.devices, .automation = r.automation, .contents = r.contents });
    try s.endArray();
    try s.objectField("boxes");
    try s.beginArray();
    for (d.boxes[0..@min(d.boxes.len, 1000)]) |b| try s.write(.{ .track = b.track, .a = .{ b.a_start, b.a_len }, .b = .{ b.b_start, b.b_len }, .change = if (b.change) |c| @tagName(c) else "same", .midi = b.midi });
    try s.endArray();
    try s.objectField("end_tick");
    try s.write(d.end_tick);
    try s.endObject();
}

fn writePlan(pl: *const core.history.merge.Plan, s: *Stringify) !void {
    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("mode");
    try s.write(@tagName(pl.mode));
    try s.objectField("base");
    try s.write(pl.base);
    try s.objectField("ours");
    try s.write(pl.ours);
    try s.objectField("theirs");
    try s.write(pl.theirs);
    try s.objectField("auto");
    try s.write(pl.auto_count);
    try s.objectField("auto_fields");
    try s.write(pl.auto_fields);
    try s.objectField("auto_changes");
    try s.write(pl.auto_labels);
    try s.objectField("renumbered");
    try s.write(pl.renumbered);
    try s.objectField("conflicts");
    try s.beginArray();
    for (pl.conflicts, 0..) |c, i| try s.write(.{ .index = i, .kind = @tagName(c.kind), .entity = c.map, .field = c.key, .label = c.label, .base = c.base, .mine = c.ours, .theirs = c.theirs });
    try s.endArray();
    try s.endObject();
}

// ------------------------------------------------------------------ R27 H4: A/B audio

/// Two offline renders of the same range (two history nodes), and which one is heard. Playback
/// goes through the engine's preview voice (the normal output), only on play.
pub const Ab = struct {
    a: u32 = nil,
    b: u32 = nil,
    ch: [2]?[2][]f32 = .{ null, null },
    which: u8 = 0,
    start: i64 = 0,
    end: i64 = 0,
    rate: f64 = 48_000,
    rms_db: [2]f32 = .{ -150, -150 },
    diff_db: f32 = -150,
    render_ms: f64 = 0,
    playing: bool = false,
    heard: bool = false,

    pub fn deinit(ab: *Ab, gpa: std.mem.Allocator) void {
        for (&ab.ch) |*c| if (c.*) |x| {
            gpa.free(x[0]);
            gpa.free(x[1]);
            c.* = null;
        };
        ab.* = .{};
    }

    fn ready(ab: *const Ab) bool {
        return ab.ch[0] != null and ab.ch[1] != null;
    }

    fn len(ab: *const Ab, w: u8) usize {
        return if (ab.ch[w]) |x| x[0].len else 0;
    }

    pub fn stop(ab: *Ab, app: *App) void {
        if (ab.playing) app.engine.previewStop() catch {};
        ab.playing = false;
        ab.heard = false;
    }

    /// Start hearing buffer `w` from frame `at`.
    fn playFrom(ab: *Ab, app: *App, w: u8, at: usize) !void {
        const x = ab.ch[w] orelse return error.NotRendered;
        const i = @min(at, x[0].len);
        try app.engine.preview(x[0][i..], x[1][i..], 0);
        ab.playing = true;
        ab.heard = false;
    }

    /// Frames already heard of the buffer playing now.
    fn pos(ab: *const Ab, app: *App) usize {
        const l = ab.len(ab.which);
        const left: usize = @intCast(@min(app.engine.previewLeft(), l));
        return l - left;
    }
};

fn rmsDb(x: [2][]f32) f32 {
    var acc: f64 = 0;
    for (x) |c| for (c) |v| {
        acc += @as(f64, v) * v;
    };
    const n: f64 = @floatFromInt(@max(1, x[0].len * 2));
    const r = @sqrt(acc / n);
    return if (r <= 1e-8) -150 else @floatCast(20 * std.math.log10(r));
}

fn peakDiffDb(a: [2][]f32, b: [2][]f32) f32 {
    var m: f32 = 0;
    for (0..2) |c| {
        const n = @max(a[c].len, b[c].len);
        for (0..n) |i| {
            const x = if (i < a[c].len) a[c][i] else 0;
            const y = if (i < b[c].len) b[c][i] else 0;
            m = @max(m, @abs(x - y));
        }
    }
    return if (m <= 1e-8) -150 else 20 * std.math.log10(m);
}

/// The state at `node` as a Project for rendering (media the history carries outside undo
/// comes along, as a jump would).
fn projectFor(app: *App, node: u32) !core.Project {
    var q = try app.history.projectAt(node);
    errdefer q.deinit(app.gpa);
    if (q.media.items.len < app.project.media.items.len)
        try q.media.appendSlice(app.gpa, app.project.media.items[q.media.items.len..]);
    return q;
}

/// Render A and B offline (the range, both the same length) and keep both in memory.
pub fn abRender(app: *App, a: u32, b: u32, start: ?i64, end: ?i64, out_dir: []const u8) !void {
    const gpa = app.gpa;
    const eng = @import("engine");
    const ab = &app.hist_ab;
    ab.stop(app);
    ab.deinit(gpa);
    _ = try app.history.attach(gpa, &app.project);
    var pa = try projectFor(app, a);
    defer pa.deinit(gpa);
    var pb = try projectFor(app, b);
    defer pb.deinit(gpa);
    const s0 = start orelse 0;
    const e0 = end orelse @max(eng.engine.projectEnd(&pa), eng.engine.projectEnd(&pb));
    if (e0 <= s0) return error.EmptyRange;
    const t0 = std.Io.Clock.awake.now(app.io);
    const xa = try eng.renderToBuffers(gpa, &pa, app.media, .{ .start = s0, .end = e0 });
    errdefer for (xa) |c| gpa.free(c);
    const xb = try eng.renderToBuffers(gpa, &pb, app.media, .{ .start = s0, .end = e0 });
    ab.* = .{ .a = a, .b = b, .ch = .{ xa, xb }, .start = s0, .end = e0, .rate = app.project.sample_rate };
    ab.render_ms = @as(f64, @floatFromInt(t0.durationTo(std.Io.Clock.awake.now(app.io)).nanoseconds)) / 1e6;
    ab.rms_db = .{ rmsDb(xa), rmsDb(xb) };
    ab.diff_db = peakDiffDb(xa, xb);
    if (out_dir.len > 0) {
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(app.io, out_dir);
        for ([_][]const u8{ "A.wav", "B.wav" }, 0..) |nm, i| {
            var pb_: [std.fs.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrint(&pb_, "{s}/{s}", .{ std.mem.trimEnd(u8, out_dir, "/"), nm });
            const x = ab.ch[i].?;
            try io_mod.wav.writeFile(gpa, app.io, cwd, path, &.{ x[0], x[1] }, @intFromFloat(ab.rate), .f32);
        }
    }
}

fn abRequest(app: *App, r: ui.types.HistoryReq) !void {
    const ab = &app.hist_ab;
    switch (r.op) {
        .ab_render => {
            const d = app.core.historyCompare();
            const a = if (r.node != nil) r.node else if (d) |x| x.a else app.history.headNode();
            const b = if (r.node_b != nil) r.node_b else if (d) |x| x.b else return error.NoB;
            try abRender(app, a, b, null, null, "");
            app.say("A/B: rendered {d:.1} s of step {d} (A) and step {d} (B): A / B switch, Play plays", .{ @as(f64, @floatFromInt(ab.len(0))) / ab.rate, a, b });
        },
        .ab_select => {
            const w: u8 = if (r.node == 1) 1 else 0;
            if (w == ab.which) return;
            if (ab.playing) {
                const at = ab.pos(app);
                ab.which = w;
                try ab.playFrom(app, w, at); // the same place in the other version
            } else ab.which = w;
        },
        .ab_play => {
            if (!ab.ready()) return error.NotRendered;
            try ab.playFrom(app, ab.which, 0);
        },
        .ab_stop => ab.stop(app),
        else => {},
    }
}

fn abMcp(app: *App, r: mcp.HistoryRequest, s: *Stringify) !void {
    const ab = &app.hist_ab;
    const op = r.ab_op;
    if (std.mem.eql(u8, op, "render")) {
        const d = app.core.historyCompare();
        const a = r.node orelse if (d) |x| x.a else app.history.headNode();
        const b = r.node_b orelse if (d) |x| x.b else return error.BadValue;
        try abRender(app, a, b, r.start, r.end, r.out_dir);
    } else if (std.mem.eql(u8, op, "select")) {
        try abRequest(app, .{ .op = .ab_select, .node = r.which });
    } else if (std.mem.eql(u8, op, "play")) {
        try abRequest(app, .{ .op = .ab_play });
    } else if (std.mem.eql(u8, op, "stop")) {
        try abRequest(app, .{ .op = .ab_stop });
    } else if (!std.mem.eql(u8, op, "state")) return error.BadValue;
    app.uiStep();
    try s.write(.{
        .ok = true,
        .ready = ab.ready(),
        .a = if (ab.a == nil) null else @as(?u32, ab.a),
        .b = if (ab.b == nil) null else @as(?u32, ab.b),
        .which = if (ab.which == 0) "A" else "B",
        .playing = ab.playing,
        .start = ab.start,
        .end = ab.end,
        .frames = ab.len(0),
        .seconds = @as(f64, @floatFromInt(ab.len(0))) / ab.rate,
        .render_ms = ab.render_ms,
        .rms_db = ab.rms_db,
        .diff_peak_db = ab.diff_db,
    });
}

/// Local time offset (ms east of UTC) at `now_ms`, for the panel's clock labels.
pub fn tzOffsetMs(now_ms: i64) i64 {
    const rec = @import("recovery.zig");
    const t: c_long = @intCast(@divFloor(now_ms, 1000));
    var tm: rec.Tm = undefined;
    if (rec.localtime_r(&t, &tm) == null) return 0;
    return @as(i64, tm.gmtoff) * 1000;
}

/// Before each UI frame: the panel reads the graph Core keeps current.
pub fn syncView(app: *App, v: *ui.view.View) void {
    v.hist.graph = app.core.historyGraph();
    links_ctl.syncView(app, v);
    v.hist.cmp = app.core.historyCompare();
    v.hist.plan = app.core.historyPlan();
    const ab = &app.hist_ab;
    if (ab.playing) {
        // a preview that ran out (heard at least once, nothing left) is over
        if (app.engine.previewLeft() > 0) ab.heard = true else if (ab.heard) ab.playing = false;
    }
    v.hist.ab = .{ .a = ab.a, .b = ab.b, .ready = ab.ready(), .which = ab.which, .playing = ab.playing, .seconds = @floatCast(@as(f64, @floatFromInt(ab.len(0))) / ab.rate), .rms_db = ab.rms_db, .diff_db = ab.diff_db };
    if (v.hist.tz_offset_ms == 0) if (app.history.clock) |c| {
        v.hist.tz_offset_ms = tzOffsetMs(c());
    };
}

test "stem" {
    try std.testing.expectEqualStrings("Song v2", stem("/a/b/Song v2.3daw/"));
    try std.testing.expectEqualStrings("Song", stem("Song.3daw"));
    try std.testing.expectEqualStrings("x", stem("/a/x"));
}
