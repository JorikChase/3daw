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
    app.core.historyNav(r) catch |e| {
        switch (e) {
            error.NothingThere => app.say("History: {s}", .{if (r.op == .chrono_back) "nothing older" else "nothing newer"}),
            error.Exists => app.sayWarn("History: a branch has that name already", .{}),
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
    if (v.hist.tz_offset_ms == 0) if (app.history.clock) |c| {
        v.hist.tz_offset_ms = tzOffsetMs(c());
    };
}

test "stem" {
    try std.testing.expectEqualStrings("Song v2", stem("/a/b/Song v2.3daw/"));
    try std.testing.expectEqualStrings("Song", stem("Song.3daw"));
    try std.testing.expectEqualStrings("x", stem("/a/x"));
}
