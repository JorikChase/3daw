//! R27 H2: the history on disk, `name.3daw/history/` (or a session's recovery folder while the
//! project has never been saved). It is the crash backup too (D119's step files and D124's cap
//! are gone): every step is appended as it happens.
//!
//!   hot.pack        the hot objects, append-only records (store.zig `Rec`, crc32 each)
//!   seg-<id>.seg    sealed warm / cold segments (written once: tmp, fsync, rename)
//!   nodes.log       append-only node records (tree.zig `Node.encode`, crc32 each); a coalesced
//!                   step appends its node again, the last record of an id wins
//!   refs.bin        head, undo/redo stacks, the saved node and its stacks (tmp, fsync, rename)
//!   lock            flock while a process writes here
//!
//! A batch (`Sync.collect`, built on the UI thread from what is not on disk yet; `Batch.run` on a
//! worker) writes new segments, then hot.pack, then nodes.log (one fsync each: the batching),
//! then refs.bin, then deletes superseded segments. A crash at any point leaves records that
//! parse up to a torn tail; `load` takes every node whose parent chain and objects are complete,
//! and the refs if they name complete nodes, else the newest complete node.
const std = @import("std");
const core = @import("../root.zig");
const doc = @import("doc.zig");
const store_mod = @import("store.zig");
const tree_mod = @import("tree.zig");
const root = @import("root.zig");
const meta_mod = @import("meta.zig");
const P = core.project;
const Allocator = std.mem.Allocator;
const Buf = doc.Buf;
const Tree = tree_mod.Tree;
const Node = tree_mod.Node;
const nil = tree_mod.nil;

pub const hot_name = "hot.pack";
pub const nodes_name = "nodes.log";
pub const refs_name = "refs.bin";
pub const lock_name = "lock";

/// Crash tests: called with "snapshot" after nodes.log, before refs.bin.
pub var hook: ?*const fn ([]const u8) void = null;

// ------------------------------------------------------------------ refs

pub const Refs = struct {
    head: u32 = 0,
    undo: []u32 = &.{},
    redo: []u32 = &.{},
    saved: u32 = nil,
    saved_undo: []u32 = &.{},
    saved_redo: []u32 = &.{},
    sealed_upto: u32 = 0,
    /// H3 (version 2): milestones and branches (owned; empty in version 1 refs).
    meta: meta_mod.Meta = .{},

    pub fn deinit(r: *Refs, gpa: Allocator) void {
        for ([_][]u32{ r.undo, r.redo, r.saved_undo, r.saved_redo }) |s| gpa.free(s);
        r.meta.deinit(gpa);
        r.* = .{};
    }
};

const refs_magic = "R27R";
const refs_version: u32 = 2;

/// A stack as runs of consecutive ids (linear editing makes few runs).
fn putRuns(gpa: Allocator, out: *Buf, ids: []const u32) !void {
    var runs: std.ArrayList([2]u32) = .empty;
    defer runs.deinit(gpa);
    for (ids) |x| {
        if (runs.items.len > 0) {
            const l = &runs.items[runs.items.len - 1];
            if (l[0] +% l[1] == x) {
                l[1] += 1;
                continue;
            }
        }
        try runs.append(gpa, .{ x, 1 });
    }
    try doc.putU32(gpa, out, @intCast(runs.items.len));
    for (runs.items) |r| {
        try doc.putU32(gpa, out, r[0]);
        try doc.putU32(gpa, out, r[1]);
    }
}

pub fn encodeRefs(gpa: Allocator, r: *const Refs, out: *Buf) !void {
    try out.appendSlice(gpa, refs_magic);
    try doc.putU32(gpa, out, refs_version);
    try doc.putU32(gpa, out, r.head);
    try doc.putU32(gpa, out, r.saved);
    try doc.putU32(gpa, out, r.sealed_upto);
    for ([_][]const u32{ r.undo, r.redo, r.saved_undo, r.saved_redo }) |s| try putRuns(gpa, out, s);
    try r.meta.encode(gpa, out);
    try doc.putU32(gpa, out, std.hash.Crc32.hash(out.items));
}

pub fn decodeRefs(gpa: Allocator, b: []const u8) !Refs {
    if (b.len < 24 or !std.mem.eql(u8, b[0..4], refs_magic)) return error.Corrupt;
    if (std.hash.Crc32.hash(b[0 .. b.len - 4]) != std.mem.readInt(u32, b[b.len - 4 ..][0..4], .little)) return error.Corrupt;
    var p: usize = 4;
    const rd = struct {
        fn f(x: []const u8, at: *usize) !u32 {
            if (x.len - 4 < at.* + 4) return error.Corrupt;
            defer at.* += 4;
            return std.mem.readInt(u32, x[at.*..][0..4], .little);
        }
    }.f;
    const version = try rd(b, &p);
    if (version != 1 and version != refs_version) return error.Corrupt;
    var r: Refs = .{};
    errdefer r.deinit(gpa);
    r.head = try rd(b, &p);
    r.saved = try rd(b, &p);
    r.sealed_upto = try rd(b, &p);
    for ([_]*[]u32{ &r.undo, &r.redo, &r.saved_undo, &r.saved_redo }) |dst| {
        const n = try rd(b, &p);
        var ids: std.ArrayList(u32) = .empty;
        errdefer ids.deinit(gpa);
        for (0..n) |_| {
            const s = try rd(b, &p);
            const len = try rd(b, &p);
            if (len > 1 << 26) return error.Corrupt;
            for (0..len) |k| try ids.append(gpa, s + @as(u32, @intCast(k)));
        }
        dst.* = try ids.toOwnedSlice(gpa);
    }
    if (version >= 2) r.meta = try meta_mod.Meta.decode(gpa, b, &p, b.len - 4);
    return r;
}

pub fn refsOf(gpa: Allocator, h: *const root.History, out: *Buf) !void {
    const t = h.tree.?;
    const r: Refs = .{
        .head = t.head,
        .undo = h.undo_stack.items,
        .redo = h.redo_stack.items,
        .saved = h.saved,
        .saved_undo = h.saved_undo.items,
        .saved_redo = h.saved_redo.items,
        .sealed_upto = t.sealed_upto,
        .meta = h.meta,
    };
    try encodeRefs(gpa, &r, out);
}

// ------------------------------------------------------------------ files on the web (wasm)

/// The WebAssembly build has no libc files: the page's in-memory file system (src/web/memfs.zig,
/// copied to IndexedDB by the page's autosave) serves the history folder instead. Set by
/// src/web/main.zig at boot; unused (and never compiled in) on the desktop.
pub const Vfs = struct {
    ctx: *anyopaque,
    /// The whole file, owned by the caller; null when there is none.
    read: *const fn (ctx: *anyopaque, gpa: Allocator, path: []const u8) anyerror!?[]u8,
    /// Replace (`append` false) or append to the file; `truncate` cuts it first.
    write: *const fn (ctx: *anyopaque, path: []const u8, data: []const u8, append: bool, truncate: ?u64) anyerror!void,
    remove: *const fn (ctx: *anyopaque, path: []const u8) void,
    exists: *const fn (ctx: *anyopaque, path: []const u8) bool,
    /// The file names directly in `dir`, one per line (owned by the caller).
    list: *const fn (ctx: *anyopaque, gpa: Allocator, dir: []const u8) anyerror![]u8,
};
pub var vfs: ?Vfs = null;
const use_vfs = @import("builtin").cpu.arch.isWasm();

fn vfsOf() !Vfs {
    return vfs orelse error.NoFileSystem;
}

// ------------------------------------------------------------------ small posix helpers

fn z(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]const u8 {
    return std.fmt.bufPrintZ(buf, fmt, args) catch error.NameTooLong;
}

pub fn mkdirP(path: []const u8) !void {
    if (comptime use_vfs) return; // folders exist implicitly
    var b: [std.fs.max_path_bytes]u8 = undefined;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            const p = try z(&b, "{s}", .{path[0..i]});
            _ = std.c.mkdir(p, 0o755);
        }
    }
    if (std.c.access(try z(&b, "{s}", .{path}), 0) != 0) return error.CannotCreateFolder;
}

fn writeAll(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data[off..].ptr, data.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// `<dir>/<name>`: write `<name>.tmp`, fsync, rename over `<name>`.
pub fn writeAtomic(dir: []const u8, name: []const u8, data: []const u8) !void {
    if (comptime use_vfs) {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const v = try vfsOf();
        return v.write(v.ctx, try z(&pb, "{s}/{s}", .{ dir, name }), data, false, null);
    }
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try z(&tb, "{s}/{s}.tmp", .{ dir, name });
    const fin = try z(&fb, "{s}/{s}", .{ dir, name });
    const fd = std.c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    var ok = false;
    defer if (!ok) {
        _ = std.c.unlink(tmp);
    };
    {
        defer _ = std.c.close(fd);
        try writeAll(fd, data);
        if (std.c.fsync(fd) != 0) return error.WriteFailed;
    }
    if (std.c.rename(tmp, fin) != 0) return error.RenameFailed;
    ok = true;
}

/// Append and fsync (one fsync per batch and file). `truncate_to`: cut a torn tail first.
fn appendSync(dir: []const u8, name: []const u8, data: []const u8, truncate_to: ?u64) !void {
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const fin = try z(&fb, "{s}/{s}", .{ dir, name });
    if (comptime use_vfs) {
        const v = try vfsOf();
        return v.write(v.ctx, fin, data, true, truncate_to);
    }
    const fd = std.c.open(fin, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    if (truncate_to) |len| if (std.c.ftruncate(fd, @intCast(len)) != 0) return error.WriteFailed;
    if (std.c.lseek(fd, 0, std.c.SEEK.END) < 0) return error.WriteFailed;
    try writeAll(fd, data);
    if (std.c.fsync(fd) != 0) return error.WriteFailed;
}

fn readFile(gpa: Allocator, dir: []const u8, name: []const u8) !?[]u8 {
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const fin = try z(&fb, "{s}/{s}", .{ dir, name });
    if (comptime use_vfs) {
        const v = try vfsOf();
        return v.read(v.ctx, gpa, fin);
    }
    const fd = std.c.open(fin, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var out: Buf = .empty;
    errdefer out.deinit(gpa);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..@intCast(n)]);
    }
    return try out.toOwnedSlice(gpa);
}

fn segName(buf: []u8, id: u32) []const u8 {
    return std.fmt.bufPrint(buf, "seg-{d}.seg", .{id}) catch unreachable;
}

fn unlinkIn(dir: []const u8, name: []const u8) void {
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const p = z(&fb, "{s}/{s}", .{ dir, name }) catch return;
    if (comptime use_vfs) {
        if (vfs) |v| v.remove(v.ctx, p);
        return;
    }
    _ = std.c.unlink(p);
}

/// The ids of `seg-<id>.seg` files in `dir`.
fn listSegs(gpa: Allocator, dir: []const u8) ![]u32 {
    if (comptime use_vfs) {
        const v = try vfsOf();
        const names = try v.list(v.ctx, gpa, dir);
        defer gpa.free(names);
        var ids: std.ArrayList(u32) = .empty;
        errdefer ids.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, names, '\n');
        while (it.next()) |name| {
            if (!std.mem.startsWith(u8, name, "seg-") or !std.mem.endsWith(u8, name, ".seg")) continue;
            try ids.append(gpa, std.fmt.parseInt(u32, name[4 .. name.len - 4], 10) catch continue);
        }
        return ids.toOwnedSlice(gpa);
    }
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const d = std.c.opendir(try z(&db, "{s}", .{dir})) orelse return &.{};
    defer _ = std.c.closedir(d);
    var ids: std.ArrayList(u32) = .empty;
    errdefer ids.deinit(gpa);
    while (std.c.readdir(d)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
        if (!std.mem.startsWith(u8, name, "seg-") or !std.mem.endsWith(u8, name, ".seg")) continue;
        const id = std.fmt.parseInt(u32, name[4 .. name.len - 4], 10) catch continue;
        try ids.append(gpa, id);
    }
    return ids.toOwnedSlice(gpa);
}

extern "c" fn flock(fd: c_int, op: c_int) c_int;

/// Take `<dir>/lock` (created). error.Locked = another process writes this history.
pub fn lock(dir: []const u8) !c_int {
    try mkdirP(dir);
    if (comptime use_vfs) return 0; // one page writes its own folder
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = try z(&b, "{s}/{s}", .{ dir, lock_name });
    const fd = std.c.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    if (flock(fd, 2 | 4) != 0) {
        _ = std.c.close(fd);
        return error.Locked;
    }
    return fd;
}

pub fn unlock(fd: c_int) void {
    if (fd < 0 or use_vfs) return;
    _ = flock(fd, 8);
    _ = std.c.close(fd);
}

/// Delete a history folder (its known files, then the folder).
pub fn removeDir(gpa: Allocator, dir: []const u8) void {
    const segs = listSegs(gpa, dir) catch &.{};
    defer gpa.free(segs);
    var nb: [32]u8 = undefined;
    for (segs) |id| unlinkIn(dir, segName(&nb, id));
    for ([_][]const u8{ hot_name, nodes_name, refs_name, lock_name, hot_name ++ ".tmp", nodes_name ++ ".tmp", refs_name ++ ".tmp" }) |n| unlinkIn(dir, n);
    if (comptime use_vfs) return;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    if (z(&b, "{s}", .{dir})) |p| {
        _ = std.c.rmdir(p);
    } else |_| {}
}

pub fn exists(dir: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = z(&b, "{s}/{s}", .{ dir, nodes_name }) catch return false;
    if (comptime use_vfs) {
        const v = vfs orelse return false;
        return v.exists(v.ctx, p);
    }
    return std.c.access(p, 0) == 0;
}

// ------------------------------------------------------------------ writing

/// One write to the history folder (built on the UI thread, run anywhere).
pub const Batch = struct {
    gpa: Allocator,
    dir: []u8,
    segs: std.ArrayList(struct { id: u32, bytes: []u8 }) = .empty,
    seg_delete: []u32 = &.{},
    hot: []u8 = &.{},
    hot_full: bool = false,
    nodes: []u8 = &.{},
    nodes_full: bool = false,
    /// Cut nodes.log to this length before appending (a torn tail found at load).
    nodes_truncate: ?u64 = null,
    refs: []u8 = &.{},
    /// A tier job to compress after the writes (installed by `Sync.finish`).
    job: ?store_mod.SealJob = null,
    // results
    err: ?anyerror = null,
    write_ns: u64 = 0,
    compress_ns: u64 = 0,
    bytes: u64 = 0,
    /// What the batch brings the disk to (applied by `Sync.finish` on success).
    hot_len: usize = 0,
    hot_gen: u32 = 0,
    nodes_written: u32 = 0,

    pub fn deinit(b: *Batch) void {
        const gpa = b.gpa;
        for (b.segs.items) |s| gpa.free(s.bytes);
        b.segs.deinit(gpa);
        gpa.free(b.seg_delete);
        gpa.free(b.hot);
        gpa.free(b.nodes);
        gpa.free(b.refs);
        gpa.free(b.dir);
        if (b.job) |*j| j.deinit();
        gpa.destroy(b);
    }

    /// Write everything (any thread); errors land in `err`.
    pub fn run(b: *Batch) void {
        const t0 = core.rt.clockNs(8);
        b.write() catch |e| {
            b.err = e;
        };
        b.write_ns = core.rt.clockNs(8) - t0;
        if (b.err == null) if (b.job) |*j| {
            const t1 = core.rt.clockNs(8);
            j.compress() catch |e| {
                b.err = e;
            };
            b.compress_ns = core.rt.clockNs(8) - t1;
        };
    }

    fn write(b: *Batch) !void {
        try mkdirP(b.dir);
        var nb: [32]u8 = undefined;
        for (b.segs.items) |s| {
            try writeAtomic(b.dir, segName(&nb, s.id), s.bytes);
            b.bytes += s.bytes.len;
        }
        if (b.hot_full) {
            try writeAtomic(b.dir, hot_name, b.hot);
        } else if (b.hot.len > 0) try appendSync(b.dir, hot_name, b.hot, null);
        b.bytes += b.hot.len;
        if (b.nodes_full) {
            try writeAtomic(b.dir, nodes_name, b.nodes);
        } else if (b.nodes.len > 0 or b.nodes_truncate != null) try appendSync(b.dir, nodes_name, b.nodes, b.nodes_truncate);
        b.bytes += b.nodes.len;
        if (hook) |f| f("snapshot");
        if (b.refs.len > 0) try writeAtomic(b.dir, refs_name, b.refs);
        b.bytes += b.refs.len;
        for (b.seg_delete) |id| unlinkIn(b.dir, segName(&nb, id));
    }
};

/// What of a History is on disk in one folder (UI thread).
pub const Sync = struct {
    gpa: Allocator,
    dir: []u8,
    lock_fd: c_int = -1,
    hot_len: usize = 0,
    hot_gen: u32 = 0,
    /// The hot file must be rewritten whole (new folder, torn tail, sealed objects left).
    hot_dirty: bool = true,
    nodes_dirty: bool = true,
    nodes_truncate: ?u64 = null,
    segs: std.AutoHashMapUnmanaged(u32, void) = .empty,
    last_refs: Buf = .empty,
    /// The Tree this folder mirrors (a different one = write everything).
    tree: ?*const Tree = null,
    // stats
    batches: u64 = 0,
    bytes: u64 = 0,
    last_write_ns: u64 = 0,
    last_compress_ns: u64 = 0,

    /// Mirror into `dir` (created, locked). error.Locked: another process writes there.
    pub fn init(gpa: Allocator, dir: []const u8) !Sync {
        const fd = try lock(dir);
        errdefer unlock(fd);
        return .{ .gpa = gpa, .dir = try gpa.dupe(u8, dir), .lock_fd = fd };
    }

    pub fn deinit(s: *Sync) void {
        unlock(s.lock_fd);
        s.gpa.free(s.dir);
        s.segs.deinit(s.gpa);
        s.last_refs.deinit(s.gpa);
        s.* = undefined;
    }

    /// The folder already holds what `l` loaded from it: append from there.
    pub fn adoptLoaded(s: *Sync, t: *const Tree, l: *const Loaded) !void {
        s.tree = t;
        s.hot_len = t.store.hot.items.len;
        s.hot_gen = t.store.hot_gen;
        s.hot_dirty = !l.hot_clean;
        s.nodes_dirty = !l.nodes_clean;
        s.nodes_truncate = if (l.nodes_clean) l.nodes_len else null;
        for (t.store.segs.items) |g| try s.segs.put(s.gpa, g.id, {});
    }

    /// Build the next batch: null = the disk is up to date. `tier`: also start a due tier job.
    pub fn collect(s: *Sync, h: *root.History, tier: bool) !?*Batch {
        const gpa = s.gpa;
        const t = h.tree orelse return null;
        if (s.tree != t) {
            // another tree (a new history): everything goes, the folder starts over
            s.tree = t;
            s.hot_dirty = true;
            s.nodes_dirty = true;
            s.nodes_truncate = null;
            t.written = 0;
            t.rewrite.clearRetainingCapacity();
            s.segs.clearRetainingCapacity();
            s.last_refs.clearRetainingCapacity();
        }
        var refs: Buf = .empty;
        defer refs.deinit(gpa);
        try refsOf(gpa, h, &refs);
        const st = &t.store;
        var seg_new: usize = 0;
        for (st.segs.items) |g| seg_new += @intFromBool(!s.segs.contains(g.id));
        const seg_gone = blk: {
            var n: usize = 0;
            var it = s.segs.keyIterator();
            while (it.next()) |id| n += @intFromBool(st.segIndex(id.*) == null);
            break :blk n;
        };
        const hot_full = s.hot_dirty or s.hot_gen != st.hot_gen or s.hot_len > st.hot.items.len;
        const hot_new = hot_full or st.hot.items.len > s.hot_len;
        const nodes_new = s.nodes_dirty or t.written < t.nodes.items.len or t.rewrite.count() > 0;
        const refs_new = !std.mem.eql(u8, refs.items, s.last_refs.items);
        const job = if (tier) try t.nextTierJob() else null;
        if (!hot_new and !nodes_new and !refs_new and seg_new == 0 and seg_gone == 0 and job == null) return null;

        const b = try gpa.create(Batch);
        b.* = .{ .gpa = gpa, .dir = try gpa.dupe(u8, s.dir), .job = job };
        errdefer b.deinit();
        for (st.segs.items) |*g| if (!s.segs.contains(g.id)) {
            var fb: Buf = .empty;
            errdefer fb.deinit(gpa);
            try g.encode(gpa, &fb);
            try b.segs.append(gpa, .{ .id = g.id, .bytes = try fb.toOwnedSlice(gpa) });
        };
        var gone: std.ArrayList(u32) = .empty;
        defer gone.deinit(gpa);
        var it = s.segs.keyIterator();
        while (it.next()) |id| if (st.segIndex(id.*) == null) try gone.append(gpa, id.*);
        b.seg_delete = try gone.toOwnedSlice(gpa);
        b.hot_full = hot_full;
        b.hot = try gpa.dupe(u8, if (hot_full) st.hot.items else st.hot.items[s.hot_len..]);
        b.hot_len = st.hot.items.len;
        b.hot_gen = st.hot_gen;
        var nodes: Buf = .empty;
        errdefer nodes.deinit(gpa);
        if (s.nodes_dirty) {
            b.nodes_full = true;
            for (t.nodes.items, 0..) |*n, i| try nodes.appendSlice(gpa, &n.encode(@intCast(i)));
        } else {
            for (t.rewrite.keys()) |id| try nodes.appendSlice(gpa, &t.nodes.items[id].encode(id));
            for (t.written..t.nodes.items.len) |i| try nodes.appendSlice(gpa, &t.nodes.items[i].encode(@intCast(i)));
            b.nodes_truncate = s.nodes_truncate;
        }
        b.nodes = try nodes.toOwnedSlice(gpa);
        b.nodes_written = @intCast(t.nodes.items.len);
        b.refs = try gpa.dupe(u8, refs.items);
        // what is in the batch counts as written now: amends after this point are new
        t.rewrite.clearRetainingCapacity();
        t.written = b.nodes_written;
        return b;
    }

    /// After `b.run()` (UI thread): note what is on disk, install a compressed tier job.
    /// The batch is freed. On error the next batch rewrites everything that might be missing.
    pub fn finish(s: *Sync, h: *root.History, b: *Batch) !void {
        defer b.deinit();
        s.batches += 1;
        s.bytes += b.bytes;
        s.last_write_ns = b.write_ns;
        s.last_compress_ns = b.compress_ns;
        if (b.err) |e| {
            s.hot_dirty = true;
            s.nodes_dirty = true;
            s.nodes_truncate = null;
            s.segs.clearRetainingCapacity();
            s.last_refs.clearRetainingCapacity();
            return e;
        }
        s.hot_len = b.hot_len;
        s.hot_gen = b.hot_gen;
        s.hot_dirty = false;
        s.nodes_dirty = false;
        s.nodes_truncate = null;
        for (b.segs.items) |g| try s.segs.put(s.gpa, g.id, {});
        for (b.seg_delete) |id| _ = s.segs.remove(id);
        s.last_refs.clearRetainingCapacity();
        try s.last_refs.appendSlice(s.gpa, b.refs);
        if (b.job) |*j| if (h.tree) |t| if (t == s.tree) {
            try t.installTierJob(j);
        };
    }

    /// Write everything due now on this thread (save, quit, tests). Repeats while tier jobs
    /// are due (`tier`).
    pub fn flushNow(s: *Sync, h: *root.History, tier: bool) !void {
        var rounds: usize = 0;
        while (try s.collect(h, tier)) |b| {
            b.run();
            try s.finish(h, b);
            rounds += 1;
            if (rounds > 64) break;
        }
    }
};

/// D132 Save a Copy: write all of `h` (every object, node and segment, as it is in memory) into
/// the new folder `dir` with `refs`, on this thread. Nothing is shared with the folder the live
/// history is mirrored to (its Sync is not touched).
pub fn writeCopy(gpa: Allocator, dir: []const u8, h: *const root.History, refs: *const Refs) !void {
    const t = h.tree orelse return error.NoHistory;
    const st = &t.store;
    const b = try gpa.create(Batch);
    b.* = .{ .gpa = gpa, .dir = try gpa.dupe(u8, dir) };
    defer b.deinit();
    for (st.segs.items) |*g| {
        var fb: Buf = .empty;
        errdefer fb.deinit(gpa);
        try g.encode(gpa, &fb);
        try b.segs.append(gpa, .{ .id = g.id, .bytes = try fb.toOwnedSlice(gpa) });
    }
    b.hot_full = true;
    b.hot = try gpa.dupe(u8, st.hot.items);
    b.nodes_full = true;
    var nodes: Buf = .empty;
    errdefer nodes.deinit(gpa);
    for (t.nodes.items, 0..) |*n, i| try nodes.appendSlice(gpa, &n.encode(@intCast(i)));
    b.nodes = try nodes.toOwnedSlice(gpa);
    var rb: Buf = .empty;
    errdefer rb.deinit(gpa);
    try encodeRefs(gpa, refs, &rb);
    b.refs = try rb.toOwnedSlice(gpa);
    b.run();
    if (b.err) |e| return e;
}

/// D132: read only the refs of the history in `dir` (a linked project's id and links).
pub fn readRefs(gpa: Allocator, dir: []const u8) !Refs {
    const b = (try readFile(gpa, dir, refs_name)) orelse return error.FileNotFound;
    defer gpa.free(b);
    return decodeRefs(gpa, b);
}

/// D132: write `r` as the refs of the history in `dir` (only when no 3DAW has that folder
/// open: error.Locked otherwise).
pub fn writeRefs(gpa: Allocator, dir: []const u8, r: *const Refs) !void {
    const fd = try lock(dir);
    defer unlock(fd);
    var out: Buf = .empty;
    defer out.deinit(gpa);
    try encodeRefs(gpa, r, &out);
    try writeAtomic(dir, refs_name, out.items);
}

// ------------------------------------------------------------------ loading

pub const Loaded = struct {
    tree: *Tree,
    /// false once a History adopted the tree.
    tree_owned: bool = true,
    refs: Refs,
    /// The refs were missing or named incomplete nodes: head = newest complete node.
    refs_fallback: bool = false,
    /// Complete nodes newer than the refs existed: head = the newest of them.
    refs_newer: bool = false,
    /// Nodes found on disk / complete (the rest were torn or lost objects).
    nodes_found: usize = 0,
    hot_clean: bool = true,
    nodes_clean: bool = true,
    nodes_len: u64 = 0,
    corrupt_segments: usize = 0,
    load_ns: u64 = 0,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        if (l.tree_owned) {
            l.tree.deinit();
            gpa.destroy(l.tree);
        }
        l.refs.deinit(gpa);
    }
};

/// Read a history folder. The tree's document is at `refs.head` (no shadow: the caller
/// materializes the head and calls `resync`).
pub fn load(gpa: Allocator, dir: []const u8) !Loaded {
    const t0 = core.rt.clockNs(8);
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = Tree.initEmpty(gpa);
    errdefer t.deinit();
    var l: Loaded = .{ .tree = t, .refs = .{} };
    // segments
    const ids = try listSegs(gpa, dir);
    defer gpa.free(ids);
    std.mem.sort(u32, ids, {}, std.sort.asc(u32));
    var nb: [32]u8 = undefined;
    for (ids) |id| {
        const bytes = (try readFile(gpa, dir, segName(&nb, id))) orelse continue;
        defer gpa.free(bytes);
        const g = store_mod.Segment.decode(gpa, bytes) catch {
            l.corrupt_segments += 1;
            continue;
        };
        try t.store.addSegment(g);
    }
    // hot records up to the first torn one
    if (try readFile(gpa, dir, hot_name)) |hot| {
        defer gpa.free(hot);
        var off: usize = 0;
        while (store_mod.Rec.parse(hot, off)) |r| : (off = r.next) try t.store.addHotRecord(hot[off..r.next]);
        l.hot_clean = off == hot.len and t.store.hot.items.len == hot.len;
    }
    // node records (last one of an id wins), up to the first torn one
    var found: std.AutoHashMapUnmanaged(u32, Node) = .empty;
    defer found.deinit(gpa);
    var max_id: u32 = 0;
    if (try readFile(gpa, dir, nodes_name)) |nl| {
        defer gpa.free(nl);
        var off: usize = 0;
        while (off + Node.disk_size <= nl.len) : (off += Node.disk_size) {
            const r = Node.decode(nl[off..][0..Node.disk_size]) orelse break;
            try found.put(gpa, r.id, r.node);
            max_id = @max(max_id, r.id);
        }
        l.nodes_len = off;
        l.nodes_clean = off == nl.len;
    }
    l.nodes_found = found.count();
    // complete nodes: dense ids from 0 whose parent is complete and whose ops exist
    var n: u32 = 0;
    while (found.get(n)) |node| : (n += 1) {
        if (n == 0) {
            if (node.parent != nil or !t.store.has(node.fwd)) break;
        } else {
            if (node.parent >= n or !t.store.has(node.fwd) or !t.store.has(node.inv)) break;
            if (t.nodes.items[node.parent].depth + 1 != node.depth) break;
        }
        try t.nodes.append(gpa, node);
    }
    if (n == 0) return error.NoHistory;
    if (found.count() != n or (found.count() > 0 and max_id + 1 != n)) l.nodes_clean = false; // dropped records stay out of the file
    for (t.nodes.items, 0..) |nd, i| if (nd.parent != nil) {
        t.nodes.items[nd.parent].last_child = @intCast(i);
    };
    t.written = n;
    // refs
    var refs_ok = false;
    if (try readFile(gpa, dir, refs_name)) |rb| {
        defer gpa.free(rb);
        if (decodeRefs(gpa, rb)) |r| {
            l.refs = r;
            refs_ok = r.head < n;
            for ([_][]const u32{ r.undo, r.redo }) |s| for (s) |x| {
                refs_ok = refs_ok and x < n;
            };
            if (r.saved != nil and r.saved >= n) {
                l.refs.saved = nil;
            }
            for ([_][]const u32{ r.saved_undo, r.saved_redo }) |s| for (s) |x| {
                if (x >= n) l.refs.saved = nil;
            };
            l.refs.meta.validate(n);
        } else |_| {}
    }
    // complete nodes newer than anything the refs name: written after the last refs (a crash
    // between nodes.log and refs.bin): continue at the newest one
    if (refs_ok) {
        var max_ref = l.refs.head;
        for ([_][]const u32{ l.refs.undo, l.refs.redo }) |s| for (s) |x| {
            max_ref = @max(max_ref, x);
        };
        if (n - 1 > max_ref) {
            l.refs_newer = true;
            const undo = try undoTo(gpa, t, n - 1, l.refs.head, l.refs.undo);
            gpa.free(l.refs.undo);
            gpa.free(l.refs.redo);
            l.refs.undo = undo;
            l.refs.redo = &.{};
            l.refs.head = n - 1;
        }
    }
    if (!refs_ok) {
        // the newest complete node, with its ancestors as the undo stack (the saved node and
        // its stacks are kept when they are complete)
        l.refs_fallback = true;
        gpa.free(l.refs.undo);
        gpa.free(l.refs.redo);
        l.refs.redo = &.{};
        l.refs.head = n - 1;
        l.refs.undo = &.{};
        l.refs.undo = try fallbackUndo(gpa, t, n - 1);
    }
    var seg_upto: u32 = 0;
    for (t.store.segs.items) |g| if (g.tier == .warm or g.tier == .cold) {
        seg_upto = @max(seg_upto, g.last);
    };
    t.sealed_upto = @min(@max(seg_upto, if (refs_ok) l.refs.sealed_upto else 0), n);
    // the document at the head: nearest available checkpoint, then forward ops
    try seat(t, l.refs.head);
    l.load_ns = core.rt.clockNs(8) - t0;
    return l;
}

/// Undo stack for `head` from its ancestors: each ancestor whose child on the path is not a
/// silent (outside change) node.
pub fn fallbackUndo(gpa: Allocator, t: *const Tree, head: u32) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    var c = head;
    var a = t.nodes.items[head].parent;
    while (a != nil) : ({
        c = a;
        a = t.nodes.items[a].parent;
    }) {
        if (!t.nodes.items[c].silent) try out.append(gpa, a);
    }
    std.mem.reverse(u32, out.items);
    return out.toOwnedSlice(gpa);
}

/// Undo stack for `head`, a descendant of `from` (whose stack was `from_undo`): that stack, then
/// the path down to `head` (the silent-node rule of `fallbackUndo`). Not a descendant: from
/// the ancestors alone.
fn undoTo(gpa: Allocator, t: *const Tree, head: u32, from: u32, from_undo: []const u32) ![]u32 {
    var path: std.ArrayList(u32) = .empty;
    defer path.deinit(gpa);
    var c = head;
    var a = t.nodes.items[head].parent;
    while (a != nil) : ({
        c = a;
        a = t.nodes.items[a].parent;
    }) {
        if (!t.nodes.items[c].silent) try path.append(gpa, a);
        if (a == from) break;
    }
    if (a != from) return fallbackUndo(gpa, t, head);
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, from_undo);
    std.mem.reverse(u32, path.items);
    try out.appendSlice(gpa, path.items);
    return out.toOwnedSlice(gpa);
}

/// Put the tree's document at `id` from scratch.
pub fn seat(t: *Tree, id: u32) !void {
    return t.seat(id);
}
