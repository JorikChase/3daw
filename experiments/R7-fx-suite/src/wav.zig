//! Minimal WAV I/O for golden tests: IEEE float32, interleaved, any channel count.
const std = @import("std");

pub const Wav = struct {
    sample_rate: u32,
    channels: [][]f32, // deinterleaved, owned

    pub fn deinit(self: *Wav, gpa: std.mem.Allocator) void {
        for (self.channels) |c| gpa.free(c);
        gpa.free(self.channels);
    }

    pub fn frames(self: Wav) usize {
        return self.channels[0].len;
    }
};

pub const Error = error{ NotRiff, NoFmt, NoData, Unsupported } || std.mem.Allocator.Error;

fn rd16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn rd32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) Error!Wav {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE"))
        return error.NotRiff;
    var i: usize = 12;
    var nch: u16 = 0;
    var rate: u32 = 0;
    var data: ?[]const u8 = null;
    while (i + 8 <= bytes.len) {
        const id = bytes[i .. i + 4];
        const len = rd32(bytes[i + 4 ..]);
        const body = bytes[i + 8 .. @min(bytes.len, i + 8 + len)];
        if (std.mem.eql(u8, id, "fmt ")) {
            const fmt = rd16(body);
            const bits = rd16(body[14..]);
            if (!(fmt == 3 or fmt == 0xFFFE) or bits != 32) return error.Unsupported;
            nch = rd16(body[2..]);
            rate = rd32(body[4..]);
        } else if (std.mem.eql(u8, id, "data")) {
            data = body;
        }
        i += 8 + len + (len & 1);
    }
    if (nch == 0) return error.NoFmt;
    const d = data orelse return error.NoData;
    const n = d.len / (4 * @as(usize, nch));
    const chans = try gpa.alloc([]f32, nch);
    for (chans, 0..) |*c, ci| {
        c.* = try gpa.alloc(f32, n);
        for (c.*, 0..) |*s, f| {
            const off = (f * nch + ci) * 4;
            s.* = @bitCast(rd32(d[off..]));
        }
    }
    return .{ .sample_rate = rate, .channels = chans };
}

/// Encode interleaved float32 WAV. Caller owns the returned bytes.
pub fn encode(gpa: std.mem.Allocator, rate: u32, chans: []const []const f32) ![]u8 {
    const nch: u32 = @intCast(chans.len);
    const n = chans[0].len;
    const data_len: u32 = @intCast(n * nch * 4);
    const out = try gpa.alloc(u8, 44 + data_len);
    var w: usize = 0;
    const put = struct {
        fn b(o: []u8, p: *usize, s: []const u8) void {
            @memcpy(o[p.* .. p.* + s.len], s);
            p.* += s.len;
        }
        fn u16_(o: []u8, p: *usize, v: u16) void {
            std.mem.writeInt(u16, o[p.*..][0..2], v, .little);
            p.* += 2;
        }
        fn u32_(o: []u8, p: *usize, v: u32) void {
            std.mem.writeInt(u32, o[p.*..][0..4], v, .little);
            p.* += 4;
        }
    };
    put.b(out, &w, "RIFF");
    put.u32_(out, &w, 36 + data_len);
    put.b(out, &w, "WAVEfmt ");
    put.u32_(out, &w, 16);
    put.u16_(out, &w, 3);
    put.u16_(out, &w, @intCast(nch));
    put.u32_(out, &w, rate);
    put.u32_(out, &w, rate * nch * 4);
    put.u16_(out, &w, @intCast(nch * 4));
    put.u16_(out, &w, 32);
    put.b(out, &w, "data");
    put.u32_(out, &w, data_len);
    for (0..n) |f| for (chans) |c| put.u32_(out, &w, @bitCast(c[f]));
    return out;
}
