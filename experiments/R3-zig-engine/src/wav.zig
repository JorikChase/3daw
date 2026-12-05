//! Minimal WAV reader/writer (PCM 16/24/32, float32, WAVE_FORMAT_EXTENSIBLE). Main thread only.
const std = @import("std");

pub const Clip = struct {
    /// Mono, at `rate`.
    samples: []f32,
    rate: u32,
    src_channels: u16,
    src_bits: u16,
};

fn rd16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn rd32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

pub fn parse(gpa: std.mem.Allocator, data: []const u8) !Clip {
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) return error.NotWav;
    var pos: usize = 12;
    var fmt_tag: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    var pcm: ?[]const u8 = null;
    while (pos + 8 <= data.len) {
        const id = data[pos .. pos + 4];
        const len = rd32(data[pos + 4 ..]);
        const body_end = @min(data.len, pos + 8 + len);
        const body = data[pos + 8 .. body_end];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (body.len < 16) return error.BadFmt;
            fmt_tag = rd16(body);
            channels = rd16(body[2..]);
            rate = rd32(body[4..]);
            bits = rd16(body[14..]);
            if (fmt_tag == 0xFFFE and body.len >= 26) fmt_tag = rd16(body[24..]); // SubFormat GUID's first 2 bytes
        } else if (std.mem.eql(u8, id, "data")) {
            pcm = body;
        }
        pos = pos + 8 + len + (len & 1);
    }
    const raw = pcm orelse return error.NoData;
    if (channels == 0 or rate == 0) return error.BadFmt;
    const bps: usize = bits / 8;
    const frame = bps * channels;
    const frames = raw.len / frame;
    const out = try gpa.alloc(f32, frames);
    for (0..frames) |i| {
        var acc: f32 = 0;
        for (0..channels) |c| {
            const s = raw[i * frame + c * bps ..];
            const v: f32 = switch (fmt_tag) {
                1 => switch (bits) {
                    16 => @as(f32, @floatFromInt(@as(i16, @bitCast(rd16(s))))) / 32768.0,
                    24 => @as(f32, @floatFromInt(@as(i32, @bitCast((@as(u32, s[0]) << 8) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 24))) >> 8)) / 8388608.0,
                    32 => @as(f32, @floatFromInt(@as(i32, @bitCast(rd32(s))))) / 2147483648.0,
                    else => return error.UnsupportedBits,
                },
                3 => if (bits == 32) @as(f32, @bitCast(rd32(s))) else return error.UnsupportedBits,
                else => return error.UnsupportedFormat,
            };
            acc += v;
        }
        out[i] = acc / @as(f32, @floatFromInt(channels));
    }
    return .{ .samples = out, .rate = rate, .src_channels = channels, .src_bits = bits };
}

/// Linear-interpolation resample (load time only, not a quality SRC — the spec will pick one).
pub fn resample(gpa: std.mem.Allocator, in: []const f32, from: u32, to: u32) ![]f32 {
    if (from == to) return gpa.dupe(f32, in);
    const n_out: usize = @intCast(@as(u64, in.len) * to / from);
    const out = try gpa.alloc(f32, n_out);
    const ratio = @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(to));
    for (out, 0..) |*o, i| {
        const x = @as(f64, @floatFromInt(i)) * ratio;
        const j: usize = @intFromFloat(x);
        const f: f32 = @floatCast(x - @as(f64, @floatFromInt(j)));
        const a = in[@min(j, in.len - 1)];
        const b = in[@min(j + 1, in.len - 1)];
        o.* = a + (b - a) * f;
    }
    return out;
}

/// Scale so the peak sits at `peak` (linear).
pub fn normalize(x: []f32, peak: f32) void {
    var m: f32 = 0;
    for (x) |v| m = @max(m, @abs(v));
    if (m == 0) return;
    const g = peak / m;
    for (x) |*v| v.* *= g;
}

/// Encode interleaved float32 WAV.
pub fn encodeF32(gpa: std.mem.Allocator, interleaved: []const f32, channels: u16, rate: u32) ![]u8 {
    const data_len: u32 = @intCast(interleaved.len * 4);
    const buf = try gpa.alloc(u8, 44 + data_len);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + data_len, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 3, .little);
    std.mem.writeInt(u16, buf[22..24], channels, .little);
    std.mem.writeInt(u32, buf[24..28], rate, .little);
    std.mem.writeInt(u32, buf[28..32], rate * channels * 4, .little);
    std.mem.writeInt(u16, buf[32..34], channels * 4, .little);
    std.mem.writeInt(u16, buf[34..36], 32, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_len, .little);
    @memcpy(buf[44..], std.mem.sliceAsBytes(interleaved));
    return buf;
}

test "wav roundtrip f32" {
    const a = std.testing.allocator;
    const x = [_]f32{ 0.5, -0.5, 0.25, -0.25 };
    const bytes = try encodeF32(a, &x, 2, 48000);
    defer a.free(bytes);
    const c = try parse(a, bytes);
    defer a.free(c.samples);
    try std.testing.expectEqual(@as(usize, 2), c.samples.len);
    try std.testing.expectEqual(@as(f32, 0.0), c.samples[0]);
    try std.testing.expectEqual(@as(u32, 48000), c.rate);
}
