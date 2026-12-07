//! src/sounds — royalty-free sound libraries for ⌘K, the browser and MCP (D32–D34, R11; WS-K).
//!
//! - `Source`: search / preview / download interface (vtable); `Openverse` (no key),
//!   `Freesound` (API key for dev, OAuth2 + PKCE public client for users, A12), `Local` (folders).
//! - `Search`: concurrent aggregator; dedup by landing URL; rank local → Freesound → Openverse;
//!   streams `Event`s through a callback.
//! - `Cache`: `~/Library/Caches/3DAW/sounds/` (previews + 10-min search responses), prunable.
//! - `Licence`: per-file record written as `<file>.licence.json`; `credits.writeFile` writes
//!   CREDITS.txt; `credits.check` lists NC/SA/ND/unknown/preview warnings for export.
//! - `Library`: wires all of the above from a `Config` (e.g. `Config.fromEnv()`).
//! Network and decoding never run on the audio thread. No keys or secrets live in this module.
const std = @import("std");
const Io = std.Io;
pub const core = @import("core");
pub const io_mod = @import("io");

pub const licence = @import("licence.zig");
pub const source = @import("source.zig");
pub const net = @import("net.zig");
pub const cache = @import("cache.zig");
pub const remote = @import("remote.zig");
pub const openverse = @import("openverse.zig");
pub const freesound = @import("freesound.zig");
pub const local = @import("local.zig");
pub const search = @import("search.zig");
pub const credits = @import("credits.zig");
pub const vorbis = @import("vorbis.zig");

pub const Source = source.Source;
pub const Result = source.Result;
pub const Filters = source.Filters;
pub const LicenceFilter = source.LicenceFilter;
pub const Kind = source.Kind;
pub const PreviewAudio = source.PreviewAudio;
pub const LocalFile = source.LocalFile;
pub const AudioFormat = source.AudioFormat;
pub const Licence = licence.Licence;
pub const Severity = licence.Severity;
pub const Search = search.Search;
pub const Event = search.Event;
pub const Callback = search.Callback;
pub const Cache = cache.Cache;
pub const Net = net.Net;
pub const Openverse = openverse.Openverse;
pub const Freesound = freesound.Freesound;
pub const Local = local.Local;

fn getenv(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len == 0) null else s;
}

pub const Config = struct {
    /// Null = `$HOME/Library/Caches/3DAW/sounds`; "" disables the disk cache.
    cache_dir: ?[]const u8 = null,
    home: ?[]const u8 = null,
    /// Development: personal Freesound API key ("Bearer <t>" for an OAuth access token).
    freesound_token: ?[]const u8 = null,
    /// Public OAuth client id of the registered 3DAW app (A12). Not a secret.
    freesound_client_id: ?[]const u8 = null,
    /// Folder for the local library source.
    local_dir: ?[]const u8 = null,
    timeout_ms: u32 = 10_000,

    /// FREESOUND_TOKEN, FREESOUND_CLIENT_ID, HOME (borrowed from the process environment).
    pub fn fromEnv() Config {
        return .{
            .home = getenv("HOME"),
            .freesound_token = getenv("FREESOUND_TOKEN"),
            .freesound_client_id = getenv("FREESOUND_CLIENT_ID"),
        };
    }
};

/// All sources wired from a `Config`. Heap-allocated (sources point into it).
pub const Library = struct {
    gpa: std.mem.Allocator,
    io: Io,
    net: Net,
    cache: ?Cache = null,
    ov: Openverse = undefined,
    fs: ?Freesound = null,
    loc: ?Local = null,
    loc_dir: ?Io.Dir = null,
    list: [3]Source = undefined,
    n: usize = 0,
    /// Owned copy of the current Freesound credential.
    fs_cred: ?[]u8 = null,

    pub fn create(gpa: std.mem.Allocator, io: Io, cfg: Config) !*Library {
        const l = try gpa.create(Library);
        errdefer gpa.destroy(l);
        l.* = .{ .gpa = gpa, .io = io, .net = .init(gpa, io) };
        l.net.timeout_ms = cfg.timeout_ms;
        errdefer l.net.deinit();

        const want_cache = !(cfg.cache_dir != null and cfg.cache_dir.?.len == 0);
        if (want_cache) blk: {
            const p = if (cfg.cache_dir) |d| try gpa.dupe(u8, d) else if (cfg.home) |h| try Cache.defaultPath(gpa, h) else break :blk;
            defer gpa.free(p);
            l.cache = Cache.open(gpa, io, p) catch null; // a missing cache only costs speed
        }
        const rem: remote.Remote = .{ .net = &l.net, .cache = if (l.cache) |*c| c else null };
        l.ov = .{ .remote = rem };
        if (cfg.local_dir) |d| {
            const dir = try Io.Dir.cwd().openDir(io, d, .{ .iterate = true });
            l.loc_dir = dir;
            l.loc = .{ .io = io, .gpa = gpa, .dir = dir, .path = d };
        }
        if (cfg.freesound_token) |t| try l.setFreesoundAuth(freesound.Auth.fromEnvValue(t));
        l.rebuild();
        return l;
    }

    pub fn destroy(l: *Library) void {
        if (l.cache) |*c| c.close();
        if (l.loc_dir) |d| d.close(l.io);
        if (l.fs_cred) |c| l.gpa.free(c);
        l.net.deinit();
        l.gpa.destroy(l);
    }

    fn rebuild(l: *Library) void {
        l.n = 0;
        if (l.loc) |*x| {
            l.list[l.n] = x.asSource();
            l.n += 1;
        }
        if (l.fs) |*x| {
            l.list[l.n] = x.asSource();
            l.n += 1;
        }
        l.list[l.n] = l.ov.asSource();
        l.n += 1;
    }

    /// Enable Freesound (after OAuth login or from a dev key). Not thread-safe with running searches.
    pub fn setFreesoundAuth(l: *Library, auth: freesound.Auth) !void {
        const cred = try l.gpa.dupe(u8, switch (auth) {
            inline else => |s| s,
        });
        if (l.fs_cred) |c| l.gpa.free(c);
        l.fs_cred = cred;
        l.fs = .{
            .remote = .{ .net = &l.net, .cache = if (l.cache) |*c| c else null },
            .auth = switch (auth) {
                .api_key => .{ .api_key = cred },
                .bearer => .{ .bearer = cred },
            },
        };
        l.rebuild();
    }

    pub fn sources(l: *Library) []const Source {
        return l.list[0..l.n];
    }

    /// A new aggregated search over all enabled sources (call `deinit` on it).
    pub fn newSearch(l: *Library) !Search {
        return Search.init(l.gpa, l.io, l.sources());
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test {
    std.testing.refAllDecls(@This());
    _ = licence;
    _ = source;
    _ = net;
    _ = cache;
    _ = remote;
    _ = openverse;
    _ = freesound;
    _ = local;
    _ = search;
    _ = vorbis;
    _ = credits;
}

test "library from config: Openverse only without a token" {
    var l = try Library.create(testing.allocator, testing.io, .{ .cache_dir = "" });
    defer l.destroy();
    try testing.expectEqual(@as(usize, 1), l.sources().len);
    try testing.expectEqual(Kind.openverse, l.sources()[0].kind());
    try l.setFreesoundAuth(.{ .api_key = "dev-key" });
    try testing.expectEqual(@as(usize, 2), l.sources().len);
    try testing.expectEqual(Kind.freesound, l.sources()[0].kind());
}

test "local source: search, sidecar licence, preview decodes WAV, download writes sidecar" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lib/drums");
    const ch = [_]f32{ 0, 0.25, -0.25, 0, 0.1 };
    try io_mod.wav.writeFile(gpa, io, tmp.dir, "lib/drums/Big Kick.wav", &.{&ch}, 44100, .pcm24);
    try io_mod.wav.writeFile(gpa, io, tmp.dir, "lib/drums/snare.wav", &.{&ch}, 44100, .pcm24);
    var side: Licence = .{ .licence_id = "", .licence_url = "", .author = "pack_author", .title = "Big Kick", .source = "local", .landing_url = "https://example.org/pack", .attribution = "" };
    side.setTerms(licence.normalise("by", "4.0", ""));
    try side.writeSidecar(gpa, io, tmp.dir, "lib/drums/Big Kick.wav");

    const base = try tmp.dir.realPathFileAlloc(io, "lib", gpa);
    defer gpa.free(base);
    var l = try Library.create(gpa, io, .{ .cache_dir = "", .local_dir = base });
    defer l.destroy();
    try testing.expectEqual(Kind.local, l.sources()[0].kind());

    var s = try l.newSearch();
    defer s.deinit();
    // Only the local source is consulted here (Openverse would hit the network).
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const rs = try l.sources()[0].search(arena.allocator(), "kick", .{});
    try testing.expectEqual(@as(usize, 1), rs.len);
    try testing.expectEqualStrings("pack_author", rs[0].author);
    try testing.expectEqualStrings("CC-BY-4.0", rs[0].terms.id);
    const none = try l.sources()[0].search(arena.allocator(), "kick", .{ .licence = .cc0 });
    try testing.expectEqual(@as(usize, 0), none.len);

    var p = try s.preview(gpa, &rs[0]);
    defer p.deinit(gpa);
    try testing.expect(!p.needs_decoder);
    try testing.expectEqual(@as(usize, 5), p.audio.?.frames());

    try tmp.dir.createDirPath(io, "proj/media");
    var media = try tmp.dir.openDir(io, "proj/media", .{});
    defer media.close(io);
    var f = try s.download(gpa, &rs[0], media);
    defer f.deinit(gpa);
    try testing.expectEqualStrings("Big Kick.wav", f.name);
    try testing.expectEqual(licence.Quality.original, f.quality);
    var c = try credits.collect(gpa, io, media, &.{f.name});
    defer c.deinit(gpa);
    try testing.expectEqualStrings("pack_author", c.licences[0].author);
    try testing.expectEqualSlices(u8, &f.sha256, c.licences[0].sha256);
}

// ---------------------------------------------------------------- network (opt-in: SOUNDS_NET=1)

fn netEnabled() bool {
    const v = getenv("SOUNDS_NET") orelse return false;
    return std.mem.eql(u8, v, "1");
}

test "net: Openverse search + preview + download (SOUNDS_NET=1)" {
    if (!netEnabled()) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const cdir = try std.fs.path.join(gpa, &.{ base, "cache" });
    defer gpa.free(cdir);
    var l = try Library.create(gpa, io, .{ .cache_dir = cdir, .timeout_ms = 20_000 });
    defer l.destroy();

    var s = try l.newSearch();
    defer s.deinit();
    const Count = struct {
        n: usize = 0,
        failed: ?anyerror = null,
        fn f(ctx: ?*anyopaque, ev: Event) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .batch => |b| c.n += b.items.len,
                .failed => |x| c.failed = x.err,
                else => {},
            }
        }
    };
    var cnt: Count = .{};
    const t0 = Io.Clock.awake.now(io);
    try s.run("kick drum", .{ .page_size = 10 }, .{ .ctx = &cnt, .func = Count.f });
    const ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    if (cnt.failed) |e| return e;
    const rs = try s.results(gpa);
    defer gpa.free(rs);
    std.debug.print("\n[net] openverse: {d} results in {d} ms\n", .{ rs.len, ms });
    try testing.expect(rs.len > 0);
    for (rs[0..@min(rs.len, 5)]) |r| std.debug.print("  {s:<16} {s:<10} {s}\n", .{ r.terms.id, r.upstream, r.title });

    // Second identical search is served from the disk cache (no new request).
    const before = l.net.requests.load(.monotonic);
    var s2 = try l.newSearch();
    defer s2.deinit();
    try s2.run("kick drum", .{ .page_size = 10 }, .none);
    try testing.expectEqual(before, l.net.requests.load(.monotonic));

    var p = try s.preview(gpa, &rs[0]);
    defer p.deinit(gpa);
    std.debug.print("  preview: {s} {d} bytes, needs_decoder={}\n", .{ @tagName(p.format), p.bytes.len, p.needs_decoder });
    try testing.expect(p.bytes.len > 1000);
    try testing.expect(p.cache_path != null);

    var f = try s.download(gpa, &rs[0], tmp.dir);
    defer f.deinit(gpa);
    std.debug.print("  download: {s} ({d} bytes, {s})\n", .{ f.name, f.size, @tagName(f.quality) });
    var c = try credits.collect(gpa, io, tmp.dir, &.{f.name});
    defer c.deinit(gpa);
    try credits.writeFile(gpa, io, tmp.dir, c.licences);
    const txt = try tmp.dir.readFileAlloc(io, credits.file_name, gpa, .limited(1 << 16));
    defer gpa.free(txt);
    std.debug.print("{s}", .{txt});
}

test "net: Freesound search (SOUNDS_NET=1 and FREESOUND_TOKEN)" {
    if (!netEnabled()) return error.SkipZigTest;
    const tok = getenv("FREESOUND_TOKEN") orelse return error.SkipZigTest;
    var l = try Library.create(testing.allocator, testing.io, .{ .cache_dir = "", .freesound_token = tok });
    defer l.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rs = try l.fs.?.search(arena.allocator(), "kick", .{ .page_size = 5 });
    try testing.expect(rs.len > 0);
}
