//! Search aggregator for ⌘K / browser / MCP: queries every source concurrently, de-duplicates by
//! landing URL (keeping the higher-ranked source: local → Freesound → Openverse), and streams
//! results through a callback as each source answers.
//!
//! One `Search` = one query. Create a new one per (debounced) keystroke; to abandon a running one,
//! run `run` inside `io.concurrent` and cancel the future. Results stay valid until `deinit`.
const std = @import("std");
const Io = std.Io;
const source = @import("source.zig");

const Result = source.Result;
const Kind = source.Kind;

pub const Event = union(enum) {
    /// New unique results from one source, in that source's order.
    batch: struct { kind: Kind, items: []const Result },
    /// Results emitted earlier that a higher-ranked duplicate has replaced: remove them from the list.
    superseded: []const Result,
    /// A source failed (network, HTTP status, parse); the others continue.
    failed: struct { kind: Kind, err: anyerror },
    /// Every source has finished.
    done,
};

/// Called serially (never concurrently), possibly from worker threads. Must not block for long.
pub const Callback = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, ev: Event) void,

    pub fn call(c: Callback, ev: Event) void {
        c.func(c.ctx, ev);
    }

    pub const none: Callback = .{ .func = struct {
        fn f(_: ?*anyopaque, _: Event) void {}
    }.f };
};

/// Dedup key: lower-case landing URL without scheme, "www." and trailing slash.
pub fn dedupKey(a: std.mem.Allocator, r: *const Result) ![]u8 {
    var u = r.landing_url;
    if (u.len == 0) return std.fmt.allocPrint(a, "{s}:{s}", .{ r.sourceName(), r.id });
    for ([_][]const u8{ "https://", "http://" }) |p| if (std.ascii.startsWithIgnoreCase(u, p)) {
        u = u[p.len..];
        break;
    };
    if (std.ascii.startsWithIgnoreCase(u, "www.")) u = u[4..];
    while (u.len > 0 and u[u.len - 1] == '/') u = u[0 .. u.len - 1];
    return std.ascii.allocLowerString(a, u);
}

pub const Search = struct {
    gpa: std.mem.Allocator,
    io: Io,
    sources: []const source.Source,
    /// One arena per source (results, keys); freed in `deinit`.
    arenas: []std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,
    merged: std.ArrayList(Result) = .empty,
    seen: std.StringHashMapUnmanaged(usize) = .empty,
    errors: usize = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io, sources: []const source.Source) !Search {
        const arenas = try gpa.alloc(std.heap.ArenaAllocator, sources.len);
        for (arenas) |*a| a.* = .init(gpa);
        return .{ .gpa = gpa, .io = io, .sources = sources, .arenas = arenas };
    }

    pub fn deinit(s: *Search) void {
        s.merged.deinit(s.gpa);
        s.seen.deinit(s.gpa);
        for (s.arenas) |*a| a.deinit();
        s.gpa.free(s.arenas);
        s.* = undefined;
    }

    /// Query all sources concurrently; blocks until all are done. Events go to `cb`.
    pub fn run(s: *Search, query: []const u8, filters: source.Filters, cb: Callback) Io.Cancelable!void {
        var group: Io.Group = .init;
        for (s.sources, 0..) |_, i| {
            group.concurrent(s.io, work, .{ s, i, query, filters, cb }) catch {
                try work(s, i, query, filters, cb);
            };
        }
        try group.await(s.io);
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        cb.call(.done);
    }

    fn work(s: *Search, i: usize, query: []const u8, filters: source.Filters, cb: Callback) Io.Cancelable!void {
        const src = s.sources[i];
        const arena = s.arenas[i].allocator(); // only this task touches arena i
        const got = src.search(arena, query, filters) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            s.errors += 1;
            cb.call(.{ .failed = .{ .kind = src.kind(), .err = e } });
            return;
        };
        s.ingest(arena, src.kind(), got, filters, cb) catch |e| {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            cb.call(.{ .failed = .{ .kind = src.kind(), .err = e } });
        };
    }

    /// Merge one source's results (also usable directly, e.g. for cached results).
    pub fn ingest(s: *Search, arena: std.mem.Allocator, kind: Kind, items: []const Result, filters: source.Filters, cb: Callback) !void {
        var added: std.ArrayList(Result) = .empty;
        var gone: std.ArrayList(Result) = .empty;
        // Keys computed outside the lock.
        const keys = try arena.alloc([]u8, items.len);
        for (items, keys) |*r, *k| k.* = try dedupKey(arena, r);

        try s.mutex.lock(s.io);
        defer s.mutex.unlock(s.io);
        for (items, keys) |r, k| {
            if (!filters.accepts(&r)) continue;
            const gop = try s.seen.getOrPut(s.gpa, k);
            if (!gop.found_existing) {
                gop.value_ptr.* = s.merged.items.len;
                try s.merged.append(s.gpa, r);
                try added.append(arena, r);
                continue;
            }
            const old = &s.merged.items[gop.value_ptr.*];
            if (r.kind.rank() < old.kind.rank()) {
                try gone.append(arena, old.*);
                old.* = r;
                try added.append(arena, r);
            }
        }
        if (gone.items.len != 0) cb.call(.{ .superseded = gone.items });
        if (added.items.len != 0) cb.call(.{ .batch = .{ .kind = kind, .items = added.items } });
    }

    /// All unique results so far, ranked (local, Freesound, Openverse; source order within each).
    /// Shallow copy owned by `gpa`; strings stay owned by the Search.
    pub fn results(s: *Search, gpa: std.mem.Allocator) ![]Result {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const out = try gpa.dupe(Result, s.merged.items);
        std.mem.sort(Result, out, {}, struct {
            fn lt(_: void, a: Result, b: Result) bool {
                return a.kind.rank() < b.kind.rank();
            }
        }.lt); // std.mem.sort is stable (insertion/block sort)
        return out;
    }

    fn sourceFor(s: *const Search, k: Kind) ?source.Source {
        for (s.sources) |src| if (src.kind() == k) return src;
        return null;
    }

    pub fn preview(s: *Search, gpa: std.mem.Allocator, r: *const Result) !source.PreviewAudio {
        const src = s.sourceFor(r.kind) orelse return error.NoSource;
        return src.preview(gpa, r);
    }

    pub fn download(s: *Search, gpa: std.mem.Allocator, r: *const Result, dest: Io.Dir) !source.LocalFile {
        const src = s.sourceFor(r.kind) orelse return error.NoSource;
        return src.download(gpa, r, dest);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const openverse = @import("openverse.zig");
const freesound = @import("freesound.zig");
const licence = @import("licence.zig");

/// Fake source: parses a fixture, optionally after a delay, optionally failing.
const Fake = struct {
    kind: Kind,
    body: []const u8 = "",
    delay_ms: i64 = 0,
    fail: bool = false,
    extra: []const Result = &.{},

    pub fn search(f: *Fake, arena: std.mem.Allocator, _: []const u8, filters: source.Filters) ![]Result {
        if (f.delay_ms != 0) try Io.sleep(testing.io, .fromMilliseconds(f.delay_ms), .awake);
        if (f.fail) return error.HttpStatus;
        return switch (f.kind) {
            .openverse => openverse.parse(arena, f.body, filters),
            .freesound => freesound.parse(arena, f.body, filters),
            else => arena.dupe(Result, f.extra),
        };
    }
    pub fn preview(_: *Fake, _: std.mem.Allocator, _: *const Result) !source.PreviewAudio {
        return error.Unsupported;
    }
    pub fn download(_: *Fake, _: std.mem.Allocator, _: *const Result, _: Io.Dir) !source.LocalFile {
        return error.Unsupported;
    }
};

const Log = struct {
    batches: usize = 0,
    superseded: usize = 0,
    failed: usize = 0,
    done: bool = false,
    order: [8]Kind = undefined,
    fn f(ctx: ?*anyopaque, ev: Event) void {
        const l: *Log = @ptrCast(@alignCast(ctx.?));
        switch (ev) {
            .batch => |b| {
                l.order[l.batches] = b.kind;
                l.batches += 1;
            },
            .superseded => |x| l.superseded += x.len,
            .failed => l.failed += 1,
            .done => l.done = true,
        }
    }
};

test "dedup key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = licence.normalise("cc0", "", "");
    const r1: Result = .{ .kind = .openverse, .id = "x", .title = "", .author = "", .landing_url = "https://freesound.org/people/A/sounds/1", .preview_url = "", .terms = t };
    const r2: Result = .{ .kind = .freesound, .id = "1", .title = "", .author = "", .landing_url = "http://www.Freesound.org/people/a/sounds/1/", .preview_url = "", .terms = t };
    try testing.expectEqualStrings(try dedupKey(a, &r1), try dedupKey(a, &r2));
}

test "aggregate: concurrent, dedup prefers Freesound over Openverse, ranks local first, streams" {
    const ov_body = @embedFile("testdata/openverse_search.json");
    const fs_body = @embedFile("testdata/freesound_search.json");
    const local_hit: Result = .{ .kind = .local, .id = "kick.wav", .title = "kick", .author = "you", .landing_url = "file:///lib/kick.wav", .preview_url = "kick.wav", .terms = licence.user_owned };

    // Openverse answers first, Freesound later: the shared sound 100001 is emitted by Openverse,
    // then superseded by Freesound.
    var ov: Fake = .{ .kind = .openverse, .body = ov_body };
    var fs: Fake = .{ .kind = .freesound, .body = fs_body, .delay_ms = 80 };
    var lo: Fake = .{ .kind = .local, .extra = &.{local_hit}, .delay_ms = 20 };
    const srcs = [_]source.Source{ source.Source.from(Fake, &ov, .openverse), source.Source.from(Fake, &fs, .freesound), source.Source.from(Fake, &lo, .local) };

    var s = try Search.init(testing.allocator, testing.io, &srcs);
    defer s.deinit();
    var log: Log = .{};
    try s.run("kick", .{}, .{ .ctx = &log, .func = Log.f });
    try testing.expect(log.done);
    try testing.expectEqual(@as(usize, 3), log.batches);
    try testing.expectEqual(Kind.openverse, log.order[0]); // streamed in arrival order
    try testing.expectEqual(@as(usize, 1), log.superseded);

    const rs = try s.results(testing.allocator);
    defer testing.allocator.free(rs);
    // 1 local + 3 freesound + 3 openverse (4 minus the duplicate) = 7
    try testing.expectEqual(@as(usize, 7), rs.len);
    try testing.expectEqual(Kind.local, rs[0].kind);
    try testing.expectEqual(Kind.freesound, rs[1].kind);
    try testing.expectEqualStrings("100001", rs[1].id);
    for (rs[4..]) |r| {
        try testing.expectEqual(Kind.openverse, r.kind);
        try testing.expect(!std.mem.eql(u8, r.id, "00000000-0000-4000-8000-000000000001"));
    }
}

test "aggregate: a failing source does not stop the others; filters apply" {
    var ov: Fake = .{ .kind = .openverse, .body = @embedFile("testdata/openverse_search.json") };
    var fs: Fake = .{ .kind = .freesound, .fail = true };
    const srcs = [_]source.Source{ source.Source.from(Fake, &ov, .openverse), source.Source.from(Fake, &fs, .freesound) };
    var s = try Search.init(testing.allocator, testing.io, &srcs);
    defer s.deinit();
    var log: Log = .{};
    try s.run("x", .{ .licence = .cc0 }, .{ .ctx = &log, .func = Log.f });
    try testing.expectEqual(@as(usize, 1), log.failed);
    const rs = try s.results(testing.allocator);
    defer testing.allocator.free(rs);
    try testing.expectEqual(@as(usize, 1), rs.len);
    try testing.expectEqualStrings("CC0-1.0", rs[0].terms.id);
}
