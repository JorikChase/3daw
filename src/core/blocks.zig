//! D192: tools as rows of blocks on the timeline. A **block** is a placed piece of a tool's curve:
//! start, length, loop length, its own curve (and, when `own`, its own module params) and on/off.
//! It belongs to a shaper lane (track lane, clip-pinned lane, hosted module), to a shaper device
//! (its first module) or to an automation lane (`Block.lane` = that id).
//!
//! Rules:
//!  * A lane without blocks plays its own looping curve, exactly as before blocks existed.
//!  * A lane with blocks **rests** outside them: the audio passes unchanged (an automation lane
//!    plays its breakpoints there).
//!  * Placing the first block hands the lane's curve to it and flattens the lane's own curve to its
//!    rest value. An older 3DAW, which does not know blocks, then plays the lane at rest instead
//!    of the old curve over the whole song, and removing the last block leaves the audio alone.
//!    `loop_blocks` is the way back: the earliest block's curve loops over the whole song again.
//!  * Blocks of one lane never overlap: what lands on another block cuts it (like clips).
//!  * Blocks on a clip-pinned lane count from the clip's start and move with the clip; trimming
//!    the clip's left edge keeps them on their audio (so their `start` can be negative).
//!  * The curve runs over `loop` ticks and repeats when the block is longer. `offset` = how far
//!    into the curve the block starts (left trims and splits keep the sound); never reduced
//!    modulo the loop, so both halves of a split share one clock to the sample.
//!
//! Storage is `Track.blocks`, on the lane's track (`normalize` keeps that true after every
//! command and after a collab merge, and drops blocks whose lane is gone).
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");
const arrange_auto = @import("arrange_auto.zig");

const Id = P.Id;
const Tick = time.Tick;
const Shape = P.Shape;
const Project = P.Project;
const Track = P.Track;
const none = P.none;

pub const Block = struct {
    id: Id,
    /// Shaper lane, shaper device (its first module) or automation lane.
    lane: Id,
    start: Tick,
    length: Tick,
    /// Length of one pass of the curve.
    loop: Tick,
    /// Ticks into the curve at `start` (≥ 0, may exceed `loop`).
    offset: Tick = 0,
    on: bool = true,
    /// Use the block's own module params `shape.p` instead of the lane's.
    own: bool = false,
    /// The block's curve. `depth` scales the lane's depth, `phase` adds to the lane's phase,
    /// `rate` / `free_hz` / `input` are unused (`loop` is the cycle), `target` mirrors the lane's.
    shape: Shape = .{},

    pub fn end(b: *const Block) Tick {
        return b.start + b.length;
    }
    pub fn contains(b: *const Block, t: Tick) bool {
        return t >= b.start and t < b.end();
    }
    /// Position in the curve 0..1 at lane tick `t` (the block's own phase applied).
    pub fn cycleAt(b: *const Block, t: f64) f64 {
        const c = (t - @as(f64, @floatFromInt(b.start - b.offset))) / @as(f64, @floatFromInt(@max(1, b.loop))) + b.shape.phase;
        return c - @floor(c);
    }
};

/// Shortest block and loop: a 1/128 note.
pub const min_len: Tick = @divTrunc(time.ticks_per_quarter, 32);
pub const max_blocks_per_lane = 4096;

pub const RangeOp = enum { move, copy, clear, insert, delete };

pub const cmd = struct {
    pub const AddBlock = struct {
        lane: Id,
        start: Tick,
        length: Tick,
        loop: Tick = 0,
        offset: Tick = 0,
        shape: ?Shape = null,
        pub const docs = .{ .lane = "Shaper lane or module id, or a shaper device id (its first module).", .start = "Ticks (from the clip's start on a clip lane).", .loop = "One pass of the curve in ticks; 0 = the block's length (the first block of a looping lane: the lane's cycle).", .offset = "Ticks into the curve at the start.", .shape = "The curve; omitted: the first block takes the lane's own curve, later ones start flat at rest." };
    };
    pub const SetBlock = struct {
        block: Id,
        start: Tick,
        length: Tick,
        loop: Tick,
        offset: Tick = 0,
        lane: Id = none,
        pub const docs = .{ .loop = "One pass of the curve in ticks. Scale length, loop and offset together to stretch.", .lane = "Move to another lane of the same tool; 0 = stay." };
    };
    pub const SetBlockShape = struct {
        block: Id,
        shape: Shape,
        own: ?bool = null,
        pub const docs = .{ .own = "true: use the block's own module params p; false: the lane's; omitted: unchanged." };
    };
    pub const SetBlockOn = struct { block: Id, on: bool };
    pub const SplitBlock = struct {
        block: Id,
        tick: Tick,
        pub const docs = .{ .tick = "Where to cut (lane ticks, inside the block). Returns the right part." };
    };
    pub const DuplicateBlock = struct { block: Id, start: Tick, lane: Id = none };
    pub const RemoveBlock = struct { block: Id };
    pub const LoopBlocks = struct {
        lane: Id,
        pub const docs = .{ .lane = "The lane's earliest block becomes its looping curve again and every block goes." };
    };
    /// D151 for blocks: one track's timeline blocks (not clip-pinned) over a time range.
    pub const BlocksRange = struct {
        track: Id,
        start: Tick,
        end: Tick,
        op: RangeOp,
        delta: Tick = 0,
        to: Id = none,
        pub const docs = .{ .op = "move / copy the range's blocks by delta (cut at its edges, onto track `to`'s same tools), clear them, insert empty time, or delete the time.", .to = "Target track for move / copy; 0 = the same track." };
    };
};

// ------------------------------------------------------------------ lookups

pub const Loc = P.Project.ItemLoc;

pub fn find(p: *const Project, id: Id) ?Loc {
    for (p.tracks.items, 0..) |*t, ti| for (t.blocks.items, 0..) |*b, i| if (b.id == id) return .{ .track = ti, .index = i };
    return null;
}

pub fn get(p: *const Project, id: Id) ?*const Block {
    const l = find(p, id) orelse return null;
    return &p.tracks.items[l.track].blocks.items[l.index];
}

fn getMut(p: *Project, id: Id) P.ApplyError!*Block {
    const l = find(p, id) orelse return error.NotFound;
    return &p.tracks.items[l.track].blocks.items[l.index];
}

pub fn hasAny(t: *const Track, lane: Id) bool {
    for (t.blocks.items) |*b| if (b.lane == lane) return true;
    return false;
}

/// The blocks of `lane` in time order (caller frees).
pub fn of(gpa: std.mem.Allocator, t: *const Track, lane: Id) ![]Block {
    var out: std.ArrayList(Block) = .empty;
    errdefer out.deinit(gpa);
    for (t.blocks.items) |b| if (b.lane == lane) try out.append(gpa, b);
    std.mem.sort(Block, out.items, {}, before);
    return out.toOwnedSlice(gpa);
}

/// Time order; at one start the newer block last (it wins, see the engine's overlap rule).
pub fn before(_: void, x: Block, y: Block) bool {
    return if (x.start != y.start) x.start < y.start else x.id < y.id;
}

/// The block of `lane` playing at lane tick `t`: the latest start wins, then the newest id
/// (only a concurrent edit in a shared session can make two overlap).
pub fn at(t: *const Track, lane: Id, tick: Tick) ?*const Block {
    var best: ?*const Block = null;
    for (t.blocks.items) |*b| if (b.lane == lane and b.contains(tick)) {
        if (best == null or before({}, best.?.*, b.*)) best = b;
    };
    return best;
}

const Owner = struct { track: usize, clip: Id = none, auto: bool = false };

/// What a block can sit on.
pub fn ownerOf(p: *const Project, lane: Id) ?Owner {
    if (p.findLane(lane)) |l| {
        const x = &p.tracks.items[l.track].lanes.items[l.lane];
        return if (x.slot == 0) .{ .track = l.track, .clip = x.clip } else null; // D194: a synth's LFO is no tool
    }
    if (p.findDevice(lane)) |l| return if (p.tracks.items[l.track].devices.items[l.device].kind == .shaper) .{ .track = l.track } else null;
    if (p.findAutoLane(lane)) |l| return .{ .track = l.track, .auto = true };
    return null;
}

/// Kind of the lane's tool (null: an automation lane).
fn targetOf(p: *Project, lane: Id) ?P.ShapeTarget {
    return if (p.shapeOf(lane)) |s| s.target else |_| null;
}

/// One cycle of a shape in ticks at the project's tempo.
pub fn cycleTicks(p: *const Project, s: *const Shape) Tick {
    const bar: f64 = @floatFromInt(p.beats_per_bar);
    const q: f64 = switch (s.rate) {
        .bars_4 => 4 * bar,
        .bars_2 => 2 * bar,
        .bar_1 => bar,
        .half => 2,
        .quarter => 1,
        .eighth => 0.5,
        .sixteenth => 0.25,
        .thirtysecond => 0.125,
        .eighth_triplet => 1.0 / 3.0,
        .sixteenth_triplet => 1.0 / 6.0,
        .eighth_dotted => 0.75,
        .sixteenth_dotted => 0.375,
        .free => p.tempo_bpm / 60 / @as(f64, s.free_hz),
    };
    return @intFromFloat(@round(q * @as(f64, @floatFromInt(time.ticks_per_quarter))));
}

/// The rate whose cycle is `loop` (exact note values), else a free rate at the current tempo.
fn setRate(p: *const Project, s: *Shape, loop: Tick) void {
    inline for (std.meta.fields(P.ShapeRate)) |f| {
        const r: P.ShapeRate = @enumFromInt(f.value);
        if (r != .free) {
            const probe: Shape = .{ .rate = r };
            if (@abs(cycleTicks(p, &probe) - loop) <= 1) {
                s.rate = r;
                return;
            }
        }
    }
    s.rate = .free;
    const q = @as(f64, @floatFromInt(loop)) / @as(f64, @floatFromInt(time.ticks_per_quarter));
    s.free_hz = @floatCast(std.math.clamp(p.tempo_bpm / 60 / q, 1e-4, 200));
}

fn flat(s: *const Shape) bool {
    for (s.points[0..s.n]) |pt| if (pt.y != s.points[0].y) return false;
    return true;
}

fn takeCurve(dst: *Shape, src: *const Shape) void {
    dst.n = src.n;
    dst.points = src.points;
    dst.src = src.src;
    dst.wave = src.wave;
    dst.sp = src.sp;
}

fn flatten(s: *Shape) void {
    const r = Shape.forTarget(s.target);
    takeCurve(s, &r);
    s.input = none;
}

/// Kinds that still change the audio at their rest value: without blocks such a lane must be off.
fn colours(t: P.ShapeTarget) bool {
    return t == .liquid or t == .filter_cutoff;
}

fn setLaneOn(p: *Project, lane: Id, on: bool) void {
    if (p.findLane(lane)) |l| {
        p.tracks.items[l.track].lanes.items[l.lane].on = on;
    } else if (p.findDevice(lane)) |l| p.tracks.items[l.track].devices.items[l.device].shape_on = on;
}

// ------------------------------------------------------------------ edits

fn checkPlace(o: Owner, start: Tick, length: Tick, loop: Tick, offset: Tick) P.ApplyError!void {
    const big: Tick = 1 << 60;
    if (length < min_len or loop < min_len or offset < 0) return error.BadValue;
    if (length > big or loop > big or offset > big or start > big or start < -big) return error.BadValue;
    if (o.clip == none and start < 0) return error.BadValue;
}

/// Cut a hole [s, e) into the blocks of `lane` on track `ti`, except block `keep`.
fn clearSpan(p: *Project, gpa: std.mem.Allocator, ti: usize, lane: Id, s: Tick, e: Tick, keep: Id) !void {
    if (e <= s) return;
    var i: usize = 0;
    while (i < p.tracks.items[ti].blocks.items.len) {
        const list = &p.tracks.items[ti].blocks;
        const b = list.items[i];
        if (b.lane != lane or b.id == keep or b.end() <= s or b.start >= e) {
            i += 1;
            continue;
        }
        const left = s - b.start;
        const right = b.end() - e;
        if (left < min_len and right < min_len) {
            _ = list.orderedRemove(i);
            continue;
        }
        if (left >= min_len) {
            list.items[i].length = left;
            if (right >= min_len) {
                var r = b;
                r.id = p.next_id;
                r.start = e;
                r.length = right;
                r.offset = b.offset + (e - b.start);
                try list.append(gpa, r);
                p.next_id += 1;
            }
        } else {
            list.items[i].start = e;
            list.items[i].length = right;
            list.items[i].offset = b.offset + (e - b.start);
        }
        i += 1;
    }
}

/// Cut block `id` at `tick`; returns the right part's id, null when a part would be too short.
fn split(p: *Project, gpa: std.mem.Allocator, id: Id, tick: Tick) !?Id {
    const l = find(p, id) orelse return null;
    const list = &p.tracks.items[l.track].blocks;
    const b = list.items[l.index];
    if (tick - b.start < min_len or b.end() - tick < min_len) return null;
    var r = b;
    r.id = p.next_id;
    r.start = tick;
    r.length = b.end() - tick;
    r.offset = b.offset + (tick - b.start);
    try list.append(gpa, r);
    p.next_id += 1;
    list.items[l.index].length = tick - b.start;
    return r.id;
}

/// The lane on track `dst` that is the same tool as `lane` on track `src` (D151 rule: the device
/// at the same chain position, the module at the same place in it, the track lane of the same
/// kind at the same place among its kind). null = the target has no such tool.
pub fn mapLane(p: *const Project, lane: Id, src: usize, dst: usize) ?Id {
    if (src == dst) return lane;
    const s = &p.tracks.items[src];
    const d = &p.tracks.items[dst];
    for (s.devices.items, 0..) |*x, i| if (x.id == lane) return if (i < d.devices.items.len and d.devices.items[i].kind == .shaper and d.devices.items[i].shape.target == x.shape.target) d.devices.items[i].id else null;
    for (s.lanes.items) |*l| if (l.id == lane) {
        if (l.clip != none) return null;
        const host = if (l.host == none) none else mapLane(p, l.host, src, dst) orelse return null;
        var k: usize = 0; // place among the same kind
        for (s.lanes.items) |*o| {
            if (o.id == l.id) break;
            if (o.host == l.host and o.clip == none and o.shape.target == l.shape.target) k += 1;
        }
        for (d.lanes.items) |*o| if (o.host == host and o.clip == none and o.shape.target == l.shape.target) {
            if (k == 0) return o.id;
            k -= 1;
        };
        return null;
    };
    for (s.auto_lanes.items) |*l| if (l.id == lane) {
        const addr = arrange_auto.mapAddr(p, l.addr, s.id, d.id) orelse return null;
        for (d.auto_lanes.items) |*o| if (o.addr.eql(addr)) return o.id;
        return null;
    };
    return null;
}

fn clipPinned(t: *const Track, lane: Id) bool {
    for (t.lanes.items) |*l| if (l.id == lane) return l.clip != none;
    return false;
}

fn range(p: *Project, gpa: std.mem.Allocator, a: cmd.BlocksRange) P.ApplyError!void {
    const src = p.trackIndex(a.track) orelse return error.NotFound;
    const dst = if (a.to == none) src else p.trackIndex(a.to) orelse return error.NotFound;
    if (a.start < 0 or a.end <= a.start) return error.BadValue;
    const moving = a.op == .move or a.op == .copy;
    if (moving and a.start + a.delta < 0) return error.BadValue;
    if (moving and a.delta == 0 and src == dst) return;

    // cut at the edges (a copy reads its pieces by value below, the source stays whole)
    const edges = [2]Tick{ a.start, a.end };
    if (a.op != .copy) for (edges[0..if (a.op == .insert) 1 else 2]) |t| {
        var i: usize = 0;
        while (i < p.tracks.items[src].blocks.items.len) : (i += 1) {
            const b = p.tracks.items[src].blocks.items[i];
            if (b.contains(t) and !clipPinned(&p.tracks.items[src], b.lane) and (!moving or mapLane(p, b.lane, src, dst) != null)) _ = try split(p, gpa, b.id, t);
        }
    };
    switch (a.op) {
        .clear, .delete => {
            const list = &p.tracks.items[src].blocks;
            var i: usize = 0;
            while (i < list.items.len) {
                const b = &list.items[i];
                // a sliver too short to split goes to the side its middle lies on
                const mid = b.start + @divTrunc(b.length, 2);
                if (!clipPinned(&p.tracks.items[src], b.lane) and mid >= a.start and mid < a.end) {
                    _ = list.orderedRemove(i);
                    continue;
                }
                if (a.op == .delete and b.start >= a.end and !clipPinned(&p.tracks.items[src], b.lane)) b.start -= a.end - a.start;
                i += 1;
            }
        },
        .insert => for (p.tracks.items[src].blocks.items) |*b| {
            if (b.start >= a.start and !clipPinned(&p.tracks.items[src], b.lane)) b.start += a.end - a.start;
        },
        .move, .copy => {
            var pieces: std.ArrayList(Block) = .empty;
            defer pieces.deinit(gpa);
            const list = &p.tracks.items[src].blocks;
            var i: usize = 0;
            while (i < list.items.len) {
                var b = list.items[i];
                const lane = if (clipPinned(&p.tracks.items[src], b.lane)) null else mapLane(p, b.lane, src, dst);
                if (lane == null or b.end() <= a.start or b.start >= a.end) {
                    i += 1;
                    continue;
                }
                if (a.op == .copy) {
                    const s = @max(b.start, a.start);
                    const e = @min(b.end(), a.end);
                    i += 1;
                    if (e - s < min_len) continue;
                    b.offset += s - b.start;
                    b.start = s;
                    b.length = e - s;
                } else {
                    const mid = b.start + @divTrunc(b.length, 2);
                    if (mid < a.start or mid >= a.end) {
                        i += 1;
                        continue;
                    }
                    _ = list.orderedRemove(i);
                }
                b.start = @max(0, b.start + a.delta);
                b.lane = lane.?;
                try pieces.append(gpa, b);
            }
            for (pieces.items) |b| try clearSpan(p, gpa, dst, b.lane, b.start, b.end(), none);
            for (pieces.items) |b| {
                var n = b;
                if (a.op == .copy) {
                    n.id = p.next_id;
                    p.next_id += 1;
                }
                try p.tracks.items[dst].blocks.append(gpa, n);
            }
        },
    }
}

/// After a block went away from `lane`: a tool that colours the sound even at rest goes off with
/// its last block, so "no blocks left" always means "audio unchanged".
fn lastGone(p: *Project, lane: Id) void {
    const o = ownerOf(p, lane) orelse return;
    if (o.auto or hasAny(&p.tracks.items[o.track], lane)) return;
    if (targetOf(p, lane)) |t| if (colours(t)) setLaneOn(p, lane, false);
}

pub fn apply(p: *Project, gpa: std.mem.Allocator, c: P.Command) P.ApplyError!P.Applied {
    var out: P.Applied = .{};
    switch (c) {
        .add_block => |a| {
            const o = ownerOf(p, a.lane) orelse return error.NotFound;
            const t = &p.tracks.items[o.track];
            var count: usize = 0;
            for (t.blocks.items) |*b| count += @intFromBool(b.lane == a.lane);
            if (count >= max_blocks_per_lane) return error.BadValue;
            var b: Block = .{ .id = p.next_id, .lane = a.lane, .start = a.start, .length = a.length, .loop = if (a.loop != 0) a.loop else a.length, .offset = a.offset };
            if (o.auto) {
                b.shape = a.shape orelse .{ .n = 2 };
                P.curves.settle(&b.shape);
            } else {
                const s = try p.shapeOf(a.lane);
                b.shape = Shape.forTarget(s.target);
                b.shape.p = s.p;
                if (a.shape) |x| {
                    b.shape = x;
                    P.curves.settle(&b.shape);
                    b.shape.target = s.target;
                    P.fillModuleDefaults(&b.shape);
                } else if (count == 0 and s.input == none) {
                    takeCurve(&b.shape, s);
                    // a looping lane keeps its pattern inside its first block
                    if (a.loop == 0 and !flat(s)) b.loop = @max(min_len, cycleTicks(p, s));
                }
            }
            b.shape.input = none;
            if (!b.shape.valid()) return error.BadValue;
            try checkPlace(o, b.start, b.length, b.loop, b.offset);
            try t.blocks.ensureUnusedCapacity(gpa, 1);
            p.next_id += 1;
            if (count == 0 and !o.auto) {
                const s = try p.shapeOf(a.lane);
                flatten(s);
                if (colours(s.target)) setLaneOn(p, a.lane, true);
            }
            try clearSpan(p, gpa, o.track, a.lane, b.start, b.end(), b.id);
            try p.tracks.items[o.track].blocks.append(gpa, b);
            out.created = b.id;
        },
        .set_block => |a| {
            const loc = find(p, a.block) orelse return error.NotFound;
            const cur = p.tracks.items[loc.track].blocks.items[loc.index];
            const lane = if (a.lane == none) cur.lane else a.lane;
            const o = ownerOf(p, lane) orelse return error.NotFound;
            if (lane != cur.lane and !sameTool(p, cur.lane, lane)) return error.BadValue;
            try checkPlace(o, a.start, a.length, a.loop, a.offset);
            var b = cur;
            b.lane = lane;
            b.start = a.start;
            b.length = a.length;
            b.loop = a.loop;
            b.offset = a.offset;
            try p.tracks.items[o.track].blocks.ensureUnusedCapacity(gpa, 1);
            if (o.track == loc.track) {
                p.tracks.items[loc.track].blocks.items[loc.index] = b;
            } else {
                _ = p.tracks.items[loc.track].blocks.orderedRemove(loc.index);
                p.tracks.items[o.track].blocks.appendAssumeCapacity(b);
            }
            if (lane != cur.lane) if (p.shapeOf(lane)) |s| flatten(s) else |_| {};
            try clearSpan(p, gpa, o.track, lane, b.start, b.end(), b.id);
            if (lane != cur.lane) lastGone(p, cur.lane);
        },
        .set_block_shape => |a| {
            const b = try getMut(p, a.block);
            var s = a.shape;
            s.input = none;
            if (p.shapeOf(b.lane)) |ls| s.target = ls.target else |_| {}
            P.fillModuleDefaults(&s);
            if (!s.valid()) return error.BadValue;
            P.curves.settle(&s);
            b.shape = s;
            if (a.own) |x| b.own = x;
        },
        .set_block_on => |a| (try getMut(p, a.block)).on = a.on,
        .split_block => |a| {
            if (find(p, a.block) == null) return error.NotFound;
            out.created = (try split(p, gpa, a.block, a.tick)) orelse return error.BadValue;
        },
        .duplicate_block => |a| {
            const loc = find(p, a.block) orelse return error.NotFound;
            var b = p.tracks.items[loc.track].blocks.items[loc.index];
            const from = b.lane;
            if (a.lane != none) b.lane = a.lane;
            const o = ownerOf(p, b.lane) orelse return error.NotFound;
            if (b.lane != from and !sameTool(p, from, b.lane)) return error.BadValue;
            b.start = a.start;
            try checkPlace(o, b.start, b.length, b.loop, b.offset);
            b.id = p.next_id;
            try p.tracks.items[o.track].blocks.ensureUnusedCapacity(gpa, 1);
            p.next_id += 1;
            if (b.lane != from) if (p.shapeOf(b.lane)) |s| flatten(s) else |_| {};
            try clearSpan(p, gpa, o.track, b.lane, b.start, b.end(), b.id);
            try p.tracks.items[o.track].blocks.append(gpa, b);
            out.created = b.id;
        },
        .remove_block => |a| {
            const loc = find(p, a.block) orelse return error.NotFound;
            const b = p.tracks.items[loc.track].blocks.orderedRemove(loc.index);
            lastGone(p, b.lane);
        },
        .loop_blocks => |a| {
            const o = ownerOf(p, a.lane) orelse return error.NotFound;
            if (o.auto) return error.BadValue;
            const t = &p.tracks.items[o.track];
            var first: ?Block = null;
            for (t.blocks.items) |b| if (b.lane == a.lane) {
                if (first == null or before({}, b, first.?)) first = b;
            };
            const b = first orelse return error.BadValue;
            const s = try p.shapeOf(a.lane);
            takeCurve(s, &b.shape);
            s.depth *= b.shape.depth;
            const ph = s.phase + b.shape.phase;
            s.phase = @min(ph - @floor(ph), 0.9999);
            if (b.own) s.p = b.shape.p;
            setRate(p, s, b.loop);
            removeOf(t, a.lane);
        },
        .blocks_range => |a| try range(p, gpa, a),
        else => unreachable,
    }
    return out;
}

/// Two lanes a block can move between: the same shaper kind, or two automation lanes.
pub fn sameTool(p: *Project, a: Id, b: Id) bool {
    const ta = targetOf(p, a);
    const tb = targetOf(p, b);
    if (ta == null or tb == null) return ta == null and tb == null and p.findAutoLane(a) != null and p.findAutoLane(b) != null;
    return ta.? == tb.?;
}

pub fn removeOf(t: *Track, lane: Id) void {
    var i: usize = 0;
    while (i < t.blocks.items.len) {
        if (t.blocks.items[i].lane == lane) _ = t.blocks.orderedRemove(i) else i += 1;
    }
}

/// The lane's tool became another kind: its blocks keep their curves and take the new kind's
/// default params.
pub fn retarget(p: *Project, lane: Id, target: P.ShapeTarget) void {
    for (p.tracks.items) |*t| for (t.blocks.items) |*b| if (b.lane == lane and b.shape.target != target) {
        b.shape.target = target;
        b.shape.p = P.moduleDefaults(target);
        b.own = false;
    };
}

/// Clip `clip` keeps its audio in place while its start moves by `d` ticks (a left trim).
pub fn shiftPinned(t: *Track, clip: Id, d: Tick) void {
    if (d == 0) return;
    for (t.lanes.items) |*l| if (l.clip == clip) for (t.blocks.items) |*b| if (b.lane == l.id) {
        b.start -= d;
    };
}

/// A copied clip takes its pinned lanes along (new ids), blocks included.
pub fn copyPinned(p: *Project, gpa: std.mem.Allocator, from: Id, to: Id, ti: usize) !void {
    const src = if (p.findClip(from)) |l| l.track else return;
    var i: usize = 0;
    const n = p.tracks.items[src].lanes.items.len;
    while (i < n) : (i += 1) {
        var l = p.tracks.items[src].lanes.items[i];
        if (l.clip != from) continue;
        const old = l.id;
        l.id = p.next_id;
        l.clip = to;
        try p.tracks.items[ti].lanes.append(gpa, l);
        p.next_id += 1;
        const m = p.tracks.items[src].blocks.items.len;
        for (0..m) |k| {
            var b = p.tracks.items[src].blocks.items[k];
            if (b.lane != old) continue;
            b.id = p.next_id;
            b.lane = l.id;
            try p.tracks.items[ti].blocks.append(gpa, b);
            p.next_id += 1;
        }
    }
}

/// Restored after every command (and by collab's materialize and the project loader): a block
/// lives on its lane's track, and dies with its lane.
pub fn normalize(p: *Project, gpa: std.mem.Allocator) !void {
    for (p.tracks.items, 0..) |*t, ti| {
        var i: usize = 0;
        while (i < t.blocks.items.len) {
            const lane = t.blocks.items[i].lane;
            // the usual case first: the lane is right here
            const home: ?usize = for (t.lanes.items) |*l| {
                if (l.id == lane) break ti;
            } else if (ownerOf(p, lane)) |o| o.track else null;
            if (home == null) {
                _ = t.blocks.orderedRemove(i);
            } else if (home.? != ti) {
                const b = t.blocks.items[i];
                try p.tracks.items[home.?].blocks.append(gpa, b);
                _ = t.blocks.orderedRemove(i);
            } else i += 1;
        }
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const Q = time.ticks_per_quarter;

fn fixture(gpa: std.mem.Allocator, p: *Project) !struct { t: Id, lane: Id } {
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const lane = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t } })).created;
    return .{ .t = t, .lane = lane };
}

fn ramp() Shape {
    var s: Shape = .{ .rate = .half };
    s.points[0] = .{ .x = 0, .y = 0 };
    s.points[1] = .{ .x = 1, .y = 1, .bend = 0.3 };
    return s;
}

test "D192 blocks: the first block takes the lane's curve, landing cuts, split, undo" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    _ = try h.do(gpa, &p, .{ .set_shape = .{ .target = f.lane, .shape = ramp() } }, 0);
    const a = (try h.do(gpa, &p, .{ .add_block = .{ .lane = f.lane, .start = 4 * Q, .length = 8 * Q } }, 0)).created;
    const t = &p.tracks.items[0];
    try testing.expectEqual(2 * Q, get(&p, a).?.loop); // the lane's 1/2 cycle
    try testing.expectEqual(@as(f32, 0.3), get(&p, a).?.shape.points[1].bend);
    try testing.expectEqual(@as(f32, 1), t.lanes.items[0].shape.points[0].y); // the lane rests
    try testing.expect(flat(&t.lanes.items[0].shape));
    // a later block starts flat and cuts a hole
    const b = (try h.do(gpa, &p, .{ .add_block = .{ .lane = f.lane, .start = 6 * Q, .length = 2 * Q } }, 0)).created;
    try testing.expect(flat(&get(&p, b).?.shape));
    const list = try of(gpa, t, f.lane);
    defer gpa.free(list);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqual(2 * Q, list[0].length);
    try testing.expectEqual(8 * Q, list[2].start);
    try testing.expectEqual(4 * Q, list[2].offset); // same clock as before the cut
    try testing.expectEqual(b, at(t, f.lane, 7 * Q).?.id);
    try testing.expect(at(t, f.lane, 0) == null);
    // split keeps the clock
    const r = (try h.do(gpa, &p, .{ .split_block = .{ .block = list[2].id, .tick = 9 * Q } }, 0)).created;
    try testing.expectEqual(5 * Q, get(&p, r).?.offset);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .split_block = .{ .block = r, .tick = 9 * Q } }));
    // undo everything back to the looping lane, then redo
    for (0..3) |_| try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].blocks.items.len);
    try testing.expectEqual(@as(f32, 0), p.tracks.items[0].lanes.items[0].shape.points[0].y);
    for (0..3) |_| try testing.expect(try h.redo(gpa, &p));
    try testing.expectEqual(@as(usize, 4), p.tracks.items[0].blocks.items.len);
}

test "D192 blocks: bad values, other tools, loop_blocks, cascades" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const f = try fixture(gpa, &p);
    const pan = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = f.t, .target = .pan } })).created;
    const dev = (try p.apply(gpa, .{ .add_device = .{ .track = f.t, .kind = .shaper } })).created;
    const eq = (try p.apply(gpa, .{ .add_device = .{ .track = f.t, .kind = .eq } })).created;
    const mod = (try p.apply(gpa, .{ .add_shaper_module = .{ .device = dev, .target = .liquid } })).created;
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .add_block = .{ .lane = eq, .start = 0, .length = Q } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_block = .{ .lane = f.lane, .start = -Q, .length = 4 * Q } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_block = .{ .lane = f.lane, .start = 0, .length = min_len - 1 } }));
    const a = (try p.apply(gpa, .{ .add_block = .{ .lane = f.lane, .start = Q, .length = Q, .shape = ramp() } })).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_block = .{ .block = a, .start = 0, .length = Q, .loop = Q, .lane = pan } }));
    const d = (try p.apply(gpa, .{ .duplicate_block = .{ .block = a, .start = 0, .lane = dev } })).created; // the device's volume module
    try testing.expectEqual(dev, get(&p, d).?.lane);
    // a module that colours at rest goes off with its last block, on with its first
    const m = (try p.apply(gpa, .{ .add_block = .{ .lane = mod, .start = 0, .length = Q } })).created;
    _ = try p.apply(gpa, .{ .remove_block = .{ .block = m } });
    try testing.expect(!p.tracks.items[0].lanes.items[p.findLane(mod).?.lane].on);
    _ = try p.apply(gpa, .{ .add_block = .{ .lane = mod, .start = 0, .length = Q } });
    try testing.expect(p.tracks.items[0].lanes.items[p.findLane(mod).?.lane].on);
    // back to one curve over the whole song
    _ = try p.apply(gpa, .{ .loop_blocks = .{ .lane = f.lane } });
    const s = p.tracks.items[0].lanes.items[p.findLane(f.lane).?.lane].shape;
    try testing.expectEqual(P.ShapeRate.quarter, s.rate);
    try testing.expectEqual(@as(f32, 0), s.points[0].y);
    try testing.expect(!hasAny(&p.tracks.items[0], f.lane));
    // removing the device takes its blocks and its modules' blocks
    _ = try p.apply(gpa, .{ .remove_device = .{ .device = dev } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].blocks.items.len);
}

test "D192 blocks on a clip lane follow the clip: trim, split copy, move to another track" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/a.wav", 48_000, 1, 480_000);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 4 * Q, .length = 8 * Q } })).created;
    const lane = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t1, .clip = c } })).created;
    const b = (try p.apply(gpa, .{ .add_block = .{ .lane = lane, .start = 2 * Q, .length = 2 * Q, .shape = ramp() } })).created;
    // left trim by one beat: the block stays on its audio (song beat 6)
    _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = 5 * Q, .length = 7 * Q, .offset = 24_000 } });
    try testing.expectEqual(Q, get(&p, b).?.start);
    // a copy of the clip has its own lane and block
    const c2 = (try p.apply(gpa, .{ .duplicate_clip = .{ .clip = c, .start = 20 * Q } })).created;
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].blocks.items.len);
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = c2 } });
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].blocks.items.len);
    _ = try p.apply(gpa, .{ .move_clip = .{ .clip = c, .track = t2, .start = 0 } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].blocks.items.len);
    try testing.expectEqual(@as(usize, 1), p.tracks.items[1].blocks.items.len);
}

test "D192 / D151 a time range carries its blocks: move, copy, insert, delete, across tracks" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const f = try fixture(gpa, &p);
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    _ = try p.apply(gpa, .{ .add_block = .{ .lane = f.lane, .start = 0, .length = 8 * Q, .loop = 2 * Q, .shape = ramp() } });
    // move beats 2..4 to 10..12: three pieces, the moved one keeps its clock
    _ = try p.apply(gpa, .{ .blocks_range = .{ .track = f.t, .start = 2 * Q, .end = 4 * Q, .op = .move, .delta = 8 * Q } });
    {
        const l = try of(gpa, &p.tracks.items[0], f.lane);
        defer gpa.free(l);
        try testing.expectEqual(@as(usize, 3), l.len);
        try testing.expectEqual(4 * Q, l[1].start);
        try testing.expectEqual(10 * Q, l[2].start);
        try testing.expectEqual(2 * Q, l[2].offset);
    }
    // copy leaves the source whole
    _ = try p.apply(gpa, .{ .blocks_range = .{ .track = f.t, .start = 5 * Q, .end = 7 * Q, .op = .copy, .delta = 11 * Q } });
    try testing.expectEqual(@as(usize, 4), p.tracks.items[0].blocks.items.len);
    // insert a bar at beat 6 (inside a block), delete it again: same positions
    _ = try p.apply(gpa, .{ .blocks_range = .{ .track = f.t, .start = 6 * Q, .end = 10 * Q, .op = .insert } });
    try testing.expect(at(&p.tracks.items[0], f.lane, 8 * Q) == null);
    try testing.expect(at(&p.tracks.items[0], f.lane, 11 * Q) != null);
    _ = try p.apply(gpa, .{ .blocks_range = .{ .track = f.t, .start = 6 * Q, .end = 10 * Q, .op = .delete } });
    try testing.expect(at(&p.tracks.items[0], f.lane, 7 * Q) != null);
    // onto a track without the tool: nothing moves; with it: the blocks land there
    const n = p.tracks.items[0].blocks.items.len;
    _ = try p.apply(gpa, .{ .blocks_range = .{ .track = f.t, .start = 0, .end = 2 * Q, .op = .move, .to = t2 } });
    try testing.expectEqual(n, p.tracks.items[0].blocks.items.len);
    const l2 = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t2 } })).created;
    _ = try p.apply(gpa, .{ .blocks_range = .{ .track = f.t, .start = 0, .end = 2 * Q, .op = .move, .to = t2 } });
    try testing.expectEqual(@as(usize, 1), p.tracks.items[1].blocks.items.len);
    try testing.expectEqual(l2, p.tracks.items[1].blocks.items[0].lane);
}
