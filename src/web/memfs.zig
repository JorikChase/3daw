//! In-memory file system as a `std.Io` (web build, docs/web/README.md). The browser has no
//! POSIX files, so `src/io` (project save/load, WAV import, .als import) runs unchanged against
//! this: "Open" fills it from picked files, "Save" zips a folder out of it. Starts from
//! `std.Io.failing` and implements what files need: dirs (create, open, access, stat, delete,
//! rename), files (create, open, stream/positional read+write, seek, stat, length), realPath.
//! Single-threaded (the page's instance); never used on the audio thread.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const MemFs = struct {
    gpa: std.mem.Allocator,
    files: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    dirs: std.StringHashMapUnmanaged(void) = .empty,
    open: std.ArrayList(?Open) = .empty,
    vtable: Io.VTable,
    /// Clock for `Io.Timestamp.now` (the web build sets it to performance.now).
    now_ns: *const fn () i96 = zeroNow,

    const base: i32 = 1 << 20; // handles: base + index into `open`
    const Open = struct { dir: bool, path: []u8, pos: u64 = 0 };

    fn zeroNow() i96 {
        return 0;
    }

    pub fn init(gpa: std.mem.Allocator) MemFs {
        var vt = std.Io.failing.vtable.*;
        vt.dirCreateDir = dirCreateDir;
        vt.dirCreateDirPath = dirCreateDirPath;
        vt.dirCreateDirPathOpen = dirCreateDirPathOpen;
        vt.dirOpenDir = dirOpenDir;
        vt.dirStat = dirStat;
        vt.dirStatFile = dirStatFile;
        vt.dirAccess = dirAccess;
        vt.dirCreateFile = dirCreateFile;
        vt.dirOpenFile = dirOpenFile;
        vt.dirClose = dirClose;
        vt.dirDeleteFile = dirDeleteFile;
        vt.dirDeleteDir = dirDeleteDir;
        vt.dirRename = dirRename;
        vt.dirRealPath = dirRealPath;
        vt.dirRealPathFile = dirRealPathFile;
        vt.fileStat = fileStat;
        vt.fileLength = fileLength;
        vt.fileClose = fileClose;
        vt.fileWritePositional = fileWritePositional;
        vt.fileReadPositional = fileReadPositional;
        vt.fileSeekBy = fileSeekBy;
        vt.fileSeekTo = fileSeekTo;
        vt.fileSync = fileSync;
        vt.fileSetLength = fileSetLength;
        vt.operate = operate;
        vt.now = now;
        return .{ .gpa = gpa, .vtable = vt };
    }

    pub fn deinit(fs: *MemFs) void {
        var it = fs.files.iterator();
        while (it.next()) |e| {
            fs.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(fs.gpa);
        }
        fs.files.deinit(fs.gpa);
        var dit = fs.dirs.keyIterator();
        while (dit.next()) |k| fs.gpa.free(k.*);
        fs.dirs.deinit(fs.gpa);
        for (fs.open.items) |o| if (o) |x| fs.gpa.free(x.path);
        fs.open.deinit(fs.gpa);
    }

    /// Removes everything under `prefix` ("" = everything).
    pub fn clear(fs: *MemFs, prefix: []const u8) void {
        var dead: std.ArrayList([]const u8) = .empty;
        defer dead.deinit(fs.gpa);
        var it = fs.files.keyIterator();
        while (it.next()) |k| if (under(k.*, prefix)) dead.append(fs.gpa, k.*) catch {};
        for (dead.items) |k| {
            var kv = fs.files.fetchRemove(k).?;
            kv.value.deinit(fs.gpa);
            fs.gpa.free(kv.key);
        }
        dead.clearRetainingCapacity();
        var dit = fs.dirs.keyIterator();
        while (dit.next()) |k| if (under(k.*, prefix)) dead.append(fs.gpa, k.*) catch {};
        for (dead.items) |k| fs.gpa.free(fs.dirs.fetchRemove(k).?.key);
    }

    fn under(path: []const u8, prefix: []const u8) bool {
        if (prefix.len == 0) return true;
        return std.mem.eql(u8, path, prefix) or (std.mem.startsWith(u8, path, prefix) and path.len > prefix.len and path[prefix.len] == '/');
    }

    pub fn io(fs: *MemFs) Io {
        return .{ .userdata = fs, .vtable = &fs.vtable };
    }

    // ------------------------------------------------------------ direct API (JS bridge)

    /// Writes a whole file (parents created).
    pub fn put(fs: *MemFs, path: []const u8, data: []const u8) !void {
        var pb: [1024]u8 = undefined;
        const p = try normalize("", path, &pb);
        try fs.mkdirs(parentOf(p));
        const gop = try fs.files.getOrPut(fs.gpa, p);
        if (!gop.found_existing) {
            gop.key_ptr.* = try fs.gpa.dupe(u8, p);
            gop.value_ptr.* = .empty;
        }
        gop.value_ptr.clearRetainingCapacity();
        try gop.value_ptr.appendSlice(fs.gpa, data);
    }

    pub fn get(fs: *const MemFs, path: []const u8) ?[]const u8 {
        var pb: [1024]u8 = undefined;
        const p = normalize("", path, &pb) catch return null;
        return if (fs.files.getPtr(p)) |f| f.items else null;
    }

    // ------------------------------------------------------------ paths

    fn me(ud: ?*anyopaque) *MemFs {
        return @ptrCast(@alignCast(ud.?));
    }

    fn dirPath(fs: *const MemFs, d: Dir) []const u8 {
        const i = d.handle - base;
        if (d.handle < base or i >= fs.open.items.len) return ""; // cwd (and any foreign handle) = root
        const o = fs.open.items[@intCast(i)] orelse return "";
        return o.path;
    }

    /// `base_path` + `sub`, "." and ".." resolved, no leading or trailing '/'; "" is the root.
    pub fn normalize(base_path: []const u8, sub: []const u8, out: []u8) error{NameTooLong}![]const u8 {
        var n: usize = 0;
        const Push = struct {
            fn seg(o: []u8, len: *usize, s: []const u8) error{NameTooLong}!void {
                if (s.len == 0 or std.mem.eql(u8, s, ".")) return;
                if (std.mem.eql(u8, s, "..")) {
                    while (len.* > 0 and o[len.* - 1] != '/') len.* -= 1;
                    if (len.* > 0) len.* -= 1;
                    return;
                }
                const need = s.len + @intFromBool(len.* > 0);
                if (len.* + need > o.len) return error.NameTooLong;
                if (len.* > 0) {
                    o[len.*] = '/';
                    len.* += 1;
                }
                @memcpy(o[len.*..][0..s.len], s);
                len.* += s.len;
            }
        };
        if (!(sub.len > 0 and sub[0] == '/')) {
            var it = std.mem.splitScalar(u8, base_path, '/');
            while (it.next()) |s| try Push.seg(out, &n, s);
        }
        var it = std.mem.splitScalar(u8, sub, '/');
        while (it.next()) |s| try Push.seg(out, &n, s);
        return out[0..n];
    }

    fn parentOf(p: []const u8) []const u8 {
        const i = std.mem.lastIndexOfScalar(u8, p, '/') orelse return "";
        return p[0..i];
    }

    fn isDir(fs: *const MemFs, p: []const u8) bool {
        return p.len == 0 or fs.dirs.contains(p);
    }

    fn mkdirs(fs: *MemFs, p: []const u8) error{OutOfMemory}!void {
        if (fs.isDir(p)) return;
        try fs.mkdirs(parentOf(p));
        try fs.dirs.put(fs.gpa, try fs.gpa.dupe(u8, p), {});
    }

    fn addOpen(fs: *MemFs, dir: bool, p: []const u8) error{SystemResources}!i32 {
        const path = fs.gpa.dupe(u8, p) catch return error.SystemResources;
        for (fs.open.items, 0..) |*o, i| if (o.* == null) {
            o.* = .{ .dir = dir, .path = path };
            return base + @as(i32, @intCast(i));
        };
        fs.open.append(fs.gpa, .{ .dir = dir, .path = path }) catch {
            fs.gpa.free(path);
            return error.SystemResources;
        };
        return base + @as(i32, @intCast(fs.open.items.len - 1));
    }

    fn openOf(fs: *MemFs, f: File) ?*Open {
        const i = f.handle - base;
        if (f.handle < base or i >= fs.open.items.len) return null;
        if (fs.open.items[@intCast(i)]) |*o| return o;
        return null;
    }

    fn release(fs: *MemFs, h: i32) void {
        const i = h - base;
        if (h < base or i >= fs.open.items.len) return;
        if (fs.open.items[@intCast(i)]) |o| fs.gpa.free(o.path);
        fs.open.items[@intCast(i)] = null;
    }

    fn statOf(fs: *const MemFs, p: []const u8) ?File.Stat {
        const kind: File.Kind = if (fs.isDir(p)) .directory else if (fs.files.contains(p)) .file else return null;
        const size: u64 = if (kind == .file) fs.files.getPtr(p).?.items.len else 0;
        return .{
            .inode = @intCast(std.hash.Wyhash.hash(0, p) & 0x7fff_ffff),
            .nlink = 1,
            .size = size,
            .permissions = .default_file,
            .kind = kind,
            .atime = null,
            .mtime = .{ .nanoseconds = 0 },
            .ctime = .{ .nanoseconds = 0 },
            .block_size = 4096,
        };
    }

    // ------------------------------------------------------------ vtable: dirs

    fn dirCreateDir(ud: ?*anyopaque, d: Dir, sub: []const u8, _: Dir.Permissions) Dir.CreateDirError!void {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (fs.isDir(p) or fs.files.contains(p)) return error.PathAlreadyExists;
        if (!fs.isDir(parentOf(p))) return error.FileNotFound;
        fs.mkdirs(p) catch return error.SystemResources;
    }

    fn dirCreateDirPath(ud: ?*anyopaque, d: Dir, sub: []const u8, _: Dir.Permissions) Dir.CreateDirPathError!Dir.CreatePathStatus {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (fs.files.contains(p)) return error.NotDir;
        if (fs.isDir(p)) return .existed;
        fs.mkdirs(p) catch return error.SystemResources;
        return .created;
    }

    fn dirCreateDirPathOpen(ud: ?*anyopaque, d: Dir, sub: []const u8, perm: Dir.Permissions, _: Dir.OpenOptions) Dir.CreateDirPathOpenError!Dir {
        const fs = me(ud);
        _ = try dirCreateDirPath(ud, d, sub, perm);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        return .{ .handle = try fs.addOpen(true, p) };
    }

    fn dirOpenDir(ud: ?*anyopaque, d: Dir, sub: []const u8, _: Dir.OpenOptions) Dir.OpenError!Dir {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (fs.files.contains(p)) return error.NotDir;
        if (!fs.isDir(p)) return error.FileNotFound;
        return .{ .handle = try fs.addOpen(true, p) };
    }

    fn dirStat(ud: ?*anyopaque, d: Dir) Dir.StatError!Dir.Stat {
        const fs = me(ud);
        return fs.statOf(fs.dirPath(d)) orelse error.Unexpected;
    }

    fn dirStatFile(ud: ?*anyopaque, d: Dir, sub: []const u8, _: Dir.StatFileOptions) Dir.StatFileError!File.Stat {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        return fs.statOf(p) orelse error.FileNotFound;
    }

    fn dirAccess(ud: ?*anyopaque, d: Dir, sub: []const u8, _: Dir.AccessOptions) Dir.AccessError!void {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (!fs.isDir(p) and !fs.files.contains(p)) return error.FileNotFound;
    }

    fn dirCreateFile(ud: ?*anyopaque, d: Dir, sub: []const u8, opts: Dir.CreateFileOptions) File.OpenError!File {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (fs.isDir(p)) return error.IsDir;
        if (!fs.isDir(parentOf(p))) return error.FileNotFound;
        const gop = fs.files.getOrPut(fs.gpa, p) catch return error.SystemResources;
        if (gop.found_existing) {
            if (opts.exclusive) return error.PathAlreadyExists;
            if (opts.truncate) gop.value_ptr.clearRetainingCapacity();
        } else {
            gop.key_ptr.* = fs.gpa.dupe(u8, p) catch {
                fs.files.removeByPtr(gop.key_ptr);
                return error.SystemResources;
            };
            gop.value_ptr.* = .empty;
        }
        return .{ .handle = try fs.addOpen(false, p), .flags = .{ .nonblocking = false } };
    }

    fn dirOpenFile(ud: ?*anyopaque, d: Dir, sub: []const u8, _: Dir.OpenFileOptions) File.OpenError!File {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (fs.isDir(p)) return error.IsDir;
        if (!fs.files.contains(p)) return error.FileNotFound;
        return .{ .handle = try fs.addOpen(false, p), .flags = .{ .nonblocking = false } };
    }

    fn dirClose(ud: ?*anyopaque, ds: []const Dir) void {
        for (ds) |d| me(ud).release(d.handle);
    }

    fn dirDeleteFile(ud: ?*anyopaque, d: Dir, sub: []const u8) Dir.DeleteFileError!void {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (fs.isDir(p)) return error.IsDir;
        var kv = fs.files.fetchRemove(p) orelse return error.FileNotFound;
        kv.value.deinit(fs.gpa);
        fs.gpa.free(kv.key);
    }

    fn dirDeleteDir(ud: ?*anyopaque, d: Dir, sub: []const u8) Dir.DeleteDirError!void {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (!fs.dirs.contains(p)) return error.FileNotFound;
        var it = fs.files.keyIterator();
        while (it.next()) |k| if (under(k.*, p)) return error.DirNotEmpty;
        fs.gpa.free(fs.dirs.fetchRemove(p).?.key);
    }

    fn dirRename(ud: ?*anyopaque, od: Dir, osub: []const u8, nd: Dir, nsub: []const u8) Dir.RenameError!void {
        const fs = me(ud);
        var pa: [1024]u8 = undefined;
        var pb: [1024]u8 = undefined;
        const a = normalize(fs.dirPath(od), osub, &pa) catch return error.NameTooLong;
        const b = normalize(fs.dirPath(nd), nsub, &pb) catch return error.NameTooLong;
        const kv = fs.files.fetchRemove(a) orelse return error.FileNotFound;
        fs.gpa.free(kv.key);
        if (fs.files.fetchRemove(b)) |old| {
            var o = old;
            o.value.deinit(fs.gpa);
            fs.gpa.free(o.key);
        }
        fs.mkdirs(parentOf(b)) catch return error.SystemResources;
        const key = fs.gpa.dupe(u8, b) catch return error.SystemResources;
        fs.files.put(fs.gpa, key, kv.value) catch return error.SystemResources;
    }

    fn dirRealPath(ud: ?*anyopaque, d: Dir, out: []u8) Dir.RealPathError!usize {
        const fs = me(ud);
        const p = fs.dirPath(d);
        if (p.len + 1 > out.len) return error.NameTooLong;
        out[0] = '/';
        @memcpy(out[1..][0..p.len], p);
        return p.len + 1;
    }

    fn dirRealPathFile(ud: ?*anyopaque, d: Dir, sub: []const u8, out: []u8) Dir.RealPathFileError!usize {
        const fs = me(ud);
        var pb: [1024]u8 = undefined;
        const p = normalize(fs.dirPath(d), sub, &pb) catch return error.NameTooLong;
        if (!fs.isDir(p) and !fs.files.contains(p)) return error.FileNotFound;
        if (p.len + 1 > out.len) return error.NameTooLong;
        out[0] = '/';
        @memcpy(out[1..][0..p.len], p);
        return p.len + 1;
    }

    // ------------------------------------------------------------ vtable: files

    fn dataOf(fs: *MemFs, f: File) ?*std.ArrayList(u8) {
        const o = fs.openOf(f) orelse return null;
        return fs.files.getPtr(o.path);
    }

    fn fileStat(ud: ?*anyopaque, f: File) File.StatError!File.Stat {
        const fs = me(ud);
        const o = fs.openOf(f) orelse return error.Unexpected;
        return fs.statOf(o.path) orelse error.Unexpected;
    }

    fn fileLength(ud: ?*anyopaque, f: File) File.LengthError!u64 {
        const fs = me(ud);
        return (fs.dataOf(f) orelse return error.Unexpected).items.len;
    }

    fn fileClose(ud: ?*anyopaque, fl: []const File) void {
        for (fl) |f| me(ud).release(f.handle);
    }

    fn writeAt(fs: *MemFs, buf: *std.ArrayList(u8), at: u64, header: []const u8, data: []const []const u8, splat: usize) error{NoSpaceLeft}!usize {
        var pos: usize = @intCast(at);
        const W = struct {
            fn one(g: std.mem.Allocator, b: *std.ArrayList(u8), p: *usize, s: []const u8) error{NoSpaceLeft}!void {
                if (p.* + s.len > b.items.len) b.resize(g, p.* + s.len) catch return error.NoSpaceLeft;
                @memcpy(b.items[p.*..][0..s.len], s);
                p.* += s.len;
            }
        };
        const start = pos;
        try W.one(fs.gpa, buf, &pos, header);
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |s| try W.one(fs.gpa, buf, &pos, s);
            for (0..splat) |_| try W.one(fs.gpa, buf, &pos, data[data.len - 1]);
        }
        return pos - start;
    }

    fn readAt(buf: []const u8, at: u64, data: []const []u8) usize {
        var pos: usize = @intCast(@min(at, buf.len));
        const start = pos;
        for (data) |d| {
            const n = @min(d.len, buf.len - pos);
            @memcpy(d[0..n], buf[pos..][0..n]);
            pos += n;
            if (n < d.len) break;
        }
        return pos - start;
    }

    fn fileWritePositional(ud: ?*anyopaque, f: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
        const fs = me(ud);
        const buf = fs.dataOf(f) orelse return error.Unexpected;
        return fs.writeAt(buf, offset, header, data, splat);
    }

    fn fileReadPositional(ud: ?*anyopaque, f: File, data: []const []u8, offset: u64) File.ReadPositionalError!usize {
        const fs = me(ud);
        const buf = fs.dataOf(f) orelse return error.Unexpected;
        return readAt(buf.items, offset, data);
    }

    fn fileSeekBy(ud: ?*anyopaque, f: File, rel: i64) File.SeekError!void {
        const o = me(ud).openOf(f) orelse return error.Unexpected;
        o.pos = @intCast(@max(0, @as(i64, @intCast(o.pos)) + rel));
    }

    fn fileSeekTo(ud: ?*anyopaque, f: File, abs: u64) File.SeekError!void {
        const o = me(ud).openOf(f) orelse return error.Unexpected;
        o.pos = abs;
    }

    fn fileSync(_: ?*anyopaque, _: File) File.SyncError!void {}

    fn fileSetLength(ud: ?*anyopaque, f: File, len: u64) File.SetLengthError!void {
        const fs = me(ud);
        const buf = fs.dataOf(f) orelse return error.Unexpected;
        const old = buf.items.len;
        buf.resize(fs.gpa, @intCast(len)) catch return error.FileTooBig;
        if (len > old) @memset(buf.items[old..], 0);
    }

    fn operate(ud: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const fs = me(ud);
        switch (op) {
            .file_read_streaming => |r| {
                const o = fs.openOf(r.file) orelse return .{ .file_read_streaming = error.NotOpenForReading };
                const buf = fs.files.getPtr(o.path) orelse return .{ .file_read_streaming = error.NotOpenForReading };
                if (o.pos >= buf.items.len) {
                    var want: usize = 0;
                    for (r.data) |d| want += d.len;
                    if (want > 0) return .{ .file_read_streaming = error.EndOfStream };
                    return .{ .file_read_streaming = 0 };
                }
                const n = readAt(buf.items, o.pos, r.data);
                o.pos += n;
                return .{ .file_read_streaming = n };
            },
            .file_write_streaming => |w| {
                const o = fs.openOf(w.file) orelse return .{ .file_write_streaming = error.NotOpenForWriting };
                const buf = fs.files.getPtr(o.path) orelse return .{ .file_write_streaming = error.NotOpenForWriting };
                const n = fs.writeAt(buf, o.pos, w.header, w.data, w.splat) catch |e| return .{ .file_write_streaming = e };
                o.pos += n;
                return .{ .file_write_streaming = n };
            },
            .device_io_control => unreachable,
            .net_receive => return .{ .net_receive = .{ error.NetworkDown, 0 } },
        }
    }

    fn now(ud: ?*anyopaque, _: Io.Clock) Io.Timestamp {
        return .{ .nanoseconds = me(ud).now_ns() };
    }
};

// ------------------------------------------------------------------ tests (native)

const testing = std.testing;

test "memfs: dirs, files, streams, positional, rename, delete" {
    var fs = MemFs.init(testing.allocator);
    defer fs.deinit();
    const io = fs.io();
    const cwd = Dir.cwd();
    try cwd.createDirPath(io, "Song.3daw/media");
    try cwd.createDirPath(io, "Song.3daw/media");
    try testing.expect(fs.dirs.contains("Song.3daw/media"));
    var d = try cwd.openDir(io, "Song.3daw", .{});
    defer d.close(io);
    try d.writeFile(io, .{ .sub_path = "project.json", .data = "{\"a\":1}" });
    const back = try cwd.readFileAlloc(io, "Song.3daw/./media/../project.json", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("{\"a\":1}", back);
    try cwd.access(io, "Song.3daw/project.json", .{});
    try testing.expectError(error.FileNotFound, cwd.access(io, "nope.txt", .{}));
    try testing.expectEqual(@as(u64, 7), (try cwd.statFile(io, "Song.3daw/project.json", .{})).size);
    try cwd.rename("Song.3daw/project.json", cwd, "Song.3daw/p2.json", io);
    try testing.expect(fs.get("Song.3daw/p2.json") != null);
    try cwd.deleteFile(io, "Song.3daw/p2.json");
    try testing.expect(fs.get("Song.3daw/p2.json") == null);
    // a big streamed write + read back through a file reader
    var big: [70000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i * 7);
    try fs.put("x/big.bin", &big);
    const rb = try cwd.readFileAlloc(io, "x/big.bin", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(rb);
    try testing.expectEqualSlices(u8, &big, rb);
    fs.clear("x");
    try testing.expect(fs.get("x/big.bin") == null);
}
