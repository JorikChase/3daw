//! Openverse source (https://api.openverse.org/v1/audio/): no key; anonymous limits 100/min,
//! 1000/day. Searches the freesound + wikimedia_audio upstreams (NOT `category=`, which is null
//! on every Freesound item — R11 gotcha). Terms require showing "powered by Openverse".
const std = @import("std");
const Io = std.Io;
const source = @import("source.zig");
const licence = @import("licence.zig");
const remote = @import("remote.zig");
const net = @import("net.zig");

pub const base_url = "https://api.openverse.org/v1/audio/";
pub const default_upstreams = "freesound,wikimedia_audio";

pub const Openverse = struct {
    remote: remote.Remote,
    /// Comma-separated upstream sources; add ",jamendo" for full songs.
    upstreams: []const u8 = default_upstreams,

    pub fn asSource(o: *Openverse) source.Source {
        return source.Source.from(Openverse, o, .openverse);
    }

    pub fn searchUrl(o: *const Openverse, gpa: std.mem.Allocator, query: []const u8, f: source.Filters) ![]u8 {
        var q = try net.Query.init(gpa, base_url);
        errdefer q.deinit();
        try q.add("q", query);
        try q.add("source", o.upstreams);
        switch (f.licence) {
            .any => {},
            .commercial => try q.add("license_type", "commercial,modification"),
            .cc0 => try q.add("license", "cc0,pdm"),
        }
        try q.addInt("page", @max(f.page, 1));
        try q.addInt("page_size", @min(@max(f.page_size, 1), 20)); // anonymous max is 20
        return q.finish();
    }

    pub fn search(o: *Openverse, arena: std.mem.Allocator, query: []const u8, f: source.Filters) ![]source.Result {
        const url = try o.searchUrl(arena, query, f);
        const body = try o.remote.getJson(arena, url, null);
        return parse(arena, body, f);
    }

    pub fn preview(o: *Openverse, gpa: std.mem.Allocator, r: *const source.Result) !source.PreviewAudio {
        return o.remote.preview(gpa, r, r.preview_url, null);
    }

    /// Downloads the file Openverse links (`url`). For Freesound upstream that is the MP3 preview
    /// (quality `.preview`); originals need the Freesound source with OAuth.
    pub fn download(o: *Openverse, gpa: std.mem.Allocator, r: *const source.Result, dest: Io.Dir) !source.LocalFile {
        const q: licence.Quality = if (std.mem.eql(u8, r.upstream, "freesound")) .preview else .original;
        return o.remote.download(gpa, r, r.preview_url, null, q, dest);
    }
};

/// Parse an Openverse `/v1/audio/` response. Results not matching `f` are dropped.
pub fn parse(arena: std.mem.Allocator, body: []const u8, f: source.Filters) ![]source.Result {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const results = remote.field(v, "results") orelse return error.BadResponse;
    if (results != .array) return error.BadResponse;
    var out: std.ArrayList(source.Result) = .empty;
    for (results.array.items) |r| {
        const terms = licence.normalise(remote.str(r, "license"), remote.str(r, "license_version"), remote.str(r, "license_url"));
        const title_raw = remote.str(r, "title");
        const title = try remote.unescapeHtml(arena, if (title_raw.len == 0) "untitled" else title_raw);
        const author = if (remote.str(r, "creator").len == 0) "unknown" else remote.str(r, "creator");
        const landing = remote.str(r, "foreign_landing_url");
        const upstream = remote.str(r, "source");
        var original: []const u8 = "";
        if (remote.field(r, "alt_files")) |alt| if (alt == .array and alt.array.items.len > 0) {
            original = remote.str(alt.array.items[0], "url");
        };
        var res: source.Result = .{
            .kind = .openverse,
            .id = remote.str(r, "id"),
            .title = title,
            .author = author,
            .author_url = remote.str(r, "creator_url"),
            .landing_url = landing,
            .preview_url = remote.str(r, "url"),
            .original_url = original,
            .duration_s = if (remote.num(r, "duration")) |ms| ms / 1000.0 else null,
            .terms = terms,
            .upstream = upstream,
            .attribution = remote.str(r, "attribution"),
        };
        if (res.attribution.len == 0)
            res.attribution = try licence.attributionLine(arena, title, author, landing, "openverse", upstream, terms);
        if (res.id.len == 0 or !f.accepts(&res)) continue;
        try out.append(arena, res);
    }
    return out.toOwnedSlice(arena);
}

const testing = std.testing;

test "openverse fixture parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rs = try parse(a, @embedFile("testdata/openverse_search.json"), .{});
    try testing.expectEqual(@as(usize, 4), rs.len);
    try testing.expectEqualStrings("Test Kick & Snare", rs[0].title);
    try testing.expectEqualStrings("CC0-1.0", rs[0].terms.id);
    try testing.expectEqual(@as(f64, 0.441), rs[0].duration_s.?);
    try testing.expectEqualStrings("freesound", rs[0].upstream);
    try testing.expectEqualStrings("https://freesound.org/apiv2/sounds/100001/download/", rs[0].original_url);
    try testing.expectEqualStrings("CC-BY-NC-4.0", rs[1].terms.id);
    try testing.expectEqualStrings("CC-BY-SA-3.0", rs[2].terms.id);
    try testing.expectEqualStrings("", rs[2].author_url);
    try testing.expectEqualStrings("UNKNOWN", rs[3].terms.id);
    try testing.expectEqualStrings("unknown", rs[3].author);
    try testing.expect(rs[3].duration_s == null);
    try testing.expect(std.mem.indexOf(u8, rs[3].attribution, "UNKNOWN") != null);

    const com = try parse(a, @embedFile("testdata/openverse_search.json"), .{ .licence = .commercial });
    try testing.expectEqual(@as(usize, 2), com.len); // CC0 + BY-SA (SA allows commercial use)
    const short = try parse(a, @embedFile("testdata/openverse_search.json"), .{ .max_duration = 5 });
    try testing.expectEqual(@as(usize, 3), short.len); // unknown duration is kept
}

test "openverse search url" {
    var n = net.Net.init(testing.allocator, testing.io);
    defer n.deinit();
    var o: Openverse = .{ .remote = .{ .net = &n } };
    const u = try o.searchUrl(testing.allocator, "kick drum", .{ .licence = .commercial, .page = 2, .page_size = 50 });
    defer testing.allocator.free(u);
    try testing.expectEqualStrings(base_url ++ "?q=kick%20drum&source=freesound%2Cwikimedia_audio&license_type=commercial%2Cmodification&page=2&page_size=20", u);
}
