//! D117 browser Places: the user's folders (Live's "Add Folder…"), indexed for the Live browser.
//!
//! The folder list belongs to the UI (`ui.view.live_br`, saved per user in `<prefs>/browser.zon`);
//! each frame `sync` compares it with what was indexed and walks the folders again when it
//! changed (or when "Index Again" asked). Entries are every file and subfolder (hidden ones
//! skipped), with size and modification time for the browser's columns, at most `max_entries`
//! per folder. They reach the browser as palette items (`ui.types.place_key + index`, section
//! `sample`, detail = the absolute path); running or dropping one imports the file
//! (`App.importAt`: audio, MIDI, .als / .aaf open), previewing plays a WAV.
const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const App = @import("app.zig").App;

pub const max_entries = 4000;

pub const Entry = struct { path: []const u8, name: []const u8, size: u64, mtime_s: i64, dir: bool };

pub const Places = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Hash of the folder list (and the UI's re-index counter) last indexed.
    key: u64 = 0,
    /// Bumped on every re-index (the palette provider's revision follows it).
    rev: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Places {
        return .{ .arena = .init(gpa) };
    }
    pub fn deinit(p: *Places) void {
        p.arena.deinit();
    }
};

fn listKey(folders: []const []const u8, rev: u32) u64 {
    var h = std.hash.Wyhash.init(rev);
    for (folders) |f| {
        h.update(f);
        h.update("\x00");
    }
    return h.final();
}

/// Once a frame: index the UI's Places folders again when the list changed.
pub fn sync(app: *App) void {
    const w = app.win orelse return;
    const v = &w.view;
    const key = listKey(ui.view.live_br.folders(v), v.lv_br.folders_rev);
    if (key == app.places.key) return;
    app.places.key = key;
    index(app, ui.view.live_br.folders(v));
}

/// Walk `folders` into `app.places.entries` (replacing them).
pub fn index(app: *App, folders: []const []const u8) void {
    const pl = &app.places;
    pl.entries = .empty;
    _ = pl.arena.reset(.retain_capacity);
    const a = pl.arena.allocator();
    for (folders) |root| indexOne(app, a, root) catch |e| std.log.warn("places: {s} not indexed: {t}", .{ root, e });
    pl.rev +%= 1;
}

fn indexOne(app: *App, a: std.mem.Allocator, root: []const u8) !void {
    const pl = &app.places;
    var d = try Io.Dir.cwd().openDir(app.io, root, .{ .iterate = true });
    defer d.close(app.io);
    var wk = try d.walk(app.gpa);
    defer wk.deinit();
    var n: usize = 0;
    while (wk.next(app.io) catch null) |e| {
        if (n >= max_entries) break;
        if (e.basename.len == 0 or e.basename[0] == '.') continue;
        if (std.mem.indexOf(u8, e.path, "/.") != null) continue; // inside a hidden folder
        if (e.kind != .file and e.kind != .directory) continue;
        const st = e.dir.statFile(app.io, e.basename, .{}) catch continue;
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, e.path });
        try pl.entries.append(a, .{ .path = path, .name = std.fs.path.basename(path), .size = st.size, .mtime_s = st.mtime.toSeconds(), .dir = e.kind == .directory });
        n += 1;
    }
}

/// The palette rows (the browser asks with no text: everything, folders too; ⌘K with text: the
/// matching files only).
pub fn rows(app: *App, text: []const u8, sink: *const ui.types.PaletteSink, score: *const fn ([]const u8, []const u8) f32) void {
    for (app.places.entries.items, 0..) |e, i| {
        if (text.len > 0 and e.dir) continue;
        const sc = score(text, e.name);
        if (sc == 0) continue;
        sink.add(.{ .section = .sample, .key = ui.types.place_key + i, .title = e.name, .detail = e.path, .size = e.size, .mtime_s = e.mtime_s, .is_dir = e.dir, .score = sc * 0.85 });
    }
}

pub fn entry(app: *App, key: u64) ?Entry {
    if (key < ui.types.place_key) return null;
    const i = key - ui.types.place_key;
    if (i >= app.places.entries.items.len) return null;
    return app.places.entries.items[@intCast(i)];
}

/// Double-click or drop: the file goes in like a dropped file (folders do nothing here).
pub fn run(app: *App, key: u64, track: ?@import("core").Id, at: @import("core").Tick) !void {
    const e = entry(app, key) orelse return app.say("That file is no longer in the Places index", .{});
    if (e.dir) return;
    try app.importAt(e.path, track, at);
}

/// The browser's preview switch on a Places file: WAV files play (others say so).
pub fn preview(app: *App, key: u64) !void {
    const e = entry(app, key) orelse return;
    if (e.dir) return;
    if (!std.ascii.endsWithIgnoreCase(e.path, ".wav") and !std.ascii.endsWithIgnoreCase(e.path, ".wave")) return app.say("Preview plays WAV files; {s} loads with a double-click", .{e.name});
    const bytes = try Io.Dir.cwd().readFileAlloc(app.io, e.path, app.gpa, .limited(256 << 20));
    defer app.gpa.free(bytes);
    const au = try @import("io").wav.read(app.gpa, bytes);
    defer {
        for (au.channels) |c| app.gpa.free(c);
        app.gpa.free(au.channels);
    }
    if (au.channels.len == 0) return;
    try app.engine.preview(au.channels[0], au.channels[if (au.channels.len > 1) 1 else 0], -12);
}

/// Places ▸ Add Folder…: the open panel (folders only); the answer goes under Places.
pub fn addFolder(app: *App) !void {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const paths = try app.openFiles(arena.allocator(), .{ .kind = .other, .title = "Add a folder to the browser's Places", .folders = true, .folders_only = true });
    if (paths.len == 0) return app.say("Add Folder: no folder chosen", .{});
    const w = app.win orelse return;
    for (paths) |pth| ui.view.live_br.addFolder(&w.view, pth);
    sync(app);
}
