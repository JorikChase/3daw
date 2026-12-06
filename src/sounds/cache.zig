//! Disk cache for previews and search responses: `~/Library/Caches/3DAW/sounds/`.
//! Layout: `<source>/<key16>.<ext>` (previews, with `.licence.json` sidecars) and
//! `search/<key16>.json` (API responses, fresh for `search_ttl_s`). Keys are the first 16 hex
//! chars of SHA-256 of a stable string ("source:id" or the request URL). The cache is evictable
//! (`prune`), never a mirror (Freesound/Openverse ToS: cache "only as necessary").
const std = @import("std");
const Io = std.Io;

pub const search_ttl_s: i64 = 10 * 60;
pub const default_max_bytes: u64 = 2 << 30;

pub const Cache = struct {
    io: Io,
    dir: Io.Dir,
    /// Absolute path of `dir` (owned).
    path: []u8,
    gpa: std.mem.Allocator,

    /// Open (creating) `path`.
    pub fn open(gpa: std.mem.Allocator, io: Io, path: []const u8) !Cache {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
        return .{ .io = io, .dir = dir, .path = try gpa.dupe(u8, path), .gpa = gpa };
    }

    /// `$HOME/Library/Caches/3DAW/sounds` (macOS convention).
    pub fn defaultPath(gpa: std.mem.Allocator, home: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ home, "Library", "Caches", "3DAW", "sounds" });
    }

    pub fn close(c: *Cache) void {
        c.dir.close(c.io);
        c.gpa.free(c.path);
        c.* = undefined;
    }

    pub fn key(s: []const u8) [16]u8 {
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(s, &d, .{});
        const hex = std.fmt.bytesToHex(d, .lower);
        return hex[0..16].*;
    }

    /// Relative path "<sub>/<key>.<ext>" (owned).
    pub fn relPath(gpa: std.mem.Allocator, sub: []const u8, k: [16]u8, ext: []const u8) ![]u8 {
        return std.fmt.allocPrint(gpa, "{s}/{s}.{s}", .{ sub, &k, ext });
    }

    /// Bytes at `rel` if present and (when `max_age_s` is set) fresh enough.
    pub fn get(c: *Cache, gpa: std.mem.Allocator, rel: []const u8, max_age_s: ?i64, limit: usize) !?[]u8 {
        if (max_age_s) |age| {
            const st = c.dir.statFile(c.io, rel, .{}) catch return null;
            const now = Io.Clock.real.now(c.io);
            if (now.toSeconds() - st.mtime.toSeconds() > age) return null;
        }
        return c.dir.readFileAlloc(c.io, rel, gpa, .limited(limit)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    /// Write via temp file + rename so readers never see half a file.
    pub fn put(c: *Cache, rel: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try c.dir.createDirPath(c.io, d);
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        var rnd: [4]u8 = undefined;
        c.io.random(&rnd);
        const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.{x}.tmp", .{ rel, std.mem.readInt(u32, &rnd, .little) });
        try c.dir.writeFile(c.io, .{ .sub_path = tmp, .data = bytes });
        try c.dir.rename(tmp, c.dir, rel, c.io);
    }

    /// Absolute path of `rel` (owned).
    pub fn absPath(c: *const Cache, gpa: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ c.path, rel });
    }

    /// Delete oldest files (by mtime) until the cache holds at most `max_bytes`. Returns bytes freed.
    pub fn prune(c: *Cache, gpa: std.mem.Allocator, max_bytes: u64) !u64 {
        const Entry = struct { path: []u8, size: u64, mtime: i96 };
        var list: std.ArrayList(Entry) = .empty;
        defer {
            for (list.items) |e| gpa.free(e.path);
            list.deinit(gpa);
        }
        var total: u64 = 0;
        var w = try c.dir.walk(gpa);
        defer w.deinit();
        while (try w.next(c.io)) |e| {
            if (e.kind != .file) continue;
            const st = c.dir.statFile(c.io, e.path, .{}) catch continue;
            try list.append(gpa, .{ .path = try gpa.dupe(u8, e.path), .size = st.size, .mtime = st.mtime.toNanoseconds() });
            total += st.size;
        }
        std.mem.sort(Entry, list.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.mtime < b.mtime;
            }
        }.lt);
        var freed: u64 = 0;
        for (list.items) |e| {
            if (total - freed <= max_bytes) break;
            c.dir.deleteFile(c.io, e.path) catch continue;
            freed += e.size;
        }
        return freed;
    }
};

const testing = std.testing;

test "cache put/get/ttl/prune" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const p = try std.fs.path.join(testing.allocator, &.{ base, "sounds" });
    defer testing.allocator.free(p);
    var c = try Cache.open(testing.allocator, io, p);
    defer c.close();

    const k = Cache.key("openverse:abc");
    try testing.expectEqual(@as(usize, 16), k.len);
    const rel = try Cache.relPath(testing.allocator, "openverse", k, "mp3");
    defer testing.allocator.free(rel);
    try testing.expect((try c.get(testing.allocator, rel, null, 1 << 20)) == null);
    try c.put(rel, "hello");
    const got = (try c.get(testing.allocator, rel, null, 1 << 20)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello", got);
    const fresh = (try c.get(testing.allocator, rel, 60, 1 << 20)).?;
    testing.allocator.free(fresh);

    try c.put("search/x.json", "0123456789");
    const freed = try c.prune(testing.allocator, 6);
    try testing.expect(freed >= 5);
}
