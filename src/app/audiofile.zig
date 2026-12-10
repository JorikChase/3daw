//! Decode any audio file macOS can read (MP3, AAC, ALAC, FLAC, AIFF, WAV, CAF…) with AudioToolbox's
//! ExtAudioFile, converted to float at a chosen sample rate. Used for ⌘K sound previews and for
//! importing downloaded sounds that are not WAV. Plain C ABI bindings, no Objective-C.
//! Never call from the audio thread (it allocates and does file I/O).
//! Linux / Windows: libsndfile, dlopen'd (WAV, AIFF, FLAC, Ogg/Opus, MP3 from 1.1), see
//! `decodeSndfile`; docs/ports/README.md.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");

const OSStatus = i32;
const ExtAudioFileRef = *opaque {};
const CFURLRef = *opaque {};

const AudioStreamBasicDescription = extern struct {
    mSampleRate: f64,
    mFormatID: u32,
    mFormatFlags: u32,
    mBytesPerPacket: u32,
    mFramesPerPacket: u32,
    mBytesPerFrame: u32,
    mChannelsPerFrame: u32,
    mBitsPerChannel: u32,
    mReserved: u32 = 0,
};

const AudioBuffer = extern struct { mNumberChannels: u32, mDataByteSize: u32, mData: ?*anyopaque };
const AudioBufferList = extern struct { mNumberBuffers: u32, mBuffers: [1]AudioBuffer };

extern "c" fn CFURLCreateFromFileSystemRepresentation(alloc: ?*anyopaque, buf: [*]const u8, len: isize, is_dir: u8) ?CFURLRef;
extern "c" fn CFRelease(cf: *anyopaque) void;
extern "c" fn ExtAudioFileOpenURL(url: CFURLRef, out: *?ExtAudioFileRef) OSStatus;
extern "c" fn ExtAudioFileDispose(f: ExtAudioFileRef) OSStatus;
extern "c" fn ExtAudioFileRead(f: ExtAudioFileRef, frames: *u32, data: *AudioBufferList) OSStatus;
extern "c" fn ExtAudioFileSetProperty(f: ExtAudioFileRef, id: u32, size: u32, data: *const anyopaque) OSStatus;
extern "c" fn ExtAudioFileGetProperty(f: ExtAudioFileRef, id: u32, size: *u32, data: *anyopaque) OSStatus;

fn fourcc(s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

const prop_client_format = fourcc("cfmt");
const prop_file_format = fourcc("ffmt");
const prop_length_frames = fourcc("#frm");
const format_lpcm = fourcc("lpcm");
const flag_float: u32 = 1;
const flag_packed: u32 = 8;

pub const Error = error{ CannotOpen, BadFormat, ReadFailed, OutOfMemory, PathTooLong };

/// Decoded audio: `channels` is 1 or 2 deinterleaved buffers (mono files stay mono).
pub const Decoded = struct {
    channels: [][]f32,
    sample_rate: f64,

    pub fn frames(d: *const Decoded) usize {
        return if (d.channels.len == 0) 0 else d.channels[0].len;
    }

    pub fn deinit(d: *Decoded, gpa: std.mem.Allocator) void {
        for (d.channels) |c| gpa.free(c);
        gpa.free(d.channels);
        d.* = undefined;
    }
};

/// Decode `path` (absolute, or relative to the cwd). `sample_rate` null keeps the file's rate;
/// otherwise AudioToolbox converts. More than 2 channels are mixed down to stereo by AudioToolbox.
pub fn decode(gpa: std.mem.Allocator, path: []const u8, sample_rate: ?f64) Error!Decoded {
    if (comptime builtin.os.tag != .macos) return decodeSndfile(gpa, path, sample_rate);
    const url = CFURLCreateFromFileSystemRepresentation(null, path.ptr, @intCast(path.len), 0) orelse return error.CannotOpen;
    defer CFRelease(url);
    var f: ?ExtAudioFileRef = null;
    if (ExtAudioFileOpenURL(url, &f) != 0 or f == null) return error.CannotOpen;
    defer _ = ExtAudioFileDispose(f.?);

    var file_fmt: AudioStreamBasicDescription = undefined;
    var size: u32 = @sizeOf(AudioStreamBasicDescription);
    if (ExtAudioFileGetProperty(f.?, prop_file_format, &size, &file_fmt) != 0) return error.BadFormat;
    var len_frames: i64 = 0;
    size = @sizeOf(i64);
    _ = ExtAudioFileGetProperty(f.?, prop_length_frames, &size, &len_frames);

    const nch: u32 = if (file_fmt.mChannelsPerFrame == 1) 1 else 2;
    const rate = sample_rate orelse file_fmt.mSampleRate;
    if (!(rate > 0)) return error.BadFormat;
    const client: AudioStreamBasicDescription = .{
        .mSampleRate = rate,
        .mFormatID = format_lpcm,
        .mFormatFlags = flag_float | flag_packed,
        .mBytesPerPacket = 4 * nch,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * nch,
        .mChannelsPerFrame = nch,
        .mBitsPerChannel = 32,
    };
    if (ExtAudioFileSetProperty(f.?, prop_client_format, @sizeOf(AudioStreamBasicDescription), &client) != 0) return error.BadFormat;

    // interleaved read, then split
    var inter: std.ArrayList(f32) = .empty;
    defer inter.deinit(gpa);
    if (len_frames > 0 and file_fmt.mSampleRate > 0) {
        const est: f64 = @as(f64, @floatFromInt(len_frames)) * rate / file_fmt.mSampleRate + 4096;
        try inter.ensureTotalCapacity(gpa, @intFromFloat(@min(est * @as(f64, @floatFromInt(nch)), 1 << 31)));
    }
    var chunk: [8192]f32 = undefined;
    while (true) {
        var frames: u32 = @intCast(chunk.len / nch);
        var abl: AudioBufferList = .{ .mNumberBuffers = 1, .mBuffers = .{.{ .mNumberChannels = nch, .mDataByteSize = frames * 4 * nch, .mData = &chunk }} };
        if (ExtAudioFileRead(f.?, &frames, &abl) != 0) return error.ReadFailed;
        if (frames == 0) break;
        try inter.appendSlice(gpa, chunk[0 .. frames * nch]);
    }
    const n = inter.items.len / nch;
    const chans = try gpa.alloc([]f32, nch);
    var made: usize = 0;
    errdefer {
        for (chans[0..made]) |c| gpa.free(c);
        gpa.free(chans);
    }
    for (chans, 0..) |*c, ci| {
        c.* = try gpa.alloc(f32, n);
        made += 1;
        for (c.*, 0..) |*v, i| v.* = inter.items[i * nch + ci];
    }
    return .{ .channels = chans, .sample_rate = rate };
}

// ---------------------------------------------------------------- libsndfile (Linux / Windows)

const SfInfo = extern struct { frames: i64, samplerate: c_int, channels: c_int, format: c_int, sections: c_int, seekable: c_int };
const Sndfile = struct {
    sf_open: *const fn ([*:0]const u8, c_int, *SfInfo) callconv(.c) ?*anyopaque,
    sf_readf_float: *const fn (*anyopaque, [*]f32, i64) callconv(.c) i64,
    sf_close: *const fn (*anyopaque) callconv(.c) c_int,
};
var sndfile: ?Sndfile = null;
var sndfile_tried = false;

fn decodeSndfile(gpa: std.mem.Allocator, path: []const u8, sample_rate: ?f64) Error!Decoded {
    if (!sndfile_tried) {
        sndfile_tried = true;
        sndfile = platform.dl.load(Sndfile, &.{ "libsndfile.so.1", "libsndfile.so", "libsndfile-1.dll", "sndfile.dll" });
    }
    const sf = sndfile orelse return error.CannotOpen;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const pz = std.fmt.bufPrintZ(&pb, "{s}", .{path}) catch return error.PathTooLong;
    var info: SfInfo = std.mem.zeroes(SfInfo);
    const h = sf.sf_open(pz.ptr, 0x10, &info) orelse return error.CannotOpen; // SFM_READ
    defer _ = sf.sf_close(h);
    if (info.channels <= 0 or info.samplerate <= 0) return error.BadFormat;
    const fch: usize = @intCast(info.channels);
    const nch: usize = if (fch == 1) 1 else 2;
    var inter: std.ArrayList(f32) = .empty;
    defer inter.deinit(gpa);
    var chunk: [8192]f32 = undefined;
    const per = chunk.len / fch;
    while (true) {
        const got = sf.sf_readf_float(h, &chunk, @intCast(per));
        if (got <= 0) break;
        const n: usize = @intCast(got);
        // >2 channels: keep the first two (AudioToolbox mixes down; good enough for previews)
        for (0..n) |i| for (0..nch) |c| try inter.append(gpa, chunk[i * fch + c]);
    }
    const file_rate: f64 = @floatFromInt(info.samplerate);
    const rate = sample_rate orelse file_rate;
    const n_in = inter.items.len / nch;
    const n_out: usize = if (rate == file_rate) n_in else @intFromFloat(@floor(@as(f64, @floatFromInt(n_in)) * rate / file_rate));
    const chans = try gpa.alloc([]f32, nch);
    var made: usize = 0;
    errdefer {
        for (chans[0..made]) |c| gpa.free(c);
        gpa.free(chans);
    }
    for (chans, 0..) |*c, ci| {
        c.* = try gpa.alloc(f32, n_out);
        made += 1;
        if (n_out == n_in) {
            for (c.*, 0..) |*v, i| v.* = inter.items[i * nch + ci];
        } else for (c.*, 0..) |*v, i| { // linear interpolation (TODO: the engine's sinc resampler)
            const pos = @as(f64, @floatFromInt(i)) * file_rate / rate;
            const j: usize = @intFromFloat(@floor(pos));
            const t: f32 = @floatCast(pos - @floor(pos));
            const a = inter.items[@min(j, n_in - 1) * nch + ci];
            const b = inter.items[@min(j + 1, n_in - 1) * nch + ci];
            v.* = a + (b - a) * t;
        }
    }
    return .{ .channels = chans, .sample_rate = rate };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "decode: WAV through AudioToolbox, with and without rate conversion" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const io_mod = @import("io");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var x: [4410]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2 * std.math.pi * 441 * @as(f64, @floatFromInt(i)) / 44_100));
    try io_mod.wav.writeFile(gpa, io, tmp.dir, "t.wav", &.{&x}, 44_100, .f32);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var fb: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&fb, "{s}/t.wav", .{base});

    var same = try decode(gpa, p, null);
    defer same.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), same.channels.len);
    try testing.expectEqual(@as(usize, 4410), same.frames());
    try testing.expectEqualSlices(f32, &x, same.channels[0]);

    var up = try decode(gpa, p, 48_000);
    defer up.deinit(gpa);
    try testing.expectEqual(@as(f64, 48_000), up.sample_rate);
    try testing.expect(up.frames() >= 4790 and up.frames() <= 4810);
    var pk: f32 = 0;
    for (up.channels[0][200..4600]) |v| pk = @max(pk, @abs(v));
    try testing.expect(pk > 0.48 and pk < 0.52);
    try testing.expectError(error.CannotOpen, decode(gpa, "/nonexistent/x.mp3", null));
}

test "decode: compressed (AAC via afconvert, when available) at the engine rate" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const io_mod = @import("io");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var x: [44_100]f32 = undefined;
    for (&x, 0..) |*v, i| v.* = @floatCast(0.4 * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 44_100));
    try io_mod.wav.writeFile(gpa, io, tmp.dir, "t.wav", &.{ &x, &x }, 44_100, .pcm24);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrint(&b1, "{s}/t.wav", .{base});
    const dst = try std.fmt.bufPrint(&b2, "{s}/t.m4a", .{base});
    var child = std.process.spawn(io, .{ .argv = &.{ "/usr/bin/afconvert", "-f", "m4af", "-d", "aac", src, dst } }) catch return error.SkipZigTest;
    const term = child.wait(io) catch return error.SkipZigTest;
    if (term != .exited or term.exited != 0) return error.SkipZigTest;
    var d = try decode(gpa, dst, 48_000);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), d.channels.len);
    try testing.expect(d.frames() > 47_000 and d.frames() < 50_000);
    var pk: f32 = 0;
    for (d.channels[1][10_000..40_000]) |v| pk = @max(pk, @abs(v));
    try testing.expect(pk > 0.35 and pk < 0.45);
}

test "decode: our MP3 encoder (io/mp3.zig) through the system decoder" {
    if (comptime builtin.os.tag != .macos) return error.SkipZigTest;
    const io_mod = @import("io");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = pb[0..try tmp.dir.realPath(io, &pb)];
    // a chord with a plucked attack every quarter second, stereo; and a mono tone
    const n = 44_100;
    const l = try gpa.alloc(f32, n);
    defer gpa.free(l);
    const r = try gpa.alloc(f32, n);
    defer gpa.free(r);
    for (l, r, 0..) |*a, *b, i| {
        const t = @as(f64, @floatFromInt(i)) / 44_100;
        const env = @exp(-@mod(t, 0.25) * 12);
        const tau = 2 * std.math.pi;
        a.* = @floatCast(0.25 * @sin(tau * 220 * t) + 0.15 * @sin(tau * 277.2 * t) + 0.3 * env * @sin(tau * 1760 * t));
        b.* = @floatCast(0.25 * @sin(tau * 220 * t) + 0.15 * @sin(tau * 329.6 * t) + 0.2 * env * @sin(tau * 1760 * t));
    }
    const cases = [_]struct { chans: []const []const f32, rate: u32, kbps: u16, min_snr: f64 }{
        .{ .chans = &.{ l, r }, .rate = 44_100, .kbps = 192, .min_snr = 20 },
        .{ .chans = &.{ l, r }, .rate = 44_100, .kbps = 320, .min_snr = 25 },
        .{ .chans = &.{l}, .rate = 48_000, .kbps = 128, .min_snr = 20 },
    };
    for (cases, 0..) |c, ci| {
        const bytes = try io_mod.mp3.encode(gpa, c.chans, c.rate, .{ .kbps = c.kbps, .title = "Round trip" });
        defer gpa.free(bytes);
        var nb: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "t{d}.mp3", .{ci});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        var d = try decode(gpa, try std.fmt.bufPrint(&fb, "{s}/{s}", .{ base, name }), null);
        defer d.deinit(gpa);
        try testing.expectEqual(@as(f64, @floatFromInt(c.rate)), d.sample_rate);
        try testing.expectEqual(c.chans.len, d.channels.len);
        try testing.expect(d.frames() >= n);
        // the decoder trims its own delay; ours (576 + 481) leaves ≈ 528 samples: find it
        var best: usize = 0;
        var bc: f64 = -1e300;
        for (0..1200) |k| {
            var s: f64 = 0;
            for (4000..n - 4000) |i| s += @as(f64, c.chans[0][i]) * d.channels[0][i + k];
            if (s > bc) {
                bc = s;
                best = k;
            }
        }
        var sig: f64 = 0;
        var err: f64 = 0;
        for (c.chans, d.channels) |x, y| for (4000..n - 4000) |i| {
            sig += @as(f64, x[i]) * x[i];
            err += (@as(f64, y[i + best]) - x[i]) * (@as(f64, y[i + best]) - x[i]);
        };
        const snr = 10 * std.math.log10(sig / err);
        if (snr < c.min_snr) std.debug.print("mp3 case {d}: delay {d}, SNR {d:.1} dB\n", .{ ci, best, snr });
        try testing.expect(snr >= c.min_snr);
    }
}
