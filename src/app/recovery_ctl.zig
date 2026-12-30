//! D119 crash recovery, the App's side (recovery.zig is the file format), on top of the R27
//! history (core/history): the backup is the project history itself.
//!
//!  - The history is written to `name.3daw/history/` once the project has a folder of its own
//!    (saved or opened), else to this session's recovery folder (`<root>/<pid>/history/`); a
//!    first save moves it into the project. `poll` (every UI frame) starts a write on a worker
//!    when something changed, `debounce_ns` after the change, at most every `interval_ns`, never
//!    two at once: the history's new records (persist.Sync: only what is not on disk; one fsync
//!    per file), a due tier job (D129), and, while there is unsaved work, the manifest naming
//!    the history (recovery.zig). The UI thread only copies the new records.
//!  - A clean save makes the project clean → the manifest goes; a clean quit flushes the
//!    history (undo survives quit and reopen) and deletes this session's folder.
//!  - Opening a project with a history continues it at the saved node, with its undo stack.
//!  - At launch (`init`) a crashed session's manifest becomes `offer`; recovering loads its
//!    history at the newest complete step (`answer`).
//!
//! The crash handler (log.zig) writes nothing: serializing allocates and reads state the
//! crashing thread may be changing (not async-signal-safe). A crash loses at most the edits of
//! the last `interval_ns`. Plugin states are as of the last save.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const ui = @import("ui");
const mcp = @import("mcp");
const App = @import("app.zig").App;
const rec = @import("recovery.zig");
const persist = core.history.persist;

const Io = std.Io;
const Project = core.Project;

pub const interval_ns: i96 = 2 * std.time.ns_per_s;
pub const debounce_ns: i96 = 300 * std.time.ns_per_ms;

const Sig = struct { gen: u32, rev: u64, undo: usize, redo: usize, media: usize, nodes: usize, head: u32, saved: u32, dirty: bool, hgen: u64 = 0 };

const Worker = struct {
    batch: ?*persist.Batch,
    snap: ?rec.Snapshot,
    sig: Sig,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    gpa: std.mem.Allocator,
    io: Io,
    write_ns: i96 = 0,

    fn run(w: *Worker) void {
        const t0 = Io.Timestamp.now(w.io, .awake).nanoseconds;
        if (w.batch) |b| {
            b.run();
            if (b.err) |e| w.err = e;
        }
        if (w.err == null) if (w.snap) |*s| rec.write(w.gpa, w.io, s) catch |e| {
            w.err = e;
        };
        w.write_ns = Io.Timestamp.now(w.io, .awake).nanoseconds - t0;
        w.done.store(true, .release);
    }

    fn destroy(w: *Worker) void {
        if (w.snap) |*s| s.deinit(w.gpa);
        if (w.batch) |b| b.deinit();
        w.gpa.destroy(w);
    }
};

pub const State = struct {
    /// `<prefs>/recovery` (owned); null = recovery off (tests without a prefs folder).
    root: ?[]u8 = null,
    /// `<root>/<pid>` (owned), this session's folder, and its lock.
    dir: ?[]u8 = null,
    lock_fd: c_int = -1,
    /// project.revision when last saved or opened; null = never (a recovered project).
    saved_rev: ?u64 = null,
    /// Bumped whenever the history is replaced (open, new, share, leave).
    gen: u32 = 0,
    /// The history's folder writer (null = not written: no folder for it, or another 3DAW
    /// writes there).
    hist: ?persist.Sync = null,
    hist_warned: bool = false,
    /// `restore` swaps the project in itself (install must not open the folder's history).
    restoring: bool = false,
    seq: u64 = 0,
    last_sig: ?Sig = null,
    pending_since: ?i96 = null,
    last_start: i96 = 0,
    worker: ?*Worker = null,
    /// A manifest of ours is on disk.
    has_snapshot: bool = false,
    snapshots: u64 = 0,
    last_ms: i64 = 0,
    warned: bool = false,
    /// The last attempt failed (status `backup_failing`).
    failing: bool = false,
    build_us: u64 = 0,
    write_ms: f64 = 0,
    /// A crashed session's manifest waiting for an answer, and the undo steps it brings back.
    offer: ?rec.Found = null,
    offer_steps: u64 = 0,
    offer_shown: bool = false,
    /// This project came from a recovery and has not been saved since.
    recovered: bool = false,
    /// D199: keep this session's recovery folder past a clean quit so the relaunched process can
    /// restore unsaved edits and full R27 undo history silently via `--resume`.
    handoff_keep: bool = false,
};

fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

/// Wall-clock ms for history node times.
fn clockMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// After App.create opened the project: take this session's lock, look for a crashed one.
pub fn init(app: *App, root: ?[]const u8) void {
    const s = &app.rec;
    app.history.clock = clockMs;
    s.saved_rev = app.project.revision;
    const r = root orelse return;
    s.root = app.gpa.dupe(u8, r) catch return;
    var nb: [16]u8 = undefined;
    const own = std.fmt.bufPrint(&nb, "{d}", .{std.c.getpid()}) catch unreachable;
    const dir = std.fmt.allocPrint(app.gpa, "{s}/{s}", .{ r, own }) catch return;
    // a folder of ours from an earlier process with the same pid would be offered below
    // otherwise; it is ours to reuse only if its lock is free, and then it is a crashed one:
    // offer it first under another name
    if (rec.lock(dir)) |fd| {
        var mb: [std.fs.max_path_bytes]u8 = undefined;
        const has_manifest = blk: {
            const p = std.fmt.bufPrintZ(&mb, "{s}/{s}", .{ dir, rec.manifest_name }) catch break :blk false;
            break :blk std.c.access(p, 0) == 0;
        };
        if (has_manifest) {
            rec.unlock(fd);
            var ab: [std.fs.max_path_bytes]u8 = undefined;
            var bb: [std.fs.max_path_bytes]u8 = undefined;
            const old = std.fmt.bufPrintZ(&ab, "{s}", .{dir}) catch "";
            const moved = std.fmt.bufPrintZ(&bb, "{s}-{d}", .{ dir, nowMs(app.io) }) catch "";
            _ = std.c.rename(old, moved);
            s.lock_fd = rec.lock(dir) catch -1;
        } else s.lock_fd = fd;
    } else |e| {
        std.log.warn("recovery: no lock in {s} ({t}); crash recovery is off", .{ dir, e });
        app.sayWarn("Crash recovery is off: its folder is not writable ({t})", .{e});
    }
    if (s.lock_fd < 0) {
        app.gpa.free(dir);
        return;
    }
    s.dir = dir;
    s.offer = rec.findCrashed(app.gpa, app.io, r, own);
    if (s.offer) |*f| {
        s.offer_steps = rec.undoSteps(app.gpa, f.dir, f.manifest());
        var tb: [32]u8 = undefined;
        std.log.info("recovery: unsaved work of \"{s}\" from {s} can be recovered ({s}, {d} undo steps)", .{ f.manifest().name, rec.fmtTime(f.manifest().saved_ms, &tb), f.dir, s.offer_steps });
    }
}

/// App.destroy. `clean`: this session ends normally: the history is flushed (a project's undo
/// survives quit and reopen) and this session's folder goes.
pub fn deinit(app: *App, clean: bool) void {
    const s = &app.rec;
    joinWorker(app);
    if (clean and app.history.tree != null) {
        retarget(app); // a project saved since the last write: its folder gets the history
        flushHistory(app, true);
    }
    if (s.hist) |*h| h.deinit();
    s.hist = null;
    if (s.offer) |*f| f.deinit(app.gpa); // unanswered: offered again next launch
    s.offer = null;
    if (s.dir) |d| {
        if (clean and !s.handoff_keep) rec.remove(app.io, d);
        rec.unlock(s.lock_fd);
        app.gpa.free(d);
    }
    if (s.root) |r| app.gpa.free(r);
    s.* = .{};
}

fn joinWorker(app: *App) void {
    const s = &app.rec;
    if (s.worker) |w| {
        w.thread.join();
        s.worker = null;
        finish(app, w);
    }
}

/// R27 H3: Save As is about to move the project to another folder: the folder it leaves gets
/// its history as it is now (so that file reopens with every step up to the Save As, even when
/// the backup writer had not got to it yet).
pub fn beforeSaveAs(app: *App) void {
    if (app.history.tree == null) return;
    joinWorker(app);
    retarget(app);
    flushHistory(app, true);
}

/// Write the history's pending records now, on this thread, if it lives in a project folder
/// (a session folder's history is not kept past a clean quit).
/// (Never retargets: when the project is being replaced, `app.folder` is the new one already.)
/// `absorb`: fold changes made outside History in first (not while the project is being
/// replaced: `app.project` is the new one already).
fn flushHistory(app: *App, absorb: bool) void {
    const s = &app.rec;
    const h = &(s.hist orelse return);
    if (app.history.tree == null) return;
    if (s.dir) |d| if (std.mem.startsWith(u8, h.dir, d)) return;
    if (h.tree != null and h.tree != app.history.tree) return; // not this history's folder
    if (absorb) _ = app.history.attach(app.gpa, &app.project) catch {};
    h.flushNow(&app.history, false) catch |e| std.log.warn("history: not written ({t})", .{e});
}

/// The project was saved at revision `rev` (or opened): the history remembers the node.
pub fn markSaved(app: *App, rev: u64) void {
    app.rec.saved_rev = rev;
    if (app.project.revision == rev) app.rec.recovered = false;
    if (app.history.tree == null) {
        app.history.saved_root = true;
    } else app.history.markSaved(app.gpa, &app.project) catch |e| std.log.warn("history: saved node not marked ({t})", .{e});
}

/// Replace the history with an empty one (open / new / share / leave). The old one is written
/// first (it may belong to a project folder).
pub fn resetHistory(app: *App) void {
    const s = &app.rec;
    joinWorker(app);
    flushHistory(app, false);
    if (s.hist) |*h| h.deinit();
    s.hist = null;
    const name = app.history.project_name;
    app.history.deinit(app.gpa);
    app.history = .{ .clock = clockMs, .project_name = name, .gen = app.history.gen +% 1 };
    s.gen +%= 1;
}

/// After `resetHistory` for an opened project: continue the history its folder holds, at the
/// saved node (with the undo / redo stacks it had then). A history that cannot be read, or that
/// has no saved node, is moved aside (`history-<ms>.old`) and a new one starts.
pub fn openHistory(app: *App) void {
    if (app.rec.restoring or app.isUntitled()) return;
    const gpa = app.gpa;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&db, "{s}/{s}", .{ std.mem.trimEnd(u8, app.folder, "/"), rec.history_dir }) catch return;
    if (!persist.exists(dir)) return;
    var l = persist.load(gpa, dir) catch |e| return moveAside(app, dir, e);
    defer l.deinit(gpa);
    if (l.refs.saved == core.history.nil) return moveAside(app, dir, error.NoSavedNode);
    var p = app.history.adoptLoaded(gpa, &l, .saved) catch |e| return moveAside(app, dir, e);
    defer p.deinit(gpa);
    // the file may have been changed by something else since: folded in as an outside change
    // by the next step (`History.attach`)
    const same = blk: {
        const a = core.schema.canonical(gpa, &p) catch break :blk false;
        defer gpa.free(a);
        const b = core.schema.canonical(gpa, &app.project) catch break :blk false;
        defer gpa.free(b);
        break :blk std.mem.eql(u8, a, b);
    };
    std.log.info("history: continued {s} at step {d} of {d} ({d} undo steps{s}; {d} µs)", .{ dir, app.history.headNode(), app.history.nodeCount(), app.history.undo_stack.items.len, if (same) "" else "; the project file differs, folded in", l.load_ns / 1000 });
    if (app.rec.hist == null) attachSync(app, dir, &l);
    // H3: this app session is a milestone on the graph
    app.history.addMark(gpa, &app.project, .session, "") catch {};
}

fn moveAside(app: *App, dir: []const u8, e: anyerror) void {
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const old = std.fmt.bufPrintZ(&ab, "{s}", .{dir}) catch return;
    const moved = std.fmt.bufPrintZ(&bb, "{s}-{d}.old", .{ dir, nowMs(app.io) }) catch return;
    _ = std.c.rename(old, moved);
    std.log.warn("history: {s} not continued ({t}); moved to {s}, a new history starts", .{ dir, e, moved });
}

/// Write the history to `dir` from now on, appending to what `l` loaded from there.
fn attachSync(app: *App, dir: []const u8, l: *const persist.Loaded) void {
    var sy = persist.Sync.init(app.gpa, dir) catch |e| return warnHist(app, dir, e);
    if (app.history.tree) |t| sy.adoptLoaded(t, l) catch {};
    app.rec.hist = sy;
}

fn warnHist(app: *App, dir: []const u8, e: anyerror) void {
    if (app.rec.hist_warned) return;
    app.rec.hist_warned = true;
    if (e == error.Locked) {
        std.log.warn("history: {s} is written by another 3DAW; this one keeps its history in memory only", .{dir});
    } else std.log.warn("history: {s} not writable ({t}); history in memory only", .{ dir, e });
}

/// Where the history belongs now: the project's folder once it has one, else this session's.
fn historyDir(app: *const App, buf: []u8) ?[]const u8 {
    if (!app.isUntitled() and folderHasProject(app.io, app.folder)) {
        const f = absFolder(std.heap.page_allocator, app.io, app.folder) catch return null;
        defer std.heap.page_allocator.free(f);
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ f, rec.history_dir }) catch null;
    }
    const d = app.rec.dir orelse return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ d, rec.history_dir }) catch null;
}

/// Point the history writer at `historyDir` (a first save moves the history into the project:
/// written there whole; the session folder's copy goes).
fn retarget(app: *App) void {
    const s = &app.rec;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const want = historyDir(app, &b);
    if (s.hist) |*h| {
        if (want != null and std.mem.eql(u8, h.dir, want.?)) return;
        const was_session = if (s.dir) |d| std.mem.startsWith(u8, h.dir, d) else false;
        const old = app.gpa.dupe(u8, h.dir) catch null;
        defer if (old) |o| app.gpa.free(o);
        h.deinit();
        s.hist = null;
        if (was_session) if (old) |o| persist.removeDir(app.gpa, o);
    }
    const w = want orelse return;
    s.hist = persist.Sync.init(app.gpa, w) catch |e| {
        warnHist(app, w, e);
        return;
    };
}

pub fn dirty(app: *const App) bool {
    const r = app.rec.saved_rev orelse return true;
    return r != app.project.revision;
}

/// The backup on disk holds the app's current state (tests, status).
pub fn upToDate(app: *const App) bool {
    const s = &app.rec;
    if (s.worker != null or !s.has_snapshot) return false;
    const l = s.last_sig orelse return false;
    return std.meta.eql(l, signature(app));
}

fn signature(app: *const App) Sig {
    const h = &app.history;
    return .{ .gen = app.rec.gen, .rev = app.project.revision, .undo = h.undo_stack.items.len, .redo = h.redo_stack.items.len, .media = app.project.media.items.len, .nodes = h.nodeCount(), .head = h.headNode(), .saved = h.saved, .dirty = dirty(app), .hgen = h.gen };
}

/// Every UI frame (App.frame): finish a written batch, start the next one when due, drop the
/// manifest after a save; show a pending offer once there is a window.
pub fn poll(app: *App) void {
    const s = &app.rec;
    if (s.offer != null and !s.offer_shown) if (app.win) |w| {
        s.offer_shown = true;
        showOffer(app, w);
    };
    if (s.worker) |w| {
        if (!w.done.load(.acquire)) return;
        w.thread.join();
        s.worker = null;
        finish(app, w);
    }
    if (!dirty(app) and s.has_snapshot) if (s.dir) |dir| {
        rec.clear(app.io, dir);
        s.has_snapshot = false;
        std.log.info("recovery: saved, backup cleared", .{});
    };
    // nothing to keep: a clean project with no history yet
    if (app.history.tree == null and !dirty(app)) {
        s.last_sig = null;
        s.pending_since = null;
        return;
    }
    if (s.hist == null and !historyDirFree(app)) return; // nowhere to write (no session folder)
    const sig = signature(app);
    if (s.last_sig) |l| if (std.meta.eql(l, sig)) {
        s.pending_since = null;
        return;
    };
    const now = Io.Timestamp.now(app.io, .awake).nanoseconds;
    const since = s.pending_since orelse blk: {
        s.pending_since = now;
        break :blk now;
    };
    if (now - since < debounce_ns or now - s.last_start < interval_ns) return;
    start(app, now) catch |e| warnOnce(app, e);
}

/// A history folder could be written (the project has a folder, or there is a session folder).
fn historyDirFree(app: *const App) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    return historyDir(app, &b) != null;
}

fn warnOnce(app: *App, e: anyerror) void {
    if (app.rec.warned) return;
    app.rec.warned = true;
    std.log.warn("recovery: backup not written ({t})", .{e});
    app.sayWarn("Backup of unsaved work failed ({t}); retrying. Save to be safe.", .{e});
}

fn finish(app: *App, w: *Worker) void {
    const s = &app.rec;
    s.write_ms = @as(f64, @floatFromInt(w.write_ns)) / 1e6;
    const batch = w.batch;
    w.batch = null;
    defer w.destroy();
    var err = w.err;
    if (batch) |b| {
        if (s.hist) |*h| {
            h.finish(&app.history, b) catch |e| {
                err = err orelse e;
            };
        } else b.deinit();
    }
    if (err) |e| {
        s.failing = true;
        return warnOnce(app, e);
    }
    if (s.failing) std.log.info("recovery: backups are written again", .{});
    s.failing = false;
    s.warned = false;
    if (w.snap) |*sn| {
        s.has_snapshot = true;
        s.snapshots += 1;
        s.last_ms = sn.manifest.saved_ms;
    }
    s.last_sig = w.sig;
    if (std.meta.eql(w.sig, signature(app))) s.pending_since = null;
}

/// The absolute form of the project folder (the manifest must not depend on the cwd).
fn absFolder(a: std.mem.Allocator, io: Io, folder: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(folder)) return a.dupe(u8, std.mem.trimEnd(u8, folder, "/"));
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPath(io, &b);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ b[0..n], std.mem.trimEnd(u8, folder, "/") });
}

/// The manifest for the app's state now (UI thread).
fn buildSnapshot(app: *App) !rec.Snapshot {
    const s = &app.rec;
    var sn: rec.Snapshot = .{ .arena = .init(app.gpa), .dir = undefined, .manifest = .{} };
    errdefer sn.deinit(app.gpa);
    const a = sn.arena.allocator();
    sn.dir = try a.dupe(u8, s.dir.?);
    const media = try a.alloc(rec.MediaRef, app.project.media.items.len);
    for (app.project.media.items, media) |m, *r| r.* = .{ .id = m.id, .path = try a.dupe(u8, m.path.slice()) };
    s.seq += 1;
    sn.manifest = .{
        .pid = std.c.getpid(),
        // a saved project is known by its file name (Save As keeps the project's own name)
        .name = try a.dupe(u8, if (app.isUntitled()) app.project.name.slice() else std.fs.path.stem(app.folder)),
        .folder = try absFolder(a, app.io, app.folder),
        .untitled = app.isUntitled(),
        .saved_ms = nowMs(app.io),
        // inside the session folder: relative (the folder may be renamed or copied)
        .history = if (s.hist) |*h| try a.dupe(u8, if (std.mem.startsWith(u8, h.dir, s.dir.?) and h.dir.len > s.dir.?.len + 1) h.dir[s.dir.?.len + 1 ..] else h.dir) else "",
        .head = app.history.headNode(),
        .undo_steps = app.history.undo_stack.items.len,
        .redo_steps = app.history.redo_stack.items.len,
        .media = media,
    };
    return sn;
}

/// Build the next write (UI thread): the history's new records and, while there is unsaved
/// work, the manifest. Null = nothing to write.
fn build(app: *App) !?*Worker {
    const s = &app.rec;
    const gpa = app.gpa;
    retarget(app);
    // a change made outside History (media registered, a fingerprint) becomes part of it now
    if (app.history.tree != null or dirty(app)) _ = try app.history.attach(gpa, &app.project);
    const sig = signature(app);
    const batch = if (s.hist) |*h| try h.collect(&app.history, true) else null;
    errdefer if (batch) |b| b.deinit();
    const want_manifest = sig.dirty and s.dir != null and (s.hist != null or app.history.tree != null);
    var snap: ?rec.Snapshot = if (want_manifest) try buildSnapshot(app) else null;
    errdefer if (snap) |*x| x.deinit(gpa);
    if (batch == null and snap == null) {
        s.last_sig = sig;
        return null;
    }
    const w = try gpa.create(Worker);
    w.* = .{ .batch = batch, .snap = snap, .sig = sig, .gpa = gpa, .io = app.io };
    return w;
}

fn start(app: *App, now: i96) !void {
    const w = (try build(app)) orelse return;
    app.rec.build_us = @intCast(@divFloor(Io.Timestamp.now(app.io, .awake).nanoseconds - now, 1000));
    errdefer w.destroy();
    app.rec.last_start = now;
    w.thread = try std.Thread.spawn(.{}, Worker.run, .{w});
    app.rec.worker = w;
}

/// Write everything now, on this thread (after a recovery, before the old backup goes).
pub fn flushNow(app: *App) !void {
    const s = &app.rec;
    if (s.dir == null) return;
    joinWorker(app);
    var rounds: usize = 0;
    while (try build(app)) |w| {
        s.last_start = Io.Timestamp.now(app.io, .awake).nanoseconds;
        const e = blk: {
            Worker.run(w);
            break :blk w.err;
        };
        finish(app, w);
        if (e) |x| return x;
        rounds += 1;
        if (rounds > 64) break;
    }
}

/// D199: synchronously flush unsaved work + R27 undo history for an update relaunch and mark
/// this session's recovery folder to survive exit so `--resume` restores it silently.
/// Returns the recovery folder path when a snapshot is on disk, else null (project is clean).
pub fn flushForHandoff(app: *App) ?[]const u8 {
    const s = &app.rec;
    const dir = s.dir orelse return null;
    if (!dirty(app) and !app.isUntitled()) return null;
    // Force a recovery manifest even for an Untitled project with edits or starter state
    flushNow(app) catch |e| {
        std.log.warn("handoff: flush failed ({t})", .{e});
        return null;
    };
    if (!s.has_snapshot) return null;
    s.handoff_keep = true;
    return dir;
}

/// D199: silently restore a flushed handoff recovery folder (no modal offer) and delete it.
pub fn restoreHandoff(app: *App, dir: []const u8) !void {
    var found = rec.loadDir(app.gpa, app.io, dir) orelse return error.NotFound;
    defer found.deinit(app.gpa);
    // Drop any crash-recovery offer that points at the same handoff folder.
    if (app.rec.offer) |*o| if (std.mem.eql(u8, o.dir, dir)) {
        o.deinit(app.gpa);
        app.rec.offer = null;
        app.rec.offer_shown = false;
    };
    try restore(app, &found);
    rec.remove(app.io, dir);
}

// ------------------------------------------------------------------ the offer

fn showOffer(app: *App, w: *ui.Window) void {
    const f = &app.rec.offer.?;
    const m = f.manifest();
    var tb: [32]u8 = undefined;
    const o = &w.view.recovery;
    o.* = .{};
    o.setName(if (m.name.len > 0) m.name else std.fs.path.stem(m.folder));
    o.setWhen(rec.fmtTime(m.saved_ms, &tb));
    o.steps = @intCast(@min(app.rec.offer_steps, std.math.maxInt(u32)));
    o.dropped = 0; // R27: a backup keeps every step
    o.untitled = m.untitled;
    w.view.dialog = .recovery;
}

pub const Answer = ui.types.RecoveryAnswer;

/// The dialog's (or MCP's) answer to the offer.
pub fn answer(app: *App, a: Answer) !void {
    var f = app.rec.offer orelse return error.NotFound;
    app.rec.offer = null;
    defer f.deinit(app.gpa);
    if (app.win) |w| if (w.view.dialog == .recovery) {
        w.view.dialog = .none;
    };
    switch (a) {
        .discard => {
            std.log.info("recovery: discarded the backup of \"{s}\"", .{f.manifest().name});
            rec.remove(app.io, f.dir);
            app.say("Discarded the unsaved changes of {s}", .{f.manifest().name});
        },
        .recover => {
            try restore(app, &f);
            @import("test_hooks.zig").hit("recover");
            // our own snapshot now holds it all: only then the crashed one goes
            flushNow(app) catch |e| {
                std.log.warn("recovery: recovered, but the new backup failed ({t}); the old one is kept", .{e});
                return;
            };
            rec.remove(app.io, f.dir);
        },
    }
}

fn folderHasProject(io: Io, folder: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&b, "{s}/{s}", .{ folder, io_mod.project_file.json_name }) catch return false;
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// Where a recovered Untitled project goes: this session's temp folder when it is the empty
/// Untitled one, else a fresh `Recovered.3daw` next to it.
fn untitledTarget(app: *App, a: std.mem.Allocator) ![]const u8 {
    if (app.isUntitled() and !folderHasProject(app.io, app.folder) and app.project.tracks.items.len <= 2 and app.history.undo_stack.items.len == 0)
        return a.dupe(u8, app.folder);
    const tmp = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    var n: u32 = 0;
    while (true) : (n += 1) {
        const f = if (n == 0)
            try std.fmt.allocPrint(a, "{s}/3daw/session-{d}/Recovered.3daw", .{ std.mem.trimEnd(u8, tmp, "/"), std.c.getpid() })
        else
            try std.fmt.allocPrint(a, "{s}/3daw/session-{d}/Recovered-{d}.3daw", .{ std.mem.trimEnd(u8, tmp, "/"), std.c.getpid(), n });
        if (!folderHasProject(app.io, f)) return f;
    }
}

/// Replace the app's project + history with the backup of `f` (marked unsaved): its history at
/// the newest complete step.
fn restore(app: *App, f: *rec.Found) !void {
    const gpa = app.gpa;
    const m = f.manifest();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var hist: core.History = .{ .clock = clockMs };
    var hist_owned = true;
    defer if (hist_owned) hist.deinit(gpa);
    var loaded: ?persist.Loaded = null;
    defer if (loaded) |*l| l.deinit(gpa);
    var current: Project = blk: {
        var hb: [std.fs.max_path_bytes]u8 = undefined;
        if (rec.historyOf(f.dir, m, &hb) != null) {
            loaded = try rec.loadHistory(gpa, f.dir, m);
            break :blk try hist.adoptLoaded(gpa, &loaded.?, .head);
        }
        // version 1: step files; they become history steps
        var r = try rec.loadV1(gpa, app.io, f.dir, m);
        defer r.deinit(gpa);
        if (r.undo.len > 0) {
            _ = try hist.attach(gpa, &r.undo[0]);
            for (r.undo[1..]) |*p| try recordSnapshot(&hist, gpa, p);
            try recordSnapshot(&hist, gpa, &r.current);
        }
        const cur = r.current;
        r.current = .{};
        break :blk cur;
    };
    var cur_owned = true;
    defer if (cur_owned) current.deinit(gpa);

    // the saved project's own folder (its media/ holds the unsaved takes too); an Untitled one
    // (or a folder that is gone) goes to a temp session folder with the copied media
    const keep_folder = !m.untitled and dirExists(app.io, m.folder);
    const target = if (keep_folder) try a.dupe(u8, m.folder) else try untitledTarget(app, a);
    var missing: usize = 0;
    if (!keep_folder) {
        var mb: [std.fs.max_path_bytes]u8 = undefined;
        try rec.mkdirP(try std.fmt.bufPrint(&mb, "{s}/{s}", .{ target, io_mod.project_file.media_dir }));
        for (m.media) |ref| {
            var sb: [std.fs.max_path_bytes]u8 = undefined;
            var db: [std.fs.max_path_bytes]u8 = undefined;
            const dst = std.fmt.bufPrint(&db, "{s}/{s}", .{ target, ref.path }) catch continue;
            if (Io.Dir.cwd().access(app.io, dst, .{})) |_| continue else |_| {}
            const src = if (ref.copied)
                std.fmt.bufPrint(&sb, "{s}/{s}/{s}", .{ f.dir, rec.media_dir, std.fs.path.basename(ref.path) }) catch continue
            else
                std.fmt.bufPrint(&sb, "{s}/{s}", .{ m.folder, ref.path }) catch continue;
            Io.Dir.cwd().copyFile(src, Io.Dir.cwd(), dst, app.io, .{ .make_path = true }) catch {
                missing += 1;
            };
        }
    }
    // the project + media store, then swap it in like an open
    const store = try gpa.create(io_mod.MediaStore);
    store.* = io_mod.MediaStore.init(gpa, app.io);
    var store_owned = true;
    defer if (store_owned) {
        store.deinit();
        gpa.destroy(store);
    };
    missing += io_mod.project_file.loadMedia(gpa, app.io, Io.Dir.cwd(), target, &current, store) catch 0;
    _ = try core.project.ensureMain(&current, gpa);
    app.rec.restoring = true;
    defer app.rec.restoring = false;
    try app.installRecovered(current, store, target);
    cur_owned = false;
    store_owned = false;
    // the history as it was (install started an empty one)
    hist.project_name = app.history.project_name;
    hist.gen = app.history.gen +% 1;
    app.history.deinit(gpa);
    app.history = hist;
    hist_owned = false;
    // a project's own history stays where it is: appended to from here (a session folder's
    // is written again into this session's folder by the next flush)
    if (loaded) |*l| {
        var hb: [std.fs.max_path_bytes]u8 = undefined;
        var wb: [std.fs.max_path_bytes]u8 = undefined;
        if (rec.historyOf(f.dir, m, &hb)) |hd| if (historyDir(app, &wb)) |want| if (std.mem.eql(u8, hd, want)) {
            if (app.rec.hist) |*h| h.deinit();
            app.rec.hist = null;
            attachSync(app, hd, l);
        };
    }
    app.rec.saved_rev = null; // unsaved until saved
    app.rec.recovered = true;
    app.history.addMark(gpa, &app.project, .recovered, "") catch {}; // H3: a milestone
    var tb: [32]u8 = undefined;
    std.log.info("recovery: recovered \"{s}\" from {s} into {s}: {d} undo step(s), {d} media missing", .{ m.name, rec.fmtTime(m.saved_ms, &tb), target, app.history.undo_stack.items.len, missing });
    if (missing > 0)
        app.sayWarn("Recovered {s} (unsaved, from {s}); {d} audio file(s) missing", .{ m.name, rec.fmtTime(m.saved_ms, &tb), missing })
    else
        app.say("Recovered {s} (unsaved, from {s}). Save to keep it.", .{ m.name, rec.fmtTime(m.saved_ms, &tb) });
}

/// A version-1 step: the whole snapshot as one undo step.
fn recordSnapshot(h: *core.History, gpa: std.mem.Allocator, p: *const Project) !void {
    const t = h.tree.?;
    t.invalidate();
    const before = t.head;
    _ = try t.record(p, "recovered", 0, false);
    try h.undo_stack.append(gpa, before);
}

fn dirExists(io: Io, p: []const u8) bool {
    if (p.len == 0) return false;
    var d = Io.Dir.cwd().openDir(io, p, .{}) catch return false;
    d.close(io);
    return true;
}

// ------------------------------------------------------------------ status_get

pub fn mcpStatus(app: *const App) mcp.host.ProjectStatus {
    const s = &app.rec;
    var out: mcp.host.ProjectStatus = .{
        .folder = app.folder,
        .unsaved = dirty(app),
        .recovered = s.recovered,
        .backup = s.dir != null,
        .backup_written = s.has_snapshot,
        .backup_current = upToDate(app),
        .backup_ms = s.last_ms,
        .backups = s.snapshots,
        .backup_failing = s.failing,
        .backup_build_us = s.build_us,
        .backup_write_ms = s.write_ms,
        .missing_media = @import("missing_ctl.zig").counts(app).media,
        .missing_plugins = @import("missing_ctl.zig").counts(app).plugins,
    };
    if (s.offer) |*f| out.offer = .{ .name = f.manifest().name, .saved_ms = f.manifest().saved_ms, .undo_steps = @intCast(@min(s.offer_steps, std.math.maxInt(u32))), .undo_dropped = 0 };
    return out;
}
