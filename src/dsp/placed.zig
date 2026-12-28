//! D192: a shaper module playing **placed blocks** instead of one endless curve
//! (docs/timeline-tools.md). The song outside the blocks passes untouched, bit for bit.
//!
//! Everything a block does is a function of the song position (which block, its clock, its edge
//! gain), so a render is the same at any block size and from any split of the work. The kernels
//! are the ones of `shaper.zig` (`Shaper.apply`); this file only decides *what* they are told.
//!
//!  * Edges: inside each block the first and last 5 ms fade between dry and processed, so a block
//!    can start or end anywhere without a click. Blocks that touch do not go through dry: their
//!    curves blend over the first 5 ms of the later one, and two halves of a split block (same
//!    curve, same clock) join with no blend at all.
//!  * Modules with memory (filter, crush, liquid, pitch, noise) run unheard for a moment before
//!    a block, so they are warm when it starts. The time module records the song all the time.
//!  * Edits while playing blend from the old blocks to the new ones over 5 ms, like
//!    `Shaper.setShape` does for a lane without blocks.
const std = @import("std");
const core = @import("core");
const P = core.project;
const S = @import("shaper.zig");
const smooth = @import("smooth.zig");
const Shape = P.Shape;
const Shaper = S.Shaper;
const Ctl = S.Ctl;

pub const edge_ms: f64 = 5;

pub const Join = enum(u8) {
    /// Starts out of the dry signal.
    none,
    /// Touches the block before: the two curves blend.
    blend,
    /// The other half of a split: carries on.
    same,
};

/// One block in samples from the lane's origin. Sorted, never overlapping.
pub const Seg = struct {
    a: i64,
    b: i64,
    /// Where the curve's clock is 0.
    org: f64,
    /// One pass of the curve, samples.
    w: f64,
    join: Join = .none,
    /// The block's own module params (else the lane's).
    own: bool = false,
    shape: Shape,
};

/// The lane's settings on top of every block (automation moves them).
pub const Mod = struct {
    depth: f32 = 1,
    phase: f32 = 0,
    p: [P.module_params]f32 = @splat(0),

    pub fn of(s: *const Shape) Mod {
        return .{ .depth = s.depth, .phase = s.phase, .p = s.p };
    }
};

/// A lane's blocks as the engine compiled them. `hash` tells an edit from a mere recompile.
pub const Lane = struct {
    segs: []const Seg,
    hash: u64,

    pub fn covers(l: *const Lane, x: i64) bool {
        const i = firstAfter(l.segs, x);
        return i < l.segs.len and x >= l.segs[i].a;
    }

    /// The curve value 0..1 at `x` (samples from the origin): what a curve input reads.
    pub fn valueAt(l: *const Lane, x: f64, phase: f64, rest: f32) f32 {
        const xi: i64 = @intFromFloat(@floor(x));
        const i = firstAfter(l.segs, xi);
        if (i == l.segs.len or xi < l.segs[i].a) return rest;
        const g = &l.segs[i];
        const c = (x - g.org) / g.w + g.shape.phase + phase;
        return @floatCast(S.evalCurve(&g.shape, c - @floor(c)));
    }
};

/// Automation: the blocks of a parameter's lane over `under`, what the parameter does without
/// them. A block's edges fade over `edge` samples inside it, blocks that touch blend.
pub fn over(l: *const Lane, x: i64, under: f32, edge: i64) f32 {
    const i = firstAfter(l.segs, x);
    if (i == l.segs.len or x < l.segs[i].a) return under;
    const g = &l.segs[i];
    const v = overOne(g, x, under);
    const n = @max(1, @min(edge, @divTrunc(g.b - g.a, 2)));
    const before = i > 0 and l.segs[i - 1].b == g.a;
    if (x - g.a < n and !(before and g.join == .same)) {
        const from = if (before) overOne(&l.segs[i - 1], g.a - 1, under) else under;
        return from + (v - from) * @as(f32, @floatFromInt(x - g.a)) / @as(f32, @floatFromInt(n));
    }
    const after = i + 1 < l.segs.len and l.segs[i + 1].a == g.b;
    if (g.b - x < n and !after) return under + (v - under) * @as(f32, @floatFromInt(g.b - x)) / @as(f32, @floatFromInt(n));
    return v;
}

fn overOne(g: *const Seg, x: i64, under: f32) f32 {
    const c = (@as(f64, @floatFromInt(x)) - g.org) / g.w + g.shape.phase;
    const y: f32 = @floatCast(S.evalCurve(&g.shape, c - @floor(c)));
    return if (g.shape.depth == 1) y else under + (y - under) * g.shape.depth;
}

pub fn hashOf(segs: []const Seg) u64 {
    var h: std.hash.Wyhash = .init(192);
    for (segs) |*g| {
        const nums = [_]u64{ @bitCast(g.a), @bitCast(g.b), @bitCast(g.org), @bitCast(g.w), @intFromBool(g.own), @intFromEnum(g.shape.target), g.shape.n };
        h.update(std.mem.asBytes(&nums));
        h.update(std.mem.asBytes(&[_]f32{ g.shape.depth, g.shape.phase }));
        h.update(std.mem.sliceAsBytes(g.shape.points[0..g.shape.n]));
        h.update(std.mem.asBytes(&g.shape.p));
    }
    return h.final();
}

/// Index of the first block that ends after `x`.
fn firstAfter(segs: []const Seg, x: i64) usize {
    var lo: usize = 0;
    var hi = segs.len;
    while (lo < hi) {
        const m = (lo + hi) / 2;
        if (segs[m].b > x) hi = m else lo = m + 1;
    }
    return lo;
}

/// How long before a block a module starts running unheard.
fn preroll(t: P.ShapeTarget, fs: f64) i64 {
    const s: f64 = switch (t) {
        .filter_cutoff, .crush, .noise => 0.05,
        .pitch => 0.15,
        .liquid => 0.25,
        .volume, .pan, .time, .width, .drive => 0,
    };
    return @intFromFloat(@round(s * fs));
}

const win_cap = 6;

/// A few blocks around the playhead by value: what was playing before an edit, after its graph
/// is gone.
const Win = struct {
    segs: [win_cap]Seg = undefined,
    n: u8 = 0,
    from: usize = 0,
    hash: u64 = 0,
    mod: Mod = .{},

    fn capture(w: *Win, segs: []const Seg, hash: u64, mod: *const Mod, x: i64, reach: i64) void {
        w.mod = mod.*;
        const lo = firstAfter(segs, x) -| 1;
        var hi = lo;
        while (hi < segs.len and hi - lo < win_cap) {
            hi += 1;
            if (segs[hi - 1].a > x + reach) break;
        }
        if (w.hash == hash and w.from == lo and w.n == hi - lo) return;
        w.from = lo;
        w.hash = hash;
        w.n = @intCast(hi - lo);
        @memcpy(w.segs[0..w.n], segs[lo..hi]);
    }
    fn slice(w: *const Win) []const Seg {
        return w.segs[0..w.n];
    }
};

pub const State = struct {
    /// The last call played blocks (else the endless curve).
    on: bool = false,
    cur: Win = .{},
    old: Win = .{},
    ramp: smooth.LinearRamp = .{},
};

/// What one set of blocks asks for at one sample.
const Ask = struct { idle: bool = true, e: f64 = 0, ctl: Ctl = .{ .c = 0 } };

/// Reads one set of blocks at rising positions.
const Cursor = struct {
    segs: []const Seg,
    mod: Mod,
    fs: f64,
    edge: i64,
    i: usize = std.math.maxInt(usize),
    cur: Shape = .{},
    prev: Shape = .{},
    pre: i64 = 0,

    fn init(segs: []const Seg, mod: *const Mod, fs: f64) Cursor {
        return .{ .segs = segs, .mod = mod.*, .fs = fs, .edge = @max(1, @as(i64, @intFromFloat(@round(edge_ms * 0.001 * fs)))) };
    }

    fn effective(c: *const Cursor, g: *const Seg) Shape {
        var s = g.shape;
        s.depth *= c.mod.depth;
        s.phase += c.mod.phase;
        if (!g.own) s.p = c.mod.p;
        return s;
    }

    fn place(c: *Cursor, x: i64) void {
        if (c.i < c.segs.len and c.segs[c.i].b > x) return; // still in (or before) this one
        const i = if (c.i < c.segs.len) blk: {
            var k = c.i;
            while (k < c.segs.len and c.segs[k].b <= x) k += 1;
            break :blk k;
        } else if (c.i == c.segs.len) return else firstAfter(c.segs, x);
        c.i = i;
        if (i == c.segs.len) return;
        c.cur = c.effective(&c.segs[i]);
        c.pre = preroll(c.cur.target, c.fs);
        if (i > 0 and c.segs[i].join == .blend) c.prev = c.effective(&c.segs[i - 1]);
    }

    /// Samples from `x` on (≤ `max`) with nothing to do.
    fn quiet(c: *Cursor, x: i64, max: i64) i64 {
        c.place(x);
        if (c.i == c.segs.len) return max;
        return std.math.clamp(c.segs[c.i].a - c.pre - x, 0, max);
    }

    fn ctlOf(c: *const Cursor, s: *const Shape, g: *const Seg, x: i64) Ctl {
        return Shaper.control(s, @as(f64, @floatFromInt(x)) - g.org, g.w, c.fs, null);
    }

    fn at(c: *Cursor, x: i64) Ask {
        c.place(x);
        if (c.i == c.segs.len) return .{};
        const g = &c.segs[c.i];
        if (x < g.a - c.pre) return .{};
        var out: Ask = .{ .idle = false, .ctl = c.ctlOf(&c.cur, g, x) };
        if (x < g.a) return out;
        const edge = @max(1, @min(c.edge, @divTrunc(g.b - g.a, 2)));
        const k = 1 / @as(f64, @floatFromInt(edge));
        out.e = 1;
        if (x - g.a < edge) {
            const r = (@as(f64, @floatFromInt(x - g.a)) + 0.5) * k;
            switch (g.join) {
                .none => out.e = r,
                .blend => if (c.cur.target != .time) { // time: the read-head jump crossfades itself
                    out.ctl = S.lerpCtl(c.ctlOf(&c.prev, &c.segs[c.i - 1], x), out.ctl, r);
                },
                .same => {},
            }
        }
        if (g.b - x <= edge and (c.i + 1 == c.segs.len or c.segs[c.i + 1].join == .none))
            out.e = @min(out.e, (@as(f64, @floatFromInt(g.b - x)) - 0.5) * k);
        return out;
    }

    fn target(c: *const Cursor) P.ShapeTarget {
        return c.cur.target;
    }
};

/// Mark which blocks carry on from the one before (call on the sorted list, lane params `p`).
pub fn joinUp(segs: []Seg, p: *const [P.module_params]f32) void {
    for (segs, 0..) |*g, i| {
        g.join = .none;
        if (i == 0 or segs[i - 1].b != g.a) continue;
        const q = &segs[i - 1];
        var x = q.shape;
        var y = g.shape;
        if (!q.own) x.p = p.*;
        if (!g.own) y.p = p.*;
        if (!S.blendable(&x, &y)) continue;
        const same = q.org == g.org and q.w == g.w and x.depth == y.depth and x.phase == y.phase and x.n == y.n and
            std.mem.eql(f32, &x.p, &y.p) and std.mem.eql(u8, std.mem.sliceAsBytes(x.points[0..x.n]), std.mem.sliceAsBytes(y.points[0..y.n]));
        g.join = if (same) .same else .blend;
    }
}

/// The endless curve as one block without edges, for the 5 ms between the two ways of playing.
fn endless(s: *const Shape, bpm: f64, fs: f64, bpb: u8) Seg {
    const far: i64 = 1 << 52;
    return .{ .a = -far, .b = far, .org = 0, .w = S.cycleLengthSig(s, bpm, fs, bpb), .own = true, .shape = s.* };
}

fn follows(self: *const Shaper, x0: f64) bool {
    return @abs(x0 - self.expected_x) <= 1.0;
}

/// Play `lane` over left/right; `x0` = samples from the lane's origin at left[0].
pub fn process(self: *Shaper, lane: *const Lane, mod: *const Mod, x0: f64, bpm: f64, left: []f32, right: []f32) void {
    const st = &self.pl;
    if (!st.on and self.started and follows(self, x0)) { // the first block just landed on a looping lane
        const whole = [1]Seg{endless(&self.shape, bpm, self.fs, self.beats_per_bar)};
        st.cur.n = 0;
        st.cur.capture(&whole, 1, &.{}, @intFromFloat(@round(x0)), 0);
        st.ramp.snap(1);
    }
    run(self, lane.segs, lane.hash, mod, x0, left, right);
    st.on = true;
}

/// The lane has no blocks (any more). True = this call was part of the 5 ms out of the blocks
/// and is done; false = the caller plays the endless curve as ever.
pub fn leave(self: *Shaper, s: *const Shape, x0: f64, bpm: f64, left: []f32, right: []f32) bool {
    const st = &self.pl;
    if (!st.on) return false;
    st.on = false;
    self.ramp.snap(1);
    self.has_pending = false;
    self.shape = s.*;
    self.old = s.*;
    self.started = true;
    if (!follows(self, x0) or st.cur.n == 0 and st.cur.hash == 0) return false;
    const whole = [1]Seg{endless(s, bpm, self.fs, self.beats_per_bar)};
    var h: std.hash.Wyhash = .init(193);
    h.update(std.mem.asBytes(&[_]u64{hashOf(&whole)}));
    run(self, &whole, h.final(), &.{}, x0, left, right);
    st.on = st.ramp.active();
    return true;
}

fn run(self: *Shaper, segs: []const Seg, hash: u64, mod: *const Mod, x0: f64, left: []f32, right: []f32) void {
    const st = &self.pl;
    const X0: i64 = @intFromFloat(@round(x0));
    st.ramp.len = self.ramp.len;
    const reach: i64 = 3 * @as(i64, st.ramp.len) + 16;
    if (!follows(self, x0)) { // seek, loop, first block: no blending with what played elsewhere
        self.filled = 0;
        self.head_valid = false;
        self.xf_active = false;
        self.live = .initEmpty();
        st.ramp.snap(1);
        st.cur.hash = hash;
        st.cur.n = 0;
        st.cur.from = std.math.maxInt(usize);
        st.cur.mod = mod.*;
    }
    self.expected_x = x0 + @as(f64, @floatFromInt(left.len));
    self.started = true;

    var k: usize = 0;
    while (k < left.len) {
        const x = X0 + @as(i64, @intCast(k));
        if (!st.ramp.active() and (st.cur.hash != hash or !std.meta.eql(st.cur.mod, mod.*))) {
            if (st.ramp.len == 0) {
                st.cur.capture(segs, hash, mod, x, reach);
            } else {
                st.old = st.cur;
                st.cur.capture(segs, hash, mod, x, reach);
                st.ramp.snap(0);
                st.ramp.set(1);
            }
        }
        if (st.ramp.active()) {
            const end = @min(left.len, k + st.ramp.remaining);
            var new: Cursor = .init(st.cur.slice(), &st.cur.mod, self.fs);
            var old: Cursor = .init(st.old.slice(), &st.old.mod, self.fs);
            while (k < end) : (k += 1) {
                const xx = X0 + @as(i64, @intCast(k));
                const r = st.ramp.next();
                const n = new.at(xx);
                const o = old.at(xx);
                var use = &new;
                var ask = n;
                if (n.idle and !o.idle) {
                    use = &old;
                    ask = o;
                    ask.e *= 1 - r;
                } else if (!n.idle and (o.idle or o.e == 0)) {
                    ask.e *= r;
                } else if (!n.idle) {
                    if (S.blendable(&old.cur, &new.cur)) {
                        if (new.target() != .time) ask.ctl = S.lerpCtl(o.ctl, n.ctl, r);
                        ask.e = o.e + (n.e - o.e) * r;
                    } else { // another mode or kind: through dry and back
                        if (r < 0.5) {
                            use = &old;
                            ask = o;
                        }
                        ask.e *= @abs(2 * r - 1);
                    }
                }
                self.placedSample(use, ask, xx, &left[k], &right[k]);
            }
            continue;
        }
        var cur: Cursor = .init(segs, mod, self.fs);
        while (k < left.len) {
            const xx = X0 + @as(i64, @intCast(k));
            const q: usize = @intCast(cur.quiet(xx, @intCast(left.len - k)));
            if (q > 0) {
                self.placedQuiet(left[k..][0..q], right[k..][0..q]);
                k += q;
                continue;
            }
            const stop = @min(left.len, k + @as(usize, @intCast(cur.segs[cur.i].b - xx)));
            while (k < stop) : (k += 1) {
                const xi = X0 + @as(i64, @intCast(k));
                self.placedSample(&cur, cur.at(xi), xi, &left[k], &right[k]);
            }
        }
    }
    if (!st.ramp.active()) st.cur.capture(segs, hash, mod, X0 + @as(i64, @intCast(left.len)), reach);
}

/// One sample as `ask` wants it (called by `Shaper.placedSample`).
pub inline fn sample(self: *Shaper, c: *const Cursor, ask: Ask, x: i64, l: *f32, r: *f32) void {
    if (ask.idle) return self.placedQuiet(l[0..1], r[0..1]);
    const t = c.target();
    const n = self.count;
    self.writeRing(n, l.*, r.*);
    const in = [2]f64{ l.*, r.* };
    if (!self.live.eql(.initOne(t))) self.live = self.live.intersectWith(.initOne(t));
    if (t != .time) self.head_valid = false;
    const wet = self.apply(t, ask.ctl, n, @floatFromInt(x), in);
    if (ask.e >= 1) {
        l.* = @floatCast(wet[0]);
        r.* = @floatCast(wet[1]);
    } else if (ask.e > 0) {
        l.* = @floatCast(in[0] + (wet[0] - in[0]) * ask.e);
        r.* = @floatCast(in[1] + (wet[1] - in[1]) * ask.e);
    }
    const g = &c.segs[c.i];
    const cyc = (@as(f64, @floatFromInt(x)) - g.org) / g.w + c.cur.phase;
    self.scopeSample(cyc, in, l.*, r.*);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const fs_t = 48_000.0;

fn seg(a: i64, b: i64, w: f64, s: Shape) Seg {
    return .{ .a = a, .b = b, .org = @floatFromInt(a), .w = w, .shape = s };
}

fn curve(t: P.ShapeTarget, y0: f32, y1: f32) Shape {
    var s = Shape.forTarget(t);
    s.points[0].y = y0;
    s.points[1].y = y1;
    return s;
}

fn modOf(t: P.ShapeTarget) Mod {
    return .{ .p = P.moduleDefaults(t) };
}

fn tone(l: []f32, r: []f32) void {
    for (l, r, 0..) |*a, *b, i| {
        const x: f32 = @floatFromInt(i);
        a.* = 0.5 * @sin(x * 0.031);
        b.* = 0.4 * @sin(x * 0.023 + 1);
    }
}

fn maxStep(a: []const f32) f32 {
    var m: f32 = 0;
    for (a[1..], a[0 .. a.len - 1]) |x, y| m = @max(m, @abs(x - y));
    return m;
}

fn renderPlaced(segs: []Seg, mod: *const Mod, l: []f32, r: []f32, sizes: []const usize) !void {
    joinUp(segs, &mod.p);
    var sh = try Shaper.prepare(testing.allocator, fs_t, 2);
    defer sh.deinit(testing.allocator);
    const lane: Lane = .{ .segs = segs, .hash = hashOf(segs) };
    var i: usize = 0;
    var k: usize = 0;
    while (i < l.len) : (k += 1) {
        const n = @min(sizes[k % sizes.len], l.len - i);
        process(&sh, &lane, mod, @floatFromInt(i), 120, l[i..][0..n], r[i..][0..n]);
        i += n;
    }
}

test "blocks: untouched outside, every module the same at any block size, click-free edges" {
    const N = 24_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    var l2: [N]f32 = undefined;
    var r2: [N]f32 = undefined;
    var dry: [N]f32 = undefined;
    var dry_r: [N]f32 = undefined;
    tone(&dry, &dry_r);
    for (std.enums.values(P.ShapeTarget)) |t| {
        var segs = [_]Seg{ seg(5_000, 11_000, 3_000, curve(t, 0.1, 0.8)), seg(11_000, 15_000, 4_000, curve(t, 0.9, 0.3)), seg(18_000, 21_000, 900, curve(t, 0, 1)) };
        const mod = modOf(t);
        tone(&l, &r);
        tone(&l2, &r2);
        try renderPlaced(&segs, &mod, &l, &r, &.{N});
        try renderPlaced(&segs, &mod, &l2, &r2, &.{ 64, 1, 333, 512, 17 });
        try testing.expectEqualSlices(f32, &l, &l2);
        try testing.expectEqualSlices(f32, &r, &r2);
        for ([_][2]usize{ .{ 0, 5_000 }, .{ 15_000, 18_000 }, .{ 21_000, N } }) |g| {
            try testing.expectEqualSlices(f32, dry[g[0]..g[1]], l[g[0]..g[1]]);
            try testing.expectEqualSlices(f32, dry_r[g[0]..g[1]], r[g[0]..g[1]]);
        }
        try testing.expect(!std.mem.eql(f32, dry[5_000..11_000], l[5_000..11_000]));
        // edges: no step beyond what the tone itself has (crush and noise are steps by design)
        if (t != .crush and t != .noise) for ([_]usize{ 5_000, 15_000, 18_000, 21_000 }) |e|
            try testing.expect(maxStep(l[e - 3 .. e + 3]) < 0.03);
    }
}

test "blocks: a split block sounds bit-identical to the whole one" {
    const N = 16_000;
    var l: [N]f32 = undefined;
    var r: [N]f32 = undefined;
    var l2: [N]f32 = undefined;
    var r2: [N]f32 = undefined;
    for (std.enums.values(P.ShapeTarget)) |t| {
        const c = curve(t, 0.1, 0.8);
        var whole = [_]Seg{seg(2_000, 14_000, 2_500, c)};
        var halves = [_]Seg{ seg(2_000, 7_001, 2_500, c), seg(7_001, 14_000, 2_500, c) };
        halves[1].org = 2_000;
        const mod = modOf(t);
        tone(&l, &r);
        tone(&l2, &r2);
        try renderPlaced(&whole, &mod, &l, &r, &.{256});
        try renderPlaced(&halves, &mod, &l2, &r2, &.{256});
        try testing.expectEqual(Join.same, halves[1].join);
        try testing.expectEqualSlices(f32, &l, &l2);
        try testing.expectEqualSlices(f32, &r, &r2);
    }
}

test "blocks: a volume block is gain = curve, exact inside its edges" {
    const N = 12_000;
    var l: [N]f32 = @splat(1);
    var r: [N]f32 = @splat(1);
    var s = curve(.volume, 0, 1);
    s.depth = 0.5; // the block's depth scales the lane's
    var segs = [_]Seg{seg(2_000, 10_000, 4_000, s)};
    const mod: Mod = .{ .depth = 0.5 };
    try renderPlaced(&segs, &mod, &l, &r, &.{512});
    for ([_]usize{ 2_300, 5_000, 7_777, 9_700 }) |i| {
        const y = @as(f64, @floatFromInt((i - 2_000) % 4_000)) / 4_000;
        try testing.expectApproxEqAbs(1 - 0.25 * (1 - y), @as(f64, l[i]), 1e-6);
    }
}

test "blocks: edits while playing stay click-free (move, delete, first block, back to looping)" {
    const n = 480;
    var sh = try Shaper.prepare(testing.allocator, fs_t, 0);
    defer sh.deinit(testing.allocator);
    const loop = curve(.volume, 0.2, 0.2);
    var a = [_]Seg{seg(0, 40_000, 40_000, curve(.volume, 0.1, 0.1))};
    var b = [_]Seg{seg(20_000, 40_000, 20_000, curve(.volume, 0.6, 0.6))};
    const la: Lane = .{ .segs = &a, .hash = hashOf(&a) };
    const lb: Lane = .{ .segs = &b, .hash = hashOf(&b) };
    const mod: Mod = .{};
    var all: [n * 12]f32 = @splat(1);
    var rr: [n * 12]f32 = @splat(1);
    for (0..12) |i| {
        const x0: f64 = @floatFromInt(i * n);
        const l = all[i * n ..][0..n];
        const r = rr[i * n ..][0..n];
        switch (i) {
            0, 1, 2, 10, 11 => if (!leave(&sh, &loop, x0, 120, l, r)) {
                sh.setShape(&loop);
                sh.processAtSample(x0, 120, l, r);
            },
            3, 4, 5, 8, 9 => process(&sh, &la, &mod, x0, 120, l, r),
            else => process(&sh, &lb, &mod, x0, 120, l, r), // the block is somewhere later: dry here
        }
    }
    try testing.expectApproxEqAbs(@as(f32, 0.2), all[100], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.1), all[n * 5], 1e-6);
    try testing.expectEqual(@as(f32, 1), all[n * 8 - 1]);
    try testing.expectApproxEqAbs(@as(f32, 0.2), all[n * 12 - 1], 1e-6);
    try testing.expect(maxStep(&all) < 0.01); // 5 ms ramps: 0.9 / 240 per sample
}
