//! Inspector: which source line draws a UI-tree id. The table is generated at build time from
//! src/ui by tools/ui_srcmap_gen.zig (`ui_srcmap` import, src/ui/build_part.zig addSrcmap):
//! id literals and id format strings ("arrangement.track.{d}.header.gain") with file:line and a
//! short excerpt. Lookup: the most specific pattern that matches the whole id, else the longest
//! pattern that matches a prefix of it (ids assembled from parts, e.g. ctx_menu.item.3.5).
const std = @import("std");
const gen = @import("ui_srcmap");

pub const Entry = gen.Entry;

/// Segment match: "{…}" matches one segment of digits/letters; other segments match exactly.
fn segMatch(pat: []const u8, seg: []const u8) bool {
    if (pat.len >= 2 and pat[0] == '{' and pat[pat.len - 1] == '}') return seg.len > 0;
    // a literal segment with a trailing format ("slot{d}") matches the literal prefix
    if (std.mem.indexOfScalar(u8, pat, '{')) |b| return std.mem.startsWith(u8, seg, pat[0..b]);
    return std.mem.eql(u8, pat, seg);
}

/// Returns the number of id segments matched (0 = no match); `full` when the pattern covers all.
fn match(pattern: []const u8, id: []const u8, full: *bool) usize {
    var pi = std.mem.splitScalar(u8, pattern, '.');
    var ii = std.mem.splitScalar(u8, id, '.');
    var n: usize = 0;
    while (pi.next()) |ps| {
        const is = ii.next() orelse return 0; // pattern longer than the id
        if (!segMatch(ps, is)) return 0;
        n += 1;
    }
    full.* = ii.next() == null;
    return n;
}

pub fn lookupIn(table: []const Entry, id: []const u8) ?Entry {
    if (id.len == 0) return null;
    var best: ?Entry = null;
    var best_score: usize = 0;
    for (table) |e| {
        var full = false;
        const n = match(e.pattern, id, &full);
        if (n == 0) continue;
        // full matches beat prefixes; more segments beat fewer; literal beats format
        const literal: usize = @intFromBool(std.mem.indexOfScalar(u8, e.pattern, '{') == null);
        const score = (if (full) @as(usize, 1000) else 0) + n * 10 + literal;
        if (score > best_score) {
            best_score = score;
            best = e;
        }
    }
    return best;
}

pub fn lookup(id: []const u8) ?Entry {
    return lookupIn(&gen.entries, id);
}

pub fn count() usize {
    return gen.entries.len;
}

test "lookup: full, format, prefix" {
    const table = [_]Entry{
        .{ .pattern = "transport.play", .file = "src/ui/view.zig", .line = 10, .excerpt = "" },
        .{ .pattern = "arrangement.track.{d}.header", .file = "src/ui/states_ui.zig", .line = 20, .excerpt = "" },
        .{ .pattern = "arrangement.track.{d}.header.gain", .file = "src/ui/states_ui.zig", .line = 21, .excerpt = "" },
        .{ .pattern = "ctx_menu", .file = "src/ui/ctx_menu.zig", .line = 30, .excerpt = "" },
    };
    try std.testing.expectEqual(@as(u32, 10), lookupIn(&table, "transport.play").?.line);
    try std.testing.expectEqual(@as(u32, 21), lookupIn(&table, "arrangement.track.12.header.gain").?.line);
    try std.testing.expectEqual(@as(u32, 20), lookupIn(&table, "arrangement.track.12.header").?.line);
    try std.testing.expectEqual(@as(u32, 20), lookupIn(&table, "arrangement.track.12.header.mute").?.line); // prefix
    try std.testing.expectEqual(@as(u32, 30), lookupIn(&table, "ctx_menu.item.3.5").?.line);
    try std.testing.expect(lookupIn(&table, "nothing.here") == null);
}

test "the generated table covers the transport" {
    try std.testing.expect(count() > 50);
    try std.testing.expect(lookup("transport.play") != null);
}
