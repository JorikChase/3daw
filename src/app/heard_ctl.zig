//! D192 step 3: the clips' waveforms after the track's shaper tools, for the window.
//!
//! `engine.heard` renders a track in pieces; here is the cache and the one background thread that
//! fills it. The window asks for the pieces it draws (`provider`), so only what is on screen is
//! ever rendered. An edit makes pieces stale: they keep showing their old picture until the new
//! one is ready, unless their clips moved (then the plain waveform shows meanwhile).
//!
//! Threading: everything runs on the UI thread except `Job.run`, which reads only its own reduced
//! project and immutable media buffers.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const engine = @import("engine");
const ui = @import("ui");

const H = engine.heard;
const Id = core.Id;

const Ref = struct { track: Id, k: u32 };

const Piece = struct {
    /// What it should show (null: no tool acts here), as of project revision `rev`.
    want: ?H.Key = null,
    rev: u64 = std.math.maxInt(u64),
    /// What `sum` shows.
    have: ?H.Key = null,
    sum: ?io_mod.summary.Summary = null,
    /// A new number per picture (what the window uploaded).
    gen: u64 = 0,
    /// This version could not be rendered: do not try it again.
    failed: u64 = 0,
    used: u64 = 0,
};

const Job = struct {
    gpa: std.mem.Allocator,
    ref: Ref,
    key: H.Key,
    project: core.Project,
    media: *const io_mod.MediaStore,
    out: anyerror!io_mod.summary.Summary = error.Canceled,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn run(j: *Job) void {
        j.out = H.summarise(j.gpa, &j.project, j.media, j.ref.track, j.ref.k);
        j.done.store(true, .release);
    }
};

/// Pictures kept when nothing on screen needs them (about 0.3 MB each).
const keep = 96;

pub const Heard = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(Ref, *Piece) = .empty,
    seeds: std.AutoHashMapUnmanaged(Id, u64) = .empty,
    seeds_rev: u64 = std.math.maxInt(u64),
    job: ?*Job = null,
    frame: u64 = 1,
    gen: u64 = 0,
    /// Set each frame by `sync`; only used inside it and the window's frame.
    project: ?*const core.Project = null,
    /// Nothing the last frame drew is missing or stale (tests, screenshots).
    settled: std.atomic.Value(bool) = .init(true),

    pub fn deinit(h: *Heard) void {
        h.reset();
        h.map.deinit(h.gpa);
        h.seeds.deinit(h.gpa);
    }

    /// Forget everything (project replaced). Waits for a running render.
    pub fn reset(h: *Heard) void {
        if (h.job) |j| h.finish(j, false);
        var it = h.map.valueIterator();
        while (it.next()) |x| h.free(x.*);
        h.map.clearRetainingCapacity();
        h.seeds.clearRetainingCapacity();
        h.seeds_rev = std.math.maxInt(u64);
        h.project = null;
    }

    fn free(h: *Heard, x: *Piece) void {
        if (x.sum) |*s| s.deinit(h.gpa);
        h.gpa.destroy(x);
    }

    fn finish(h: *Heard, j: *Job, use: bool) void {
        if (j.thread) |t| t.join();
        h.job = null;
        defer {
            j.project.deinit(h.gpa);
            h.gpa.destroy(j);
        }
        if (j.out) |sum| {
            var s = sum;
            const x = h.map.get(j.ref) orelse return s.deinit(h.gpa);
            if (!use) return s.deinit(h.gpa);
            if (x.sum) |*old| old.deinit(h.gpa);
            x.sum = s;
            x.have = j.key;
            h.gen += 1;
            x.gen = h.gen;
        } else |e| {
            if (use) std.log.warn("waveform after the tools: {t}", .{e});
            if (h.map.get(j.ref)) |x| x.failed = j.key.all;
        }
    }

    /// Once per frame, before the window's frame.
    pub fn sync(h: *Heard, p: *const core.Project, media: *const io_mod.MediaStore) void {
        h.project = p;
        if (h.job) |j| if (j.done.load(.acquire)) h.finish(j, true);
        // the last frame's needs: a picture that is only out of date first (someone is editing it)
        var next: ?Ref = null;
        var next_rank: u64 = std.math.maxInt(u64);
        var it = h.map.iterator();
        while (it.next()) |en| {
            const x = en.value_ptr.*;
            if (x.used != h.frame) continue;
            const w = x.want orelse continue;
            if (x.failed == w.all or (x.have != null and x.have.?.all == w.all)) continue;
            const rank = (if (x.sum != null) @as(u64, 0) else 1 << 32) + en.key_ptr.k;
            if (rank < next_rank) {
                next = en.key_ptr.*;
                next_rank = rank;
            }
        }
        h.settled.store(next == null and h.job == null, .release);
        if (h.job == null) if (next) |r| h.start(p, media, r) catch |e| {
            if (e != error.OutOfMemory) h.map.get(r).?.failed = h.map.get(r).?.want.?.all;
        };
        if (h.map.count() > keep) h.trim();
        h.frame += 1;
    }

    fn start(h: *Heard, p: *const core.Project, media: *const io_mod.MediaStore, r: Ref) !void {
        const tr = &p.tracks.items[p.trackIndex(r.track) orelse return error.NotFound];
        const key = H.keyOf(p, tr, H.trackSeed(p, tr), r.k) orelse return;
        const j = try h.gpa.create(Job);
        errdefer h.gpa.destroy(j);
        j.* = .{ .gpa = h.gpa, .ref = r, .key = key, .project = try H.reduce(h.gpa, p, tr, r.k), .media = media };
        errdefer j.project.deinit(h.gpa);
        j.thread = try std.Thread.spawn(.{}, Job.run, .{j});
        h.job = j;
    }

    fn trim(h: *Heard) void {
        var old: [32]Ref = undefined;
        var n: usize = 0;
        var it = h.map.iterator();
        while (it.next()) |en| if (n < old.len and en.value_ptr.*.used + 120 < h.frame) {
            old[n] = en.key_ptr.*;
            n += 1;
        };
        for (old[0..n]) |r| h.free(h.map.fetchRemove(r).?.value);
    }

    pub fn provider(h: *Heard) ui.types.HeardProvider {
        return .{ .ctx = h, .piece_frames = H.piece, .get = get };
    }

    fn get(ctx: ?*anyopaque, track: Id, k: u32) ?ui.types.HeardPiece {
        const h: *Heard = @ptrCast(@alignCast(ctx.?));
        const p = h.project orelse return null;
        const e = h.map.getOrPut(h.gpa, .{ .track = track, .k = k }) catch return null;
        if (!e.found_existing) {
            const x = h.gpa.create(Piece) catch {
                h.map.removeByPtr(e.key_ptr);
                return null;
            };
            x.* = .{};
            e.value_ptr.* = x;
        }
        const x = e.value_ptr.*;
        x.used = h.frame;
        if (x.rev != p.revision) {
            const tr = &p.tracks.items[p.trackIndex(track) orelse return null];
            x.rev = p.revision;
            x.want = H.keyOf(p, tr, h.seed(p, tr), k);
        }
        const w = x.want orelse return null;
        const s = &(x.sum orelse return null);
        if (x.have.?.clips != w.clips) return null;
        return .{ .gen = x.gen, .sample_rate = s.sample_rate, .hop = s.hop, .levels = @intCast(s.levels.len), .ctx = x, .level = level };
    }

    fn level(ctx: *const anyopaque, k: u32) ui.SummaryLevel {
        const x: *const Piece = @ptrCast(@alignCast(ctx));
        const l = x.sum.?.levels[k];
        return .{ .words = l.words, .spectrum = l.spectrum };
    }

    fn seed(h: *Heard, p: *const core.Project, tr: *const core.Track) u64 {
        if (h.seeds_rev != p.revision) {
            h.seeds.clearRetainingCapacity();
            h.seeds_rev = p.revision;
        }
        const e = h.seeds.getOrPut(h.gpa, tr.id) catch return H.trackSeed(p, tr);
        if (!e.found_existing) e.value_ptr.* = H.trackSeed(p, tr);
        return e.value_ptr.*;
    }
};
