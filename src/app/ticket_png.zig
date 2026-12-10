//! Ticket screenshots: the window's PNG (ui/png.zig writes stored, uncompressed deflate; ~20 MB at
//! 2x) is decoded, box-downsampled and re-encoded with real deflate (std.compress.flate, zlib) so
//! a ticket carries a ~100-400 KB image.
const std = @import("std");
const flate = std.compress.flate;

pub const Image = struct { w: u32, h: u32, rgba: []u8 };

/// Decode a PNG written by ui/png.zig (8-bit RGBA, filter 0, stored deflate blocks).
pub fn decodeStored(a: std.mem.Allocator, png: []const u8) !Image {
    if (png.len < 8 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
    var i: usize = 8;
    var w: u32 = 0;
    var h: u32 = 0;
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    while (i + 8 <= png.len) {
        const n = std.mem.readInt(u32, png[i..][0..4], .big);
        const tag = png[i + 4 ..][0..4];
        if (i + 12 + n > png.len) return error.Truncated;
        const body = png[i + 8 ..][0..n];
        if (std.mem.eql(u8, tag, "IHDR")) {
            w = std.mem.readInt(u32, body[0..4], .big);
            h = std.mem.readInt(u32, body[4..8], .big);
            if (body[8] != 8 or body[9] != 6) return error.Unsupported;
        } else if (std.mem.eql(u8, tag, "IDAT")) try z.appendSlice(a, body);
        i += 12 + n;
    }
    // zlib header (2) + stored blocks: [BFINAL/BTYPE byte][LEN u16][NLEN u16][data]
    const raw_len = (@as(usize, w) * 4 + 1) * h;
    var raw = try a.alloc(u8, raw_len);
    errdefer a.free(raw);
    var o: usize = 0;
    var p: usize = 2;
    while (p < z.items.len and o < raw_len) {
        const hdr = z.items[p];
        if ((hdr >> 1) & 3 != 0) return error.NotStored;
        const len = std.mem.readInt(u16, z.items[p + 1 ..][0..2], .little);
        p += 5;
        @memcpy(raw[o..][0..len], z.items[p..][0..len]);
        o += len;
        p += len;
        if (hdr & 1 == 1) break;
    }
    if (o != raw_len) return error.Truncated;
    const rgba = try a.alloc(u8, @as(usize, w) * h * 4);
    for (0..h) |y| {
        if (raw[y * (w * 4 + 1)] != 0) return error.Unsupported; // filter 0 only
        @memcpy(rgba[y * w * 4 ..][0 .. w * 4], raw[y * (w * 4 + 1) + 1 ..][0 .. w * 4]);
    }
    a.free(raw);
    return .{ .w = w, .h = h, .rgba = rgba };
}

pub fn downsample(a: std.mem.Allocator, img: Image, k: u32) !Image {
    if (k <= 1) return .{ .w = img.w, .h = img.h, .rgba = try a.dupe(u8, img.rgba) };
    const W = img.w / k;
    const H = img.h / k;
    const out = try a.alloc(u8, @as(usize, W) * H * 4);
    for (0..H) |Y| for (0..W) |X| {
        var acc = [4]u32{ 0, 0, 0, 0 };
        for (0..k) |dy| for (0..k) |dx| {
            const o = ((Y * k + dy) * img.w + X * k + dx) * 4;
            for (0..4) |c| acc[c] += img.rgba[o + c];
        };
        for (0..4) |c| out[(Y * W + X) * 4 + c] = @intCast(acc[c] / (k * k));
    };
    return .{ .w = W, .h = H, .rgba = out };
}

/// RGBA -> PNG with filter 1 (Sub) per row and zlib deflate.
pub fn encode(a: std.mem.Allocator, img: Image) ![]u8 {
    const stride = img.w * 4;
    const raw = try a.alloc(u8, (stride + 1) * img.h);
    defer a.free(raw);
    for (0..img.h) |y| {
        const row = img.rgba[y * stride ..][0..stride];
        const dst = raw[y * (stride + 1) ..][0 .. stride + 1];
        dst[0] = 1;
        for (0..stride) |x| dst[1 + x] = row[x] -% (if (x >= 4) row[x - 4] else 0);
    }
    var zout = try std.Io.Writer.Allocating.initCapacity(a, 64 * 1024); // Compress needs a buffer
    defer zout.deinit();
    const win = try a.alloc(u8, flate.max_window_len);
    defer a.free(win);
    var c = try flate.Compress.init(&zout.writer, win, .zlib, .default);
    try c.writer.writeAll(raw);
    try c.finish();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.w, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.h, .big);
    ihdr[8] = 8;
    ihdr[9] = 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(a, &out, "IHDR", &ihdr);
    try chunk(a, &out, "IDAT", zout.written());
    try chunk(a, &out, "IEND", "");
    return out.toOwnedSlice(a);
}

fn chunk(a: std.mem.Allocator, out: *std.ArrayList(u8), tag: *const [4]u8, data: []const u8) !void {
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, @intCast(data.len), .big);
    try out.appendSlice(a, &n);
    try out.appendSlice(a, tag);
    try out.appendSlice(a, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    std.mem.writeInt(u32, &n, crc.final(), .big);
    try out.appendSlice(a, &n);
}

/// The window PNG -> a ticket PNG at most `max_w` wide (2x screens become 1x).
pub fn forTicket(a: std.mem.Allocator, png: []const u8, max_w: u32) ![]u8 {
    const img = try decodeStored(a, png);
    defer a.free(img.rgba);
    var k: u32 = 1;
    while (img.w / k > max_w) k += 1;
    const small = try downsample(a, img, k);
    defer a.free(small.rgba);
    return encode(a, small);
}

test "stored PNG -> smaller deflated PNG" {
    const a = std.testing.allocator;
    const W = 64;
    const H = 40;
    var px: [W * H * 4]u8 = undefined;
    for (0..H) |y| for (0..W) |x| {
        const o = (y * W + x) * 4;
        px[o] = @intCast(x * 4);
        px[o + 1] = @intCast(y * 6);
        px[o + 2] = 128;
        px[o + 3] = 255;
    };
    // a stored PNG like ui/png.zig writes
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (0..H) |y| {
        try raw.append(a, 0);
        try raw.appendSlice(a, px[y * W * 4 ..][0 .. W * 4]);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x01, 1 });
    var l: [4]u8 = undefined;
    std.mem.writeInt(u16, l[0..2], @intCast(raw.items.len), .little);
    std.mem.writeInt(u16, l[2..4], ~@as(u16, @intCast(raw.items.len)), .little);
    try z.appendSlice(a, &l);
    try z.appendSlice(a, raw.items);
    try z.appendSlice(a, &.{ 0, 0, 0, 0 });
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(a);
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var ihdr = [_]u8{ 0, 0, 0, W, 0, 0, 0, H, 8, 6, 0, 0, 0 };
    try chunk(a, &png, "IHDR", &ihdr);
    try chunk(a, &png, "IDAT", z.items);
    try chunk(a, &png, "IEND", "");

    const img = try decodeStored(a, png.items);
    defer a.free(img.rgba);
    try std.testing.expectEqualSlices(u8, &px, img.rgba);
    const out = try forTicket(a, png.items, 32);
    defer a.free(out);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", out[0..8]);
    try std.testing.expectEqual(@as(u32, 32), std.mem.readInt(u32, out[16..20], .big));
    try std.testing.expect(out.len < png.items.len);
}
