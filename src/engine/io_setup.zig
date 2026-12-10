//! Audio I/O setup (Settings ▸ Audio, docs/research/R25-live-preferences.md): which devices the
//! engine opens, the buffer, channel configuration, driver error compensation, test tone and the
//! CPU usage simulator. Pure data plus the CoreAudio device list (macOS); the app persists a
//! `Setup` in its prefs (audio.zon) and hands it to `Engine.applySetup`.
const std = @import("std");
const builtin = @import("builtin");
const is_mac = builtin.os.tag == .macos;
const ca = @import("ca.zig");

/// A CoreAudio device UID (empty = the system default device).
pub const Uid = struct {
    buf: [128]u8 = undefined,
    len: u8 = 0,

    pub fn from(s: []const u8) Uid {
        var u: Uid = .{};
        u.len = @intCast(@min(s.len, u.buf.len));
        @memcpy(u.buf[0..u.len], s[0..u.len]);
        return u;
    }
    pub fn slice(u: *const Uid) []const u8 {
        return u.buf[0..u.len];
    }
    pub fn eql(a: *const Uid, b: []const u8) bool {
        return std.mem.eql(u8, a.slice(), b);
    }
};

pub const Setup = struct {
    /// Input / output device UID; empty = follow the system default.
    in_dev: Uid = .{},
    out_dev: Uid = .{},
    /// false = "No input" (output only; armed tracks record silence and the UI says so).
    input: bool = true,
    buffer_frames: u32 = 128,
    /// Enabled input channels (bit k = channel k + 1). Disabled channels read as silence.
    in_mask: u32 = 0xffff_ffff,
    /// Main stereo output pair (0 = channels 1/2, 1 = 3/4, …).
    out_pair: u8 = 0,
    /// Driver error compensation (Live's name): added to the measured round-trip latency when
    /// recorded takes are placed. Positive = takes move earlier.
    driver_comp_ms: f32 = 0,
    /// Test tone on the main output (sine), level dBFS and frequency.
    test_tone: bool = false,
    tone_db: f32 = -36,
    tone_hz: f32 = 440,
    /// CPU usage simulator: the audio thread stays busy this share (%) of every buffer.
    cpu_sim: u8 = 0,
    /// Fake input (TDAW_FAKE_INPUT=1, tests and demos without a microphone): a 220 Hz tone with
    /// a 4 Hz tremolo on inputs 1–2 replaces whatever the device delivers. Never saved.
    fake_input: bool = false,
};

/// Buffer sizes offered (frames).
pub const buffer_sizes = [_]u32{ 32, 64, 128, 256, 512, 1024, 2048 };
pub const rates = [_]f64{ 44_100, 48_000, 88_200, 96_000 };

pub const DeviceInfo = struct {
    uid: Uid = .{},
    name_buf: [48]u8 = undefined,
    name_len: u8 = 0,
    in_ch: u16 = 0,
    out_ch: u16 = 0,

    pub fn name(d: *const DeviceInfo) []const u8 {
        return d.name_buf[0..d.name_len];
    }
};

pub const max_devices = 32;

/// Every audio device (macOS). Elsewhere: empty (the platform backends open the default).
pub fn listDevices(out: []DeviceInfo) []DeviceInfo {
    if (comptime !is_mac) return out[0..0];
    var ids: [64]ca.AudioObjectID = undefined;
    var n: usize = 0;
    for (ca.deviceIds(&ids)) |id| {
        if (n == out.len) break;
        var d: DeviceInfo = .{};
        var b: [256]u8 = @splat(0);
        const uid = ca.getString(id, ca.prop.device_uid, &b) catch continue;
        // our own private aggregate is not a choice
        if (std.mem.startsWith(u8, uid, "dev.3daw.")) continue;
        d.uid = .from(uid);
        var nb: [256]u8 = @splat(0);
        const nm = ca.getString(id, ca.prop.name, &nb) catch "?";
        // typographic apostrophes (macOS device names) as ASCII: not every UI font has them
        var i: usize = 0;
        while (i < nm.len and d.name_len < d.name_buf.len) {
            if (i + 2 < nm.len and nm[i] == 0xe2 and nm[i + 1] == 0x80 and nm[i + 2] == 0x99) {
                d.name_buf[d.name_len] = '\'';
                i += 3;
            } else {
                d.name_buf[d.name_len] = nm[i];
                i += 1;
            }
            d.name_len += 1;
        }
        d.in_ch = @intCast(@min(ca.channelCount(id, ca.scope_input), 64));
        d.out_ch = @intCast(@min(ca.channelCount(id, ca.scope_output), 64));
        out[n] = d;
        n += 1;
    }
    return out[0..n];
}

/// The system default device's UID for `input` / output ("" when unknown or not macOS).
pub fn defaultUid(input: bool, buf: []u8) []const u8 {
    if (comptime !is_mac) return "";
    const id = ca.quiet(ca.AudioObjectID, ca.kAudioObjectSystemObject, if (input) ca.prop.default_input else ca.prop.default_output, ca.scope_global) orelse return "";
    if (id == ca.kAudioObjectUnknown) return "";
    return ca.getString(id, ca.prop.device_uid, buf) catch "";
}

// ---------------------------------------------------------------- prefs file (audio.zon)

/// What audio.zon holds (strings for the UIDs; missing fields keep their defaults).
pub const File = struct {
    in_dev: []const u8 = "",
    out_dev: []const u8 = "",
    input: bool = true,
    sample_rate: f64 = 0,
    buffer_frames: u32 = 128,
    in_mask: u32 = 0xffff_ffff,
    out_pair: u8 = 0,
    driver_comp_ms: f32 = 0,
    tone_db: f32 = -36,
    tone_hz: f32 = 440,
};

pub fn toFile(s: *const Setup, sample_rate: f64) File {
    return .{ .in_dev = s.in_dev.slice(), .out_dev = s.out_dev.slice(), .input = s.input, .sample_rate = sample_rate, .buffer_frames = s.buffer_frames, .in_mask = s.in_mask, .out_pair = s.out_pair, .driver_comp_ms = s.driver_comp_ms, .tone_db = s.tone_db, .tone_hz = s.tone_hz };
}

/// Test tone and CPU simulator are never restored (a loud tone at start-up would surprise).
pub fn fromFile(f: File) Setup {
    return .{
        .in_dev = .from(f.in_dev),
        .out_dev = .from(f.out_dev),
        .input = f.input,
        .buffer_frames = std.math.clamp(f.buffer_frames, 16, 4096),
        .in_mask = f.in_mask,
        .out_pair = f.out_pair,
        .driver_comp_ms = std.math.clamp(f.driver_comp_ms, -500, 500),
        .tone_db = std.math.clamp(f.tone_db, -60, 0),
        .tone_hz = std.math.clamp(f.tone_hz, 20, 20_000),
    };
}

test "audio.zon round trip keeps devices, buffer, channels, compensation; never the tone" {
    const gpa = std.testing.allocator;
    var s: Setup = .{ .in_dev = .from("BuiltInMicrophoneDevice"), .out_dev = .from("BuiltInSpeakerDevice"), .buffer_frames = 256, .in_mask = 0b101, .out_pair = 1, .driver_comp_ms = 2.5, .test_tone = true, .cpu_sim = 40 };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.zon.stringify.serialize(toFile(&s, 44_100), .{}, &aw.writer);
    const src = try gpa.dupeZ(u8, aw.written());
    defer gpa.free(src);
    const f = try std.zon.parse.fromSliceAlloc(File, gpa, src, null, .{ .ignore_unknown_fields = true });
    defer std.zon.parse.free(gpa, f);
    const t = fromFile(f);
    try std.testing.expectEqualStrings("BuiltInMicrophoneDevice", t.in_dev.slice());
    try std.testing.expectEqualStrings("BuiltInSpeakerDevice", t.out_dev.slice());
    try std.testing.expectEqual(@as(u32, 256), t.buffer_frames);
    try std.testing.expectEqual(@as(u32, 0b101), t.in_mask);
    try std.testing.expectEqual(@as(u8, 1), t.out_pair);
    try std.testing.expectEqual(@as(f32, 2.5), t.driver_comp_ms);
    try std.testing.expectEqual(@as(f64, 44_100), f.sample_rate);
    try std.testing.expect(!t.test_tone);
    try std.testing.expectEqual(@as(u8, 0), t.cpu_sim);
    s.input = false;
    try std.testing.expect(!fromFile(toFile(&s, 0)).input);
}
