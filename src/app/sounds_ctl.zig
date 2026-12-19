//! Sounds for ⌘K (D32–D34): streamed library search, previews and downloads, all off the UI
//! thread. The UI thread calls `request` (debounced search), `poll` (start due searches, collect
//! finished tasks), `items` (current rows) and `startPreview` / `startDownload`; finished tasks
//! come back from `poll` for the App to apply (play a preview, import a download).
//!
//! Sources: `sounds.Library` from the environment (Openverse; Freesound when FREESOUND_TOKEN is
//! set), created on first use, or a fixed source list (tests use a `sounds.Local` folder).
const std = @import("std");
const sounds = @import("sounds");
const io_mod = @import("io");
const ui = @import("ui");
const audiofile = @import("audiofile.zig");

const Io = std.Io;
const Result = sounds.Result;

pub const debounce_ns: i96 = 250 * std.time.ns_per_ms;
pub const max_rows = 40;

/// Deep copy of a result (strings into `a`).
fn dupeResult(a: std.mem.Allocator, r: *const Result) !Result {
    var o = r.*;
    inline for (.{ "id", "title", "author", "author_url", "landing_url", "preview_url", "original_url", "upstream", "attribution" }) |f|
        @field(o, f) = try a.dupe(u8, @field(r, f));
    o.terms.id = try a.dupe(u8, r.terms.id);
    o.terms.url = try a.dupe(u8, r.terms.url);
    return o;
}

pub fn licenceClass(t: sounds.licence.Terms) ui.types.Licence {
    if (!t.known) return .other;
    if (t.noncommercial) return .cc_by_nc;
    if (t.sharealike) return .cc_by_sa;
    if (t.attribution) return .cc_by;
    return .cc0;
}

const SearchJob = struct {
    ctl: *SoundCtl,
    gen: u32,
    search: sounds.Search,
    query: []u8,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    /// Rows in arrival order (guarded by ctl.mutex); `gone` marks superseded ones.
    rows: std.ArrayList(Result) = .empty,
    gone: std.ArrayList(bool) = .empty,
    failed: u32 = 0,

    fn run(j: *SearchJob) void {
        j.search.run(j.query, .{ .page_size = 20 }, .{ .ctx = j, .func = onEvent }) catch {};
        j.done.store(true, .release);
        _ = j.ctl.rev.fetchAdd(1, .release);
    }

    fn onEvent(ctx: ?*anyopaque, ev: sounds.Event) void {
        const j: *SearchJob = @ptrCast(@alignCast(ctx.?));
        const c = j.ctl;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        switch (ev) {
            .batch => |b| for (b.items) |r| {
                j.rows.append(c.gpa, r) catch return;
                j.gone.append(c.gpa, false) catch {
                    _ = j.rows.pop();
                    return;
                };
            },
            .superseded => |old| for (old) |o| for (j.rows.items, j.gone.items) |r, *g| {
                if (std.mem.eql(u8, r.id, o.id) and r.kind == o.kind) g.* = true;
            },
            .failed => j.failed += 1,
            .done => {},
        }
        _ = c.rev.fetchAdd(1, .release);
    }

    fn destroy(j: *SearchJob) void {
        const gpa = j.ctl.gpa;
        j.rows.deinit(gpa);
        j.gone.deinit(gpa);
        j.search.deinit();
        gpa.free(j.query);
        gpa.destroy(j);
    }
};

pub const Task = struct {
    pub const Kind = enum { preview, download };
    kind: Kind,
    ctl: *SoundCtl,
    arena: std.heap.ArenaAllocator,
    result: Result,
    gen: u32 = 0,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    // preview output
    audio: ?audiofile.Decoded = null,
    rate: f64 = 48_000,
    // download input/output (absolute paths in `arena`)
    dest_dir: []const u8 = "",
    wav_path: []const u8 = "",
    sidecar_path: []const u8 = "",
    /// Drop target, carried through for the App.
    track: ?u64 = null,
    at: i64 = 0,
    /// D188: a Session slot (scene id; 0 = the arrangement at `at`).
    scene: u64 = 0,

    fn run(t: *Task) void {
        t.work() catch |e| {
            t.err = e;
        };
        t.done.store(true, .release);
    }

    fn work(t: *Task) !void {
        const c = t.ctl;
        const src = c.sourceFor(t.result.kind) orelse return error.NoSource;
        const a = t.arena.allocator();
        switch (t.kind) {
            .preview => {
                var pa = try src.preview(c.gpa, &t.result);
                defer pa.deinit(c.gpa);
                if (pa.format == .ogg) {
                    // AudioToolbox cannot read Ogg: sounds decoded it (stb_vorbis); AudioToolbox
                    // only converts the rate, from a temp float WAV
                    const au = pa.audio orelse return error.UnsupportedFormat; // e.g. Opus in Ogg
                    const tmp = try std.fmt.allocPrint(a, "{s}/3daw-preview-{d}.wav", .{ c.tmpBase(), t.gen });
                    const cs = try a.alloc([]const f32, au.channels.len);
                    for (cs, au.channels) |*o, ch| o.* = ch;
                    try io_mod.wav.writeFile(c.gpa, c.io, Io.Dir.cwd(), tmp, cs, au.sample_rate, .f32);
                    defer Io.Dir.cwd().deleteFile(c.io, tmp) catch {};
                    t.audio = try audiofile.decode(c.gpa, tmp, t.rate);
                    return;
                }
                const path = if (pa.cache_path) |p| p else blk: {
                    // not cached on disk: decode from a temp copy
                    const tmp = try std.fmt.allocPrint(a, "{s}/3daw-preview-{d}.{s}", .{ c.tmpBase(), t.gen, pa.format.ext() });
                    try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = tmp, .data = pa.bytes });
                    break :blk tmp;
                };
                defer if (pa.cache_path == null) Io.Dir.cwd().deleteFile(c.io, path) catch {};
                t.audio = try audiofile.decode(c.gpa, path, t.rate);
            },
            .download => {
                const cwd = Io.Dir.cwd();
                try cwd.createDirPath(c.io, t.dest_dir);
                var dir = try cwd.openDir(c.io, t.dest_dir, .{});
                defer dir.close(c.io);
                var lf = try src.download(c.gpa, &t.result, dir);
                defer lf.deinit(c.gpa);
                const file = try std.fs.path.join(a, &.{ t.dest_dir, lf.name });
                t.sidecar_path = try std.fs.path.join(a, &.{ t.dest_dir, lf.licence_name });
                if (lf.format == .wav) {
                    t.wav_path = file;
                } else if (lf.format == .ogg) {
                    // Ogg Vorbis: decoded here (AudioToolbox cannot), stored as WAV at its rate
                    const bytes = try dir.readFileAlloc(c.io, lf.name, c.gpa, .limited(512 << 20));
                    defer c.gpa.free(bytes);
                    var au = try sounds.vorbis.decode(c.gpa, bytes);
                    defer au.deinit(c.gpa);
                    const wname = try std.fmt.allocPrint(a, "{s}.wav", .{std.fs.path.stem(lf.name)});
                    const cs = try a.alloc([]const f32, au.channels.len);
                    for (cs, au.channels) |*o, ch| o.* = ch;
                    try io_mod.wav.writeFile(c.gpa, c.io, dir, wname, cs, au.sample_rate, .f32);
                    t.wav_path = try std.fs.path.join(a, &.{ t.dest_dir, wname });
                } else {
                    // MP3/FLAC/AIFF/OGG…: decode with AudioToolbox at the file's rate, store as WAV
                    var d = try audiofile.decode(c.gpa, file, null);
                    defer d.deinit(c.gpa);
                    const stem = std.fs.path.stem(lf.name);
                    const wname = try std.fmt.allocPrint(a, "{s}.wav", .{stem});
                    const cs = try a.alloc([]const f32, d.channels.len);
                    for (cs, d.channels) |*o, ch| o.* = ch;
                    try io_mod.wav.writeFile(c.gpa, c.io, dir, wname, cs, @intFromFloat(d.sample_rate), .f32);
                    t.wav_path = try std.fs.path.join(a, &.{ t.dest_dir, wname });
                }
            },
        }
    }

    pub fn destroy(t: *Task) void {
        const gpa = t.ctl.gpa;
        if (t.audio) |*d| d.deinit(gpa);
        t.arena.deinit();
        gpa.destroy(t);
    }
};

pub const SoundCtl = struct {
    gpa: std.mem.Allocator,
    io: Io,
    lib: ?*sounds.Library = null,
    lib_failed: bool = false,
    fixed: ?[]const sounds.Source = null,
    mutex: Io.Mutex = .init,
    /// Bumped on every streamed event (the palette re-queries when it changes).
    rev: std.atomic.Value(u64) = .init(0),
    cur: ?*SearchJob = null,
    old: std.ArrayList(*SearchJob) = .empty,
    gen: u32 = 0,
    pending: ?[]u8 = null,
    pending_at: i96 = 0,
    last_query: []u8 = &.{},
    tasks: std.ArrayList(*Task) = .empty,
    preview_gen: u32 = 0,
    tmp_buf: [512]u8 = undefined,
    tmp_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io, fixed: ?[]const sounds.Source) SoundCtl {
        return .{ .gpa = gpa, .io = io, .fixed = fixed };
    }

    pub fn deinit(c: *SoundCtl) void {
        if (c.cur) |j| c.old.append(c.gpa, j) catch {};
        c.cur = null;
        for (c.old.items) |j| {
            j.thread.join();
            j.destroy();
        }
        c.old.deinit(c.gpa);
        for (c.tasks.items) |t| {
            t.thread.join();
            t.destroy();
        }
        c.tasks.deinit(c.gpa);
        if (c.pending) |p| c.gpa.free(p);
        c.gpa.free(c.last_query);
        if (c.lib) |l| l.destroy();
    }

    fn tmpBase(c: *SoundCtl) []const u8 {
        if (c.tmp_len == 0) {
            const t = if (std.c.getenv("TMPDIR")) |v| std.mem.span(v) else "/tmp";
            const s = std.mem.trimEnd(u8, t, "/");
            const n = @min(s.len, c.tmp_buf.len);
            @memcpy(c.tmp_buf[0..n], s[0..n]);
            c.tmp_len = n;
        }
        return c.tmp_buf[0..c.tmp_len];
    }

    fn sources(c: *SoundCtl) []const sounds.Source {
        if (c.fixed) |f| return f;
        if (c.lib == null and !c.lib_failed) {
            c.lib = sounds.Library.create(c.gpa, c.io, sounds.Config.fromEnv()) catch blk: {
                c.lib_failed = true;
                break :blk null;
            };
        }
        return if (c.lib) |l| l.sources() else &.{};
    }

    fn sourceFor(c: *SoundCtl, k: sounds.Kind) ?sounds.Source {
        for (c.sources()) |s| if (s.kind() == k) return s;
        return null;
    }

    /// UI thread: the ⌘K text changed. Searches start `debounce_ns` after the last change.
    pub fn request(c: *SoundCtl, text: []const u8) void {
        const q = std.mem.trim(u8, text, " \t");
        if (std.mem.eql(u8, q, c.last_query)) {
            if (c.pending) |p| c.gpa.free(p);
            c.pending = null;
            return;
        }
        if (c.pending) |p| {
            if (std.mem.eql(u8, p, q)) return;
            c.gpa.free(p);
        }
        c.pending = c.gpa.dupe(u8, q) catch null;
        c.pending_at = Io.Timestamp.now(c.io, .awake).nanoseconds;
    }

    /// UI thread, every frame: start a due search, free finished old searches, and hand back
    /// finished tasks (caller applies them, then calls `Task.destroy`).
    pub fn poll(c: *SoundCtl, finished: *std.ArrayList(*Task)) void {
        if (c.pending) |p| if (Io.Timestamp.now(c.io, .awake).nanoseconds - c.pending_at >= debounce_ns) {
            c.pending = null;
            c.startSearch(p) catch |e| std.log.warn("sound search not started: {t}", .{e});
        };
        var i: usize = 0;
        while (i < c.old.items.len) {
            const j = c.old.items[i];
            if (!j.done.load(.acquire)) {
                i += 1;
                continue;
            }
            j.thread.join();
            j.destroy();
            _ = c.old.swapRemove(i);
        }
        i = 0;
        while (i < c.tasks.items.len) {
            const t = c.tasks.items[i];
            if (!t.done.load(.acquire)) {
                i += 1;
                continue;
            }
            t.thread.join();
            _ = c.tasks.swapRemove(i);
            finished.append(c.gpa, t) catch t.destroy();
        }
    }

    /// Takes ownership of `q`.
    fn startSearch(c: *SoundCtl, q: []u8) !void {
        c.gpa.free(c.last_query);
        c.last_query = q;
        if (c.cur) |j| {
            try c.old.ensureUnusedCapacity(c.gpa, 1);
            c.cur = null;
            c.old.appendAssumeCapacity(j);
        }
        _ = c.rev.fetchAdd(1, .release);
        if (q.len < 2) return; // one letter is not a sound search
        const srcs = c.sources();
        if (srcs.len == 0) return;
        const j = try c.gpa.create(SearchJob);
        errdefer c.gpa.destroy(j);
        c.gen +%= 1;
        j.* = .{ .ctl = c, .gen = c.gen, .search = try sounds.Search.init(c.gpa, c.io, srcs), .query = try c.gpa.dupe(u8, q) };
        errdefer {
            c.gpa.free(j.query);
            j.search.deinit();
        }
        j.thread = try std.Thread.spawn(.{}, SearchJob.run, .{j});
        c.cur = j;
    }

    /// True while the current search still runs (or one is pending).
    pub fn busy(c: *SoundCtl) bool {
        if (c.pending != null) return true;
        const j = c.cur orelse return false;
        return !j.done.load(.acquire);
    }

    pub const Row = struct { key: u64, title: []const u8, author: []const u8, licence: ui.types.Licence, duration_s: f32 };

    /// UI thread: current rows (strings valid until the next `poll`). Keys encode the search
    /// generation so a row from a replaced search is never mistaken for a new one.
    pub fn rows(c: *SoundCtl, out: *std.ArrayList(Row), a: std.mem.Allocator) !void {
        const j = c.cur orelse return;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (j.rows.items, j.gone.items, 0..) |r, g, i| {
            if (g) continue;
            if (out.items.len == max_rows) break;
            try out.append(a, .{ .key = (@as(u64, j.gen) << 32) | i, .title = r.title, .author = r.author, .licence = licenceClass(r.terms), .duration_s = @floatCast(r.duration_s orelse 0) });
        }
    }

    /// Copy of the result behind `key` (into `a`), or null if that search is gone.
    pub fn resultFor(c: *SoundCtl, key: u64, a: std.mem.Allocator) !?Result {
        const j = c.cur orelse return null;
        if (key >> 32 != j.gen) return null;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const i: usize = @intCast(key & 0xffff_ffff);
        if (i >= j.rows.items.len or j.gone.items[i]) return null;
        return try dupeResult(a, &j.rows.items[i]);
    }

    fn newTask(c: *SoundCtl, kind: Task.Kind, key: u64) !*Task {
        const t = try c.gpa.create(Task);
        errdefer c.gpa.destroy(t);
        t.* = .{ .kind = kind, .ctl = c, .arena = .init(c.gpa), .result = undefined };
        errdefer t.arena.deinit();
        t.result = (try c.resultFor(key, t.arena.allocator())) orelse return error.SoundGone;
        return t;
    }

    fn spawn(c: *SoundCtl, t: *Task) !void {
        try c.tasks.ensureUnusedCapacity(c.gpa, 1);
        t.thread = try std.Thread.spawn(.{}, Task.run, .{t});
        c.tasks.appendAssumeCapacity(t);
    }

    /// Fetch + decode a preview at `rate` (engine rate). Only the latest one is played (`gen`).
    pub fn startPreview(c: *SoundCtl, key: u64, rate: f64) !void {
        const t = try c.newTask(.preview, key);
        errdefer t.destroy();
        c.preview_gen +%= 1;
        t.gen = c.preview_gen;
        t.rate = rate;
        try c.spawn(t);
    }

    /// Any preview still being fetched is dropped when it arrives.
    pub fn stopPreview(c: *SoundCtl) void {
        c.preview_gen +%= 1;
    }

    pub fn previewCurrent(c: *const SoundCtl, t: *const Task) bool {
        return t.gen == c.preview_gen;
    }

    /// Download into `dest_dir` (absolute; with licence sidecar), converted to WAV if needed.
    pub fn startDownload(c: *SoundCtl, key: u64, dest_dir: []const u8, track: ?u64, at: i64, scene: u64) !void {
        const t = try c.newTask(.download, key);
        errdefer t.destroy();
        t.dest_dir = try t.arena.allocator().dupe(u8, dest_dir);
        t.track = track;
        t.at = at;
        t.scene = scene;
        try c.spawn(t);
    }

    pub fn tasksRunning(c: *const SoundCtl) usize {
        return c.tasks.items.len;
    }
};
