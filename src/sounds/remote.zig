//! Shared plumbing for network sources: JSON field access, cached GETs, preview fetch, download.
const std = @import("std");
const Io = std.Io;
const net = @import("net.zig");
const cache_mod = @import("cache.zig");
const source = @import("source.zig");

pub const Net = net.Net;
pub const Cache = cache_mod.Cache;

pub const Remote = struct {
    net: *Net,
    cache: ?*Cache = null,

    /// GET JSON, served from the search cache when fresh (key = URL; credentials are never in URLs).
    pub fn getJson(r: Remote, gpa: std.mem.Allocator, url: []const u8, authorization: ?[]const u8) ![]u8 {
        const rel = try Cache.relPath(gpa, "search", Cache.key(url), "json");
        defer gpa.free(rel);
        if (r.cache) |c| if (c.get(gpa, rel, cache_mod.search_ttl_s, 8 << 20) catch null) |hit| return hit;
        const body = try r.net.get(gpa, url, authorization, 8 << 20);
        if (r.cache) |c| c.put(rel, body) catch {};
        return body;
    }

    /// Fetch a preview through the disk cache (`<source>/<key>.<ext>` + licence sidecar).
    pub fn preview(r: Remote, gpa: std.mem.Allocator, res: *const source.Result, url: []const u8, authorization: ?[]const u8) !source.PreviewAudio {
        if (url.len == 0) return error.NoPreview;
        const id_key = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ res.sourceName(), res.id });
        defer gpa.free(id_key);
        const ext = source.AudioFormat.fromName(url).ext();
        const rel = try Cache.relPath(gpa, res.sourceName(), Cache.key(id_key), ext);
        defer gpa.free(rel);
        const url_owned = try gpa.dupe(u8, url);
        errdefer gpa.free(url_owned);
        if (r.cache) |c| {
            if (c.get(gpa, rel, null, 64 << 20) catch null) |hit| {
                return source.makePreview(gpa, url_owned, hit, try c.absPath(gpa, rel));
            }
        }
        const bytes = try r.net.get(gpa, url, authorization, 64 << 20);
        errdefer gpa.free(bytes);
        var cache_path: ?[]u8 = null;
        if (r.cache) |c| store: {
            c.put(rel, bytes) catch break :store;
            const rec = res.licenceRecord(.preview);
            rec.writeSidecar(gpa, c.io, c.dir, rel) catch {};
            cache_path = c.absPath(gpa, rel) catch null;
        }
        return source.makePreview(gpa, url_owned, bytes, cache_path);
    }

    /// Download `url` into `dest` as "<source>-<id>-<title>.<ext>" with its licence sidecar.
    pub fn download(r: Remote, gpa: std.mem.Allocator, res: *const source.Result, url: []const u8, authorization: ?[]const u8, quality: @import("licence.zig").Quality, dest: Io.Dir) !source.LocalFile {
        if (url.len == 0) return error.NoDownload;
        const bytes = try r.net.get(gpa, url, authorization, 512 << 20);
        defer gpa.free(bytes);
        var fmt = source.AudioFormat.sniff(bytes);
        if (fmt == .unknown) fmt = source.AudioFormat.fromName(url);
        const name = try source.fileName(gpa, res, fmt);
        return source.storeFile(gpa, r.net.io, dest, name, bytes, res.licenceRecord(quality), fmt);
    }
};

// ---------------------------------------------------------------- JSON helpers

const Value = std.json.Value;

pub fn field(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .null) null else x;
}

pub fn str(v: Value, key: []const u8) []const u8 {
    const x = field(v, key) orelse return "";
    return switch (x) {
        .string => |s| s,
        .number_string => |s| s,
        else => "",
    };
}

pub fn num(v: Value, key: []const u8) ?f64 {
    const x = field(v, key) orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string, .string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// Integer field as decimal text (ids), duplicated into `a`.
pub fn idText(a: std.mem.Allocator, v: Value, key: []const u8) ![]const u8 {
    const x = field(v, key) orelse return "";
    return switch (x) {
        .integer => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
        .string, .number_string => |s| try a.dupe(u8, s),
        else => "",
    };
}

/// Minimal HTML entity decoding for titles (&amp; &lt; &gt; &quot; &#39; &#NN;).
pub fn unescapeHtml(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |end| if (end - i <= 8) {
            const ent = s[i + 1 .. end];
            const rep: ?u8 = if (std.mem.eql(u8, ent, "amp")) '&' else if (std.mem.eql(u8, ent, "lt")) '<' else if (std.mem.eql(u8, ent, "gt")) '>' else if (std.mem.eql(u8, ent, "quot")) '"' else if (std.mem.eql(u8, ent, "apos")) '\'' else if (ent.len > 1 and ent[0] == '#') std.fmt.parseInt(u8, ent[1..], 10) catch null else null;
            if (rep) |c| {
                try out.append(a, c);
                i = end + 1;
                continue;
            }
        };
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

test "html unescape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Rock & \"Roll\" 'x'", try unescapeHtml(arena.allocator(), "Rock &amp; &quot;Roll&quot; &#39;x&#39;"));
    try std.testing.expectEqualStrings("a & b", try unescapeHtml(arena.allocator(), "a & b"));
}
