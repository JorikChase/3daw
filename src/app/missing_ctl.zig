//! D120 missing media, the App's side (io/media_search.zig does the matching). Clean-room, after
//! the behaviour Live's manual describes for its File Manager.
//!
//!  - When a project is installed (open, import, recover), every media the store could not load
//!    is "missing": its clips play silence and the arrangement draws them as offline. The missing
//!    media dialog (ui/missing_ui.zig) lists them and an automatic search starts on a worker:
//!    the project folder and the folder around it, the samples library and ⌘K's sources, the
//!    recent file-dialog folders, ~/Music, ~/Desktop, ~/Downloads.
//!  - A file found unambiguously (same hash, or one best match by size / length) is relinked
//!    at once; when several files match, the row offers them in turn ("1 of 3", Use); the user
//!    can also search a folder of their choice, Locate… a file, or Replace… it with another one.
//!  - Relinking copies the file into the project's media folder (Collect): a 3DAW project
//!    never points outside its folder (imports copy too), so there is no separate Collect and
//!    Save step. Locate keeps the media's file name; Replace names it after the new file and
//!    updates its length. Either makes the project unsaved until saved.
//!  - Missing plug-ins keep their device (pass-through, its saved state kept and carried along by
//!    Save As); the dialog counts them.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const ui = @import("ui");
const mcp = @import("mcp");
const App = @import("app.zig").App;
const audiofile = @import("audiofile.zig");
const file_dialog = @import("platform").file_dialog;

const MS = io_mod.media_search;
const Io = std.Io;
const Stringify = std.json.Stringify;
const T = ui.types;

pub const Cand = struct { path: []const u8, by: MS.Match, score: u8 };

pub const Row = struct {
    id: core.MediaId,
    state: enum { missing, choose, found } = .missing,
    cands: []Cand = &.{},
    sel: u16 = 0,
    /// Where it was found (arena).
    found: []const u8 = "",
    by: ?MS.Match = null,
};

const Search = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    roots: []MS.Root = &.{},
    wants: []MS.Want = &.{},
    result: ?MS.Results = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    progress: std.atomic.Value(u64) = .init(0),
    thread: std.Thread = undefined,
    auto: bool,

    fn run(s: *Search) void {
        if (MS.search(s.gpa, s.io, s.roots, s.wants, .{ .cancel = &s.cancel, .progress = &s.progress })) |r| {
            s.result = r;
        } else |e| s.err = e;
        s.done.store(true, .release);
    }

    fn destroy(s: *Search) void {
        if (s.result) |*r| r.deinit();
        s.arena.deinit();
        s.gpa.destroy(s);
    }
};

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    rows: std.ArrayList(Row) = .empty,
    /// Media ids whose clips draw as offline (View.offline points here).
    offline: std.ArrayList(core.MediaId) = .empty,
    plugins: usize = 0,
    search: ?*Search = null,
    /// Show the dialog once a window can (and no other dialog is up).
    show_pending: bool = false,
    last_files: u64 = 0,
    searches: u32 = 0,
    /// Automatic search includes ~/Music, ~/Desktop, ~/Downloads.
    search_home: bool = true,
};

fn arenaOf(app: *App) std.mem.Allocator {
    if (app.miss.arena == null) app.miss.arena = .init(app.gpa);
    return app.miss.arena.?.allocator();
}

pub fn deinit(app: *App) void {
    const s = &app.miss;
    if (s.search) |x| {
        x.cancel.store(true, .release);
        x.thread.join();
        x.destroy();
    }
    if (app.win) |w| w.view.offline = &.{};
    s.rows.deinit(app.gpa);
    s.offline.deinit(app.gpa);
    if (s.arena) |*a| a.deinit();
    s.* = .{ .search_home = s.search_home };
}

fn missingPlugins(app: *App) usize {
    var n: usize = 0;
    for (app.project.tracks.items) |t| for (t.devices.items) |d| {
        if (d.kind != .plugin or d.plugin.uid.len == 0) continue;
        if (d.plugin.format == .live) continue; // D100: a Live device placeholder, not a plug-in to install
        if (app.plugs.find(d.plugin.format, d.plugin.uid.slice()) == null) n += 1;
    };
    return n;
}

/// After a project was installed: which media are missing; open the dialog and search.
pub fn afterOpen(app: *App) void {
    const s = &app.miss;
    if (s.search) |x| { // a search for the previous project
        x.cancel.store(true, .release);
        x.thread.join();
        x.destroy();
        s.search = null;
    }
    s.rows.clearRetainingCapacity();
    if (s.arena) |*a| _ = a.reset(.retain_capacity);
    s.plugins = missingPlugins(app);
    if (app.session == null) for (app.project.media.items) |m| {
        if (app.media.get(m.id) != null) continue;
        s.rows.append(app.gpa, .{ .id = m.id }) catch break;
    };
    syncOffline(app);
    if (s.rows.items.len == 0 and s.plugins == 0) {
        s.show_pending = false;
        if (app.win) |w| if (w.view.dialog == .missing) {
            w.view.dialog = .none;
        };
        return;
    }
    std.log.warn("missing: {d} audio file(s) and {d} plug-in(s) not found for {s}", .{ s.rows.items.len, s.plugins, app.folder });
    if (s.rows.items.len > 0) {
        app.sayWarn("{d} audio file(s) missing: searching…", .{s.rows.items.len});
        startSearch(app, null) catch |e| std.log.warn("missing: search not started ({t})", .{e});
    } else app.sayWarn("{d} plug-in(s) not installed: their devices pass audio through and keep their settings", .{s.plugins});
    s.show_pending = true;
}

fn syncOffline(app: *App) void {
    const s = &app.miss;
    s.offline.clearRetainingCapacity();
    for (s.rows.items) |r| if (r.state != .found) s.offline.append(app.gpa, r.id) catch {};
    if (app.win) |w| w.view.offline = s.offline.items;
}

fn homeDir() ?[]const u8 {
    return if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;
}

/// The automatic search's folders (most likely first).
fn autoRoots(app: *App, a: std.mem.Allocator) ![]MS.Root {
    var out: std.ArrayList(MS.Root) = .empty;
    const abs = try absPath(a, app.io, app.folder);
    try out.append(a, .{ .path = abs, .depth = 8 });
    if (std.fs.path.dirname(abs)) |parent| try out.append(a, .{ .path = parent, .depth = 4 });
    if (app.samples_folder) |sf| try out.append(a, .{ .path = sf, .depth = 12 });
    for (app.sample_paths[0..app.sample_n]) |sp| if (sp.len > 0) try out.append(a, .{ .path = sp, .depth = 12 });
    for ([_]file_dialog.Kind{ .audio, .project, .rack, .interchange }) |k| {
        const f = file_dialog.lastFolder(k);
        if (f.len > 0) try out.append(a, .{ .path = try a.dupe(u8, f), .depth = 6 });
    }
    if (app.miss.search_home) if (homeDir()) |h| for ([_][]const u8{ "Music", "Desktop", "Downloads" }) |sub|
        try out.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ h, sub }), .depth = 6 });
    return out.toOwnedSlice(a);
}

fn absPath(a: std.mem.Allocator, io: Io, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return a.dupe(u8, std.mem.trimEnd(u8, p, "/"));
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPath(io, &b);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ b[0..n], std.mem.trimEnd(u8, p, "/") });
}

/// Search `folder` (null = automatic) for the rows not found yet, on a worker.
pub fn startSearch(app: *App, folder: ?[]const u8) !void {
    const s = &app.miss;
    if (s.search != null) return error.Busy;
    var n_want: usize = 0;
    for (s.rows.items) |r| n_want += @intFromBool(r.state != .found);
    if (n_want == 0) return;
    const x = try app.gpa.create(Search);
    x.* = .{ .gpa = app.gpa, .io = app.io, .arena = .init(app.gpa), .auto = folder == null };
    errdefer x.destroy();
    const a = x.arena.allocator();
    x.roots = if (folder) |f| try a.dupe(MS.Root, &.{.{ .path = try absPath(a, app.io, f), .depth = 32 }}) else try autoRoots(app, a);
    x.wants = try a.alloc(MS.Want, n_want);
    var i: usize = 0;
    for (s.rows.items) |r| {
        if (r.state == .found) continue;
        const m = app.project.findMedia(r.id) orelse continue;
        var w = MS.Want.of(m);
        w.path = try a.dupe(u8, w.path);
        x.wants[i] = w;
        i += 1;
    }
    x.wants = x.wants[0..i];
    x.thread = try std.Thread.spawn(.{}, Search.run, .{x});
    s.search = x;
    s.searches += 1;
}

pub fn searching(app: *const App) bool {
    return app.miss.search != null;
}

/// Every frame: finish a search, keep the view's offline list and dialog rows current.
pub fn poll(app: *App) void {
    const s = &app.miss;
    if (s.search) |x| if (x.done.load(.acquire)) {
        x.thread.join();
        s.search = null;
        finishSearch(app, x);
        x.destroy();
    };
    const w = app.win orelse return;
    w.view.offline = s.offline.items;
    if (s.show_pending and w.view.dialog == .none and app.rec.offer == null) {
        s.show_pending = false;
        w.view.dialog = .missing;
    }
    if (w.view.dialog == .missing) fillView(app, &w.view.missing);
}

fn finishSearch(app: *App, x: *Search) void {
    const s = &app.miss;
    s.last_files = x.progress.load(.monotonic);
    const r = x.result orelse {
        app.sayWarn("Search failed: {t}", .{x.err orelse error.Unknown});
        return;
    };
    const a = arenaOf(app);
    var relinked: usize = 0;
    var choose: usize = 0;
    for (x.wants, r.per) |w, list| {
        const row = findRow(app, w.id) orelse continue;
        if (row.state == .found) continue; // located by hand meanwhile
        if (list.items.len == 0) continue;
        const cands = a.alloc(Cand, list.items.len) catch continue;
        for (list.items, cands) |c, *o| o.* = .{ .path = a.dupe(u8, c.path) catch "", .by = c.by, .score = c.score };
        row.cands = cands;
        row.sel = 0;
        if (MS.autoPick(list.items)) |k| {
            relink(app, w.id, cands[k].path, .locate) catch |e| {
                std.log.warn("missing: relink of media {d} failed ({t})", .{ w.id, e });
                row.state = .choose;
                choose += 1;
                continue;
            };
            if (findRow(app, w.id)) |rr| rr.by = cands[k].by;
            relinked += 1;
        } else {
            row.state = .choose;
            choose += 1;
        }
    }
    syncOffline(app);
    const left = countState(app, .missing);
    std.log.info("missing: searched {d} file(s) in {d} folder(s): {d} relinked, {d} with several candidates, {d} still missing", .{ r.files_seen, r.folders_seen, relinked, choose, left });
    if (left == 0 and choose == 0)
        app.say("Found all missing audio files ({d} relinked)", .{relinked})
    else
        app.sayWarn("{d} relinked, {d} to choose, {d} still missing", .{ relinked, choose, left });
}

fn countState(app: *const App, st: @FieldType(Row, "state")) usize {
    var n: usize = 0;
    for (app.miss.rows.items) |r| n += @intFromBool(r.state == st);
    return n;
}

fn findRow(app: *App, id: core.MediaId) ?*Row {
    for (app.miss.rows.items) |*r| if (r.id == id) return r;
    return null;
}

pub const How = enum {
    /// Same media, its file found again: keeps its project file name.
    locate,
    /// Another file in its place: named after it, its length taken over.
    replace,
};

/// Copy `src` into the project as media `id` and load it (UI thread).
pub fn relink(app: *App, id: core.MediaId, src: []const u8, how: How) !void {
    const gpa = app.gpa;
    const m = app.project.findMedia(id) orelse return error.NotFound;
    const cwd = Io.Dir.cwd();
    const is_wav = std.ascii.endsWithIgnoreCase(src, ".wav") or std.ascii.endsWithIgnoreCase(src, ".wave");
    var nb: [64]u8 = undefined;
    const rel: []const u8 = switch (how) {
        .locate => m.path.slice(),
        .replace => blk: {
            const stem = std.fs.path.stem(src);
            const room = m.path.buf.len - "media/0000-.wav".len;
            var cut = @min(stem.len, room);
            while (cut > 0 and cut < stem.len and (stem[cut] & 0xc0) == 0x80) cut -= 1;
            break :blk try std.fmt.bufPrint(&nb, "{s}/{d:0>4}-{s}.wav", .{ io_mod.project_file.media_dir, id, stem[0..cut] });
        },
    };
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dst = try std.fmt.bufPrint(&db, "{s}/{s}", .{ app.folder, rel });
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    try cwd.createDirPath(app.io, try std.fmt.bufPrint(&mb, "{s}/{s}", .{ app.folder, io_mod.project_file.media_dir }));
    var audio: io_mod.wav.Audio = undefined;
    if (is_wav) {
        // the decode first: a file that is not audio never lands in the project
        audio = try io_mod.wav.readFile(gpa, app.io, cwd, src);
        errdefer audio.deinit(gpa);
        if (!samePath(app, src, dst)) try cwd.copyFile(src, cwd, dst, app.io, .{ .make_path = true, .replace = true });
    } else {
        var d = try audiofile.decode(gpa, src, null);
        errdefer d.deinit(gpa);
        const cs = try gpa.alloc([]const f32, d.channels.len);
        defer gpa.free(cs);
        for (cs, d.channels) |*o, c| o.* = c;
        try io_mod.wav.writeFile(gpa, app.io, cwd, dst, cs, @intFromFloat(d.sample_rate), .f32);
        audio = .{ .sample_rate = @intFromFloat(d.sample_rate), .channels = d.channels };
        d.channels = &.{};
    }
    const rate: f64 = @floatFromInt(audio.sample_rate);
    const chans: u8 = @intCast(@min(audio.channels.len, 255));
    const frames: u64 = if (audio.channels.len > 0) audio.channels[0].len else 0;
    _ = app.media.put(id, rate, audio.channels) catch |e| {
        audio.deinit(gpa);
        return e;
    };
    const fp = MS.fingerprintFile(dst) catch MS.Fingerprint{};
    const changed = !std.mem.eql(u8, rel, m.path.slice()) or frames != m.frames or rate != m.sample_rate or chans != m.channels;
    if (changed) {
        try app.project.relinkMedia(id, rel, rate, chans, frames, fp.bytes, fp.hash);
    } else for (app.project.media.items) |*mm| if (mm.id == id) {
        mm.bytes = fp.bytes; // the same media: no project change
        mm.hash = fp.hash;
    };
    app.summaries.forget(id);
    if (app.win) |w| if (@hasField(ui.Window, "media")) w.media.clearRetainingCapacity(); // GPU waveforms by id
    app.forcePublishPub() catch {};
    if (findRow(app, id)) |r| {
        r.state = .found;
        r.found = arenaOf(app).dupe(u8, src) catch "";
        r.by = null;
    }
    syncOffline(app);
    std.log.info("missing: media {d} {s} from {s}", .{ id, if (how == .locate) "relinked" else "replaced", src });
}

fn samePath(app: *App, a: []const u8, b: []const u8) bool {
    var x: [std.fs.max_path_bytes]u8 = undefined;
    var y: [std.fs.max_path_bytes]u8 = undefined;
    const ra = Io.Dir.cwd().realPathFile(app.io, a, &x) catch return false; // dst may not exist
    const rb = Io.Dir.cwd().realPathFile(app.io, b, &y) catch return false;
    return std.mem.eql(u8, x[0..ra], y[0..rb]);
}

/// Use candidate `idx` of a row with several.
pub fn pick(app: *App, id: core.MediaId, idx: usize) !void {
    const r = findRow(app, id) orelse return error.NotFound;
    if (idx >= r.cands.len) return error.BadValue;
    const c = r.cands[idx];
    r.sel = @intCast(idx);
    try relink(app, id, c.path, .locate);
    if (findRow(app, id)) |rr| rr.by = c.by;
}

// ------------------------------------------------------------------ the dialog

pub fn uiRequest(app: *App, req: T.MissingReq) !void {
    switch (req) {
        .close => if (app.win) |w| {
            w.view.dialog = .none;
        },
        .auto_search => try startSearch(app, null),
        .search_folder => {
            const paths = try app.openFiles(app.gpa, .{ .kind = .audio, .title = "Search a Folder for Missing Files", .folders_only = true });
            defer freePaths(app.gpa, paths);
            if (paths.len > 0) try startSearch(app, paths[0]);
        },
        .locate, .replace => |id| {
            const m = app.project.findMedia(id) orelse return error.NotFound;
            var tb: [96]u8 = undefined;
            const title = if (req == .locate) std.fmt.bufPrint(&tb, "Locate {s}", .{MS.origName(m.path.slice())}) catch "Locate" else "Replace with…";
            const paths = try app.openFiles(app.gpa, .{ .kind = .audio, .title = title, .exts = &.{ "wav", "aif", "aiff", "flac", "mp3", "m4a", "caf" } });
            defer freePaths(app.gpa, paths);
            if (paths.len == 0) return;
            relink(app, id, paths[0], if (req == .locate) .locate else .replace) catch |e| {
                app.sayErr("{s} not used: {t}", .{ std.fs.path.basename(paths[0]), e });
                return;
            };
            app.say("{s} {s}", .{ if (req == .locate) "Relinked" else "Replaced with", std.fs.path.basename(paths[0]) });
        },
        .pick => |x| try pick(app, x.media, x.idx),
        .select => |x| if (findRow(app, x.media)) |r| {
            if (x.idx < r.cands.len) r.sel = x.idx;
        },
    }
}

fn freePaths(gpa: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

fn setBuf(buf: []u8, len: *u8, s: []const u8) void {
    // the end of a path is the informative part: keep the tail
    const n = @min(s.len, buf.len);
    var start = s.len - n;
    while (start < s.len and (s[start] & 0xc0) == 0x80) start += 1;
    const t = s[start..];
    @memcpy(buf[0..t.len], t);
    len.* = @intCast(t.len);
}

fn fillView(app: *App, mv: *T.MissingView) void {
    const s = &app.miss;
    mv.n = @min(s.rows.items.len, T.max_missing_rows);
    mv.total = s.rows.items.len;
    mv.found = countState(app, .found);
    mv.plugins = s.plugins;
    mv.searching = s.search != null;
    mv.files_seen = if (s.search) |x| x.progress.load(.monotonic) else s.last_files;
    for (s.rows.items[0..mv.n], mv.rows[0..mv.n]) |r, *o| {
        o.* = .{ .media = r.id, .n = @intCast(@min(r.cands.len, std.math.maxInt(u16))), .sel = r.sel };
        o.state = switch (r.state) {
            .missing => .missing,
            .choose => .choose,
            .found => .found,
        };
        const m = app.project.findMedia(r.id);
        setBuf(&o.name_buf, &o.name_len, if (m) |mm| MS.origName(mm.path.slice()) else "?");
        const detail = switch (r.state) {
            .found => r.found,
            .choose => if (r.sel < r.cands.len) r.cands[r.sel].path else "",
            .missing => if (m) |mm| mm.path.slice() else "",
        };
        setBuf(&o.detail_buf, &o.detail_len, detail);
    }
}

// ------------------------------------------------------------------ MCP media_missing

pub fn mcpRequest(app: *App, r: mcp.host.MissingRequest, s: *Stringify) !void {
    if (std.mem.eql(u8, r.op, "list")) {} else if (std.mem.eql(u8, r.op, "search")) {
        try startSearch(app, r.folder);
        if (r.wait) waitSearch(app);
    } else if (std.mem.eql(u8, r.op, "locate") or std.mem.eql(u8, r.op, "replace")) {
        const path = r.path orelse return error.MissingField;
        try relink(app, r.media orelse return error.MissingField, path, if (r.op[0] == 'l') .locate else .replace);
    } else if (std.mem.eql(u8, r.op, "pick")) {
        try pick(app, r.media orelse return error.MissingField, r.index orelse 0);
    } else if (std.mem.eql(u8, r.op, "open")) {
        app.miss.show_pending = true;
    } else if (std.mem.eql(u8, r.op, "close")) {
        if (app.win) |w| if (w.view.dialog == .missing) {
            w.view.dialog = .none;
        };
    } else if (std.mem.eql(u8, r.op, "recheck")) {
        afterOpen(app);
        if (r.wait) waitSearch(app);
    } else return error.BadValue;
    try writeState(app, s);
}

/// MCP `wait`: finish the running search on this (UI) thread.
fn waitSearch(app: *App) void {
    const x = app.miss.search orelse return;
    x.thread.join();
    app.miss.search = null;
    finishSearch(app, x);
    x.destroy();
}

pub fn writeState(app: *App, s: *Stringify) !void {
    const st = &app.miss;
    try s.beginObject();
    try s.objectField("searching");
    try s.write(st.search != null);
    try s.objectField("searches");
    try s.write(st.searches);
    try s.objectField("files_seen");
    try s.write(if (st.search) |x| x.progress.load(.monotonic) else st.last_files);
    try s.objectField("media");
    try s.beginArray();
    for (st.rows.items) |r| {
        const m = app.project.findMedia(r.id);
        try s.write(.{
            .media = r.id,
            .path = if (m) |mm| mm.path.slice() else "",
            .state = @tagName(r.state),
            .found = r.found,
            .by = if (r.by) |b| @tagName(b) else null,
            .selected = r.sel,
            .candidates = r.cands,
        });
    }
    try s.endArray();
    try s.objectField("offline");
    try s.write(st.offline.items);
    try s.objectField("plugins");
    try s.beginArray();
    for (app.project.tracks.items) |t| for (t.devices.items) |d| {
        if (d.kind != .plugin or d.plugin.uid.len == 0) continue;
        if (d.plugin.format == .live) continue; // D100: a Live device placeholder, not a plug-in to install
        if (app.plugs.find(d.plugin.format, d.plugin.uid.slice()) != null) continue;
        try s.write(.{ .device = d.id, .track = t.id, .name = d.plugin.name.slice(), .format = @tagName(d.plugin.format), .uid = d.plugin.uid.slice(), .state = d.plugin.state_path.slice() });
    };
    try s.endArray();
    try s.endObject();
}

pub fn counts(app: *const App) struct { media: u32, plugins: u32 } {
    return .{ .media = @intCast(app.miss.offline.items.len), .plugins = @intCast(app.miss.plugins) };
}
