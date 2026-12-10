//! D111 render dialog (⌘R): Live's Export Audio options, shared by the UI (the dialog), MCP
//! (`render_export`) and the app (the Long job). Pure data and rules, no I/O:
//!
//!   Settings      what the dialog shows; persisted per project (the app keeps `render.json` in
//!                 the project folder). Defaults follow D112: 32-bit float WAV.
//!   rangeFor      which time range the dialog opens on: the time selection, else the loop brace
//!                 when it is on, else the song start to the end marker (or the song end).
//!   fileName      `<Project> <Track>.<ext>` for individual tracks (Live's naming).
//!   Bbs strings   Render Start (1-based position) and Render Length (0-based) in
//!                 bars.beats.sixteenths.
const std = @import("std");
const time = @import("time.zig");

const Tick = time.Tick;
const tpq = time.ticks_per_quarter;

pub const Mode = enum {
    /// The main output (Live's "Master").
    main,
    /// Every track, every return and the main output, each to its own file.
    all,
    /// Only the selected tracks, each to its own file.
    selected,

    pub fn label(m: Mode) []const u8 {
        return switch (m) {
            .main => "Main",
            .all => "All Individual Tracks",
            .selected => "Selected Tracks Only",
        };
    }
};

pub const FileType = enum {
    wav,
    aiff,
    flac,

    pub fn ext(f: FileType) []const u8 {
        return switch (f) {
            .wav => "wav",
            .aiff => "aif",
            .flac => "flac",
        };
    }
    pub fn label(f: FileType) []const u8 {
        return switch (f) {
            .wav => "WAV",
            .aiff => "AIFF",
            .flac => "FLAC",
        };
    }
};

pub const Depth = enum {
    b16,
    b24,
    f32,

    pub fn label(d: Depth) []const u8 {
        return switch (d) {
            .b16 => "16",
            .b24 => "24",
            .f32 => "32 float",
        };
    }
};

/// Live offers None / Rectangular / Triangular and three noise-shaped modes. The shaped mode
/// here is our own first-order error-feedback shaper over triangular dither.
pub const Dither = enum {
    none,
    rectangular,
    triangular,
    shaped,

    pub fn label(d: Dither) []const u8 {
        return switch (d) {
            .none => "No Dither",
            .rectangular => "Rectangular",
            .triangular => "Triangular",
            .shaped => "Noise Shaped",
        };
    }
};

pub const rates = [_]u32{ 0, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000 };

/// MP3 bitrates the dialog offers (CBR, kbps). The encoder is our own (io/mp3.zig).
pub const mp3_bitrates = [_]u16{ 128, 160, 192, 224, 256, 320 };

pub const Settings = struct {
    mode: Mode = .main,
    /// Off by default, as in Live: individual files are the tracks' post-fader outputs.
    include_fx: bool = false,
    loop: bool = false,
    mono: bool = false,
    normalize: bool = false,
    analysis: bool = false,
    /// 0 = the project rate.
    sample_rate: u32 = 0,
    pcm: bool = true,
    file_type: FileType = .wav,
    depth: Depth = .f32,
    dither: Dither = .triangular,
    /// Encode MP3: an .mp3 beside the PCM file (or alone when Encode PCM is off), CBR.
    mp3: bool = false,
    mp3_kbps: u16 = 320,
    /// The last folder rendered to (empty: the file dialog's own memory).
    folder: []const u8 = "",

    /// FLAC carries integers only: 32-bit float falls back to 24-bit there.
    pub fn effectiveDepth(s: Settings) Depth {
        return if (s.file_type == .flac and s.depth == .f32) .b24 else s.depth;
    }
    /// The extension the render's own file names carry: the PCM type's, or "mp3" for MP3 only.
    pub fn mainExt(s: Settings) []const u8 {
        return if (s.pcm or !s.mp3) s.file_type.ext() else "mp3";
    }
    /// Something to write: PCM, MP3 or both.
    pub fn encodes(s: Settings) bool {
        return s.pcm or s.mp3;
    }
    /// The MP3 bitrate, snapped to one the dialog offers.
    pub fn mp3Kbps(s: Settings) u16 {
        var best: u16 = mp3_bitrates[mp3_bitrates.len - 1];
        for (mp3_bitrates) |b| if (b <= s.mp3_kbps) {
            best = b;
        };
        return if (s.mp3_kbps < mp3_bitrates[0]) mp3_bitrates[0] else best;
    }
    /// Dither applies to integer depths only.
    pub fn ditherOn(s: Settings) bool {
        return s.effectiveDepth() != .f32 and s.dither != .none;
    }
};

/// One render request (dialog → app, or MCP `render_export`). `path` is the file the save
/// window returned: Main renders to it; individual tracks go next to it, named after it.
pub const Request = struct {
    start: Tick,
    end: Tick,
    tracks: []const u64 = &.{},
    settings: Settings = .{},
    path: []const u8 = "",
};

pub const Range = struct { start: Tick, end: Tick };

/// What the dialog opens on (D111): a time selection (start ≠ end) gives start and length;
/// otherwise the loop brace when it is on; otherwise the song start up to the end marker, or up
/// to the end of the last clip when no end marker is set.
pub fn rangeFor(sel: ?Range, loop: ?Range, end_marker: ?Tick, song_end: Tick) Range {
    if (sel) |r| if (r.end > r.start) return r;
    if (loop) |r| if (r.end > r.start) return r;
    if (end_marker) |m| if (m > 0) return .{ .start = 0, .end = m };
    return .{ .start = 0, .end = @max(song_end, tpq * 4) };
}

/// The end marker clips a range that runs past it (palette exports, the end of the song).
pub fn clipToEnd(r: Range, end_marker: ?Tick) Range {
    const m = end_marker orelse return r;
    if (m <= r.start) return r;
    return .{ .start = r.start, .end = @min(r.end, m) };
}

/// "17.1.1": a 1-based position.
pub fn fmtPos(buf: []u8, t: Tick, bpb: u8) []const u8 {
    const b = time.toBbs(t, bpb);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ b.bar, b.beat, b.six }) catch "";
}

/// "4.0.0": a 0-based length.
pub fn fmtLen(buf: []u8, t: Tick, bpb: u8) []const u8 {
    const b = time.toBbs(t, bpb);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ b.bar - 1, b.beat - 1, b.six - 1 }) catch "";
}

/// Parse "17.1.1" (position, 1-based) or "4.0.0" (length, `zero_based`). Missing parts = first.
pub fn parseBbs(s: []const u8, bpb: u8, zero_based: bool) ?Tick {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, s, " "), '.');
    var v: [3]i64 = .{ 0, 0, 0 };
    var n: usize = 0;
    while (it.next()) |w| : (n += 1) {
        if (n == 3) return null;
        v[n] = std.fmt.parseInt(i64, w, 10) catch return null;
    }
    if (n == 0) return null;
    const off: i64 = if (zero_based) 0 else 1;
    if (!zero_based) for (0..3) |k| {
        if (k < n and v[k] < 1) return null;
        if (k >= n) v[k] = 1;
    };
    const six = @divTrunc(tpq, 4);
    return (v[0] - off) * tpq * bpb + (v[1] - off) * tpq + (v[2] - off) * six;
}

/// A file-name-safe copy of `s` (path separators and control characters become `_`).
pub fn clean(buf: []u8, s: []const u8) []const u8 {
    var k: usize = 0;
    for (s) |c| {
        if (k == buf.len) break;
        buf[k] = if (c == '/' or c == '\\' or c == ':' or c < 0x20) '_' else c;
        k += 1;
    }
    return buf[0..k];
}

/// `<base> <track>.<ext>` (Live: "<Project> <Track>.wav").
pub fn fileName(a: std.mem.Allocator, base: []const u8, track: []const u8, ext: []const u8) ![]u8 {
    var b1: [96]u8 = undefined;
    var b2: [64]u8 = undefined;
    return std.fmt.allocPrint(a, "{s} {s}.{s}", .{ clean(&b1, base), clean(&b2, if (track.len == 0) "Track" else track), ext });
}

// ---------------------------------------------------------------- persistence

pub fn toJson(a: std.mem.Allocator, s: Settings) ![]u8 {
    return std.json.Stringify.valueAlloc(a, s, .{ .whitespace = .indent_2 });
}

/// Unknown fields are ignored and missing ones keep their defaults (older / newer files).
/// Strings are copied into `a`.
pub fn fromJson(a: std.mem.Allocator, text: []const u8) !Settings {
    const parsed = try std.json.parseFromSlice(Settings, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return parsed.value;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "range: selection, then loop, then end marker, then song end" {
    const sel: Range = .{ .start = 4 * tpq, .end = 12 * tpq };
    const loop: Range = .{ .start = 16 * tpq, .end = 32 * tpq };
    try testing.expectEqual(sel, rangeFor(sel, loop, 20 * tpq, 64 * tpq));
    // an insert marker (start == end) is not a selection
    try testing.expectEqual(loop, rangeFor(.{ .start = 4 * tpq, .end = 4 * tpq }, loop, 20 * tpq, 64 * tpq));
    try testing.expectEqual(Range{ .start = 0, .end = 20 * tpq }, rangeFor(null, null, 20 * tpq, 64 * tpq));
    try testing.expectEqual(Range{ .start = 0, .end = 64 * tpq }, rangeFor(null, null, null, 64 * tpq));
    // the end marker clips a longer range
    try testing.expectEqual(Range{ .start = 0, .end = 20 * tpq }, clipToEnd(.{ .start = 0, .end = 64 * tpq }, 20 * tpq));
}

test "bars.beats.sixteenths in and out" {
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("2.1.1", fmtPos(&b, 4 * tpq, 4));
    try testing.expectEqualStrings("2.0.0", fmtLen(&b, 8 * tpq, 4));
    try testing.expectEqualStrings("0.1.2", fmtLen(&b, tpq + @divTrunc(tpq, 2), 4));
    try testing.expectEqual(@as(?Tick, 4 * tpq + tpq + @divTrunc(tpq, 4)), parseBbs("2.2.2", 4, false));
    try testing.expectEqual(@as(?Tick, 8 * tpq), parseBbs("2.0.0", 4, true));
    try testing.expectEqual(@as(?Tick, 4 * tpq), parseBbs("2", 4, false));
    try testing.expectEqual(@as(?Tick, null), parseBbs("0.1.1", 4, false));
}

test "names and settings round trip" {
    const n = try fileName(testing.allocator, "Song", "Bass/Sub", "wav");
    defer testing.allocator.free(n);
    try testing.expectEqualStrings("Song Bass_Sub.wav", n);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s: Settings = .{ .mode = .all, .depth = .b24, .file_type = .aiff, .folder = "/x/out" };
    const j = try toJson(arena.allocator(), s);
    const back = try fromJson(arena.allocator(), j);
    try testing.expectEqual(Mode.all, back.mode);
    try testing.expectEqual(Depth.b24, back.depth);
    try testing.expectEqualStrings("/x/out", back.folder);
    // defaults (D112) and FLAC's integer-only depth
    const d: Settings = .{};
    try testing.expectEqual(Depth.f32, d.depth);
    try testing.expect(!d.ditherOn());
    try testing.expectEqual(Depth.b24, (Settings{ .file_type = .flac }).effectiveDepth());
    const old = try fromJson(arena.allocator(), "{\"mono\":true,\"future\":1}");
    try testing.expect(old.mono and old.depth == .f32);
    try testing.expect(!old.mp3 and old.mp3_kbps == 320);
}

test "mp3: extension, bitrate snap, nothing to encode" {
    try testing.expectEqualStrings("wav", (Settings{ .mp3 = true }).mainExt());
    try testing.expectEqualStrings("mp3", (Settings{ .mp3 = true, .pcm = false }).mainExt());
    try testing.expectEqualStrings("aif", (Settings{ .file_type = .aiff }).mainExt());
    try testing.expect(!(Settings{ .pcm = false }).encodes());
    try testing.expectEqual(@as(u16, 192), (Settings{ .mp3_kbps = 200 }).mp3Kbps());
    try testing.expectEqual(@as(u16, 128), (Settings{ .mp3_kbps = 64 }).mp3Kbps());
    try testing.expectEqual(@as(u16, 320), (Settings{ .mp3_kbps = 999 }).mp3Kbps());
}
