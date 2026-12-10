//! System log panel: a ring of the newest app-log lines (src/app/log.zig format
//! `HH:MM:SS <level> [scope] message`), parsed into level + category, filtered by a minimum level,
//! a category and a case-insensitive search. Pure: the app feeds new bytes as the log file grows.
const std = @import("std");

pub const Level = enum(u8) {
    debug,
    info,
    warn,
    err,

    pub fn label(l: Level) []const u8 {
        return switch (l) {
            .debug => "debug",
            .info => "info",
            .warn => "warn",
            .err => "error",
        };
    }
};

/// What a line is about (keyword match, so new log lines need no registration).
pub const Category = enum(u8) {
    other,
    audio,
    dropout,
    timing,
    plugin,
    mcp,

    pub fn label(c: Category) []const u8 {
        return switch (c) {
            .other => "other",
            .audio => "audio device",
            .dropout => "dropouts",
            .timing => "timing",
            .plugin => "plug-ins",
            .mcp => "mcp",
        };
    }
};

pub const Line = struct {
    text: []const u8,
    level: Level,
    cat: Category,
};

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn parse(text: []const u8) Line {
    // "12:34:56 warning [scope] ..." — level is the second word
    var level: Level = .info;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    _ = it.next();
    if (it.next()) |w| {
        if (std.mem.eql(u8, w, "error") or std.mem.eql(u8, w, "err") or std.mem.startsWith(u8, w, "CRASH")) level = .err else if (std.mem.eql(u8, w, "warning") or std.mem.eql(u8, w, "warn")) level = .warn else if (std.mem.eql(u8, w, "debug")) level = .debug;
    }
    if (containsIgnoreCase(text, "CRASH") or containsIgnoreCase(text, "panic")) level = .err;
    const cat: Category = if (containsIgnoreCase(text, "xrun") or containsIgnoreCase(text, "dropout") or containsIgnoreCase(text, "underrun") or containsIgnoreCase(text, "overrun") or containsIgnoreCase(text, "overload"))
        .dropout
    else if (containsIgnoreCase(text, "audio") or containsIgnoreCase(text, "device") or containsIgnoreCase(text, "coreaudio") or containsIgnoreCase(text, " hz") or containsIgnoreCase(text, "buffer"))
        .audio
    else if (containsIgnoreCase(text, "frame") or containsIgnoreCase(text, " ms") or containsIgnoreCase(text, "late") or containsIgnoreCase(text, "budget") or containsIgnoreCase(text, "took"))
        .timing
    else if (containsIgnoreCase(text, "plugin") or containsIgnoreCase(text, "plug-in") or containsIgnoreCase(text, "vst") or containsIgnoreCase(text, "clap"))
        .plugin
    else if (containsIgnoreCase(text, "mcp"))
        .mcp
    else
        .other;
    return .{ .text = text, .level = level, .cat = cat };
}

pub const Filter = struct {
    min: Level = .info,
    /// null = every category
    cat: ?Category = null,
    query: []const u8 = "",

    pub fn keep(f: Filter, l: Line) bool {
        if (@intFromEnum(l.level) < @intFromEnum(f.min)) return false;
        if (f.cat) |c| if (l.cat != c) return false;
        return containsIgnoreCase(l.text, f.query);
    }
};

/// The newest `cap` lines, each at most `width` bytes (longer lines are cut).
pub fn Ring(comptime cap: usize, comptime width: usize) type {
    return struct {
        const Self = @This();
        buf: [cap][width]u8 = undefined,
        lens: [cap]u16 = [_]u16{0} ** cap,
        head: usize = 0,
        n: usize = 0,
        /// bytes of a line still being written (no newline yet)
        partial: [width]u8 = undefined,
        partial_len: usize = 0,
        /// total lines ever pushed (lets a view notice new ones)
        total: u64 = 0,

        pub fn push(r: *Self, line: []const u8) void {
            const l = @min(line.len, width);
            @memcpy(r.buf[r.head][0..l], line[0..l]);
            r.lens[r.head] = @intCast(l);
            r.head = (r.head + 1) % cap;
            r.n = @min(r.n + 1, cap);
            r.total += 1;
        }

        /// Feed raw bytes from the log file (any chunking); complete lines are pushed.
        pub fn feed(r: *Self, bytes: []const u8) void {
            var rest = bytes;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                const piece = rest[0..nl];
                if (r.partial_len > 0) {
                    const room = width - r.partial_len;
                    const take = @min(room, piece.len);
                    @memcpy(r.partial[r.partial_len..][0..take], piece[0..take]);
                    r.push(r.partial[0 .. r.partial_len + take]);
                    r.partial_len = 0;
                } else if (piece.len > 0) r.push(piece);
                rest = rest[nl + 1 ..];
            }
            const take = @min(width - r.partial_len, rest.len);
            @memcpy(r.partial[r.partial_len..][0..take], rest[0..take]);
            r.partial_len += take;
        }

        /// i = 0 oldest .. n-1 newest
        pub fn get(r: *const Self, i: usize) []const u8 {
            const slot = (r.head + cap - r.n + i) % cap;
            return r.buf[slot][0..r.lens[slot]];
        }

        /// Indices (oldest first) of the lines `f` keeps, into `out`; returns the count.
        pub fn select(r: *const Self, f: Filter, out: []u32) usize {
            var k: usize = 0;
            for (0..r.n) |i| {
                if (f.keep(parse(r.get(i)))) {
                    if (k == out.len) {
                        std.mem.copyForwards(u32, out[0 .. out.len - 1], out[1..]); // keep the newest
                        k -= 1;
                    }
                    out[k] = @intCast(i);
                    k += 1;
                }
            }
            return k;
        }
    };
}

test "parse levels and categories" {
    const L = parse("10:00:01 warning [audio] device MacBook Pro Speakers at 48000 Hz, buffer 128");
    try std.testing.expectEqual(Level.warn, L.level);
    try std.testing.expectEqual(Category.audio, L.cat);
    try std.testing.expectEqual(Category.dropout, parse("10:00:02 warning xrun: 3 dropouts in 10 s").cat);
    try std.testing.expectEqual(Level.err, parse("10:00:03 error could not open set").level);
    try std.testing.expectEqual(Level.err, parse("CRASH signal 11; last activity: x").level);
    try std.testing.expectEqual(Category.timing, parse("10:00:04 info frame took 21.3 ms (budget 8.3)").cat);
    try std.testing.expectEqual(Category.plugin, parse("10:00:05 info plugin scan skipped").cat);
    try std.testing.expectEqual(Level.debug, parse("10:00:06 debug tick").level);
}

test "filter: level, category, search" {
    const lines = [_][]const u8{
        "10:00:00 info 3DAW starting",
        "10:00:01 info audio: device running at 48000 Hz",
        "10:00:02 warning xrun on the audio thread",
        "10:00:03 error could not import /x.wav",
        "10:00:04 debug noisy",
    };
    var r: Ring(8, 128) = .{};
    for (lines) |l| r.push(l);
    var idx: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 4), r.select(.{}, &idx)); // debug hidden by default
    try std.testing.expectEqual(@as(usize, 2), r.select(.{ .min = .warn }, &idx));
    try std.testing.expectEqual(@as(usize, 1), r.select(.{ .min = .debug, .cat = .dropout }, &idx));
    try std.testing.expectEqual(@as(usize, 1), r.select(.{ .query = "IMPORT" }, &idx));
    try std.testing.expectEqualStrings("10:00:03 error could not import /x.wav", r.get(idx[0]));
    var small: [2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), r.select(.{}, &small));
    try std.testing.expectEqualStrings("10:00:03 error could not import /x.wav", r.get(small[1])); // newest kept
}

test "ring keeps the newest and feeds partial lines" {
    var r: Ring(3, 16) = .{};
    r.feed("a\nb\nc");
    try std.testing.expectEqual(@as(usize, 2), r.n);
    r.feed("cc\nd\n");
    try std.testing.expectEqual(@as(usize, 3), r.n);
    try std.testing.expectEqualStrings("b", r.get(0));
    try std.testing.expectEqualStrings("ccc", r.get(1));
    try std.testing.expectEqualStrings("d", r.get(2));
    r.feed("0123456789abcdefXYZ\n"); // cut to the width
    try std.testing.expectEqualStrings("0123456789abcdef", r.get(2));
    try std.testing.expectEqual(@as(u64, 5), r.total);
}
