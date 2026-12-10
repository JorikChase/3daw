//! D111: AIFF and FLAC writers for the render dialog (WAV is wav.zig). Same quantiser as WAV
//! (round(x · 2^(bits−1)), clipped), so a render is the same samples in every container.
//!
//!   AIFF  16/24-bit big-endian PCM ("AIFF"); 32-bit float as AIFF-C "fl32".
//!   FLAC  16/24-bit, written from the spec (clean room): STREAMINFO with frame sizes and MD5,
//!         an explicit sample-rate code in every frame header (macOS's decoder wants both),
//!         fixed-blocksize frames of 4096, each channel a FIXED subframe of the best order 0–4
//!         with one Rice partition (or VERBATIM when that is smaller). No float in FLAC.
const std = @import("std");
const wav = @import("wav.zig");

pub const Format = wav.Format;

fn q(v: f32, bits: u5) i32 {
    const s: f64 = @floatFromInt(@as(u32, 1) << (bits - 1));
    const x = std.math.clamp(@as(f64, v) * s, -s, s - 1);
    return @intFromFloat(@round(x));
}

// ---------------------------------------------------------------- AIFF

/// 80-bit IEEE extended (AIFF's sample rate field), big-endian.
fn ext80(rate: u32) [10]u8 {
    var out: [10]u8 = @splat(0);
    if (rate == 0) return out;
    const e: u16 = 16383 + @as(u16, 31 - @clz(rate));
    const m: u64 = @as(u64, rate) << @intCast(32 + @clz(rate));
    std.mem.writeInt(u16, out[0..2], e, .big);
    std.mem.writeInt(u64, out[2..10], m, .big);
    return out;
}

pub fn writeAiff(gpa: std.mem.Allocator, chans: []const []const f32, rate: u32, fmt: Format) ![]u8 {
    const frames = if (chans.len == 0) 0 else chans[0].len;
    const nch = chans.len;
    const bps = fmt.bytes();
    const float = fmt == .f32;
    const data_len = frames * nch * bps;
    const name = "\x1532-bit floating point"; // pstring (21 chars + count = 22, even)
    const comm_len: usize = 18 + if (float) 4 + name.len else 0;
    const fver_len: usize = if (float) 12 else 0;
    const total = 12 + fver_len + 8 + comm_len + 16 + data_len;
    const buf = try gpa.alloc(u8, total);
    var w: usize = 0;
    const put = struct {
        fn b(dst: []u8, at: *usize, s: []const u8) void {
            @memcpy(dst[at.*..][0..s.len], s);
            at.* += s.len;
        }
        fn u32be(dst: []u8, at: *usize, v: u32) void {
            std.mem.writeInt(u32, dst[at.*..][0..4], v, .big);
            at.* += 4;
        }
        fn u16be(dst: []u8, at: *usize, v: u16) void {
            std.mem.writeInt(u16, dst[at.*..][0..2], v, .big);
            at.* += 2;
        }
    };
    put.b(buf, &w, "FORM");
    put.u32be(buf, &w, @intCast(total - 8));
    put.b(buf, &w, if (float) "AIFC" else "AIFF");
    if (float) {
        put.b(buf, &w, "FVER");
        put.u32be(buf, &w, 4);
        put.u32be(buf, &w, 0xA2805140); // AIFF-C version 1
    }
    put.b(buf, &w, "COMM");
    put.u32be(buf, &w, @intCast(comm_len));
    put.u16be(buf, &w, @intCast(nch));
    put.u32be(buf, &w, @intCast(frames));
    put.u16be(buf, &w, @intCast(bps * 8));
    put.b(buf, &w, &ext80(rate));
    if (float) {
        put.b(buf, &w, "fl32");
        put.b(buf, &w, name);
    }
    put.b(buf, &w, "SSND");
    put.u32be(buf, &w, @intCast(8 + data_len));
    put.u32be(buf, &w, 0);
    put.u32be(buf, &w, 0);
    for (0..frames) |i| for (chans) |c| switch (fmt) {
        .f32 => put.u32be(buf, &w, @bitCast(c[i])),
        .pcm16 => put.u16be(buf, &w, @bitCast(@as(i16, @intCast(q(c[i], 16))))),
        .pcm24 => {
            const u: u32 = @bitCast(q(c[i], 24));
            buf[w] = @truncate(u >> 16);
            buf[w + 1] = @truncate(u >> 8);
            buf[w + 2] = @truncate(u);
            w += 3;
        },
    };
    std.debug.assert(w == total);
    return buf;
}

// ---------------------------------------------------------------- FLAC

const BitW = struct {
    out: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    acc: u64 = 0,
    n: u6 = 0,

    fn bits(b: *BitW, v: u64, count: u7) !void {
        var left = count;
        while (left > 0) {
            const take: u6 = @intCast(@min(left, 32));
            left -= take;
            const part = (v >> @intCast(left)) & ((@as(u64, 1) << take) - 1);
            b.acc = (b.acc << take) | part;
            b.n += take;
            while (b.n >= 8) {
                b.n -= 8;
                try b.out.append(b.gpa, @truncate(b.acc >> b.n));
            }
        }
    }
    fn signed(b: *BitW, v: i64, count: u7) !void {
        try b.bits(@as(u64, @bitCast(v)) & ((@as(u64, 1) << @intCast(count)) - 1), count);
    }
    fn unary(b: *BitW, zeros: u64) !void {
        var z = zeros;
        while (z >= 32) : (z -= 32) try b.bits(0, 32);
        try b.bits(1, @intCast(z + 1));
    }
    fn alignByte(b: *BitW) !void {
        if (b.n > 0) try b.bits(0, 8 - @as(u7, b.n));
    }
};

fn crc8(d: []const u8) u8 {
    var c: u8 = 0;
    for (d) |x| {
        c ^= x;
        for (0..8) |_| c = if (c & 0x80 != 0) (c << 1) ^ 0x07 else c << 1;
    }
    return c;
}

fn crc16(d: []const u8) u16 {
    var c: u16 = 0;
    for (d) |x| {
        c ^= @as(u16, x) << 8;
        for (0..8) |_| c = if (c & 0x8000 != 0) (c << 1) ^ 0x8005 else c << 1;
    }
    return c;
}

/// Residual of the FIXED predictor of `order` at sample i (i ≥ order).
fn residual(x: []const i32, i: usize, order: usize) i64 {
    const a: i64 = x[i];
    return switch (order) {
        0 => a,
        1 => a - x[i - 1],
        2 => a - 2 * @as(i64, x[i - 1]) + x[i - 2],
        3 => a - 3 * @as(i64, x[i - 1]) + 3 * @as(i64, x[i - 2]) - x[i - 3],
        else => a - 4 * @as(i64, x[i - 1]) + 6 * @as(i64, x[i - 2]) - 4 * @as(i64, x[i - 3]) + x[i - 4],
    };
}

fn zig(r: i64) u64 {
    return if (r >= 0) @as(u64, @intCast(r)) * 2 else @as(u64, @intCast(-r)) * 2 - 1;
}

/// Bits of a FIXED subframe body (warm-up + residual) at its best Rice parameter.
fn fixedCost(x: []const i32, order: usize, bps: u7, k_out: *u5) u64 {
    var sum: u64 = 0;
    for (order..x.len) |i| sum += zig(residual(x, i, order));
    const n: u64 = x.len - order;
    const mean = if (n == 0) 0 else sum / n;
    var k: u5 = 0;
    while (k < 14 and (@as(u64, 1) << (k + 1)) <= mean + 1) k += 1;
    k_out.* = k;
    // cost at k (quotients + k + 1 bits per residual)
    var bits: u64 = 0;
    for (order..x.len) |i| bits += (zig(residual(x, i, order)) >> k) + 1 + k;
    return @as(u64, order) * bps + 6 + 4 + bits;
}

pub const flac_block = 4096;

/// Frame-header sample-rate code and the extra bits it needs (FLAC spec table).
fn rateCode(rate: u32) struct { code: u4, extra: u64 = 0, bits: u7 = 0 } {
    return switch (rate) {
        88_200 => .{ .code = 0b0001 },
        176_400 => .{ .code = 0b0010 },
        192_000 => .{ .code = 0b0011 },
        8_000 => .{ .code = 0b0100 },
        16_000 => .{ .code = 0b0101 },
        22_050 => .{ .code = 0b0110 },
        24_000 => .{ .code = 0b0111 },
        32_000 => .{ .code = 0b1000 },
        44_100 => .{ .code = 0b1001 },
        48_000 => .{ .code = 0b1010 },
        96_000 => .{ .code = 0b1011 },
        else => if (rate % 1000 == 0 and rate / 1000 < 256) .{ .code = 0b1100, .extra = rate / 1000, .bits = 8 } else if (rate < 65_536) .{ .code = 0b1101, .extra = rate, .bits = 16 } else if (rate % 10 == 0 and rate / 10 < 65_536) .{ .code = 0b1110, .extra = rate / 10, .bits = 16 } else .{ .code = 0 },
    };
}

pub fn writeFlac(gpa: std.mem.Allocator, chans: []const []const f32, rate: u32, fmt: Format) ![]u8 {
    if (fmt == .f32) return error.UnsupportedFormat;
    const bps: u7 = if (fmt == .pcm16) 16 else 24;
    const nch = chans.len;
    if (nch == 0 or nch > 8) return error.BadValue;
    const frames = chans[0].len;
    var bw: BitW = .{ .gpa = gpa };
    errdefer bw.out.deinit(gpa);
    try bw.out.appendSlice(gpa, "fLaC");
    // STREAMINFO (last metadata block)
    try bw.bits(1, 1);
    try bw.bits(0, 7);
    try bw.bits(34, 24);
    try bw.bits(flac_block, 16);
    try bw.bits(flac_block, 16);
    try bw.bits(0, 24);
    try bw.bits(0, 24);
    try bw.bits(rate, 20);
    try bw.bits(nch - 1, 3);
    try bw.bits(bps - 1, 5);
    try bw.bits(frames, 36);
    const md5_at = bw.out.items.len; // STREAMINFO's MD5, filled in at the end
    const sizes_at = md5_at - 14; // min / max frame size (STREAMINFO body + 4)
    try bw.bits(0, 64);
    try bw.bits(0, 64);
    var md5 = std.crypto.hash.Md5.init(.{});
    var min_fs: usize = std.math.maxInt(usize);
    var max_fs: usize = 0;
    const rc = rateCode(rate);
    const ints = try gpa.alloc(i32, flac_block);
    defer gpa.free(ints);
    var fi: u64 = 0;
    var at: usize = 0;
    while (at < frames) : (fi += 1) {
        const n = @min(flac_block, frames - at);
        const start = bw.out.items.len;
        try bw.bits(0b11111111111110, 14);
        try bw.bits(0, 1);
        try bw.bits(0, 1); // fixed blocksize
        try bw.bits(if (n == flac_block) 0b1100 else 0b0111, 4);
        try bw.bits(rc.code, 4);
        try bw.bits(nch - 1, 4); // independent channels
        try bw.bits(if (bps == 16) 0b100 else 0b110, 3);
        try bw.bits(0, 1);
        // frame number, UTF-8 style
        if (fi < 0x80) try bw.bits(fi, 8) else {
            var nb: u7 = 2;
            while (fi >= (@as(u64, 1) << @intCast(5 * nb + 1))) nb += 1;
            try bw.bits(((@as(u64, 0xFF) << @intCast(8 - nb)) & 0xFF) | (fi >> @intCast(6 * (nb - 1))), 8);
            var k: u7 = nb - 1;
            while (k > 0) {
                k -= 1;
                try bw.bits(0x80 | ((fi >> @intCast(6 * k)) & 0x3F), 8);
            }
        }
        if (n != flac_block) try bw.bits(n - 1, 16);
        if (rc.bits > 0) try bw.bits(rc.extra, rc.bits);
        try bw.bits(crc8(bw.out.items[start..]), 8);
        // MD5 of the samples: interleaved, little-endian, bps/8 bytes each
        for (0..n) |i| for (chans) |c| {
            var le: [4]u8 = undefined;
            std.mem.writeInt(i32, &le, q(c[at + i], @intCast(bps)), .little);
            md5.update(le[0 .. bps / 8]);
        };
        for (chans) |c| {
            const x = ints[0..n];
            for (x, c[at..][0..n]) |*d, v| d.* = q(v, @intCast(bps));
            var best_o: usize = 0;
            var best_k: u5 = 0;
            var best: u64 = std.math.maxInt(u64);
            for (0..5) |o| if (o < n) {
                var k: u5 = 0;
                const cost = fixedCost(x, o, bps, &k);
                if (cost < best) {
                    best = cost;
                    best_o = o;
                    best_k = k;
                }
            };
            try bw.bits(0, 1);
            if (best >= @as(u64, n) * bps) { // VERBATIM
                try bw.bits(0b000001, 6);
                try bw.bits(0, 1);
                for (x) |v| try bw.signed(v, bps);
                continue;
            }
            try bw.bits(0b001000 | best_o, 6);
            try bw.bits(0, 1);
            for (x[0..best_o]) |v| try bw.signed(v, bps);
            try bw.bits(0, 2); // Rice, 4-bit parameters
            try bw.bits(0, 4); // partition order 0
            try bw.bits(best_k, 4);
            for (best_o..n) |i| {
                const u = zig(residual(x, i, best_o));
                try bw.unary(u >> best_k);
                if (best_k > 0) try bw.bits(u & ((@as(u64, 1) << best_k) - 1), best_k);
            }
        }
        try bw.alignByte();
        try bw.bits(crc16(bw.out.items[start..]), 16);
        const fs = bw.out.items.len - start;
        min_fs = @min(min_fs, fs);
        max_fs = @max(max_fs, fs);
        at += n;
    }
    if (max_fs > 0) {
        std.mem.writeInt(u24, bw.out.items[sizes_at..][0..3], @intCast(@min(min_fs, 0xFFFFFF)), .big);
        std.mem.writeInt(u24, bw.out.items[sizes_at + 3 ..][0..3], @intCast(@min(max_fs, 0xFFFFFF)), .big);
    }
    md5.final(bw.out.items[md5_at..][0..16]);
    return bw.out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A reader for exactly the subset written above (the round-trip check).
const BitR = struct {
    d: []const u8,
    pos: usize = 0, // bits
    fn bits(r: *BitR, n: u7) u64 {
        var v: u64 = 0;
        for (0..n) |_| {
            const byte = r.d[r.pos >> 3];
            v = (v << 1) | ((byte >> @intCast(7 - (r.pos & 7))) & 1);
            r.pos += 1;
        }
        return v;
    }
    fn signed(r: *BitR, n: u7) i64 {
        const u = r.bits(n);
        const sh: u6 = @intCast(64 - @as(u7, n));
        return @as(i64, @bitCast(u << sh)) >> sh;
    }
};

fn decodeSubset(gpa: std.mem.Allocator, d: []const u8) ![][]i32 {
    var r: BitR = .{ .d = d, .pos = 32 };
    _ = r.bits(32);
    _ = r.bits(16 + 16 + 24 + 24 + 20);
    const nch: usize = @intCast(r.bits(3) + 1);
    const bps: u7 = @intCast(r.bits(5) + 1);
    const total: usize = @intCast(r.bits(36));
    _ = r.bits(64);
    _ = r.bits(64);
    const out = try gpa.alloc([]i32, nch);
    for (out) |*c| c.* = try gpa.alloc(i32, total);
    var at: usize = 0;
    while (at < total) {
        const fstart = r.pos / 8;
        try testing.expectEqual(@as(u64, 0b11111111111110), r.bits(14));
        _ = r.bits(2);
        const bsc = r.bits(4);
        try testing.expectEqual(@as(u64, 0b1010), r.bits(4)); // 48 kHz
        _ = r.bits(4 + 3 + 1);
        const b0 = r.bits(8);
        var extra: usize = 0;
        if (b0 >= 0xC0) {
            var m: u8 = @intCast(b0);
            while (m & 0x40 != 0) : (m <<= 1) extra += 1;
        }
        _ = r.bits(@intCast(8 * extra));
        const n: usize = if (bsc == 0b1100) flac_block else @intCast(r.bits(16) + 1);
        _ = r.bits(rateCode(48_000).bits);
        try testing.expectEqual(crc8(d[fstart .. r.pos / 8]), @as(u8, @intCast(r.bits(8))));
        for (out) |c| {
            _ = r.bits(1);
            const t = r.bits(6);
            _ = r.bits(1);
            const x = c[at..][0..n];
            if (t == 1) {
                for (x) |*v| v.* = @intCast(r.signed(bps));
                continue;
            }
            const o: usize = @intCast(t & 7);
            for (x[0..o]) |*v| v.* = @intCast(r.signed(bps));
            _ = r.bits(2 + 4);
            const k: u6 = @intCast(r.bits(4));
            for (o..n) |i| {
                var qq: u64 = 0;
                while (r.bits(1) == 0) qq += 1;
                const u = (qq << k) | r.bits(k);
                const res: i64 = if (u & 1 == 0) @intCast(u >> 1) else -@as(i64, @intCast(u >> 1)) - 1;
                // prediction from earlier samples only
                const p: i64 = switch (o) {
                    0 => 0,
                    1 => x[i - 1],
                    2 => 2 * @as(i64, x[i - 1]) - x[i - 2],
                    3 => 3 * @as(i64, x[i - 1]) - 3 * @as(i64, x[i - 2]) + x[i - 3],
                    else => 4 * @as(i64, x[i - 1]) - 6 * @as(i64, x[i - 2]) + 4 * @as(i64, x[i - 3]) - x[i - 4],
                };
                x[i] = @intCast(p + res);
            }
        }
        if (r.pos % 8 != 0) r.pos += 8 - r.pos % 8;
        const fend = r.pos / 8;
        try testing.expectEqual(crc16(d[fstart..fend]), @as(u16, @intCast(r.bits(16))));
        at += n;
    }
    return out;
}

test "FLAC round trip (own subset reader), 16 and 24 bit, odd length" {
    const gpa = testing.allocator;
    const n = flac_block * 2 + 1234;
    var ch: [2][]f32 = undefined;
    for (&ch, 0..) |*c, k| {
        c.* = try gpa.alloc(f32, n);
        var seed: u32 = @intCast(k + 1);
        for (c.*, 0..) |*v, i| {
            seed = seed *% 1664525 +% 1013904223;
            v.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(i)) * 0.01 * @as(f64, @floatFromInt(k + 1))) + 0.01 * (@as(f64, @floatFromInt(seed)) / 4294967296.0 - 0.5));
        }
        if (k == 1) @memset(c.*[100..300], 0);
    }
    defer for (ch) |c| gpa.free(c);
    for ([_]Format{ .pcm16, .pcm24 }) |fmt| {
        const bits: u5 = if (fmt == .pcm16) 16 else 24;
        const bytes = try writeFlac(gpa, &.{ ch[0], ch[1] }, 48_000, fmt);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("fLaC", bytes[0..4]);
        try testing.expect(bytes.len < n * 2 * @as(usize, bits / 8)); // it compresses
        const back = try decodeSubset(gpa, bytes);
        defer {
            for (back) |c| gpa.free(c);
            gpa.free(back);
        }
        for (0..2) |c| for (0..n) |i| try testing.expectEqual(q(ch[c][i], bits), back[c][i]);
    }
}

test "AIFF headers: 24-bit PCM and AIFF-C float" {
    const gpa = testing.allocator;
    const l = [_]f32{ 0.5, -0.5, 0.25 };
    const a = try writeAiff(gpa, &.{&l}, 44_100, .pcm24);
    defer gpa.free(a);
    try testing.expectEqualStrings("FORM", a[0..4]);
    try testing.expectEqualStrings("AIFF", a[8..12]);
    try testing.expectEqual(@as(u32, @intCast(a.len - 8)), std.mem.readInt(u32, a[4..8], .big));
    // 44100 Hz as 80-bit extended: 0x400E AC44 0000 0000 0000
    try testing.expectEqualSlices(u8, &.{ 0x40, 0x0E, 0xAC, 0x44, 0, 0, 0, 0, 0, 0 }, a[12 + 8 + 8 .. 12 + 8 + 18]);
    const f = try writeAiff(gpa, &.{ &l, &l }, 48_000, .f32);
    defer gpa.free(f);
    try testing.expectEqualStrings("AIFC", f[8..12]);
    try testing.expect(std.mem.indexOf(u8, f, "fl32") != null);
    const last = f[f.len - 4 ..];
    try testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.25))), std.mem.readInt(u32, last[0..4], .big));
}

test "FLAC STREAMINFO: frame sizes and MD5 filled in" {
    const gpa = testing.allocator;
    var l: [5000]f32 = undefined;
    for (&l, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(@as(f64, @floatFromInt(i)) * 0.05));
    const bytes = try writeFlac(gpa, &.{&l}, 44_100, .pcm16);
    defer gpa.free(bytes);
    const min_fs = std.mem.readInt(u24, bytes[12..15], .big);
    const max_fs = std.mem.readInt(u24, bytes[15..18], .big);
    try testing.expect(min_fs > 0 and max_fs >= min_fs);
    var md5 = std.crypto.hash.Md5.init(.{});
    for (l) |v| {
        var le: [2]u8 = undefined;
        std.mem.writeInt(i16, &le, @intCast(q(v, 16)), .little);
        md5.update(&le);
    }
    var want: [16]u8 = undefined;
    md5.final(&want);
    try testing.expectEqualSlices(u8, &want, bytes[26..42]);
}
