//! D132 linked copies / D133 relinking of linked projects, the App's side.
//!
//! Save a Copy (history_ctl.saveCopy) writes a project of its own: project.json, every media
//! file any step of the history uses, plug-in states, and its own history up to the copy point
//! (all of it, written fresh into the copy's folder: nothing is shared by reference). Both
//! histories record the link (`core.history.meta.Link`): the copy its origin, the original its
//! copies, by project id, the step on each side and the other project's last known path.
//!
//! Here: whether each link's project is where the link says (the History panel greys a missing
//! one and offers Locate), opening a linked project, Locate (point to its folder) and Search (by
//! project id, near this project and where it was last seen), and keeping the other side's
//! link current: when this project was found somewhere else, or is opened from a new place,
//! the linked project's back-link gets the new path (only when no 3DAW has it open).
const std = @import("std");
const core = @import("core");
const ui = @import("ui");
const App = @import("app.zig").App;
const persist = core.history.persist;
const Meta = core.history.meta;
const Io = std.Io;

pub const State = struct {
    /// Bit i = link i's project is there (checked when the links change, and every 2 s).
    ok: u64 = std.math.maxInt(u64),
    gen: u64 = std.math.maxInt(u64),
    checked_ms: i64 = 0,
    n: usize = 0,
};

pub const Where = enum { ok, missing, other };

/// Is the project at `path` the one with id `want`? (`other`: a project, but another one.)
pub fn check(gpa: std.mem.Allocator, io: Io, path: []const u8, want: Meta.ProjectId) Where {
    if (path.len == 0) return .missing;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const pj = std.fmt.bufPrint(&b, "{s}/project.json", .{path}) catch return .missing;
    Io.Dir.cwd().access(io, pj, .{}) catch return .missing;
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const hd = std.fmt.bufPrint(&hb, "{s}/history", .{path}) catch return .missing;
    var r = persist.readRefs(gpa, hd) catch return .ok; // no readable history: cannot tell, trust the path
    defer r.deinit(gpa);
    if (std.mem.eql(u8, &r.meta.id, &Meta.no_id)) return .ok;
    return if (std.mem.eql(u8, &r.meta.id, &want)) .ok else .other;
}

pub fn absPath(a: std.mem.Allocator, io: Io, p_in: []const u8) ![]u8 {
    const p = std.mem.trimEnd(u8, p_in, "/");
    var b: [std.fs.max_path_bytes]u8 = undefined;
    if (Io.Dir.cwd().realPathFile(io, if (p.len == 0) "." else p, &b)) |n| return a.dupe(u8, b[0..n]) else |_| {}
    if (std.fs.path.isAbsolute(p)) return a.dupe(u8, p);
    const n = try Io.Dir.cwd().realPath(io, &b);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ b[0..n], p });
}

/// Before each UI frame (and for MCP): which links point at a project that is there.
pub fn refresh(app: *App, force: bool) void {
    const s = &app.links;
    const links = app.history.meta.links.items;
    const now = if (app.history.clock) |c| c() else 0;
    if (!force and s.gen == app.history.gen and s.n == links.len and now - s.checked_ms < 2000) return;
    s.gen = app.history.gen;
    s.n = links.len;
    s.checked_ms = now;
    var ok: u64 = std.math.maxInt(u64);
    for (links, 0..) |*l, i| if (i < 64 and check(app.gpa, app.io, l.path.slice(), l.other) != .ok) {
        ok &= ~(@as(u64, 1) << @intCast(i));
    };
    s.ok = ok;
}

pub fn isOk(app: *const App, i: usize) bool {
    return i >= 64 or (app.links.ok >> @intCast(i)) & 1 != 0;
}

pub fn syncView(app: *App, v: *ui.view.View) void {
    refresh(app, false);
    v.hist.link_ok = app.links.ok;
}

fn link(app: *App, i: u32) !*Meta.Link {
    if (i >= app.history.meta.links.items.len) return error.NotFound;
    return &app.history.meta.links.items[i];
}

/// Open linked project `i` (it replaces this one; this one's history is kept in its folder).
pub fn open(app: *App, i: u32, blocking: bool) !void {
    const l = try link(app, i);
    switch (check(app.gpa, app.io, l.path.slice(), l.other)) {
        .ok => {},
        .missing => return error.LinkMissing,
        .other => return error.NotThatProject,
    }
    const path = try app.gpa.dupe(u8, l.path.slice());
    defer app.gpa.free(path);
    app.say("Opening {s} (linked {s})", .{ l.name.slice(), if (l.kind == .copy) "copy" else "origin" });
    if (blocking) try app.openProject(path) else try app.startUiLong(.{ .open = path });
}

/// The linked project `i` is at `path` (Locate): checked, remembered, and its back-link updated.
pub fn locate(app: *App, i: u32, path_in: []const u8) !void {
    const gpa = app.gpa;
    const l = try link(app, i);
    const path = try absPath(gpa, app.io, path_in);
    defer gpa.free(path);
    switch (check(gpa, app.io, path, l.other)) {
        .ok => {},
        .missing => return error.NotAProject,
        .other => return error.NotThatProject,
    }
    try app.history.setLinkPath(i, path);
    pushBackLink(app, l.*);
    refresh(app, true);
    std.log.info("links: {s} relinked to {s}", .{ l.name.slice(), path });
}

/// Search for linked project `i` by its id: where it was last seen (and the folders around it),
/// around this project, the recent project folders, ~/Music, ~/Desktop, ~/Documents.
pub fn search(app: *App, i: u32) !bool {
    const gpa = app.gpa;
    const l = try link(app, i);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var roots: std.ArrayList(Root) = .empty;
    const last = l.path.slice();
    if (std.fs.path.dirname(last)) |d| {
        try roots.append(a, .{ .path = d, .depth = 3 });
        if (std.fs.path.dirname(d)) |dd| try roots.append(a, .{ .path = dd, .depth = 4 });
    }
    const here = try absPath(a, app.io, app.folder);
    if (std.fs.path.dirname(here)) |d| {
        try roots.append(a, .{ .path = d, .depth = 3 });
        if (std.fs.path.dirname(d)) |dd| try roots.append(a, .{ .path = dd, .depth = 4 });
    }
    const fd = @import("platform").file_dialog;
    const pf = fd.lastFolder(.project);
    if (pf.len > 0) try roots.append(a, .{ .path = try a.dupe(u8, pf), .depth = 4 });
    if (app.miss.search_home) if (std.c.getenv("HOME")) |h| for ([_][]const u8{ "Music", "Desktop", "Documents" }) |sub|
        try roots.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.span(h), sub }), .depth = 5 });
    const found = try findProject(a, app.io, roots.items, l.other, here) orelse return false;
    try locate(app, i, found);
    return true;
}

pub const Root = struct { path: []const u8, depth: u8 };

/// Walk `roots` for a `name.3daw` folder whose history has id `want` (never `skip`).
pub fn findProject(a: std.mem.Allocator, io: Io, roots: []const Root, want: Meta.ProjectId, skip: []const u8) !?[]const u8 {
    const Item = struct { path: []const u8, depth: u8 };
    var stack: std.ArrayList(Item) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var r = roots.len;
    while (r > 0) { // the first root is searched first
        r -= 1;
        try stack.append(a, .{ .path = std.mem.trimEnd(u8, roots[r].path, "/"), .depth = roots[r].depth });
    }
    var dirs: usize = 0;
    while (stack.pop()) |it| {
        if (seen.contains(it.path)) continue;
        try seen.put(a, it.path, {});
        dirs += 1;
        if (dirs > 20_000) break;
        var d = Io.Dir.cwd().openDir(io, if (it.path.len == 0) "/" else it.path, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var iter = d.iterate();
        while (iter.next(io) catch null) |e| {
            if (e.kind != .directory or e.name.len == 0 or e.name[0] == '.') continue;
            const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ it.path, e.name });
            if (std.ascii.endsWithIgnoreCase(e.name, ".3daw")) {
                if (std.mem.eql(u8, full, skip)) continue;
                var hb: [std.fs.max_path_bytes]u8 = undefined;
                const hd = std.fmt.bufPrint(&hb, "{s}/history", .{full}) catch continue;
                var refs = persist.readRefs(a, hd) catch continue;
                defer refs.deinit(a);
                if (std.mem.eql(u8, &refs.meta.id, &want)) return full;
                continue; // never inside a project
            }
            if (it.depth == 0 or std.mem.endsWith(u8, e.name, ".app") or std.mem.eql(u8, e.name, "node_modules")) continue;
            try stack.append(a, .{ .path = full, .depth = it.depth - 1 });
        }
    }
    return null;
}

/// The other side of link `l` learns where this project is now (its link back to us). Skipped
/// when the other project is open in a 3DAW (it updates itself when it next checks) or gone.
pub fn pushBackLink(app: *App, l: Meta.Link) void {
    const gpa = app.gpa;
    const here = absPath(gpa, app.io, app.folder) catch return;
    defer gpa.free(here);
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const hd = std.fmt.bufPrint(&hb, "{s}/history", .{l.path.slice()}) catch return;
    var r = persist.readRefs(gpa, hd) catch return;
    defer r.deinit(gpa);
    const back_kind: Meta.LinkKind = if (l.kind == .copy) .origin else .copy;
    const bi = r.meta.findLink(app.history.meta.id, back_kind) orelse return;
    const bl = &r.meta.links.items[bi];
    if (std.mem.eql(u8, bl.path.slice(), here)) return;
    bl.path = .from(here);
    persist.writeRefs(gpa, hd, &r) catch |e| {
        std.log.info("links: {s} not told where {s} is now ({t})", .{ l.name.slice(), here, e });
        return;
    };
    std.log.info("links: {s} now points back to {s}", .{ l.name.slice(), here });
}

/// After a project was opened: links whose project moved are looked for (quietly), and every
/// linked project that is there learns this project's path (it may have moved as a whole).
pub fn afterOpen(app: *App) void {
    if (app.session != null) return;
    const n = app.history.meta.links.items.len;
    var found: usize = 0;
    var missing: usize = 0;
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const l = app.history.meta.links.items[i];
        switch (check(app.gpa, app.io, l.path.slice(), l.other)) {
            .ok => pushBackLink(app, l),
            else => {
                if (search(app, i) catch false) found += 1 else missing += 1;
            },
        }
    }
    refresh(app, true);
    if (found > 0) app.say("Found {d} linked project(s) in a new place", .{found});
    if (missing > 0) app.sayWarn("{d} linked project(s) not found: History panel → Locate", .{missing});
}

// ------------------------------------------------------------------ MCP / panel requests

pub fn request(app: *App, op: ui.types.HistoryOp, i: u32, path: []const u8, blocking: bool) !void {
    switch (op) {
        .open_link => open(app, i, blocking) catch |e| {
            if (e == error.LinkMissing) app.sayWarn("Linked project not found: Locate it", .{}) else app.sayWarn("Linked project: {t}", .{e});
            return e;
        },
        .locate_link => {
            var owned: ?[]const []const u8 = null;
            defer if (owned) |ps| {
                for (ps) |p| app.gpa.free(p);
                app.gpa.free(ps);
            };
            const p = if (path.len > 0) path else blk: {
                const l = try link(app, i);
                var tb: [96]u8 = undefined;
                const ps = try app.openFiles(app.gpa, .{ .kind = .project, .title = std.fmt.bufPrint(&tb, "Locate {s}", .{l.name.slice()}) catch "Locate", .exts = &.{"3daw"}, .folders = true });
                owned = ps;
                if (ps.len == 0) return;
                break :blk ps[0];
            };
            locate(app, i, p) catch |e| {
                app.sayErr("{s}: {s}", .{ std.fs.path.basename(p), switch (e) {
                    error.NotThatProject => "another project (not the linked one)",
                    error.NotAProject => "not a 3DAW project",
                    else => @errorName(e),
                } });
                return e;
            };
            app.say("Linked project found: {s}", .{std.fs.path.basename(p)});
        },
        .search_link => if (!try search(app, i)) {
            app.sayWarn("Linked project not found nearby: Locate it", .{});
            return error.NotFound;
        } else app.say("Linked project found", .{}),
        else => unreachable,
    }
}
