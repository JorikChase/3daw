//! The `Source` interface every sound library implements (R11 §5 "SoundSource"), and the value
//! types it trades in. Sources are type-erased (ptr + vtable) so mods can add their own later.
const std = @import("std");
const Io = std.Io;
const io_mod = @import("io");
const licence = @import("licence.zig");

pub const Licence = licence.Licence;
pub const Terms = licence.Terms;

/// Which library a result came from. The enum order is the ranking order (D32/R11: local first).
pub const Kind = enum(u8) {
    local = 0,
    freesound = 1,
    openverse = 2,
    other = 3,

    pub fn rank(k: Kind) u8 {
        return @intFromEnum(k);
    }
};

pub const LicenceFilter = enum {
    any,
    /// Licences that allow commercial use and modification (CC0, PDM, BY, BY-SA, Sampling+).
    commercial,
    /// CC0 / public domain only.
    cc0,

    pub fn allows(f: LicenceFilter, t: Terms) bool {
        return switch (f) {
            .any => true,
            .commercial => t.known and !t.noncommercial and !t.noderivs,
            .cc0 => t.known and !t.attribution and !t.noncommercial and !t.sharealike and !t.noderivs,
        };
    }
};

pub const Filters = struct {
    licence: LicenceFilter = .any,
    /// Seconds; null = no bound.
    min_duration: ?f64 = null,
    max_duration: ?f64 = null,
    /// 1-based page.
    page: u32 = 1,
    page_size: u16 = 20,

    /// Client-side check (sources also pass the filters to their API where they can).
    pub fn accepts(f: Filters, r: *const Result) bool {
        if (!f.licence.allows(r.terms)) return false;
        if (r.duration_s) |d| {
            if (f.min_duration) |m| if (d < m) return false;
            if (f.max_duration) |m| if (d > m) return false;
        }
        return true;
    }
};

pub const AudioFormat = enum {
    wav,
    flac,
    aiff,
    mp3,
    ogg,
    unknown,

    pub fn ext(f: AudioFormat) []const u8 {
        return switch (f) {
            .wav => "wav",
            .flac => "flac",
            .aiff => "aiff",
            .mp3 => "mp3",
            .ogg => "ogg",
            .unknown => "bin",
        };
    }

    /// From a file name / URL path extension (query string ignored).
    pub fn fromName(name: []const u8) AudioFormat {
        const path = name[0 .. std.mem.indexOfAny(u8, name, "?#") orelse name.len];
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return .unknown;
        var b: [8]u8 = undefined;
        const e = path[dot + 1 ..];
        if (e.len > b.len) return .unknown;
        const l = std.ascii.lowerString(&b, e);
        const map = [_]struct { []const u8, AudioFormat }{
            .{ "wav", .wav },   .{ "wave", .wav }, .{ "flac", .flac }, .{ "aif", .aiff },
            .{ "aiff", .aiff }, .{ "mp3", .mp3 },  .{ "ogg", .ogg },   .{ "oga", .ogg },
        };
        for (map) |m| if (std.mem.eql(u8, l, m[0])) return m[1];
        return .unknown;
    }

    /// From magic bytes; falls back to `.unknown`.
    pub fn sniff(bytes: []const u8) AudioFormat {
        if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) return .wav;
        if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "fLaC")) return .flac;
        if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "OggS")) return .ogg;
        if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "FORM") and (std.mem.eql(u8, bytes[8..12], "AIFF") or std.mem.eql(u8, bytes[8..12], "AIFC"))) return .aiff;
        if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "ID3")) return .mp3;
        if (bytes.len >= 2 and bytes[0] == 0xFF and (bytes[1] & 0xE0) == 0xE0) return .mp3;
        return .unknown;
    }
};

/// One search hit. All strings are owned by the allocator the source was given (an arena).
pub const Result = struct {
    kind: Kind,
    /// Id inside the source (Freesound numeric id, Openverse uuid, local relative path).
    id: []const u8,
    title: []const u8,
    author: []const u8,
    author_url: []const u8 = "",
    /// Human landing page: the credit link and the de-duplication key.
    landing_url: []const u8,
    /// Streamable preview (no auth); for local results, the file path.
    preview_url: []const u8,
    /// Full-quality file; may need OAuth (Freesound) or be empty.
    original_url: []const u8 = "",
    duration_s: ?f64 = null,
    terms: Terms,
    /// Where the file really lives (Openverse: freesound / jamendo / wikimedia_audio).
    upstream: []const u8 = "",
    bpm: ?f64 = null,
    /// Ready-made attribution line (Openverse provides one; otherwise built by the source).
    attribution: []const u8 = "",

    pub fn sourceName(r: *const Result) []const u8 {
        return @tagName(r.kind);
    }

    /// Licence record for this result (strings borrowed from `r`).
    pub fn licenceRecord(r: *const Result, quality: licence.Quality) Licence {
        var l: Licence = .{
            .licence_id = "",
            .licence_url = "",
            .author = r.author,
            .author_url = r.author_url,
            .title = r.title,
            .source = r.sourceName(),
            .source_id = r.id,
            .upstream = r.upstream,
            .landing_url = r.landing_url,
            .attribution = r.attribution,
            .quality = quality,
        };
        l.setTerms(r.terms);
        return l;
    }
};

/// Audio for auditioning. `bytes` is the encoded file (owned); `audio` is decoded PCM when we can
/// decode the format ourselves (WAV via `io.wav`, Ogg Vorbis via `vorbis.zig`). MP3/FLAC/AIFF set `needs_decoder`: the
/// caller decodes `bytes` (or streams `url`) with a platform decoder — see docs/m2/WS-K.md.
pub const PreviewAudio = struct {
    url: []const u8,
    format: AudioFormat,
    bytes: []u8,
    /// Absolute path of the cached copy, if it was cached on disk.
    cache_path: ?[]const u8 = null,
    audio: ?io_mod.wav.Audio = null,
    needs_decoder: bool,

    pub fn deinit(p: *PreviewAudio, gpa: std.mem.Allocator) void {
        if (p.audio) |*a| a.deinit(gpa);
        gpa.free(p.bytes);
        if (p.cache_path) |c| gpa.free(c);
        gpa.free(p.url);
        p.* = undefined;
    }
};

/// A downloaded file plus its licence sidecar, both inside the destination directory.
pub const LocalFile = struct {
    /// File name relative to the destination directory.
    name: []const u8,
    /// `<name>.licence.json`.
    licence_name: []const u8,
    format: AudioFormat,
    quality: licence.Quality,
    size: u64,
    /// Hex SHA-256 of the file bytes.
    sha256: [64]u8,

    pub fn deinit(f: *LocalFile, gpa: std.mem.Allocator) void {
        gpa.free(f.name);
        gpa.free(f.licence_name);
        f.* = undefined;
    }
};

pub const Source = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        kind: Kind,
        /// Strings in the returned results are allocated with `arena` (freed with it).
        search: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, query: []const u8, filters: Filters) anyerror![]Result,
        /// Owned by `gpa`; free with `PreviewAudio.deinit`.
        preview: *const fn (ptr: *anyopaque, gpa: std.mem.Allocator, result: *const Result) anyerror!PreviewAudio,
        /// Writes the file and its `.licence.json` sidecar into `dest`. Owned by `gpa`.
        download: *const fn (ptr: *anyopaque, gpa: std.mem.Allocator, result: *const Result, dest: Io.Dir) anyerror!LocalFile,
    };

    pub fn kind(s: Source) Kind {
        return s.vtable.kind;
    }
    pub fn search(s: Source, arena: std.mem.Allocator, query: []const u8, filters: Filters) anyerror![]Result {
        return s.vtable.search(s.ptr, arena, query, filters);
    }
    pub fn preview(s: Source, gpa: std.mem.Allocator, result: *const Result) anyerror!PreviewAudio {
        return s.vtable.preview(s.ptr, gpa, result);
    }
    pub fn download(s: Source, gpa: std.mem.Allocator, result: *const Result, dest: Io.Dir) anyerror!LocalFile {
        return s.vtable.download(s.ptr, gpa, result, dest);
    }

    /// Build a `Source` from a pointer to a type with `search`, `preview`, `download` methods.
    pub fn from(comptime T: type, impl: *T, comptime k: Kind) Source {
        const G = struct {
            fn searchFn(p: *anyopaque, a: std.mem.Allocator, q: []const u8, f: Filters) anyerror![]Result {
                return @as(*T, @ptrCast(@alignCast(p))).search(a, q, f);
            }
            fn previewFn(p: *anyopaque, a: std.mem.Allocator, r: *const Result) anyerror!PreviewAudio {
                return @as(*T, @ptrCast(@alignCast(p))).preview(a, r);
            }
            fn downloadFn(p: *anyopaque, a: std.mem.Allocator, r: *const Result, d: Io.Dir) anyerror!LocalFile {
                return @as(*T, @ptrCast(@alignCast(p))).download(a, r, d);
            }
            const vt: VTable = .{ .kind = k, .search = searchFn, .preview = previewFn, .download = downloadFn };
        };
        return .{ .ptr = impl, .vtable = &G.vt };
    }
};

/// Turn fetched bytes into a `PreviewAudio` (decodes WAV; flags everything else). Takes ownership
/// of `bytes`, `url` and `cache_path` (all from `gpa`).
pub fn makePreview(gpa: std.mem.Allocator, url: []u8, bytes: []u8, cache_path: ?[]u8) PreviewAudio {
    var fmt = AudioFormat.sniff(bytes);
    if (fmt == .unknown) fmt = AudioFormat.fromName(url);
    var p: PreviewAudio = .{ .url = url, .format = fmt, .bytes = bytes, .cache_path = cache_path, .needs_decoder = fmt != .wav };
    if (fmt == .wav) {
        p.audio = io_mod.wav.read(gpa, bytes) catch null;
        p.needs_decoder = p.audio == null;
    } else if (fmt == .ogg) {
        p.audio = @import("vorbis.zig").decode(gpa, bytes) catch null; // Opus-in-Ogg stays undecoded
        p.needs_decoder = p.audio == null;
    }
    return p;
}

/// Make a safe file name: "<source>-<id>-<title>.<ext>", ASCII letters/digits/-/_ only, ≤ 96 chars.
pub fn fileName(gpa: std.mem.Allocator, r: *const Result, fmt: AudioFormat) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, r.sourceName());
    try out.append(gpa, '-');
    try appendSafe(gpa, &out, r.id, 40);
    try out.append(gpa, '-');
    try appendSafe(gpa, &out, r.title, 40);
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') out.items.len -= 1;
    try out.append(gpa, '.');
    try out.appendSlice(gpa, fmt.ext());
    return out.toOwnedSlice(gpa);
}

fn appendSafe(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, max: usize) !void {
    var n: usize = 0;
    var dash = false;
    for (s) |c| {
        if (n >= max) break;
        const ok = std.ascii.isAlphanumeric(c) or c == '_';
        if (ok) {
            try out.append(gpa, c);
            dash = false;
            n += 1;
        } else if (!dash and n > 0) {
            try out.append(gpa, '-');
            dash = true;
            n += 1;
        }
    }
}

/// Hex SHA-256.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// Current UTC time as "YYYY-MM-DDTHH:MM:SSZ".
pub fn isoNow(io: Io, buf: *[20]u8) []const u8 {
    const secs: u64 = @intCast(@max(0, Io.Clock.real.now(io).toSeconds()));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Write `bytes` as `name` plus the licence sidecar into `dest`; returns the `LocalFile`.
/// `name` is taken over by the result.
pub fn storeFile(gpa: std.mem.Allocator, io: Io, dest: Io.Dir, name: []u8, bytes: []const u8, rec_in: Licence, fmt: AudioFormat) !LocalFile {
    errdefer gpa.free(name);
    const hex = sha256Hex(bytes);
    var tbuf: [20]u8 = undefined;
    var rec = rec_in;
    rec.sha256 = &hex;
    rec.fetched_at = isoNow(io, &tbuf);
    try dest.writeFile(io, .{ .sub_path = name, .data = bytes });
    try rec.writeSidecar(gpa, io, dest, name);
    return .{
        .name = name,
        .licence_name = try licence.sidecarName(gpa, name),
        .format = fmt,
        .quality = rec.quality,
        .size = bytes.len,
        .sha256 = hex,
    };
}

const testing = std.testing;

test "format detection" {
    try testing.expectEqual(AudioFormat.mp3, AudioFormat.fromName("https://cdn.freesound.org/previews/1/1_2-hq.mp3?x=1"));
    try testing.expectEqual(AudioFormat.ogg, AudioFormat.fromName("a.OGG"));
    try testing.expectEqual(AudioFormat.unknown, AudioFormat.fromName("https://x/download/"));
    try testing.expectEqual(AudioFormat.flac, AudioFormat.sniff("fLaC\x00\x00"));
    try testing.expectEqual(AudioFormat.mp3, AudioFormat.sniff("ID3\x04"));
    try testing.expectEqual(AudioFormat.mp3, AudioFormat.sniff("\xFF\xFB\x90"));
}

test "file names are safe" {
    const r: Result = .{ .kind = .freesound, .id = "274775", .title = "Kick / drum: ../../etc", .author = "a", .landing_url = "", .preview_url = "", .terms = licence.normalise("cc0", "", "") };
    const n = try fileName(testing.allocator, &r, .wav);
    defer testing.allocator.free(n);
    try testing.expectEqualStrings("freesound-274775-Kick-drum-etc.wav", n);
}

test "wav preview decodes, mp3 flags decoder" {
    const gpa = testing.allocator;
    const ch = [_]f32{ 0, 0.5, -0.5, 0 };
    const chans = [_][]const f32{&ch};
    const wav = try io_mod.wav.write(gpa, &chans, 48000, .f32);
    var p = makePreview(gpa, try gpa.dupe(u8, "file:///x.wav"), wav, null);
    defer p.deinit(gpa);
    try testing.expect(!p.needs_decoder);
    try testing.expectEqual(@as(usize, 4), p.audio.?.frames());

    var q = makePreview(gpa, try gpa.dupe(u8, "https://x/a.mp3"), try gpa.dupe(u8, "ID3\x04junk"), null);
    defer q.deinit(gpa);
    try testing.expect(q.needs_decoder);
    try testing.expectEqual(AudioFormat.mp3, q.format);
}

test "ogg preview decodes (Openverse/Freesound .ogg)" {
    const gpa = testing.allocator;
    var p = makePreview(gpa, try gpa.dupe(u8, "https://example.org/a.ogg"), try gpa.dupe(u8, @embedFile("testdata/sine440_22k.ogg")), null);
    defer p.deinit(gpa);
    try testing.expectEqual(AudioFormat.ogg, p.format);
    try testing.expect(!p.needs_decoder);
    try testing.expectEqual(@as(u32, 22_050), p.audio.?.sample_rate);
}
