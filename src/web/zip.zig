//! ZIP for the web build's Save / Open (docs/web/README.md). A desktop project is a folder
//! (`Song.3daw/project.json` + `media/`); a browser downloads one file, so Save writes the folder
//! as a .zip (stored, CRC-32) that unzips to a folder the desktop app opens. Open reads stored
//! and deflated entries (what Finder's "Compress" makes) into the MemFs.
const std = @import("std");
const MemFs = @import("memfs.zig").MemFs;

fn put16(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try out.appendSlice(gpa, &b);
}
fn put32(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

/// Every file under `folder` in `fs`, as a zip whose entries start with the folder's basename.
pub fn write(gpa: std.mem.Allocator, fs: *const MemFs, folder: []const u8) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var it = fs.files.keyIterator();
    while (it.next()) |k| if (std.mem.startsWith(u8, k.*, folder) and k.len > folder.len and k.*[folder.len] == '/') try names.append(gpa, k.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const strip = if (std.mem.lastIndexOfScalar(u8, folder, '/')) |i| i + 1 else 0;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var central: std.ArrayList(u8) = .empty;
    defer central.deinit(gpa);
    for (names.items) |name| {
        const data = fs.files.getPtr(name).?.items;
        const zname = name[strip..];
        const crc = std.hash.Crc32.hash(data);
        const off: u32 = @intCast(out.items.len);
        try put32(&out, gpa, 0x04034b50);
        try put16(&out, gpa, 20); // version needed
        try put16(&out, gpa, 0x0800); // UTF-8 names
        try put16(&out, gpa, 0); // stored
        try put16(&out, gpa, 0);
        try put16(&out, gpa, 0x21); // 1980-01-01
        try put32(&out, gpa, crc);
        try put32(&out, gpa, @intCast(data.len));
        try put32(&out, gpa, @intCast(data.len));
        try put16(&out, gpa, @intCast(zname.len));
        try put16(&out, gpa, 0);
        try out.appendSlice(gpa, zname);
        try out.appendSlice(gpa, data);
        try put32(&central, gpa, 0x02014b50);
        try put16(&central, gpa, 0x0314); // made by: unix, 2.0
        try put16(&central, gpa, 20);
        try put16(&central, gpa, 0x0800);
        try put16(&central, gpa, 0);
        try put16(&central, gpa, 0);
        try put16(&central, gpa, 0x21);
        try put32(&central, gpa, crc);
        try put32(&central, gpa, @intCast(data.len));
        try put32(&central, gpa, @intCast(data.len));
        try put16(&central, gpa, @intCast(zname.len));
        try put16(&central, gpa, 0);
        try put16(&central, gpa, 0);
        try put16(&central, gpa, 0);
        try put16(&central, gpa, 0);
        try put32(&central, gpa, 0o100644 << 16);
        try put32(&central, gpa, off);
        try central.appendSlice(gpa, zname);
    }
    const cd_off: u32 = @intCast(out.items.len);
    try out.appendSlice(gpa, central.items);
    try put32(&out, gpa, 0x06054b50);
    try put16(&out, gpa, 0);
    try put16(&out, gpa, 0);
    try put16(&out, gpa, @intCast(names.items.len));
    try put16(&out, gpa, @intCast(names.items.len));
    try put32(&out, gpa, @intCast(central.items.len));
    try put32(&out, gpa, cd_off);
    try put16(&out, gpa, 0);
    return out.toOwnedSlice(gpa);
}

fn rd16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn rd32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// Extracts every entry into `fs` under `dest`. Returns the folder holding `project.json`
/// (or `.als`), owned, e.g. "dest/Song.3daw"; "" when there is none.
pub fn read(gpa: std.mem.Allocator, fs: *MemFs, bytes: []const u8, dest: []const u8) ![]u8 {
    if (bytes.len < 22) return error.BadZip;
    var eocd: usize = bytes.len - 22;
    while (rd32(bytes, eocd) != 0x06054b50) {
        if (eocd == 0 or bytes.len - eocd > 22 + 65535) return error.BadZip;
        eocd -= 1;
    }
    const n = rd16(bytes, eocd + 10);
    var at: usize = rd32(bytes, eocd + 16);
    var root: ?[]u8 = null;
    errdefer if (root) |r| gpa.free(r);
    for (0..n) |_| {
        if (at + 46 > bytes.len or rd32(bytes, at) != 0x02014b50) return error.BadZip;
        const method = rd16(bytes, at + 10);
        const csize = rd32(bytes, at + 20);
        const usize_ = rd32(bytes, at + 24);
        const nlen = rd16(bytes, at + 28);
        const xlen = rd16(bytes, at + 30);
        const clen = rd16(bytes, at + 32);
        const loc = rd32(bytes, at + 42);
        const name = bytes[at + 46 ..][0..nlen];
        at += 46 + nlen + xlen + clen;
        if (name.len == 0 or name[name.len - 1] == '/' or std.mem.startsWith(u8, name, "__MACOSX/")) continue;
        if (loc + 30 > bytes.len) return error.BadZip;
        const data_at = loc + 30 + rd16(bytes, loc + 26) + rd16(bytes, loc + 28);
        if (data_at + csize > bytes.len) return error.BadZip;
        const comp = bytes[data_at..][0..csize];
        var path_buf: [1024]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dest, name });
        switch (method) {
            0 => try fs.put(path, comp),
            8 => {
                const out = try gpa.alloc(u8, usize_);
                defer gpa.free(out);
                var in: std.Io.Reader = .fixed(comp);
                var window: [std.compress.flate.max_window_len]u8 = undefined;
                var d: std.compress.flate.Decompress = .init(&in, .raw, &window);
                d.reader.readSliceAll(out) catch return error.BadZip;
                try fs.put(path, out);
            },
            else => return error.UnsupportedZipMethod,
        }
        const base = std.fs.path.basename(name);
        if (root == null and (std.mem.eql(u8, base, "project.json") or std.ascii.endsWithIgnoreCase(base, ".als"))) {
            const dir = std.fs.path.dirname(path) orelse dest;
            root = try gpa.dupe(u8, dir);
        }
    }
    return root orelse try gpa.dupe(u8, "");
}
