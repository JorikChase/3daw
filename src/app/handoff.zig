//! D199 seamless update handoff (`--resume <path>`): captures the tester's live workflow
//! right before an update relaunch and restores it silently (~1 s) in the new process so
//! clicking Update never breaks or resets their session.
//!
//! Captures: open project folder, flushed unsaved recovery snapshot (including full R27 undo
//! history and untitled media), playhead/loop/playing state, arrangement scroll & zoom,
//! selected track/clip/device, bottom panel tab, active D166 workflow guide & step, and active
//! multiplayer session (re-host or re-join ticket).
const std = @import("std");
const rec = @import("recovery.zig");

const Io = std.Io;

pub const format_name = "3daw-handoff";
pub const format_version: u32 = 1;
pub const file_name = "handoff.json";

pub const Checkpoint = struct {
    format: []const u8 = format_name,
    version: u32 = format_version,
    created_ms: i64 = 0,
    from_version: []const u8 = "",
    project_folder: []const u8 = "",
    /// Non-empty when unsaved edits (or an Untitled session) were flushed to a recovery dir.
    recovery_dir: []const u8 = "",
    playhead: i64 = 0,
    playing: bool = false,
    loop_on: bool = false,
    loop_start: i64 = 0,
    loop_end: i64 = 0,
    sel_track: u64 = 0,
    sel_clip: u64 = 0,
    sel_device: u64 = 0,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    ppq: f32 = 20,
    bottom: u8 = 0,
    guide_active: bool = false,
    guide_idx: u8 = 0,
    guide_step: u16 = 0,
    collab_host: bool = false,
    collab_ticket: []const u8 = "",
};

/// Atomically writes `cp` to `<dir>/handoff.json` and returns the written path in `out_buf`.
pub fn write(gpa: std.mem.Allocator, dir: []const u8, cp: Checkpoint, out_buf: []u8) ![]const u8 {
    try rec.mkdirP(dir);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.value(cp, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try rec.writeAtomic(dir, file_name, aw.written());
    return std.fmt.bufPrint(out_buf, "{s}/{s}", .{ dir, file_name }) catch error.NameTooLong;
}

/// One-shot read: parses `<path>` and immediately unlinks it so a crash never loops.
pub fn take(gpa: std.mem.Allocator, io: Io, path: []const u8) !std.json.Parsed(Checkpoint) {
    const cwd = Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, path, gpa, .limited(256 * 1024));
    defer gpa.free(bytes);
    cwd.deleteFile(io, path) catch {};
    const parsed = try std.json.parseFromSlice(Checkpoint, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    if (!std.mem.eql(u8, parsed.value.format, format_name) or parsed.value.version != format_version) {
        parsed.deinit();
        return error.BadHandoff;
    }
    return parsed;
}

test "handoff: atomic write + one-shot take round trip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &db);
    const dir = db[0..n];

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const cp: Checkpoint = .{
        .created_ms = 1_700_000_000_000,
        .from_version = "0.1.877",
        .project_folder = "/tmp/Song.3daw",
        .recovery_dir = "/tmp/rec/42",
        .playhead = 9600,
        .playing = true,
        .loop_on = true,
        .loop_start = 1920,
        .loop_end = 15360,
        .sel_track = 7,
        .scroll_x = 124.5,
        .scroll_y = 48.0,
        .ppq = 32.0,
        .guide_active = true,
        .guide_idx = 2,
        .guide_step = 4,
        .collab_ticket = "3daw1.abc.def.ghi",
    };
    const path = try write(gpa, dir, cp, &pb);
    const got = try take(gpa, io, path);
    defer got.deinit();
    try std.testing.expectEqualStrings("/tmp/Song.3daw", got.value.project_folder);
    try std.testing.expectEqualStrings("/tmp/rec/42", got.value.recovery_dir);
    try std.testing.expectEqual(@as(i64, 9600), got.value.playhead);
    try std.testing.expect(got.value.playing);
    try std.testing.expectEqual(@as(u64, 7), got.value.sel_track);
    try std.testing.expectApproxEqAbs(@as(f32, 32.0), got.value.ppq, 1e-4);
    try std.testing.expectEqual(@as(u16, 4), got.value.guide_step);
    try std.testing.expectEqualStrings("3daw1.abc.def.ghi", got.value.collab_ticket);
    // one-shot: file is gone
    try std.testing.expectError(error.FileNotFound, take(gpa, io, path));
}
