//! Ogg Vorbis → PCM (⌘K previews and downloads: Openverse/Freesound serve `.ogg`, which
//! AudioToolbox cannot read). Wraps the vendored stb_vorbis (public domain / MIT,
//! `vendor/README.md`), memory input only. Output is `io.wav.Audio` (planar f32, file rate).
const std = @import("std");
const io_mod = @import("io");

const Vorbis = opaque {};
const Info = extern struct {
    sample_rate: c_uint,
    channels: c_int,
    setup_memory_required: c_uint,
    setup_temp_memory_required: c_uint,
    temp_memory_required: c_uint,
    max_frame_size: c_int,
};
extern fn stb_vorbis_open_memory(data: [*]const u8, len: c_int, err: *c_int, alloc: ?*const anyopaque) ?*Vorbis;
extern fn stb_vorbis_get_info(f: *Vorbis) Info;
extern fn stb_vorbis_get_samples_float(f: *Vorbis, channels: c_int, buffer: [*]const [*]f32, num_samples: c_int) c_int;
extern fn stb_vorbis_close(f: *Vorbis) void;

pub const Error = error{ NotVorbis, BadStream, TooLong } || std.mem.Allocator.Error;

/// At most 30 minutes at 48 kHz (a preview or library sound; guards hostile headers).
const max_frames: usize = 48_000 * 60 * 30;

/// Decode a whole Ogg Vorbis file held in memory. Channels beyond 8 are refused.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!io_mod.wav.Audio {
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "OggS")) return error.NotVorbis;
    if (bytes.len > std.math.maxInt(c_int)) return error.TooLong;
    var err: c_int = 0;
    const v = stb_vorbis_open_memory(bytes.ptr, @intCast(bytes.len), &err, null) orelse return error.NotVorbis;
    defer stb_vorbis_close(v);
    const info = stb_vorbis_get_info(v);
    if (info.channels < 1 or info.channels > 8 or info.sample_rate == 0) return error.BadStream;
    const nch: usize = @intCast(info.channels);

    var chans: [8]std.ArrayList(f32) = @splat(.empty);
    defer for (chans[0..nch]) |*c| c.deinit(gpa);
    var block: [8][1024]f32 = undefined;
    var ptrs: [8][*]f32 = undefined;
    for (0..nch) |k| ptrs[k] = &block[k];
    while (true) {
        const n: usize = @intCast(@max(0, stb_vorbis_get_samples_float(v, info.channels, &ptrs, block[0].len)));
        if (n == 0) break;
        if (chans[0].items.len + n > max_frames) return error.TooLong;
        for (0..nch) |k| try chans[k].appendSlice(gpa, block[k][0..n]);
    }
    if (chans[0].items.len == 0) return error.BadStream;

    const out = try gpa.alloc([]f32, nch);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |c| gpa.free(c);
        gpa.free(out);
    }
    for (0..nch) |k| {
        out[k] = try chans[k].toOwnedSlice(gpa);
        done += 1;
    }
    return .{ .sample_rate = info.sample_rate, .channels = out, .src_bits = 32, .src_float = true };
}

const testing = std.testing;

test "vorbis: decodes the generated fixture (stereo 440 Hz, 22.05 kHz, 0.25 s)" {
    // made with: ffmpeg -f lavfi -i sine=frequency=440:sample_rate=22050:duration=0.25 -ac 2 -c:a vorbis -strict -2
    const bytes = @embedFile("testdata/sine440_22k.ogg");
    var a = try decode(testing.allocator, bytes);
    defer a.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 22_050), a.sample_rate);
    try testing.expectEqual(@as(usize, 2), a.channels.len);
    try testing.expect(@abs(@as(i64, @intCast(a.frames())) - 5512) < 600);
    // a sine at ffmpeg's default amplitude (1/8): RMS ≈ 0.088, and ~110 cycles → zero crossings
    var sum: f64 = 0;
    var zc: usize = 0;
    const x = a.channels[0];
    for (x, 0..) |s, i| {
        sum += s * s;
        if (i > 0 and (x[i - 1] < 0) != (s < 0)) zc += 1;
    }
    const rms = @sqrt(sum / @as(f64, @floatFromInt(x.len)));
    try testing.expect(rms > 0.05 and rms < 0.15);
    try testing.expect(zc > 180 and zc < 260); // 2 per cycle × 110
    try testing.expectError(error.NotVorbis, decode(testing.allocator, "RIFF0000WAVE"));
    try testing.expectError(error.NotVorbis, decode(testing.allocator, bytes[0..64])); // truncated
}
