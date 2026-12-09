//! Discovery file: `<app-support>/3DAW/mcp/<pid>.json` = {url, pid, transport, version,
//! protocolVersions}, mode 0600, deleted on exit. No token (D43). `3daw mcp` and test runners
//! read it to find a running instance.
const std = @import("std");
const core = @import("core");
const server = @import("server.zig");

const Io = std.Io;

pub const Discovery = struct {
    dir: Io.Dir,
    owns_dir: bool,
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,

    pub fn name(d: *const Discovery) []const u8 {
        return d.name_buf[0..d.name_len];
    }

    /// Writes `<pid>.json` into `dir`, or into the default app-support folder when `dir` is null.
    pub fn create(io: Io, dir: ?Io.Dir, port: u16) !Discovery {
        var d: Discovery = .{ .dir = undefined, .owns_dir = dir == null };
        if (dir) |x| d.dir = x else {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = try defaultDir(&buf);
            try Io.Dir.cwd().createDirPath(io, path);
            d.dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        }
        errdefer if (d.owns_dir) d.dir.close(io);
        const pid = core.rt.pid();
        d.name_len = (try std.fmt.bufPrint(&d.name_buf, "{d}.json", .{pid})).len;
        var body: [512]u8 = undefined;
        const data = try std.fmt.bufPrint(&body,
            \\{{"url":"http://127.0.0.1:{d}/mcp","pid":{d},"transport":"streamable-http","version":"{s}","protocolVersions":["{s}","{s}"]}}
            \\
        , .{ port, pid, server.server_version, server.protocol_versions[0], server.protocol_versions[1] });
        try d.dir.writeFile(io, .{ .sub_path = d.name(), .data = data, .flags = .{ .permissions = @enumFromInt(0o600) } });
        return d;
    }

    /// Deletes the file (call on exit).
    pub fn remove(d: *Discovery, io: Io) void {
        d.dir.deleteFile(io, d.name()) catch {};
        if (d.owns_dir) d.dir.close(io);
        d.* = undefined;
    }
};

/// `$HOME/Library/Application Support/3DAW/mcp` (macOS; M1 is macOS-only).
pub fn defaultDir(buf: []u8) ![]const u8 {
    const home = std.c.getenv("HOME") orelse return error.NoHome;
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/3DAW/mcp", .{std.mem.span(home)});
}

/// Finds the url of a live instance (pid still running) in `dir` (default folder when null).
/// Stale files from crashed instances are skipped. Caller owns the returned slice.
pub fn findInstance(io: Io, gpa: std.mem.Allocator, dir: ?Io.Dir) !?[]u8 {
    var owned = false;
    var d: Io.Dir = undefined;
    if (dir) |x| d = x else {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try defaultDir(&buf);
        d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
        owned = true;
    }
    defer if (owned) d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
        const bytes = d.readFileAlloc(io, e.name, gpa, .limited(4096)) catch continue;
        defer gpa.free(bytes);
        const parsed = std.json.parseFromSlice(struct { url: []const u8, pid: i32 }, gpa, bytes, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (!alive(parsed.value.pid)) continue; // stale
        return try gpa.dupe(u8, parsed.value.url);
    }
    return null;
}

test "discovery file: written 0600, found, removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var d = try Discovery.create(io, tmp.dir, 4242);
    const st = try tmp.dir.statFile(io, d.name(), .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intFromEnum(st.permissions)) & 0o777);
    const url = (try findInstance(io, std.testing.allocator, tmp.dir)).?;
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("http://127.0.0.1:4242/mcp", url);
    d.remove(io);
    try std.testing.expectEqual(@as(?[]u8, null), try findInstance(io, std.testing.allocator, tmp.dir));
}

/// Is process `pid` still running? (POSIX: kill 0. Windows: not checked yet, assumed alive.)
fn alive(pid: i32) bool {
    if (comptime @import("builtin").os.tag == .windows) return true;
    return std.c.kill(pid, @enumFromInt(0)) == 0;
}
