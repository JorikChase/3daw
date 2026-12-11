//! D119 crash recovery, the file side (no App): a backup of the open project and its undo
//! history while there is unsaved work, written so that a crash at any instant leaves either the
//! previous complete snapshot or the new one.
//!
//! Layout (`root` = <prefs>/recovery, durable: never $TMPDIR, which macOS may wipe):
//!
//!   <root>/<pid>/lock            flock(LOCK_EX) held by the running app for its whole life (the
//!                                kernel drops it when the process dies, SIGKILL included, so a
//!                                free lock = that session did not quit cleanly; no pid reuse
//!                                trouble)
//!   <root>/<pid>/manifest.json   the commit point: project name, folder, time, which files hold
//!                                the current project and each undo / redo step, the media list
//!   <root>/<pid>/e<gen>-<rev>.json   one undo/redo step (a project.json), written once
//!   <root>/<pid>/c<seq>.json     the current project of snapshot <seq>
//!   <root>/<pid>/media/          copies (hard links when possible) of an Untitled project's
//!                                media: its folder lives in $TMPDIR
//!
//! D124: a backup keeps the last `max_steps` (30) undo steps and the `max_steps` redo steps
//! nearest the current state; older steps are not written (and their files go with the next gc),
//! so a huge project with a long history keeps a small backup. The manifest counts what it left
//! out (`undo_dropped`, `redo_dropped`) and the recovery dialog says so.
//!
//! Every file is written to `<name>.tmp`, fsynced and renamed; the manifest is renamed last,
//! then files no manifest names are deleted. Undo steps never change once on the stack, so a
//! snapshot writes only the steps it has not written before plus the current project.
//!
//! A clean quit deletes `<root>/<pid>`; a clean save leaves only the lock. At launch,
//! `findCrashed` looks for folders whose lock is free and offers the newest manifest.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");

const pf = io_mod.project_file;
const Io = std.Io;
const Project = core.Project;

pub const format_name = "3daw-recovery";
pub const format_version: u32 = 1;
pub const manifest_name = "manifest.json";
pub const lock_name = "lock";
pub const media_dir = "media";

/// D124: undo steps a backup keeps (the newest); redo steps likewise (the nearest).
pub const max_steps = 30;

/// The undo steps a backup keeps: the newest `max_steps` of `undo` (oldest first).
pub fn keptUndo(comptime T: type, undo: []const T) []const T {
    return undo[undo.len - @min(undo.len, max_steps) ..];
}

/// The redo steps a backup keeps: the `max_steps` nearest the current state (the stack's top,
/// the next redo, is last).
pub fn keptRedo(comptime T: type, redo: []const T) []const T {
    return redo[redo.len - @min(redo.len, max_steps) ..];
}

/// Crash tests (app/test_hooks.zig): called at "snapshot" between the step files and the
/// manifest.
pub var hook: ?*const fn ([]const u8) void = null;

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
    /// File holding the current project.
    current: []const u8 = "",
    /// Undo steps, oldest first; redo steps as on the stack (the next redo last).
    undo: []const []const u8 = &.{},
    redo: []const []const u8 = &.{},
    /// D124: older undo steps (and farther redo steps) the backup did not keep.
    undo_dropped: u64 = 0,
    redo_dropped: u64 = 0,
    media: []const MediaRef = &.{},
};

/// One undo/redo step not yet on disk (owned project).
pub const Fresh = struct { name: []const u8, project: Project };

/// Everything a worker needs to write one snapshot; built on the UI thread (clones), written
/// anywhere, freed by `deinit`.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// `<root>/<pid>` (absolute).
    dir: []const u8,
    manifest: Manifest,
    current: Project,
    fresh: []Fresh,

    pub fn deinit(s: *Snapshot, gpa: std.mem.Allocator) void {
        s.current.deinit(gpa);
        for (s.fresh) |*f| f.project.deinit(gpa);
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

/// Write `s` (worker thread). Order: new undo steps, current project, media copies, manifest
/// (the commit), then delete files the manifest no longer names.
pub fn write(gpa: std.mem.Allocator, io: Io, s: *Snapshot) !void {
    try mkdirP(s.dir);
    for (s.fresh) |*f| {
        const text = try pf.toJson(gpa, &f.project);
        defer gpa.free(text);
        try writeAtomic(s.dir, f.name, text);
    }
    {
        const text = try pf.toJson(gpa, &s.current);
        defer gpa.free(text);
        try writeAtomic(s.dir, s.manifest.current, text);
    }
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
    if (hook) |h| h("snapshot");
    const mj = try std.json.Stringify.valueAlloc(gpa, s.manifest, .{});
    defer gpa.free(mj);
    try writeAtomic(s.dir, manifest_name, mj);
    gc(io, s.dir, &s.manifest);
}

fn named(m: *const Manifest, name: []const u8) bool {
    if (std.mem.eql(u8, name, m.current)) return true;
    for (m.undo) |n| if (std.mem.eql(u8, n, name)) return true;
    for (m.redo) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Delete step / current files `m` does not name, and stray temp files. (`m` null: all of them.)
fn gcNamed(io: Io, dir: []const u8, m: ?*const Manifest) void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        const stray = std.mem.endsWith(u8, e.name, ".tmp");
        const step = std.mem.endsWith(u8, e.name, ".json") and !std.mem.eql(u8, e.name, manifest_name);
        if (!stray and !step) continue;
        if (!stray) if (m) |mm| if (named(mm, e.name)) continue;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const p = z(&b, "{s}/{s}", .{ dir, e.name }) catch continue;
        _ = std.c.unlink(p);
    }
}

fn gc(io: Io, dir: []const u8, m: *const Manifest) void {
    gcNamed(io, dir, m);
}

/// After a clean save: no unsaved work, so no snapshot (the manifest goes first, then the rest).
/// The lock and copied media stay.
pub fn clear(io: Io, dir: []const u8) void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    if (z(&b, "{s}/{s}", .{ dir, manifest_name })) |p| {
        _ = std.c.unlink(p);
    } else |_| {}
    gcNamed(io, dir, null);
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

/// Read the snapshot `m` of `dir`. Revisions are renumbered 1, 2, … (undo steps, then redo
/// steps, then the current project) so they stay unique after the restore.
pub fn load(gpa: std.mem.Allocator, io: Io, dir: []const u8, m: *const Manifest) !Restored {
    var cur = try loadOne(gpa, io, dir, m.current);
    errdefer cur.deinit(gpa);
    const undo = try loadList(gpa, io, dir, m.undo);
    errdefer {
        for (undo) |*p| p.deinit(gpa);
        gpa.free(undo);
    }
    const redo = try loadList(gpa, io, dir, m.redo);
    var rev: u64 = 1;
    for (undo) |*p| {
        p.revision = rev;
        rev += 1;
    }
    for (redo) |*p| {
        p.revision = rev;
        rev += 1;
    }
    cur.revision = rev;
    return .{ .current = cur, .undo = undo, .redo = redo };
}

// ------------------------------------------------------------------ text for the offer

const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

/// "2026-12-10 14:05" in local time.
pub fn fmtTime(ms: i64, buf: []u8) []const u8 {
    const t: c_long = @intCast(@divFloor(ms, 1000));
    var tm: Tm = undefined;
    if (localtime_r(&t, &tm) == null) return "?";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)), @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)) }) catch "?";
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn testProject(gpa: std.mem.Allocator, name: []const u8, tempo: f64, tracks: usize) !Project {
    var p: Project = .{ .name = core.Name.from(name), .tempo_bpm = tempo };
    errdefer p.deinit(gpa);
    for (0..tracks) |_| _ = try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("T") } });
    return p;
}

fn tmpPath(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    return buf[0..try tmp.dir.realPath(testing.io, buf)];
}

/// A snapshot as the app builds one: undo steps `undo`, current `cur`, all fresh.
fn snap(gpa: std.mem.Allocator, dir: []const u8, cur: *const Project, undo: []const Project, seq: u64, fresh_from: usize) !Snapshot {
    var s: Snapshot = .{ .arena = .init(gpa), .dir = dir, .manifest = .{}, .current = try cur.clone(gpa), .fresh = &.{} };
    errdefer s.deinit(gpa);
    const a = s.arena.allocator();
    var names = try a.alloc([]const u8, undo.len);
    var fresh: std.ArrayList(Fresh) = .empty;
    for (undo, 0..) |*u, i| {
        names[i] = try std.fmt.allocPrint(a, "e0-{d}.json", .{u.revision});
        if (i >= fresh_from) try fresh.append(a, .{ .name = names[i], .project = try u.clone(gpa) });
    }
    s.fresh = fresh.items;
    s.manifest = .{ .pid = 42, .name = cur.name.slice(), .folder = "/nowhere/Song.3daw", .saved_ms = 1_765_000_000_000, .current = try std.fmt.allocPrint(a, "c{d}.json", .{seq}), .undo = names };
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

test "recovery: snapshot round trip with undo history, incremental steps, gc" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &pb);
    const dir = try std.fmt.allocPrint(gpa, "{s}/123", .{root});
    defer gpa.free(dir);

    // a history of three steps: 0, 1, 2 tracks; the current project has 3
    var steps: [3]Project = undefined;
    for (&steps, 0..) |*p, i| {
        p.* = try testProject(gpa, "Song", 120, i);
        p.revision = 10 + i;
    }
    defer for (&steps) |*p| p.deinit(gpa);
    var cur = try testProject(gpa, "Song", 133, 3);
    defer cur.deinit(gpa);

    var s1 = try snap(gpa, dir, &cur, steps[0..2], 1, 0);
    try write(gpa, testing.io, &s1);
    s1.deinit(gpa);
    // the next snapshot names one more step and writes only it
    var s2 = try snap(gpa, dir, &cur, steps[0..3], 2, 2);
    try testing.expectEqual(@as(usize, 1), s2.fresh.len);
    try write(gpa, testing.io, &s2);
    s2.deinit(gpa);
    // c1.json is gone (gc), no temp files remain
    try testing.expectEqual(@as(usize, 5), try countFiles(dir, ".json")); // manifest, c2, 3 steps
    try testing.expectEqual(@as(usize, 0), try countFiles(dir, ".tmp"));

    var m = try readManifest(gpa, testing.io, dir);
    defer m.deinit();
    try testing.expectEqualStrings("Song", m.value.name);
    try testing.expectEqualStrings("c2.json", m.value.current);
    var r = try load(gpa, testing.io, dir, &m.value);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), r.undo.len);
    try testing.expectEqual(@as(usize, 0), r.redo.len);
    for (r.undo, 0..) |*p, i| try testing.expectEqual(i, p.tracks.items.len);
    try testing.expectEqual(@as(usize, 3), r.current.tracks.items.len);
    try testing.expectEqual(@as(f64, 133), r.current.tempo_bpm);
    // revisions renumbered, current last
    try testing.expect(r.current.revision > r.undo[2].revision and r.undo[2].revision > r.undo[0].revision);

    clear(testing.io, dir);
    try testing.expectError(error.FileNotFound, readManifest(gpa, testing.io, dir));
    try testing.expectEqual(@as(usize, 0), try countFiles(dir, ".json"));
}

test "recovery: atomic writes keep the previous snapshot when one is interrupted" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &pb);
    const dir = try std.fmt.allocPrint(gpa, "{s}/7", .{root});
    defer gpa.free(dir);
    var cur = try testProject(gpa, "Atomic", 100, 1);
    defer cur.deinit(gpa);
    var s1 = try snap(gpa, dir, &cur, &.{}, 1, 0);
    try write(gpa, testing.io, &s1);
    s1.deinit(gpa);

    // a crash mid-way through the next snapshot: its files exist only as .tmp, or a new step
    // was renamed but the manifest was not → the old manifest still loads, the old current too
    try writeAtomic(dir, "c2.json", "{\"half"); // complete rename of an unreferenced file
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const half = try std.fmt.bufPrint(&b, "{s}/{s}.tmp", .{ dir, manifest_name });
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = half, .data = "{\"format\":\"3daw-rec" });
    var m = try readManifest(gpa, testing.io, dir);
    defer m.deinit();
    try testing.expectEqualStrings("c1.json", m.value.current);
    var r = try load(gpa, testing.io, dir, &m.value);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(f64, 100), r.current.tempo_bpm);

    // writeAtomic replaces whole files and leaves no temp file
    try writeAtomic(dir, "x.json", "one");
    try writeAtomic(dir, "x.json", "two");
    var xb: [std.fs.max_path_bytes]u8 = undefined;
    const x = try Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&xb, "{s}/x.json", .{dir}), gpa, .limited(64));
    defer gpa.free(x);
    try testing.expectEqualStrings("two", x);

    // the next good snapshot sweeps the debris
    var s3 = try snap(gpa, dir, &cur, &.{}, 3, 0);
    try write(gpa, testing.io, &s3);
    s3.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), try countFiles(dir, ".tmp"));
    try testing.expectEqual(@as(usize, 2), try countFiles(dir, ".json")); // manifest + c3
}

test "recovery: lock, findCrashed skips live sessions, removes empty ones, picks the newest" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &pb);
    var cur = try testProject(gpa, "Old", 90, 1);
    defer cur.deinit(gpa);

    // "live": locked by a process that is still running (a forked child holding the lock)
    const live = try std.fmt.allocPrint(gpa, "{s}/live", .{root});
    defer gpa.free(live);
    var s_live = try snap(gpa, live, &cur, &.{}, 1, 0);
    try write(gpa, testing.io, &s_live);
    s_live.deinit(gpa);
    // flock is per open file description: a second open() in this process conflicts like
    // another process would
    const held = try lock(live);
    defer unlock(held);
    try testing.expectError(error.Locked, lock(live));

    // two crashed sessions (no lock holder) with snapshots, the second newer
    const a_dir = try std.fmt.allocPrint(gpa, "{s}/a", .{root});
    defer gpa.free(a_dir);
    const b_dir = try std.fmt.allocPrint(gpa, "{s}/b", .{root});
    defer gpa.free(b_dir);
    var sa = try snap(gpa, a_dir, &cur, &.{}, 1, 0);
    try write(gpa, testing.io, &sa);
    sa.deinit(gpa);
    cur.name = core.Name.from("Newer");
    var sb = try snap(gpa, b_dir, &cur, &.{}, 1, 0);
    sb.manifest.saved_ms += 60_000;
    try write(gpa, testing.io, &sb);
    sb.deinit(gpa);
    // a crashed session with nothing unsaved: just its lock file
    const empty = try std.fmt.allocPrint(gpa, "{s}/empty", .{root});
    defer gpa.free(empty);
    unlock(try lock(empty));
    // our own folder is never offered
    const own = try std.fmt.allocPrint(gpa, "{s}/own", .{root});
    defer gpa.free(own);
    var so = try snap(gpa, own, &cur, &.{}, 1, 0);
    so.manifest.saved_ms += 120_000;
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
    // "a" stays for a later launch
    var f2 = findCrashed(gpa, testing.io, root, "own") orelse return error.TestExpectedOffer;
    defer f2.deinit(gpa);
    try testing.expect(std.mem.endsWith(u8, f2.dir, "/b") or std.mem.endsWith(u8, f2.dir, "/a"));
    var tb: [32]u8 = undefined;
    try testing.expect(fmtTime(f2.manifest().saved_ms, &tb).len == 16);
}

test "recovery: an Untitled project's media is copied next to the snapshot" {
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
    var cur = try testProject(gpa, "Untitled", 120, 1);
    defer cur.deinit(gpa);
    var s = try snap(gpa, dir, &cur, &.{}, 1, 0);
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

test "D124: a backup keeps the newest 30 undo steps and the 30 redo steps nearest the current state" {
    var xs: [200]u32 = undefined;
    for (&xs, 0..) |*x, i| x.* = @intCast(i);
    const u = keptUndo(u32, &xs);
    try testing.expectEqual(@as(usize, max_steps), u.len);
    try testing.expectEqual(@as(u32, 170), u[0]); // oldest kept
    try testing.expectEqual(@as(u32, 199), u[u.len - 1]); // the next undo
    const r = keptRedo(u32, &xs);
    try testing.expectEqual(@as(u32, 199), r[r.len - 1]); // the next redo (top of the stack)
    try testing.expectEqual(@as(usize, 7), keptUndo(u32, xs[0..7]).len); // short histories whole
    // an old manifest (no counts) still parses
    const m = try std.json.parseFromSlice(Manifest, testing.allocator, "{\"format\":\"3daw-recovery\",\"version\":1,\"current\":\"c1.json\"}", .{ .ignore_unknown_fields = true });
    defer m.deinit();
    try testing.expectEqual(@as(u64, 0), m.value.undo_dropped);
}
