//! R27 / D119 / D129 / D131 in the browser: the project history is kept with the project.
//!
//! The desktop writes the history (core/history/persist.zig) to `name.3daw/history/` as it goes,
//! and that folder is its crash backup. Here the same writer runs against the MemFs (persist.Vfs,
//! installed below), into `<project folder>/history/`, right before each autosave lists the
//! folder; the page's autosave then copies those files to IndexedDB with project.json and the
//! media. Reopening the project from Recent, or the reload after a crash, puts them back in the
//! MemFs and `continueAfterOpen` continues the history at its head: undo, redo, branches and
//! milestones survive, every step kept (D129).
const std = @import("std");
const core = @import("core");
const MemFs = @import("memfs.zig").MemFs;

const persist = core.history.persist;
const Allocator = std.mem.Allocator;

pub const dir_name = "history";

var fs_ptr: ?*MemFs = null;
var sync: ?persist.Sync = null;
/// `History.gen` at the last write (a history-only change, such as naming a version, is kept
/// even when the project revision did not move).
var written_gen: ?u64 = null;

/// Boot: persist.zig reads and writes the MemFs on wasm.
pub fn installVfs(fs: *MemFs) void {
    fs_ptr = fs;
    persist.vfs = .{ .ctx = fs, .read = vRead, .write = vWrite, .remove = vRemove, .exists = vExists, .list = vList };
}

fn of(ctx: *anyopaque) *MemFs {
    return @ptrCast(@alignCast(ctx));
}

fn vRead(ctx: *anyopaque, gpa: Allocator, path: []const u8) anyerror!?[]u8 {
    const d = of(ctx).get(path) orelse return null;
    return try gpa.dupe(u8, d);
}

fn vWrite(ctx: *anyopaque, path: []const u8, data: []const u8, append: bool, truncate: ?u64) anyerror!void {
    const fs = of(ctx);
    if (!append) return fs.put(path, data);
    const old = fs.get(path) orelse &.{};
    const keep = @min(old.len, truncate orelse old.len);
    const joined = try fs.gpa.alloc(u8, keep + data.len);
    defer fs.gpa.free(joined);
    @memcpy(joined[0..keep], old[0..keep]);
    @memcpy(joined[keep..], data);
    try fs.put(path, joined);
}

fn vRemove(ctx: *anyopaque, path: []const u8) void {
    const fs = of(ctx);
    var pb: [1024]u8 = undefined;
    const p = MemFs.normalize("", path, &pb) catch return;
    if (fs.files.fetchRemove(p)) |kv| {
        var v = kv.value;
        v.deinit(fs.gpa);
        fs.gpa.free(kv.key);
    }
}

fn vExists(ctx: *anyopaque, path: []const u8) bool {
    return of(ctx).get(path) != null;
}

fn vList(ctx: *anyopaque, gpa: Allocator, dir: []const u8) anyerror![]u8 {
    const fs = of(ctx);
    var pb: [1024]u8 = undefined;
    const d = try MemFs.normalize("", dir, &pb);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = fs.files.keyIterator();
    while (it.next()) |k| {
        const key = k.*;
        if (key.len <= d.len + 1 or !std.mem.startsWith(u8, key, d) or key[d.len] != '/') continue;
        const name = key[d.len + 1 ..];
        if (std.mem.indexOfScalar(u8, name, '/') != null) continue;
        try out.appendSlice(gpa, name);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn dirOf(folder: []const u8, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ std.mem.trimEnd(u8, folder, "/"), dir_name });
}

/// The history changed since the last write.
pub fn pending(h: *const core.History) bool {
    if (h.tree == null) return false;
    return written_gen == null or written_gen.? != h.gen;
}

/// Write what is not in `<folder>/history/` yet (autosave, Save). Changes made to the project
/// outside the history are folded in first, as the desktop does before a write.
pub fn flush(gpa: Allocator, h: *core.History, p: *const core.Project, folder: []const u8) void {
    if (h.tree == null) return;
    var db: [1024]u8 = undefined;
    const dir = dirOf(folder, &db) catch return;
    if (sync) |*s| if (!std.mem.eql(u8, s.dir, dir)) {
        s.deinit();
        sync = null;
    };
    if (sync == null) sync = persist.Sync.init(gpa, dir) catch |e| {
        std.log.warn("history: {s} not writable ({t})", .{ dir, e });
        return;
    };
    _ = h.attach(gpa, p) catch {};
    sync.?.flushNow(h, true) catch |e| {
        std.log.warn("history: not written ({t})", .{e});
        return;
    };
    written_gen = h.gen;
}

/// A project is being replaced: stop writing the old one's folder.
pub fn detach() void {
    if (sync) |*s| s.deinit();
    sync = null;
    written_gen = null;
}

pub const Continued = struct { steps: usize, undo: usize };

/// After a project folder was opened (Recent, the reload after a crash, a .3daw folder or zip
/// that carries `history/`): continue its history at the head. Returns null when it has none or
/// it cannot be read (then a new history starts with the next edit, as on the desktop).
pub fn continueAfterOpen(gpa: Allocator, h: *core.History, p: *core.Project, folder: []const u8) ?Continued {
    detach();
    var db: [1024]u8 = undefined;
    const dir = dirOf(folder, &db) catch return null;
    if (!persist.exists(dir)) return null;
    var l = persist.load(gpa, dir) catch |e| {
        std.log.warn("history: {s} not continued ({t})", .{ dir, e });
        return null;
    };
    defer l.deinit(gpa);
    var at = h.adoptLoaded(gpa, &l, .head) catch |e| {
        std.log.warn("history: {s} not continued ({t})", .{ dir, e });
        return null;
    };
    defer at.deinit(gpa);
    // project.json is written with each history flush: when they differ (a write that did not
    // finish), project.json wins and is folded in as an outside change by the next step.
    _ = h.attach(gpa, p) catch {};
    sync = persist.Sync.init(gpa, dir) catch null;
    if (sync) |*s| if (h.tree) |t| s.adoptLoaded(t, &l) catch {};
    // H3: this browser session is a milestone on the graph
    h.addMark(gpa, p, .session, "") catch {};
    written_gen = null;
    return .{ .steps = h.nodeCount(), .undo = h.undo_stack.items.len };
}
