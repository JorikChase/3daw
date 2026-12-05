//! Minimal PNG encoder (RGBA8, filter 0, zlib "stored" blocks — no compression).
//! Good enough for screenshots in an experiment; the real app should use a fast
//! deflate (std.compress.flate) or hand the GPU readback to a encoder thread.
const std = @import("std");

pub fn encodeRgba(gpa: std.mem.Allocator, w: u32, h: u32, rgba: []const u8) ![]u8 {
    std.debug.assert(rgba.len == @as(usize, w) * h * 4);
    // Raw scanlines: 1 filter byte + row.
    const row = @as(usize, w) * 4 + 1;
    const raw = try gpa.alloc(u8, row * h);
    defer gpa.free(raw);
    for (0..h) |y| {
        raw[y * row] = 0;
        @memcpy(raw[y * row + 1 ..][0 .. row - 1], rgba[y * (row - 1) ..][0 .. row - 1]);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(gpa, &out, "IHDR", &ihdr);

    // zlib stream with stored deflate blocks.
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw.len) {
        const n = @min(raw.len - off, 65535);
        const final: u8 = if (off + n == raw.len) 1 else 0;
        try z.append(gpa, final);
        var len: [4]u8 = undefined;
        std.mem.writeInt(u16, len[0..2], @intCast(n), .little);
        std.mem.writeInt(u16, len[2..4], ~@as(u16, @intCast(n)), .little);
        try z.appendSlice(gpa, &len);
        try z.appendSlice(gpa, raw[off..][0..n]);
        off += n;
    }
    var ad: [4]u8 = undefined;
    std.mem.writeInt(u32, &ad, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(gpa, &ad);
    try chunk(gpa, &out, "IDAT", z.items);
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), tag: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, tag);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(gpa, &c);
}

test "png header" {
    const px = [_]u8{ 255, 0, 0, 255 } ** 4;
    const png = try encodeRgba(std.testing.allocator, 2, 2, &px);
    defer std.testing.allocator.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
}
