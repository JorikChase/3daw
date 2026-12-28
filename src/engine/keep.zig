//! Keeps the audio the audio thread reads next in physical memory (docs/perf/2026-12-dropouts.md).
//!
//! All media is ordinary heap memory. On a Mac that is short of memory, macOS compresses or swaps
//! out whatever was not read for a while: also song audio a few seconds ahead of the playhead. The
//! audio thread then waits, inside its read, until the page is back: 1 to 16 ms measured, with a
//! budget of 2.7 ms at 128 samples. No thread priority helps against that; locked pages do.
//!
//! A helper thread locks (`mlock`) every clip's audio from the playhead to `ahead` seconds on, and
//! after the start of the loop, and unlocks it when it has been played. The renderer's own buffers
//! stay locked all the time. The audio thread never waits for this thread: a page that is not
//! locked yet is read as before.
//!
//!   control thread  `plan` (every publish): what each clip reads when; hands it over
//!   helper thread   every `tick_ms`: locks and unlocks around the playhead
//!
//! macOS counts locks per page, so ranges that share a page, and an old and a new plan, may overlap.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const graph = @import("graph.zig");

pub const supported = builtin.os.tag == .macos;
/// Seconds of song kept ahead of the playhead.
pub const ahead: f64 = 6;
/// Song seconds one item covers.
const step: f64 = 4;
const tick_ms = 100;
/// Session clips can start at any time: this much of each is kept.
const session_s: f64 = 4;

extern "c" fn mlock(a: *const anyopaque, n: usize) c_int;
extern "c" fn munlock(a: *const anyopaque, n: usize) c_int;
extern "c" fn pthread_set_qos_class_self_np(qos: c_uint, rel: c_int) c_int;
extern "c" fn usleep(us: c_uint) c_int;

/// The samples one channel of one clip reads while the song is in [t0, t1).
const Item = struct {
    t0: i64,
    t1: i64,
    mem: []const f32,
    on: bool = false,

    fn same(a: *const Item, b: *const Item) bool {
        return a.t0 == b.t0 and a.t1 == b.t1 and a.mem.ptr == b.mem.ptr and a.mem.len == b.mem.len;
    }
};

pub const Plan = struct {
    items: []Item,
    /// The song uses Complex Pro HQ voices: their buffers are kept too.
    hq: bool = false,

    fn destroy(p: *Plan, gpa: std.mem.Allocator) void {
        gpa.free(p.items);
        gpa.destroy(p);
    }
    fn same(a: *const Plan, b: *const Plan) bool {
        if (a.hq != b.hq or a.items.len != b.items.len) return false;
        for (a.items, b.items) |*x, *y| if (!x.same(y)) return false;
        return true;
    }
};

/// Where the audio thread is, in samples (null loop: none).
pub const Where = struct { pos: i64, loop: ?[2]i64 = null };

pub const Stats = struct { bytes: u64 = 0, failed: u64 = 0, plans: u64 = 0 };

fn put(gpa: std.mem.Allocator, out: *std.ArrayList(Item), t0: i64, t1: i64, src: []const f32, from: f64, to: f64) !void {
    const n: f64 = @floatFromInt(src.len);
    const a: usize = @intFromFloat(std.math.clamp(@floor(@min(from, to)), 0, n));
    const b: usize = @intFromFloat(std.math.clamp(@ceil(@max(from, to)), 0, n));
    if (b > a) try out.append(gpa, .{ .t0 = t0, .t1 = t1, .mem = src[a..b] });
}

fn addClip(gpa: std.mem.Allocator, out: *std.ArrayList(Item), hq: *bool, c: *const graph.Clip, sr: f64, always: bool) !void {
    const chunk: i64 = @intFromFloat(step * sr);
    const end = if (always) @min(c.end, c.start + @as(i64, @intFromFloat(session_s * sr))) else c.end;
    var t = c.start;
    while (t < end) : (t += chunk) {
        const e = @min(t + chunk, end);
        const t0: i64 = if (always) std.math.minInt(i64) else t;
        const t1: i64 = if (always) std.math.maxInt(i64) else e;
        if (c.warp) |w| {
            // the stretchers look around the exact place: window halves, slices, look-back
            const pad = 16384;
            const a = w.map.at(@floatFromInt(t)) - pad;
            const b = w.map.at(@floatFromInt(e)) + pad;
            for ([_][2][]const f32{ w.ch, w.harm, w.perc }) |two| for (0..if (w.mono) 1 else 2) |k| try put(gpa, out, t0, t1, two[k], a, b);
            hq.* = hq.* or w.algo == .hq;
        } else {
            const pad = 256; // resampler taps
            const o: f64 = @floatFromInt(c.offset);
            const a = o + @as(f64, @floatFromInt(t - c.start)) * c.ratio - pad;
            const b = o + @as(f64, @floatFromInt(e - c.start)) * c.ratio + pad;
            for (0..if (c.mono) 1 else 2) |k| try put(gpa, out, t0, t1, c.ch[k], a, b);
        }
    }
}

/// What `g` reads when. Control thread, before the graph is handed to the audio thread.
pub fn plan(gpa: std.mem.Allocator, g: *const graph.Graph) !*Plan {
    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(gpa);
    var hq = false;
    for (g.tracks) |*t| {
        if (t.frozen) |*c| {
            try addClip(gpa, &items, &hq, c, g.sample_rate, false);
            continue;
        }
        for (t.clips) |*c| try addClip(gpa, &items, &hq, c, g.sample_rate, false);
        for (t.session) |*c| if (c.audio) |*a| try addClip(gpa, &items, &hq, a, g.sample_rate, true);
    }
    const p = try gpa.create(Plan);
    errdefer gpa.destroy(p);
    p.* = .{ .items = try items.toOwnedSlice(gpa), .hq = hq };
    return p;
}

/// Samples until the song reads `it` (0 = now); null: not within `reach`.
fn distance(it: *const Item, w: Where, reach: i64) ?i64 {
    var best: ?i64 = null;
    if (it.t1 > w.pos and it.t0 < w.pos +| reach) best = @max(0, it.t0 -| w.pos);
    // the loop jumps back to its start (always kept: the jump can come at any time)
    if (w.loop) |l| if (w.pos < l[1] and it.t1 > l[0] and it.t0 < l[0] +| reach and it.t0 < l[1]) {
        const d = (l[1] - w.pos) +| @max(0, it.t0 -| l[0]);
        best = if (best) |b| @min(b, d) else d;
    };
    return best;
}

pub const Keep = struct {
    gpa: std.mem.Allocator,
    sr: f64,
    ctx: *anyopaque,
    where: *const fn (*anyopaque) Where,
    /// Most bytes of media locked at once.
    limit: u64,
    /// The Complex Pro HQ voices (locked when a plan needs them).
    hq_mem: []const u8,
    hq_on: bool = false,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(true),
    next: std.atomic.Value(?*Plan) = .init(null),
    cur: ?*Plan = null,
    st_bytes: std.atomic.Value(u64) = .init(0),
    st_failed: std.atomic.Value(u64) = .init(0),
    st_plans: std.atomic.Value(u64) = .init(0),

    pub fn create(gpa: std.mem.Allocator, sr: f64, hq_mem: []const u8, ctx: *anyopaque, where: *const fn (*anyopaque) Where) !*Keep {
        const k = try gpa.create(Keep);
        errdefer gpa.destroy(k);
        k.* = .{ .gpa = gpa, .sr = sr, .ctx = ctx, .where = where, .limit = limitFor(memSize()), .hq_mem = hq_mem };
        k.thread = try std.Thread.spawn(.{}, run, .{k});
        return k;
    }

    pub fn destroy(k: *Keep) void {
        k.running.store(false, .release);
        if (k.thread) |t| t.join();
        if (k.next.swap(null, .acq_rel)) |p| p.destroy(k.gpa);
        if (k.cur) |p| {
            k.drop(p);
            p.destroy(k.gpa);
        }
        if (k.hq_on) unlock(k.hq_mem);
        k.gpa.destroy(k);
    }

    /// Control thread: `p` (owned from here on) describes the graph published next.
    pub fn set(k: *Keep, p: *Plan) void {
        if (k.next.swap(p, .acq_rel)) |old| old.destroy(k.gpa);
    }

    pub fn stats(k: *const Keep) Stats {
        return .{ .bytes = k.st_bytes.load(.monotonic), .failed = k.st_failed.load(.monotonic), .plans = k.st_plans.load(.monotonic) };
    }

    fn run(k: *Keep) void {
        if (comptime !supported) return;
        _ = pthread_set_qos_class_self_np(0x21, 0); // user-interactive: late here = a page fault there
        while (k.running.load(.acquire)) {
            k.tick();
            _ = usleep(tick_ms * 1000);
        }
    }

    /// One round (the helper thread; tests call it on their own).
    pub fn tick(k: *Keep) void {
        var old: ?*Plan = null;
        if (k.next.swap(null, .acq_rel)) |p| {
            if (k.cur != null and k.cur.?.same(p)) p.destroy(k.gpa) else { // a fader moved: nothing to do
                old = k.cur;
                k.cur = p;
                _ = k.st_plans.fetchAdd(1, .monotonic);
            }
        }
        const p = k.cur orelse return;
        if (p.hq and !k.hq_on) k.hq_on = lock(k.hq_mem);
        const w = k.where(k.ctx);
        var used: u64 = 0;
        for (p.items) |*it| if (it.on) {
            if (distance(it, w, k.samples(ahead)) == null) {
                unlock(std.mem.sliceAsBytes(it.mem));
                it.on = false;
            } else used += it.mem.len * 4;
        };
        // what plays soonest first: after a jump the rest can wait
        for ([_]f64{ 0.25, 1.5, ahead }) |s| for (p.items) |*it| {
            if (it.on or distance(it, w, k.samples(s)) == null) continue;
            const n = it.mem.len * 4;
            if (used + n > k.limit) continue;
            if (lock(std.mem.sliceAsBytes(it.mem))) {
                it.on = true;
                used += n;
            } else _ = k.st_failed.fetchAdd(1, .monotonic);
        };
        if (old) |o| { // after the new plan holds what both need
            k.drop(o);
            o.destroy(k.gpa);
        }
        k.st_bytes.store(used, .monotonic);
    }

    fn samples(k: *const Keep, s: f64) i64 {
        return @intFromFloat(s * k.sr);
    }
    fn drop(_: *Keep, p: *Plan) void {
        for (p.items) |*it| if (it.on) unlock(std.mem.sliceAsBytes(it.mem));
    }
};

/// Whole pages, so locking and unlocking always name the same ones.
const page = 16384;
fn pages(m: []const u8) struct { *const anyopaque, usize } {
    const a = std.mem.alignBackward(usize, @intFromPtr(m.ptr), page);
    return .{ @ptrFromInt(a), std.mem.alignForward(usize, @intFromPtr(m.ptr) + m.len, page) - a };
}
/// Lock memory that stays (the renderer's buffers). False: refused, everything works as before.
pub fn lock(m: []const u8) bool {
    if (comptime !supported) return false;
    if (m.len == 0) return false;
    const p = pages(m);
    return mlock(p[0], p[1]) == 0;
}
pub fn unlock(m: []const u8) void {
    if (comptime !supported) return;
    if (m.len == 0) return;
    const p = pages(m);
    _ = munlock(p[0], p[1]);
}

fn memSize() u64 {
    if (comptime !supported) return 0;
    var v: u64 = 0;
    var n: usize = @sizeOf(u64);
    return if (std.c.sysctlbyname("hw.memsize", &v, &n, null, 0) == 0) v else 8 << 30;
}
/// A 32nd of the machine's memory (8 GB: 256 MB = 17 stereo clips for 40 s), at most 1 GB.
pub fn limitFor(mem: u64) u64 {
    return std.math.clamp(mem / 32, 64 << 20, 1 << 30);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "distance: ahead of the playhead, behind it, and across the loop" {
    const it: Item = .{ .t0 = 1000, .t1 = 2000, .mem = &.{} };
    try testing.expectEqual(@as(?i64, 0), distance(&it, .{ .pos = 1500 }, 100));
    try testing.expectEqual(@as(?i64, 50), distance(&it, .{ .pos = 950 }, 100));
    try testing.expectEqual(@as(?i64, null), distance(&it, .{ .pos = 800 }, 100));
    try testing.expectEqual(@as(?i64, null), distance(&it, .{ .pos = 2000 }, 100)); // played
    // the loop 1000..5000: its start stays while the playhead is further on
    try testing.expectEqual(@as(?i64, 1000), distance(&it, .{ .pos = 4000, .loop = .{ 1000, 5000 } }, 100));
    try testing.expectEqual(@as(?i64, null), distance(&it, .{ .pos = 6000, .loop = .{ 1000, 5000 } }, 100)); // past it: no jump
    const s: Item = .{ .t0 = std.math.minInt(i64), .t1 = std.math.maxInt(i64), .mem = &.{} };
    try testing.expectEqual(@as(?i64, 0), distance(&s, .{ .pos = 0 }, 100)); // a session clip: always
}

test "the limit follows the machine's memory" {
    try testing.expectEqual(@as(u64, 256 << 20), limitFor(8 << 30));
    try testing.expectEqual(@as(u64, 1 << 30), limitFor(128 << 30));
}
