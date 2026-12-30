//! D119 crash recovery, the file side (no App): which session has unsaved work, and where its
//! history is. Since R27 (H2) the backup *is* the project history (core/history/persist.zig):
//! every step is appended to `name.3daw/history/` as it happens (or to this session's folder
//! while the project has never been saved); D119's per-step project.json files and D124's
//! 30-step cap are gone. A crash loses at most the last debounce interval, never undo history.
//!
//! Layout (`root` = <prefs>/recovery, durable: never $TMPDIR, which macOS may wipe):
//!
//!   <root>/<pid>/lock            flock(LOCK_EX) held by the running app for its whole life (the
//!                                kernel drops it when the process dies, SIGKILL included, so a
//!                                free lock = that session did not quit cleanly; no pid reuse
//!                                trouble)
//!   <root>/<pid>/manifest.json   written while there is unsaved work: project name, folder,
//!                                time, the history folder and its head, the media list
//!   <root>/<pid>/history/        the history of a project that has no folder of its own yet
//!   <root>/<pid>/media/          copies (hard links when possible) of an Untitled project's
//!                                media: its folder lives in $TMPDIR
//!
//! The manifest is written to `manifest.json.tmp`, fsynced and renamed. A clean quit deletes
//! `<root>/<pid>`; a clean save leaves only the lock. At launch, `findCrashed` looks for folders
//! whose lock is free and offers the newest manifest; recovering loads the history and continues
//! at its newest complete step.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");

const pf = io_mod.project_file;
const Io = std.Io;
const Project = core.Project;

pub const format_name = "3daw-recovery";
/// 2 = R27: the manifest names a history folder. 1 = D119/D124 step files (still read).
pub const format_version: u32 = 2;
pub const manifest_name = "manifest.json";
pub const lock_name = "lock";
pub const media_dir = "media";
pub const history_dir = "history";
const persist = core.history.persist;

extern "c" fn flock(fd: c_int, op: c_int) c_int;
const LOCK_EX = 2;
const LOCK_NB = 4;
const LOCK_UN = 8;

pub const MediaRef = struct {
    id: u32,
    /// Relative to the project folder ("media/0003-Take 1.wav").
    path: []const u8,
    /// A copy is in `<dir>/media/<basename>` (Untitled projects).
    copied: bool = false,
};

pub const Manifest = struct {
    format: []const u8 = format_name,
    version: u32 = format_version,
    pid: i32 = 0,
    /// Project name (shown in the offer).
    name: []const u8 = "",
    /// Absolute project folder at the time of the snapshot.
    folder: []const u8 = "",
    /// The folder was a temp session folder ($TMPDIR/3daw/session-<pid>): media copied here.
    untitled: bool = false,
    /// Wall-clock time of the snapshot, ms since the epoch.
    saved_ms: i64 = 0,
    /// R27: the history folder (relative to the session folder when it is inside it, else
    /// absolute: a project's own `history/`) and its head node when the manifest was written; the
    /// undo / redo depth then (the offer reads the history itself for the exact count).
    history: []const u8 = "",
    head: u32 = 0,
    undo_steps: u64 = 0,
    redo_steps: u64 = 0,
    media: []const MediaRef = &.{},
    // ---- version 1 (D119 / D124): the current project and step files in the folder
    current: []const u8 = "",
    undo: []const []const u8 = &.{},
    redo: []const []const u8 = &.{},
    undo_dropped: u64 = 0,
    redo_dropped: u64 = 0,
};

/// Everything a worker needs to write one manifest; built on the UI thread, written anywhere,
/// freed by `deinit`.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// `<root>/<pid>` (absolute).
    dir: []const u8,
    manifest: Manifest,

    pub fn deinit(s: *Snapshot, gpa: std.mem.Allocator) void {
        _ = gpa;
        s.arena.deinit();
    }
};

// ------------------------------------------------------------------ small posix helpers

fn z(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]const u8 {
    return std.fmt.bufPrintZ(buf, fmt, args) catch error.NameTooLong;
}

fn exists(path: [:0]const u8) bool {
    return std.c.access(path, 0) == 0;
}

/// mkdir -p (absolute or cwd-relative path).
pub fn mkdirP(path: []const u8) !void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            const p = try z(&b, "{s}", .{path[0..i]});
            _ = std.c.mkdir(p, 0o755);
        }
    }
    if (!exists(try z(&b, "{s}", .{path}))) return error.CannotCreateFolder;
}

/// `<dir>/<name>`: write `<name>.tmp`, fsync, rename over `<name>`. A crash leaves the old file
/// or the new one, never half of one.
pub fn writeAtomic(dir: []const u8, name: []const u8, data: []const u8) !void {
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
        var off: usize = 0;
        while (off < data.len) {
            const n = std.c.write(fd, data[off..].ptr, data.len - off);
            if (n <= 0) return error.WriteFailed;
            off += @intCast(n);
        }
        if (std.c.fsync(fd) != 0) return error.WriteFailed;
    }
    if (std.c.rename(tmp, fin) != 0) return error.RenameFailed;
    ok = true;
}

/// Copy a file (hard link first: same volume, instant, no extra space; media never change).
fn linkOrCopy(src: []const u8, dir: []const u8, name: []const u8) !void {
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const s = try z(&sb, "{s}", .{src});
    const d = try z(&db, "{s}/{s}", .{ dir, name });
    if (exists(d)) return;
    if (!exists(s)) return error.FileNotFound;
    if (std.c.link(s, d) == 0) return;
    // another volume: copy through a temp file
    const sfd = std.c.open(s, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (sfd < 0) return error.OpenFailed;
    defer _ = std.c.close(sfd);
    var tb: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try z(&tb, "{s}/{s}.tmp", .{ dir, name });
    const dfd = std.c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    if (dfd < 0) return error.OpenFailed;
    var ok = false;
    defer if (!ok) {
        _ = std.c.unlink(tmp);
    };
    {
        defer _ = std.c.close(dfd);
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = std.c.read(sfd, &buf, buf.len);
            if (n < 0) return error.ReadFailed;
            if (n == 0) break;
            var off: usize = 0;
            const len: usize = @intCast(n);
            while (off < len) {
                const w = std.c.write(dfd, buf[off..len].ptr, len - off);
                if (w <= 0) return error.WriteFailed;
                off += @intCast(w);
            }
        }
        if (std.c.fsync(dfd) != 0) return error.WriteFailed;
    }
    if (std.c.rename(tmp, d) != 0) return error.RenameFailed;
    ok = true;
}

// ------------------------------------------------------------------ the session lock

/// Create `<dir>` and take its lock for this process (kept until `unlock` or exit). The fd is
/// close-on-exec so plugin sandbox children never hold it.
pub fn lock(dir: []const u8) !c_int {
    try mkdirP(dir);
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = try z(&b, "{s}/{s}", .{ dir, lock_name });
    const fd = std.c.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        _ = std.c.close(fd);
        return error.Locked;
    }
    return fd;
}

pub fn unlock(fd: c_int) void {
    if (fd < 0) return;
    _ = flock(fd, LOCK_UN);
    _ = std.c.close(fd);
}

// ------------------------------------------------------------------ writing

/// Write `s` (worker thread, after the history batch): media copies, then the manifest.
pub fn write(gpa: std.mem.Allocator, io: Io, s: *Snapshot) !void {
    try mkdirP(s.dir);
    if (s.manifest.untitled and s.manifest.media.len > 0) {
        var mb: [std.fs.max_path_bytes]u8 = undefined;
        const mdir = try std.fmt.bufPrint(&mb, "{s}/{s}", .{ s.dir, media_dir });
        try mkdirP(mdir);
        // the arena owns the list; mark what is there now
        const media: []MediaRef = @constCast(s.manifest.media);
        for (media) |*m| {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const src = std.fmt.bufPrint(&pb, "{s}/{s}", .{ s.manifest.folder, m.path }) catch continue;
            linkOrCopy(src, mdir, std.fs.path.basename(m.path)) catch |e| {
                std.log.warn("recovery: media not copied ({t}): {s}", .{ e, m.path });
                continue;
            };
            m.copied = true;
        }
    }
    const mj = try std.json.Stringify.valueAlloc(gpa, s.manifest, .{});
    defer gpa.free(mj);
    try writeAtomic(s.dir, manifest_name, mj);
    gcStray(io, s.dir);
}

/// Delete stray temp files and version-1 step files.
fn gcStray(io: Io, dir: []const u8) void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        const stray = std.mem.endsWith(u8, e.name, ".tmp");
        const step = std.mem.endsWith(u8, e.name, ".json") and !std.mem.eql(u8, e.name, manifest_name);
        if (!stray and !step) continue;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const p = z(&b, "{s}/{s}", .{ dir, e.name }) catch continue;
        _ = std.c.unlink(p);
    }
}

/// After a clean save: no unsaved work, so no manifest. The lock, copied media and (while the
/// project still has no folder of its own) the history stay.
pub fn clear(io: Io, dir: []const u8) void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    if (z(&b, "{s}/{s}", .{ dir, manifest_name })) |p| {
        _ = std.c.unlink(p);
    } else |_| {}
    gcStray(io, dir);
}

/// Clean quit / recovered or discarded: the whole session folder.
pub fn remove(io: Io, dir: []const u8) void {
    Io.Dir.cwd().deleteTree(io, dir) catch |e| std.log.warn("recovery: {s} not removed ({t})", .{ dir, e });
}

// ------------------------------------------------------------------ finding and loading

pub const Found = struct {
    /// `<root>/<pid>` of the crashed session (owned).
    dir: []u8,
    parsed: std.json.Parsed(Manifest),
    /// Its lock, held by us while the offer stands (a second 3DAW launched now won't offer it).
    lock_fd: c_int,

    pub fn manifest(f: *const Found) *const Manifest {
        return &f.parsed.value;
    }

    pub fn deinit(f: *Found, gpa: std.mem.Allocator) void {
        unlock(f.lock_fd);
        f.parsed.deinit();
        gpa.free(f.dir);
    }
};

pub fn readManifest(gpa: std.mem.Allocator, io: Io, dir: []const u8) !std.json.Parsed(Manifest) {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&b, "{s}/{s}", .{ dir, manifest_name });
    const text = try Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 20));
    defer gpa.free(text);
    const parsed = std.json.parseFromSlice(Manifest, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadManifest;
    errdefer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.format, format_name)) return error.BadManifest;
    if (parsed.value.version > format_version) return error.UnsupportedVersion;
    return parsed;
}

/// D199: loads a specific recovery folder's manifest directly (for seamless `--resume` handoff).
pub fn loadDir(gpa: std.mem.Allocator, io: Io, dir: []const u8) ?Found {
    const parsed = readManifest(gpa, io, dir) catch return null;
    const owned = gpa.dupe(u8, dir) catch {
        parsed.deinit();
        return null;
    };
    return .{ .dir = owned, .parsed = parsed, .lock_fd = -1 };
}

/// The newest snapshot of a session that did not quit cleanly (its lock is free), or null.
/// Folders of such sessions with nothing to recover are deleted. `own` (this process's folder
/// name) is skipped.
pub fn findCrashed(gpa: std.mem.Allocator, io: Io, root: []const u8, own: []const u8) ?Found {
    var d = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?Found = null;
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory or std.mem.eql(u8, e.name, own)) continue;
        const n = gpa.dupe(u8, e.name) catch continue;
        names.append(gpa, n) catch {
            gpa.free(n);
            continue;
        };
    }
    for (names.items) |name| {
        const dir = std.fmt.allocPrint(gpa, "{s}/{s}", .{ root, name }) catch continue;
        const fd = lock(dir) catch {
            gpa.free(dir); // locked: that 3DAW is running
            continue;
        };
        const parsed = readManifest(gpa, io, dir) catch |e| {
            // a crashed session with no unsaved work (or a broken manifest): nothing to offer
            if (e != error.UnsupportedVersion) {
                unlock(fd);
                remove(io, dir);
            } else unlock(fd);
            gpa.free(dir);
            continue;
        };
        var f: Found = .{ .dir = dir, .parsed = parsed, .lock_fd = fd };
        if (best) |*b| {
            if (b.manifest().saved_ms >= f.manifest().saved_ms) {
                f.deinit(gpa); // offered on a later launch
                continue;
            }
            b.deinit(gpa);
        }
        best = f;
    }
    return best;
}

/// The history folder the manifest of session folder `dir` names, or (version 1) null.
pub fn historyOf(dir: []const u8, m: *const Manifest, buf: []u8) ?[]const u8 {
    if (m.version < 2 or m.history.len == 0) return null;
    if (std.fs.path.isAbsolute(m.history)) return m.history;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, m.history }) catch null;
}

/// Load the history the manifest of `dir` names. The tree is at the newest complete step
/// (persist.load); the caller adopts it (`History.adoptLoaded(.head)`).
pub fn loadHistory(gpa: std.mem.Allocator, dir: []const u8, m: *const Manifest) !persist.Loaded {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const h = historyOf(dir, m, &b) orelse return error.NoHistory;
    return persist.load(gpa, h);
}

/// Undo steps a crashed session's history brings back (for the offer): the stack at its newest
/// complete step; the manifest's count if the history cannot be read.
pub fn undoSteps(gpa: std.mem.Allocator, dir: []const u8, m: *const Manifest) u64 {
    if (m.version < 2) return m.undo.len;
    var l = loadHistory(gpa, dir, m) catch return m.undo_steps;
    defer l.deinit(gpa);
    return l.refs.undo.len;
}

// ---- version 1 (D119 / D124 step files): still recovered, its steps become history steps

pub const Restored = struct {
    current: Project,
    undo: []Project,
    redo: []Project,

    pub fn deinit(r: *Restored, gpa: std.mem.Allocator) void {
        r.current.deinit(gpa);
        for (r.undo) |*p| p.deinit(gpa);
        for (r.redo) |*p| p.deinit(gpa);
        gpa.free(r.undo);
        gpa.free(r.redo);
    }
};

fn loadOne(gpa: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) !Project {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.BadManifest;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&b, "{s}/{s}", .{ dir, name });
    const text = try Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(256 << 20));
    defer gpa.free(text);
    return pf.fromJson(gpa, text);
}

fn loadList(gpa: std.mem.Allocator, io: Io, dir: []const u8, names: []const []const u8) ![]Project {
    var out: std.ArrayList(Project) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(gpa);
        out.deinit(gpa);
    }
    for (names) |n| {
        var p = try loadOne(gpa, io, dir, n);
        out.append(gpa, p) catch |e| {
            p.deinit(gpa);
            return e;
        };
    }
    return out.toOwnedSlice(gpa);
}

/// Read a version-1 snapshot of `dir`.
pub fn loadV1(gpa: std.mem.Allocator, io: Io, dir: []const u8, m: *const Manifest) !Restored {
    var cur = try loadOne(gpa, io, dir, m.current);
    errdefer cur.deinit(gpa);
    const undo = try loadList(gpa, io, dir, m.undo);
    errdefer {
        for (undo) |*p| p.deinit(gpa);
        gpa.free(undo);
    }
    const redo = try loadList(gpa, io, dir, m.redo);
    return .{ .current = cur, .undo = undo, .redo = redo };
}

// ------------------------------------------------------------------ text for the offer

pub const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
pub extern "c" fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

/// "2026-12-10 14:05" in local time.
pub fn fmtTime(ms: i64, buf: []u8) []const u8 {
    const t: c_long = @intCast(@divFloor(ms, 1000));
    var tm: Tm = undefined;
    if (localtime_r(&t, &tm) == null) return "?";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)), @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)) }) catch "?";
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn tmpPath(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    return buf[0..try tmp.dir.realPath(testing.io, buf)];
}

fn snap(gpa: std.mem.Allocator, dir: []const u8, name: []const u8, ms: i64) !Snapshot {
    var s: Snapshot = .{ .arena = .init(gpa), .dir = dir, .manifest = .{} };
    errdefer s.deinit(gpa);
    const a = s.arena.allocator();
    s.manifest = .{ .pid = 42, .name = try a.dupe(u8, name), .folder = "/nowhere/Song.3daw", .saved_ms = ms, .history = "history", .undo_steps = 3 };
    return s;
}

fn countFiles(dir: []const u8, suffix: []const u8) !usize {
    var d = try Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer d.close(testing.io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(testing.io)) |e| n += @intFromBool(std.mem.endsWith(u8, e.name, suffix));
    return n;
}

test "recovery: manifest round trip names the history; stray files swept; clear" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &pb);
    const dir = try std.fmt.allocPrint(gpa, "{s}/123", .{root});
    defer gpa.free(dir);
    try mkdirP(dir);
    // debris of an interrupted write and of a version-1 backup
    try writeAtomic(dir, "e0-3.json", "{}");
    var b: [std.fs.max_path_bytes]u8 = undefined;
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&b, "{s}/{s}.tmp", .{ dir, manifest_name }), .data = "{\"format\":\"3daw-rec" });
    var s1 = try snap(gpa, dir, "Song", 1_765_000_000_000);
    try write(gpa, testing.io, &s1);
    s1.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), try countFiles(dir, ".json"));
    try testing.expectEqual(@as(usize, 0), try countFiles(dir, ".tmp"));
    var m = try readManifest(gpa, testing.io, dir);
    defer m.deinit();
    try testing.expectEqualStrings("Song", m.value.name);
    try testing.expectEqual(@as(u32, 2), m.value.version);
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, historyOf(dir, &m.value, &hb).?, "/123/history"));
    // no history on disk: the offer falls back to the manifest's count
    try testing.expectEqual(@as(u64, 3), undoSteps(gpa, dir, &m.value));
    clear(testing.io, dir);
    try testing.expectError(error.FileNotFound, readManifest(gpa, testing.io, dir));
}

test "recovery: lock, findCrashed skips live sessions, removes empty ones, picks the newest" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &pb);

    // "live": locked by a process that is still running
    const live = try std.fmt.allocPrint(gpa, "{s}/live", .{root});
    defer gpa.free(live);
    var s_live = try snap(gpa, live, "Old", 1_765_000_000_000);
    try write(gpa, testing.io, &s_live);
    s_live.deinit(gpa);
    // flock is per open file description: a second open() in this process conflicts like
    // another process would
    const held = try lock(live);
    defer unlock(held);
    try testing.expectError(error.Locked, lock(live));

    // two crashed sessions (no lock holder) with manifests, the second newer
    const a_dir = try std.fmt.allocPrint(gpa, "{s}/a", .{root});
    defer gpa.free(a_dir);
    const b_dir = try std.fmt.allocPrint(gpa, "{s}/b", .{root});
    defer gpa.free(b_dir);
    var sa = try snap(gpa, a_dir, "Old", 1_765_000_000_000);
    try write(gpa, testing.io, &sa);
    sa.deinit(gpa);
    var sb = try snap(gpa, b_dir, "Newer", 1_765_000_060_000);
    try write(gpa, testing.io, &sb);
    sb.deinit(gpa);
    // a crashed session with nothing unsaved: just its lock file
    const empty = try std.fmt.allocPrint(gpa, "{s}/empty", .{root});
    defer gpa.free(empty);
    unlock(try lock(empty));
    // our own folder is never offered
    const own = try std.fmt.allocPrint(gpa, "{s}/own", .{root});
    defer gpa.free(own);
    var so = try snap(gpa, own, "Own", 1_765_000_120_000);
    try write(gpa, testing.io, &so);
    so.deinit(gpa);

    var f = findCrashed(gpa, testing.io, root, "own") orelse return error.TestExpectedOffer;
    try testing.expectEqualStrings("Newer", f.manifest().name);
    try testing.expect(std.mem.endsWith(u8, f.dir, "/b"));
    // held while offered
    try testing.expectError(error.Locked, lock(b_dir));
    f.deinit(gpa);
    var eb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(!exists(try z(&eb, "{s}", .{empty})));
    var f2 = findCrashed(gpa, testing.io, root, "own") orelse return error.TestExpectedOffer;
    defer f2.deinit(gpa);
    try testing.expect(std.mem.endsWith(u8, f2.dir, "/b") or std.mem.endsWith(u8, f2.dir, "/a"));
    var tb: [32]u8 = undefined;
    try testing.expect(fmtTime(f2.manifest().saved_ms, &tb).len == 16);
}

test "recovery: an Untitled project's media is copied next to the manifest" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &pb);
    const folder = try std.fmt.allocPrint(gpa, "{s}/session-1/Untitled.3daw", .{root});
    defer gpa.free(folder);
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    try mkdirP(try std.fmt.bufPrint(&mb, "{s}/media", .{folder}));
    try writeAtomic(try std.fmt.bufPrint(&mb, "{s}/media", .{folder}), "0001-Take 1.wav", "RIFF....");
    const dir = try std.fmt.allocPrint(gpa, "{s}/rec/1", .{root});
    defer gpa.free(dir);
    var s = try snap(gpa, dir, "Untitled", 1_765_000_000_000);
    const media = try s.arena.allocator().dupe(MediaRef, &.{ .{ .id = 1, .path = "media/0001-Take 1.wav" }, .{ .id = 2, .path = "media/0002-gone.wav" } });
    s.manifest.folder = folder;
    s.manifest.untitled = true;
    s.manifest.media = media;
    try write(gpa, testing.io, &s);
    s.deinit(gpa);
    var m = try readManifest(gpa, testing.io, dir);
    defer m.deinit();
    try testing.expect(m.value.media[0].copied);
    try testing.expect(!m.value.media[1].copied);
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(exists(try z(&cb, "{s}/media/0001-Take 1.wav", .{dir})));
}

test "recovery: a version-1 manifest (D119/D124 step files) still parses and loads" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &pb);
    var p: Project = .{ .tempo_bpm = 111 };
    defer p.deinit(gpa);
    const j = try pf.toJson(gpa, &p);
    defer gpa.free(j);
    try writeAtomic(dir, "c1.json", j);
    try writeAtomic(dir, "e0-1.json", j);
    try writeAtomic(dir, manifest_name, "{\"format\":\"3daw-recovery\",\"version\":1,\"current\":\"c1.json\",\"undo\":[\"e0-1.json\"],\"undo_dropped\":12}");
    var m = try readManifest(gpa, testing.io, dir);
    defer m.deinit();
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(historyOf(dir, &m.value, &hb) == null);
    try testing.expectEqual(@as(u64, 1), undoSteps(gpa, dir, &m.value));
    var r = try loadV1(gpa, testing.io, dir, &m.value);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(f64, 111), r.current.tempo_bpm);
    try testing.expectEqual(@as(usize, 1), r.undo.len);
}
