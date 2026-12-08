//! WAV read/write. Read: PCM 8/16/24/32-bit int, IEEE float 32/64, WAVE_FORMAT_EXTENSIBLE,
//! any channel count, any rate. Write: 16- or 24-bit PCM or 32-bit float. Not for the audio thread.
const std = @import("std");
const Io = std.Io;

pub const Format = enum {
    pcm24,
    f32,
    /// docs/export.md: 16-bit PCM (dither is the exporter's job; this rounds and clips).
    pcm16,

    pub fn bytes(f: Format) usize {
        return switch (f) {
            .pcm16 => 2,
            .pcm24 => 3,
            .f32 => 4,
        };
    }
};

/// Decoded audio: deinterleaved f32 channels, owned.
pub const Audio = struct {
    sample_rate: u32,
    channels: [][]f32,
    /// What the file held (informative).
    src_bits: u16 = 32,
    src_float: bool = true,

    pub fn frames(a: *const Audio) usize {
        return if (a.channels.len == 0) 0 else a.channels[0].len;
    }

    pub fn deinit(a: *Audio, gpa: std.mem.Allocator) void {
        for (a.channels) |c| gpa.free(c);
        gpa.free(a.channels);
        a.* = undefined;
    }
};

pub const ReadError = error{ NotWav, BadFmt, NoData, UnsupportedFormat, UnsupportedBits } || std.mem.Allocator.Error;

fn rd16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn rd32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

pub const Info = struct { tag: u16, channels: u16, rate: u32, bits: u16, data: []const u8 };

/// Parse headers only; `data` points into `bytes`.
pub fn info(bytes: []const u8) ReadError!Info {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var pos: usize = 12;
    var r: Info = .{ .tag = 0, .channels = 0, .rate = 0, .bits = 0, .data = &.{} };
    var have_fmt = false;
    var have_data = false;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos .. pos + 4];
        const len = rd32(bytes[pos + 4 ..]);
        const body = bytes[pos + 8 .. @min(bytes.len, pos + 8 + @as(usize, len))];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (body.len < 16) return error.BadFmt;
            r.tag = rd16(body);
            r.channels = rd16(body[2..]);
            r.rate = rd32(body[4..]);
            r.bits = rd16(body[14..]);
            if (r.tag == 0xFFFE) {
                if (body.len < 26) return error.BadFmt;
                r.tag = rd16(body[24..]); // SubFormat GUID's first 2 bytes
            }
            have_fmt = true;
        } else if (std.mem.eql(u8, id, "data")) {
            r.data = body; // a truncated file (len past EOF) still reads what is there
            have_data = true;
        }
        pos = pos + 8 + @as(usize, len) + (len & 1);
    }
    if (!have_fmt or r.channels == 0 or r.rate == 0 or r.bits == 0) return error.BadFmt;
    if (!have_data) return error.NoData;
    return r;
}

/// Decode a whole WAV file held in memory.
pub fn read(gpa: std.mem.Allocator, bytes: []const u8) ReadError!Audio {
    const h = try info(bytes);
    const bps: usize = (h.bits + 7) / 8;
    switch (h.tag) {
        1 => if (h.bits != 8 and h.bits != 16 and h.bits != 24 and h.bits != 32) return error.UnsupportedBits,
        3 => if (h.bits != 32 and h.bits != 64) return error.UnsupportedBits,
        else => return error.UnsupportedFormat,
    }
    const nch: usize = h.channels;
    const frame = bps * nch;
    const n = h.data.len / frame;
    const chans = try gpa.alloc([]f32, nch);
    var done: usize = 0;
    errdefer {
        for (chans[0..done]) |c| gpa.free(c);
        gpa.free(chans);
    }
    while (done < nch) : (done += 1) chans[done] = try gpa.alloc(f32, n);
    const d = h.data;
    for (0..n) |i| {
        for (0..nch) |c| {
            const s = d[i * frame + c * bps ..];
            chans[c][i] = switch (h.tag) {
                1 => switch (h.bits) {
                    8 => (@as(f32, @floatFromInt(s[0])) - 128.0) / 128.0,
                    16 => @as(f32, @floatFromInt(@as(i16, @bitCast(rd16(s))))) / 32768.0,
                    24 => @as(f32, @floatFromInt(@as(i32, @bitCast((@as(u32, s[0]) << 8) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 24))) >> 8)) / 8388608.0,
                    32 => @floatCast(@as(f64, @floatFromInt(@as(i32, @bitCast(rd32(s))))) / 2147483648.0),
                    else => unreachable,
                },
                3 => if (h.bits == 32) @bitCast(rd32(s)) else @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, s[0..8], .little)))),
                else => unreachable,
            };
        }
    }
    return .{ .sample_rate = h.rate, .channels = chans, .src_bits = h.bits, .src_float = h.tag == 3 };
}

/// Read a WAV file from disk.
pub fn readFile(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !Audio {
    const bytes = try dir.readFileAlloc(io, path, gpa, .limited(@min(4 << 30, std.math.maxInt(usize))));
    defer gpa.free(bytes);
    return read(gpa, bytes);
}

pub const header_len = 44;

/// 44-byte canonical header for `frames` frames. Used by `write` and by streaming writers
/// (record thread) that patch the sizes when the take ends.
pub fn header(fmt: Format, channels: u16, rate: u32, frames: u64) [header_len]u8 {
    const bps: u32 = @intCast(fmt.bytes());
    const data_len64 = frames * channels * bps;
    const data_len: u32 = @intCast(@min(data_len64, std.math.maxInt(u32) - 36));
    var h: [header_len]u8 = undefined;
    @memcpy(h[0..4], "RIFF");
    std.mem.writeInt(u32, h[4..8], 36 + data_len, .little);
    @memcpy(h[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, h[16..20], 16, .little);
    std.mem.writeInt(u16, h[20..22], if (fmt == .f32) 3 else 1, .little);
    std.mem.writeInt(u16, h[22..24], channels, .little);
    std.mem.writeInt(u32, h[24..28], rate, .little);
    std.mem.writeInt(u32, h[28..32], rate * channels * bps, .little);
    std.mem.writeInt(u16, h[32..34], @intCast(channels * bps), .little);
    std.mem.writeInt(u16, h[34..36], @intCast(bps * 8), .little);
    @memcpy(h[36..40], "data");
    std.mem.writeInt(u32, h[40..44], data_len, .little);
    return h;
}

/// f32 → 24-bit little-endian, rounded, clipped to full scale (no dither in M1).
pub inline fn put24(dst: *[3]u8, v: f32) void {
    const x = std.math.clamp(@as(f64, v) * 8388608.0, -8388608.0, 8388607.0);
    const i: i32 = @intFromFloat(@round(x));
    const u: u32 = @bitCast(i);
    dst.* = .{ @truncate(u), @truncate(u >> 8), @truncate(u >> 16) };
}

/// f32 → 16-bit little-endian, rounded, clipped to full scale.
pub inline fn put16(dst: *[2]u8, v: f32) void {
    const x = std.math.clamp(@as(f64, v) * 32768.0, -32768.0, 32767.0);
    const i: i16 = @intFromFloat(@round(x));
    std.mem.writeInt(i16, dst, i, .little);
}

/// Encode interleaved frames of `chans` into `out` (len = frames * channels * bps).
pub fn encodeFrames(fmt: Format, chans: []const []const f32, start: usize, n: usize, out: []u8) void {
    const nch = chans.len;
    switch (fmt) {
        .pcm24 => for (0..n) |i| for (chans, 0..) |c, k| put24(out[(i * nch + k) * 3 ..][0..3], c[start + i]),
        .f32 => for (0..n) |i| for (chans, 0..) |c, k| std.mem.writeInt(u32, out[(i * nch + k) * 4 ..][0..4], @bitCast(c[start + i]), .little),
        .pcm16 => for (0..n) |i| for (chans, 0..) |c, k| put16(out[(i * nch + k) * 2 ..][0..2], c[start + i]),
    }
}

/// Encode deinterleaved channels into a complete WAV file in memory.
pub fn write(gpa: std.mem.Allocator, chans: []const []const f32, rate: u32, fmt: Format) ![]u8 {
    const frames = if (chans.len == 0) 0 else chans[0].len;
    for (chans) |c| std.debug.assert(c.len == frames);
    const bps: usize = fmt.bytes();
    const buf = try gpa.alloc(u8, header_len + frames * chans.len * bps);
    buf[0..header_len].* = header(fmt, @intCast(chans.len), rate, frames);
    encodeFrames(fmt, chans, 0, frames, buf[header_len..]);
    return buf;
}

pub fn writeFile(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, chans: []const []const f32, rate: u32, fmt: Format) !void {
    const bytes = try write(gpa, chans, rate, fmt);
    defer gpa.free(bytes);
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn makeInt(gpa: std.mem.Allocator, bits: u16, ext: bool, frames: []const [2]i32) ![]u8 {
    const bps: usize = bits / 8;
    const fmt_len: u32 = if (ext) 40 else 16;
    const data_len: u32 = @intCast(frames.len * 2 * bps);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    try list.appendSlice(gpa, "RIFF");
    try list.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, 4 + 8 + fmt_len + 8 + data_len + 10)));
    try list.appendSlice(gpa, "WAVE");
    // an unknown chunk first (odd length → pad byte) to exercise chunk walking
    try list.appendSlice(gpa, "junk");
    try list.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, 1)));
    try list.appendSlice(gpa, &.{ 0xAA, 0 });
    try list.appendSlice(gpa, "fmt ");
    try list.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, fmt_len)));
    var fmt: [40]u8 = @splat(0);
    std.mem.writeInt(u16, fmt[0..2], if (ext) 0xFFFE else 1, .little);
    std.mem.writeInt(u16, fmt[2..4], 2, .little);
    std.mem.writeInt(u32, fmt[4..8], 44100, .little);
    std.mem.writeInt(u16, fmt[14..16], bits, .little);
    if (ext) std.mem.writeInt(u16, fmt[24..26], 1, .little);
    try list.appendSlice(gpa, fmt[0..fmt_len]);
    try list.appendSlice(gpa, "data");
    try list.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, data_len)));
    for (frames) |f| for (f) |v| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(i32, &b, v, .little);
        try list.appendSlice(gpa, b[0..bps]);
    };
    return list.toOwnedSlice(gpa);
}

test "read 16/24/32-bit int, plain and extensible" {
    const gpa = testing.allocator;
    const cases = [_]struct { bits: u16, full: i32 }{ .{ .bits = 16, .full = 32768 }, .{ .bits = 24, .full = 8388608 }, .{ .bits = 32, .full = std.math.minInt(i32) } };
    for (cases) |cs| for ([_]bool{ false, true }) |ext| {
        const half: i32 = if (cs.bits == 32) 1 << 30 else @divExact(cs.full, 2);
        const neg_full: i32 = if (cs.bits == 32) std.math.minInt(i32) else -cs.full;
        const bytes = try makeInt(gpa, cs.bits, ext, &.{ .{ half, -half }, .{ neg_full, 0 } });
        defer gpa.free(bytes);
        var a = try read(gpa, bytes);
        defer a.deinit(gpa);
        try testing.expectEqual(@as(u32, 44100), a.sample_rate);
        try testing.expectEqual(@as(usize, 2), a.channels.len);
        try testing.expectEqual(@as(usize, 2), a.frames());
        try testing.expectEqual(@as(f32, 0.5), a.channels[0][0]);
        try testing.expectEqual(@as(f32, -0.5), a.channels[1][0]);
        try testing.expectEqual(@as(f32, -1), a.channels[0][1]);
        try testing.expectEqual(cs.bits, a.src_bits);
    };
}

test "write/read round trip: f32 exact, 24-bit within 1 LSB, mono" {
    const gpa = testing.allocator;
    var l: [1000]f32 = undefined;
    var r: [1000]f32 = undefined;
    for (&l, &r, 0..) |*a, *b, i| {
        const t: f32 = @floatFromInt(i);
        a.* = 0.9 * @sin(t * 0.01);
        b.* = -0.3 * @cos(t * 0.37);
    }
    for ([_]Format{ .f32, .pcm24 }) |fmt| {
        const bytes = try write(gpa, &.{ &l, &r }, 96000, fmt);
        defer gpa.free(bytes);
        var a = try read(gpa, bytes);
        defer a.deinit(gpa);
        try testing.expectEqual(@as(u32, 96000), a.sample_rate);
        for (l, r, a.channels[0], a.channels[1]) |x, y, p, q| {
            if (fmt == .f32) {
                try testing.expectEqual(x, p);
                try testing.expectEqual(y, q);
            } else {
                try testing.expect(@abs(x - p) <= 0.6 / 8388608.0);
                try testing.expect(@abs(y - q) <= 0.6 / 8388608.0);
            }
        }
    }
    const mono = try write(gpa, &.{&l}, 22050, .pcm24);
    defer gpa.free(mono);
    var m = try read(gpa, mono);
    defer m.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), m.channels.len);
    try testing.expectEqual(@as(usize, 1000), m.frames());
}

test "24-bit clips at full scale; garbage is rejected" {
    var b: [3]u8 = undefined;
    put24(&b, 2.0);
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0x7F }, &b);
    put24(&b, -2.0);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x80 }, &b);
    try testing.expectError(error.NotWav, read(testing.allocator, "hello world, not a wav"));
}

test "file round trip through a tmp dir" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const x = [_]f32{ 0.25, -0.25, 0.125 };
    try writeFile(gpa, testing.io, tmp.dir, "a.wav", &.{&x}, 48000, .f32);
    var a = try readFile(gpa, testing.io, tmp.dir, "a.wav");
    defer a.deinit(gpa);
    try testing.expectEqualSlices(f32, &x, a.channels[0]);
}
