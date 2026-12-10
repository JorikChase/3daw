//! File dialogs: the one API every "choose a file" place in the app uses (save as, open, export
//! and render destinations, import, panels, the Sampler Rack's "Pick files…").
//!
//!     const fd = @import("platform").file_dialog;
//!     const paths = try fd.openFiles(arena, .{ .kind = .audio, .multi = true, .exts = &.{ "wav", "aif" } });
//!     if (paths.len == 0) return; // cancelled
//!     const dest = (try fd.saveFile(arena, .{ .kind = .export_audio, .name = "Song.wav", .ext = "wav" })) orelse return;
//!
//! Both are blocking calls on the main (UI) thread. The audio thread keeps running; only the UI
//! waits, as with any modal panel. Paths come back in `a`. Cancel = empty slice / null.
//!
//! Backends, chosen at run time:
//!   * native — macOS NSOpenPanel / NSSavePanel (src/ui/objc.zig installs it with the window);
//!              Linux zenity / kdialog (files.zig; the xdg-desktop-portal FileChooser is a TODO);
//!              Windows IFileOpenDialog / IFileSaveDialog and the web pickers are TODO (the app
//!              shell does not build there yet: docs/ports/README.md).
//!   * stub   — headless and test runs, and every dialog raised by MCP work (the app sets it
//!              per call: a test must never put a panel on the user's screen): never blocks.
//!              Answers come from a queue filled by `answer` (MCP `dialog_answer`); with none
//!              queued the dialog counts as cancelled. Every ask is recorded in `last_ask`.
//!
//! The folder each kind last used is remembered for the run and is where the next dialog of
//! that kind opens (unless the caller gives `folder`).
const std = @import("std");
const builtin = @import("builtin");
const files = @import("files.zig");

/// What the dialog is for: picks the remembered folder (and is reported to the stub).
pub const Kind = enum { project, audio, midi, interchange, export_audio, export_folder, panel, rack, pattern, other };

pub const OpenOpts = struct {
    kind: Kind = .other,
    title: []const u8 = "Open",
    /// Allowed extensions without the dot ("wav", "3daw"); empty = any file.
    exts: []const []const u8 = &.{},
    multi: bool = false,
    /// Folders may be chosen too (the Sampler Rack loads a folder's audio files).
    folders: bool = false,
    /// Only folders (stems destination).
    folders_only: bool = false,
    /// Start folder; empty = the kind's last folder.
    folder: []const u8 = "",
};

pub const SaveOpts = struct {
    kind: Kind = .other,
    title: []const u8 = "Save",
    /// Suggested file name ("Song.wav").
    name: []const u8 = "",
    /// Start folder; empty = the kind's last folder.
    folder: []const u8 = "",
    /// Extension without the dot; added to the answer when it lacks it.
    ext: []const u8 = "",
};

/// A platform implementation (macOS: src/ui/objc.zig). Results in `a`.
pub const Backend = struct {
    open: *const fn (a: std.mem.Allocator, o: OpenOpts, folder: []const u8) anyerror![]const []const u8,
    save: *const fn (a: std.mem.Allocator, o: SaveOpts, folder: []const u8) anyerror!?[]const u8,
};

pub const Mode = enum { native, stub };

/// Main thread only.
pub var mode: Mode = .native;
pub var backend: ?Backend = null;

// ------------------------------------------------------------------ stub

const max_answers = 16;
const Answer = struct { cancel: bool, paths: [8][]u8 = undefined, n: u8 = 0 };
var answers: [max_answers]Answer = undefined;
var n_answers: usize = 0;
var answer_buf: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

pub const Ask = struct { save: bool = false, kind: Kind = .other, title: [64]u8 = undefined, title_len: u8 = 0, answered: bool = false };
/// The latest dialog asked (stub or native).
pub var last_ask: ?Ask = null;
pub var asks: u32 = 0;

/// Queue an answer for the next stub dialog. `paths` empty = cancel.
pub fn answer(paths: []const []const u8) !void {
    if (n_answers == max_answers) return error.TooMany;
    var x: Answer = .{ .cancel = paths.len == 0 };
    for (paths[0..@min(paths.len, x.paths.len)]) |p| {
        x.paths[x.n] = try answer_buf.allocator().dupe(u8, p);
        x.n += 1;
    }
    answers[n_answers] = x;
    n_answers += 1;
}

pub fn queued() usize {
    return n_answers;
}

fn take() ?Answer {
    if (n_answers == 0) return null;
    const x = answers[0];
    std.mem.copyForwards(Answer, answers[0 .. n_answers - 1], answers[1..n_answers]);
    n_answers -= 1;
    return x;
}

fn record(save: bool, kind: Kind, title: []const u8) void {
    var k: Ask = .{ .save = save, .kind = kind };
    k.title_len = @intCast(@min(title.len, k.title.len));
    @memcpy(k.title[0..k.title_len], title[0..k.title_len]);
    last_ask = k;
    asks += 1;
}

// ------------------------------------------------------------------ last folders

var last_dir: [@typeInfo(Kind).@"enum".fields.len][std.fs.max_path_bytes]u8 = undefined;
var last_len: [@typeInfo(Kind).@"enum".fields.len]u16 = @splat(0);

pub fn lastFolder(kind: Kind) []const u8 {
    return last_dir[@intFromEnum(kind)][0..last_len[@intFromEnum(kind)]];
}

/// Remember the folder of `path` (or `path` itself when it is a folder pick) for `kind`.
pub fn remember(kind: Kind, path: []const u8, is_folder: bool) void {
    const dir = if (is_folder) path else (std.fs.path.dirname(path) orelse return);
    const i = @intFromEnum(kind);
    const n = @min(dir.len, last_dir[i].len);
    @memcpy(last_dir[i][0..n], dir[0..n]);
    last_len[i] = @intCast(n);
}

// ------------------------------------------------------------------ the API

/// Choose files (and/or folders) to open. Empty = cancelled (or no dialog available).
pub fn openFiles(a: std.mem.Allocator, o: OpenOpts) ![]const []const u8 {
    record(false, o.kind, o.title);
    const folder = if (o.folder.len > 0) o.folder else lastFolder(o.kind);
    const out: []const []const u8 = switch (mode) {
        .stub => blk: {
            const x = take() orelse break :blk &.{};
            if (last_ask) |*k| k.answered = true;
            if (x.cancel) break :blk &.{};
            const ps = try a.alloc([]const u8, x.n);
            for (ps, x.paths[0..x.n]) |*d, s| d.* = try a.dupe(u8, s);
            break :blk ps;
        },
        .native => if (backend) |b| try b.open(a, o, folder) else try linuxOpen(a, o, folder),
    };
    if (out.len > 0) remember(o.kind, out[0], o.folders_only);
    return out;
}

/// Choose where to save. Null = cancelled. The answer gets `.ext` when it lacks it.
pub fn saveFile(a: std.mem.Allocator, o: SaveOpts) !?[]const u8 {
    record(true, o.kind, o.title);
    const folder = if (o.folder.len > 0) o.folder else lastFolder(o.kind);
    const got: ?[]const u8 = switch (mode) {
        .stub => blk: {
            const x = take() orelse break :blk null;
            if (last_ask) |*k| k.answered = true;
            if (x.cancel or x.n == 0) break :blk null;
            break :blk try a.dupe(u8, x.paths[0]);
        },
        .native => if (backend) |b| try b.save(a, o, folder) else try linuxSave(a, o, folder),
    };
    const p = got orelse return null;
    remember(o.kind, p, false);
    return try withExt(a, p, o.ext);
}

pub fn withExt(a: std.mem.Allocator, p: []const u8, ext: []const u8) ![]const u8 {
    if (ext.len == 0) return p;
    const e = std.fs.path.extension(std.mem.trimEnd(u8, p, "/"));
    if (e.len > 1 and std.ascii.eqlIgnoreCase(e[1..], ext)) return p;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ p, ext });
}

fn linuxOpen(a: std.mem.Allocator, o: OpenOpts, folder: []const u8) ![]const []const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const kind: files.Kind = if (o.folders_only) .open_folder else .open_file;
    var nb: [std.fs.max_path_bytes]u8 = undefined;
    const start = if (folder.len > 0) std.fmt.bufPrint(&nb, "{s}/", .{folder}) catch "" else "";
    const p = files.dialog(kind, o.title, start, &buf) orelse return &.{};
    const out = try a.alloc([]const u8, 1);
    out[0] = try a.dupe(u8, p);
    return out;
}

fn linuxSave(a: std.mem.Allocator, o: SaveOpts, folder: []const u8) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var nb: [std.fs.max_path_bytes]u8 = undefined;
    const start = if (folder.len > 0) (std.fmt.bufPrint(&nb, "{s}/{s}", .{ folder, o.name }) catch o.name) else o.name;
    const p = files.dialog(.save_file, o.title, start, &buf) orelse return null;
    return try a.dupe(u8, p);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "file dialog stub: queued answers in order, cancel, extension added, last folder per kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const was = mode;
    defer mode = was;
    mode = .stub;
    try answer(&.{ "/x/kit/a.wav", "/x/kit/b.wav" });
    try answer(&.{});
    try answer(&.{"/out/mix"});
    const got = try openFiles(a, .{ .kind = .rack, .multi = true, .title = "Pick" });
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("/x/kit/b.wav", got[1]);
    try testing.expectEqualStrings("/x/kit", lastFolder(.rack));
    try testing.expectEqual(@as(?[]const u8, null), try saveFile(a, .{ .kind = .export_audio }));
    try testing.expectEqualStrings("/out/mix.wav", (try saveFile(a, .{ .kind = .export_audio, .ext = "wav" })).?);
    try testing.expectEqualStrings("/out", lastFolder(.export_audio));
    try testing.expect(last_ask.?.save and last_ask.?.kind == .export_audio);
    // nothing queued: cancelled, never blocks
    try testing.expectEqual(@as(usize, 0), (try openFiles(a, .{})).len);
    try testing.expect(!last_ask.?.answered);
    try testing.expectEqualStrings("/a/Song.3daw", try withExt(a, "/a/Song.3daw", "3daw"));
    try testing.expectEqualStrings("/a/S.WAV", try withExt(a, "/a/S.WAV", "wav"));
}
