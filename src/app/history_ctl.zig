//! R27 H3 / D131: the History panel's requests, the branches Save As and Save a Copy make, and
//! the MCP history tools.
//!
//! - Save As (a save to another folder): the project continues under the new name as a new
//!   branch of the same history (the history moves with it, so the new file holds every branch;
//!   the old file keeps its own copy as it was). A first save of an Untitled project only names
//!   the main branch.
//! - Save a Copy: a copy of the current state is written to another folder (project + media,
//!   no history: a clean copy, see the report) and recorded as a branch stub here; switching to
//!   it continues that state inside this project.
//! - While a project is shared (collab), the panel shows the local graph but its actions are
//!   refused: the session has its own (Loro) history (R27 §5.6 is still open).
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const mcp = @import("mcp");
const io_mod = @import("io");
const App = @import("app.zig").App;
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
    }
}

/// After a successful save to `path` (finishLong / saveProject): Save As is a branch.
pub fn afterSave(app: *App, path: []const u8, same_folder: bool, was_untitled: bool) void {
    if (same_folder or app.session != null) return;
    if (was_untitled) return app.history.setProjectName(stem(path));
    _ = app.history.saveAsBranch(app.gpa, &app.project, stem(path)) catch |e| std.log.warn("history: Save As branch not recorded ({t})", .{e});
}

/// Save a Copy: the current state to `path` (a new name.3daw folder), recorded as a branch.
pub fn saveCopy(app: *App, path_in: []const u8) !void {
    const gpa = app.gpa;
    const path = std.mem.trimEnd(u8, path_in, "/");
    if (std.mem.eql(u8, path, std.mem.trimEnd(u8, app.folder, "/"))) return error.SameFolder;
    const cwd = Io.Dir.cwd();
    var copy = try app.project.clone(gpa);
    defer copy.deinit(gpa);
    // plug-in states into the copy's own plugins/ (the copy is complete on its own)
    var changes: std.ArrayList(@import("plugin_ctl.zig").PluginCtl.StateChange) = .empty;
    defer changes.deinit(gpa);
    app.plugs.saveStates(app.engine, &copy, path, &changes) catch |e| std.log.warn("save copy: plugin states not saved: {t}", .{e});
    for (changes.items) |c| _ = copy.apply(gpa, .{ .set_plugin_state = .{ .device = c.device, .state_path = c.path } }) catch {};
    for (copy.media.items) |m| {
        const src = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ app.folder, m.path.slice() });
        defer gpa.free(src);
        const dst = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, m.path.slice() });
        defer gpa.free(dst);
        cwd.copyFile(src, cwd, dst, app.io, .{ .make_path = true, .replace = true }) catch |e| switch (e) {
            error.FileNotFound => std.log.warn("save copy: media file missing, not copied: {s}", .{src}),
            else => return e,
        };
    }
    io_mod.media_search.fingerprintAll(path, &copy);
    try io_mod.project_file.save(gpa, app.io, cwd, path, &copy);
    if (app.session == null) _ = try app.history.copyBranch(gpa, &app.project, stem(path));
    app.say("Saved a copy: {s} (a branch in this project's history)", .{stem(path)});
}

fn branchIndex(h: *const core.History, s: ?[]const u8) !u32 {
    const b = s orelse return error.BadValue;
    if (std.fmt.parseInt(u32, b, 10)) |i| {
        if (i < h.meta.branches.items.len) return i;
    } else |_| {}
    return h.meta.findBranch(b) orelse error.NotFound;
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

fn flagNames(f: u16, buf: *[12][]const u8) []const []const u8 {
    const F = G.Flag;
    var n: usize = 0;
    inline for (.{ .{ F.root, "root" }, .{ F.head, "head" }, .{ F.save, "save" }, .{ F.named, "named" }, .{ F.session, "session" }, .{ F.save_as, "save_as" }, .{ F.copy, "copy" }, .{ F.recovered, "recovered" }, .{ F.fork, "fork" }, .{ F.merge, "merge" }, .{ F.tip, "tip" }, .{ F.base, "base" } }) |x| {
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
    var fb: [12][]const u8 = undefined;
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
    if (v.hist.tz_offset_ms == 0) if (app.history.clock) |c| {
        v.hist.tz_offset_ms = tzOffsetMs(c());
    };
}

test "stem" {
    try std.testing.expectEqualStrings("Song v2", stem("/a/b/Song v2.3daw/"));
    try std.testing.expectEqualStrings("Song", stem("Song.3daw"));
    try std.testing.expectEqualStrings("x", stem("/a/x"));
}
