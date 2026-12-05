//! Tiny PNG writer (stored deflate blocks, no compression) for framebuffer screenshots.
const std = @import("std");

pub fn encodeRgba(alloc: std.mem.Allocator, w: u32, h: u32, rgba: []const u8) ![]u8 {
    const raw_len = (w * 4 + 1) * h;
    const raw = try alloc.alloc(u8, raw_len);
    defer alloc.free(raw);
    for (0..h) |y| {
        raw[y * (w * 4 + 1)] = 0;
        @memcpy(raw[y * (w * 4 + 1) + 1 ..][0 .. w * 4], rgba[y * w * 4 ..][0 .. w * 4]);
    }
    const nblocks = (raw_len + 65534) / 65535;
    const zlen = 2 + raw_len + nblocks * 5 + 4;
    const total = 8 + (12 + 13) + (12 + zlen) + 12;
    const out = try alloc.alloc(u8, total);
    var i: usize = 0;
    const put = struct {
        fn bytes(o: []u8, idx: *usize, b: []const u8) void {
            @memcpy(o[idx.*..][0..b.len], b);
            idx.* += b.len;
        }
        fn be32(o: []u8, idx: *usize, v: u32) void {
            std.mem.writeInt(u32, o[idx.*..][0..4], v, .big);
            idx.* += 4;
        }
    };
    put.bytes(out, &i, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    // IHDR
    put.be32(out, &i, 13);
    const ihdr_start = i;
    put.bytes(out, &i, "IHDR");
    put.be32(out, &i, w);
    put.be32(out, &i, h);
    put.bytes(out, &i, &.{ 8, 6, 0, 0, 0 });
    put.be32(out, &i, std.hash.Crc32.hash(out[ihdr_start..i]));
    // IDAT
    put.be32(out, &i, @intCast(zlen));
    const idat_start = i;
    put.bytes(out, &i, "IDAT");
    put.bytes(out, &i, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw_len) {
        const n: u16 = @intCast(@min(65535, raw_len - off));
        const last: u8 = if (off + n == raw_len) 1 else 0;
        out[i] = last;
        std.mem.writeInt(u16, out[i + 1 ..][0..2], n, .little);
        std.mem.writeInt(u16, out[i + 3 ..][0..2], ~n, .little);
        i += 5;
        put.bytes(out, &i, raw[off..][0..n]);
        off += n;
    }
    put.be32(out, &i, std.hash.Adler32.hash(raw));
    put.be32(out, &i, std.hash.Crc32.hash(out[idat_start..i]));
    // IEND
    put.be32(out, &i, 0);
    const iend_start = i;
    put.bytes(out, &i, "IEND");
    put.be32(out, &i, std.hash.Crc32.hash(out[iend_start..i]));
    return out[0..i];
}
