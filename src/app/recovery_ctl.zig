//! D119 crash recovery, the App's side (recovery.zig is the file format):
//!
//!  - While the project has unsaved work (`project.revision != saved_rev`), `poll` (every UI
//!    frame) starts a snapshot on a worker thread: at most every `interval_ns`, `debounce_ns`
//!    after the first change, never two at once. The UI thread only clones the current project
//!    and the undo/redo steps not written before (undo steps never change once on the stack);
//!    JSON, fsync and media copies happen on the worker.
//!  - A clean save makes the project clean again → the snapshot is cleared; a clean quit
//!    (`deinit(clean)`) deletes this session's folder.
//!  - At launch (`init`) a crashed session's snapshot becomes `offer`; with a window the app
//!    shows the Live-style "recover unsaved work?" dialog (ui/recovery_ui.zig), answered by
//!    `answer` (.recover / .discard).
//!
//! The crash handler (log.zig) does not write a snapshot: serializing the project allocates
//! and reads state the crashing thread may be changing, which is not async-signal-safe. The
//! periodic snapshot is the backup; a crash loses at most the last `interval_ns` of edits.
//! Plugin states are as of the last save (reading them needs the plugins, on the main thread).
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const ui = @import("ui");
const mcp = @import("mcp");
const App = @import("app.zig").App;
const rec = @import("recovery.zig");

const Io = std.Io;
const Project = core.Project;

pub const interval_ns: i96 = 2 * std.time.ns_per_s;
pub const debounce_ns: i96 = 300 * std.time.ns_per_ms;

const Sig = struct { gen: u32, rev: u64, undo: usize, redo: usize, media: usize };

const Worker = struct {
    snap: rec.Snapshot,
    sig: Sig,
    /// Revisions of every step the manifest names (the written set after success).
    revs: []u64,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    gpa: std.mem.Allocator,
    io: Io,
    write_ns: i96 = 0,

    fn run(w: *Worker) void {
        const t0 = Io.Timestamp.now(w.io, .awake).nanoseconds;
        rec.write(w.gpa, w.io, &w.snap) catch |e| {
            w.err = e;
        };
        w.write_ns = Io.Timestamp.now(w.io, .awake).nanoseconds - t0;
        w.done.store(true, .release);
    }

    fn destroy(w: *Worker) void {
        w.snap.deinit(w.gpa);
        w.gpa.free(w.revs);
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
    /// Bumped whenever the history is replaced (open, new, share, leave): step files of an
    /// older generation are never reused.
    gen: u32 = 0,
    written_gen: u32 = 0,
    written: std.AutoHashMapUnmanaged(u64, void) = .empty,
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
    /// A crashed session's snapshot waiting for an answer.
    offer: ?rec.Found = null,
    offer_shown: bool = false,
    /// This project came from a recovery and has not been saved since.
    recovered: bool = false,
};

fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

/// After App.create opened the project: take this session's lock, look for a crashed one.
pub fn init(app: *App, root: ?[]const u8) void {
    const s = &app.rec;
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
        var tb: [32]u8 = undefined;
        std.log.info("recovery: unsaved work of \"{s}\" from {s} can be recovered ({s})", .{ f.manifest().name, rec.fmtTime(f.manifest().saved_ms, &tb), f.dir });
    }
}

/// App.destroy. `clean`: this session ends normally, its folder goes.
pub fn deinit(app: *App, clean: bool) void {
    const s = &app.rec;
    if (s.worker) |w| {
        w.thread.join();
        w.destroy();
        s.worker = null;
    }
    if (s.offer) |*f| f.deinit(app.gpa); // unanswered: offered again next launch
    s.offer = null;
    if (s.dir) |d| {
        if (clean) rec.remove(app.io, d);
        rec.unlock(s.lock_fd);
        app.gpa.free(d);
    }
    s.written.deinit(app.gpa);
    if (s.root) |r| app.gpa.free(r);
    s.* = .{};
}

/// The project was saved at revision `rev`, or a different project replaced it (`newHistory`).
pub fn markSaved(app: *App, rev: u64) void {
    app.rec.saved_rev = rev;
    if (app.project.revision == rev) app.rec.recovered = false;
}

/// The history was replaced (open / new / share / leave): a new generation of step files.
pub fn newHistory(app: *App) void {
    app.rec.gen +%= 1;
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
    return .{ .gen = app.rec.gen, .rev = app.project.revision, .undo = app.history.undo_stack.items.len, .redo = app.history.redo_stack.items.len, .media = app.project.media.items.len };
}

/// Every UI frame (App.frame): finish a written snapshot, start the next one when due, clear
/// after a save; show a pending offer once there is a window.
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
    const dir = s.dir orelse return;
    if (!dirty(app)) {
        if (s.has_snapshot) {
            rec.clear(app.io, dir);
            s.has_snapshot = false;
            s.written.clearRetainingCapacity();
            std.log.info("recovery: saved, backup cleared", .{});
        }
        s.last_sig = null;
        s.pending_since = null;
        return;
    }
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
    start(app, sig, now) catch |e| warnOnce(app, e);
}

fn warnOnce(app: *App, e: anyerror) void {
    if (app.rec.warned) return;
    app.rec.warned = true;
    std.log.warn("recovery: backup not written ({t})", .{e});
    app.sayWarn("Backup of unsaved work failed ({t}); retrying. Save to be safe.", .{e});
}

fn finish(app: *App, w: *Worker) void {
    const s = &app.rec;
    defer w.destroy();
    s.write_ms = @as(f64, @floatFromInt(w.write_ns)) / 1e6;
    if (w.err) |e| {
        s.failing = true;
        return warnOnce(app, e);
    }
    if (s.failing) std.log.info("recovery: backups are written again", .{});
    s.failing = false;
    s.warned = false;
    s.written.clearRetainingCapacity();
    for (w.revs) |r| s.written.put(app.gpa, r, {}) catch {};
    s.written_gen = w.sig.gen;
    s.has_snapshot = true;
    s.last_sig = w.sig;
    s.snapshots += 1;
    s.last_ms = w.snap.manifest.saved_ms;
    if (s.last_sig) |l| if (std.meta.eql(l, signature(app))) {
        s.pending_since = null;
    };
}

/// The absolute form of the project folder (the manifest must not depend on the cwd).
fn absFolder(a: std.mem.Allocator, io: Io, folder: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(folder)) return a.dupe(u8, std.mem.trimEnd(u8, folder, "/"));
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPath(io, &b);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ b[0..n], std.mem.trimEnd(u8, folder, "/") });
}

/// Build the snapshot of the app's state (UI thread). Caller owns the worker.
fn build(app: *App, sig: Sig) !*Worker {
    const s = &app.rec;
    const gpa = app.gpa;
    if (s.written_gen != s.gen) {
        s.written.clearRetainingCapacity();
        s.written_gen = s.gen;
    }
    const w = try gpa.create(Worker);
    errdefer gpa.destroy(w);
    w.* = .{ .snap = .{ .arena = .init(gpa), .dir = undefined, .manifest = .{}, .current = .{}, .fresh = &.{} }, .sig = sig, .revs = &.{}, .gpa = gpa, .io = app.io };
    errdefer w.snap.deinit(gpa);
    const a = w.snap.arena.allocator();
    w.snap.dir = try a.dupe(u8, s.dir.?);
    w.snap.current = try app.project.clone(gpa);
    const h = &app.history;
    // D124: only the last `max_steps` undo steps (and the nearest redo steps) go into a backup
    const undo = rec.keptUndo(Project, h.undo_stack.items);
    const redo = rec.keptRedo(Project, h.redo_stack.items);
    const total = undo.len + redo.len;
    w.revs = try gpa.alloc(u64, total);
    var fresh: std.ArrayList(rec.Fresh) = .empty;
    errdefer for (fresh.items) |*f| f.project.deinit(gpa);
    var names = try a.alloc([]const u8, total);
    var i: usize = 0;
    for ([_][]const Project{ undo, redo }) |list| for (list) |*p| {
        names[i] = try std.fmt.allocPrint(a, "e{d}-{d}.json", .{ s.gen, p.revision });
        w.revs[i] = p.revision;
        if (!s.written.contains(p.revision)) {
            try fresh.ensureUnusedCapacity(a, 1);
            fresh.appendAssumeCapacity(.{ .name = names[i], .project = try p.clone(gpa) });
        }
        i += 1;
    };
    w.snap.fresh = fresh.items;
    s.seq += 1;
    const media = try a.alloc(rec.MediaRef, app.project.media.items.len);
    for (app.project.media.items, media) |m, *r| r.* = .{ .id = m.id, .path = try a.dupe(u8, m.path.slice()) };
    w.snap.manifest = .{
        .pid = std.c.getpid(),
        // a saved project is known by its file name (Save As keeps the project's own name)
        .name = try a.dupe(u8, if (app.isUntitled()) app.project.name.slice() else std.fs.path.stem(app.folder)),
        .folder = try absFolder(a, app.io, app.folder),
        .untitled = app.isUntitled(),
        .saved_ms = nowMs(app.io),
        .current = try std.fmt.allocPrint(a, "c{d}.json", .{s.seq}),
        .undo = names[0..undo.len],
        .redo = names[undo.len..],
        .undo_dropped = h.undo_stack.items.len - undo.len,
        .redo_dropped = h.redo_stack.items.len - redo.len,
        .media = media,
    };
    return w;
}

fn start(app: *App, sig: Sig, now: i96) !void {
    const w = try build(app, sig);
    app.rec.build_us = @intCast(@divFloor(Io.Timestamp.now(app.io, .awake).nanoseconds - now, 1000));
    errdefer w.destroy();
    app.rec.last_start = now;
    w.thread = try std.Thread.spawn(.{}, Worker.run, .{w});
    app.rec.worker = w;
}

/// Write a snapshot now, on this thread (after a recovery, before the old backup goes).
pub fn flushNow(app: *App) !void {
    const s = &app.rec;
    if (s.dir == null) return;
    if (s.worker) |w| {
        w.thread.join();
        s.worker = null;
        finish(app, w);
    }
    const w = try build(app, signature(app));
    s.last_start = Io.Timestamp.now(app.io, .awake).nanoseconds;
    Worker.run(w);
    finish(app, w);
    if (w.err) |e| return e;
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
    o.steps = @intCast(@min(m.undo.len, std.math.maxInt(u32)));
    o.dropped = @intCast(@min(m.undo_dropped, std.math.maxInt(u32)));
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

/// Replace the app's project + history with the snapshot of `f` (marked unsaved).
fn restore(app: *App, f: *rec.Found) !void {
    const gpa = app.gpa;
    const m = f.manifest();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try rec.load(gpa, app.io, f.dir, m);
    var owned = true;
    defer if (owned) r.deinit(gpa);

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
    missing += io_mod.project_file.loadMedia(gpa, app.io, Io.Dir.cwd(), target, &r.current, store) catch 0;
    _ = try core.project.ensureMain(&r.current, gpa);
    try app.installRecovered(r.current, store, target);
    store_owned = false;
    // the undo history as it was
    try app.history.undo_stack.appendSlice(gpa, r.undo);
    gpa.free(r.undo);
    app.history.redo_stack.appendSlice(gpa, r.redo) catch {
        for (r.redo) |*p| p.deinit(gpa);
    };
    gpa.free(r.redo);
    owned = false;
    app.rec.saved_rev = null; // unsaved until saved
    app.rec.recovered = true;
    var tb: [32]u8 = undefined;
    std.log.info("recovery: recovered \"{s}\" from {s} into {s}: {d} undo step(s), {d} media missing", .{ m.name, rec.fmtTime(m.saved_ms, &tb), target, app.history.undo_stack.items.len, missing });
    if (missing > 0)
        app.sayWarn("Recovered {s} (unsaved, from {s}); {d} audio file(s) missing", .{ m.name, rec.fmtTime(m.saved_ms, &tb), missing })
    else
        app.say("Recovered {s} (unsaved, from {s}). Save to keep it.", .{ m.name, rec.fmtTime(m.saved_ms, &tb) });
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
    if (s.offer) |*f| out.offer = .{ .name = f.manifest().name, .saved_ms = f.manifest().saved_ms, .undo_steps = @intCast(f.manifest().undo.len), .undo_dropped = @intCast(@min(f.manifest().undo_dropped, std.math.maxInt(u32))) };
    return out;
}
