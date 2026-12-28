//! D198: curves as keyframes. One place for what a curve *is*, shared by the sound
//! (`dsp/shaper.zig`) and the drawing (`ui/rows_ui.zig`), so both read the same value:
//!
//! - `eval`: the value of a `Shape` at a position in its cycle, for every segment type.
//! - `bake`: the points of a source (LFO, envelope, random). A source keeps its settings in the
//!   shape and its points are always written with it, so playback, older apps and the drawing
//!   never need to know the source. Editing a point turns it into drawn keyframes.
//! - Edits of several points at once: move, scale, flip, reverse, segment type, simplify, insert a
//!   curve into a span, take a span out.
//!
//! A segment belongs to the point that *ends* it (as `bend` always did). Points are selected with a
//! bit mask (`max_shape_points` = 32).
const std = @import("std");
const P = @import("project.zig");
const Id = P.Id;
const Shape = P.Shape;
const Point = P.ShapePoint;
const max = P.max_shape_points;

/// Type of the segment that ends at a point. `curve` = straight, or bent by `bend`.
/// `smooth` = cubic Hermite through the points' tangents (`tan`).
/// 32 bits wide so `ShapePoint` has no padding (it is hashed and compared as bytes).
pub const Seg = enum(u32) { curve, s_curve, step, hold, smooth };
/// `ShapePoint.tan`: take the tangent from the neighbours (no overshoot).
pub const auto_tan: f32 = 2;

pub const Source = enum { drawn, lfo, envelope, random };
pub const Wave = enum { sine, triangle, saw_up, saw_down, square, pulse };

/// What `Shape.sp` means per source: name, range, default.
pub const Param = struct { name: []const u8, min: f32, max: f32, def: f32, percent: bool = true };
pub fn params(src: Source) []const Param {
    return switch (src) {
        .drawn => &.{},
        .lfo => &.{.{ .name = "Shape", .min = 0.02, .max = 0.98, .def = 0.5 }},
        .envelope => &.{
            .{ .name = "Attack", .min = 0, .max = 1, .def = 0.1 },
            .{ .name = "Decay", .min = 0, .max = 1, .def = 0.3 },
            .{ .name = "Sustain", .min = 0, .max = 1, .def = 0.5 },
            .{ .name = "Release", .min = 0, .max = 1, .def = 0.3 },
        },
        .random => &.{
            .{ .name = "Steps", .min = 2, .max = 30, .def = 8, .percent = false },
            .{ .name = "Seed", .min = 0, .max = 999, .def = 1, .percent = false },
            .{ .name = "Glide", .min = 0, .max = 1, .def = 0 },
        },
    };
}

pub const CurveOp = enum { move, scale, flip, reverse, segment, simplify, keyframes, preset };

pub const cmd = struct {
    /// Edit the points of one curve in place (MCP; the UI writes whole shapes).
    pub const EditCurve = struct {
        target: Id,
        op: CurveOp,
        from: f32 = 0,
        to: f32 = 1,
        dx: f32 = 0,
        dy: f32 = 0,
        sx: f32 = 1,
        sy: f32 = 1,
        seg: Seg = .smooth,
        bend: f32 = 0,
        tolerance: f32 = 0.02,
        preset: u16 = 0,
        pub const docs = .{
            .target = "Block, shaper lane, hosted module or shaper device id.",
            .op = "move (dx, dy) | scale (sx, sy; time from the first selected point, value around their middle) | flip (upside down) | reverse (in time) | segment (type `seg`) | simplify (fewest points within `tolerance`) | keyframes (LFO / envelope / random becomes drawn keyframes) | preset (put preset curve `preset` into the span).",
            .from = "Points at cycle positions from..to (0..1) are edited.",
            .to = "See from.",
            .dx = "move: cycle positions.",
            .dy = "move: value.",
            .sx = "scale: time factor > 0.",
            .sy = "scale: value factor.",
            .seg = "segment: curve | s_curve | step | hold | smooth.",
            .bend = "segment: bend -1..1 of curve and s_curve (0 = straight).",
            .tolerance = "simplify: largest allowed change of the value, 0..1.",
            .preset = "preset: index of the preset curve.",
        };
    };
};

// ------------------------------------------------------------------ evaluation

/// Exponential segment bend: monotonic, exact at (0,0) and (1,1); 0 is straight.
pub inline fn bendCurve(t: f64, bend: f64) f64 {
    if (@abs(bend) < 1e-6) return t;
    const k = bend * 6.0;
    return (@exp(k * t) - 1.0) / (@exp(k) - 1.0);
}

pub fn slopeOf(tan: f32) f64 {
    return @tan(@as(f64, std.math.clamp(tan, -0.995, 0.995)) * std.math.pi / 2.0);
}
pub fn tanOf(slope: f64) f32 {
    return @floatCast(std.math.clamp(std.math.atan(slope) * 2.0 / std.math.pi, -0.995, 0.995));
}

const Pt = struct { x: f64, y: f64 };

/// Neighbour of point `i` in the endless repetition of the cycle; null = the curve jumps there.
fn neighbour(pts: []const Point, i: usize, comptime forward: bool) ?Pt {
    const x0: f64 = pts[i].x;
    const y0: f64 = pts[i].y;
    var j = i;
    var off: f64 = 0;
    for (0..pts.len) |_| {
        if (forward) {
            j += 1;
            if (j == pts.len) {
                j = 0;
                off += 1;
            }
        } else {
            if (j == 0) {
                j = pts.len;
                off -= 1;
            }
            j -= 1;
        }
        const q = Pt{ .x = @as(f64, pts[j].x) + off, .y = pts[j].y };
        if (@abs(q.x - x0) > 1e-7) return q;
        if (@abs(q.y - y0) > 1e-7) return null;
    }
    return null;
}

/// Slope of the smooth curve through point `i` (value per cycle).
pub fn slopeAt(pts: []const Point, i: usize) f64 {
    if (pts[i].tan <= 1) return slopeOf(pts[i].tan);
    const x: f64 = pts[i].x;
    const y: f64 = pts[i].y;
    const a = neighbour(pts, i, false);
    const b = neighbour(pts, i, true);
    if (a == null and b == null) return 0;
    if (a == null) return (b.?.y - y) / (b.?.x - x);
    if (b == null) return (y - a.?.y) / (x - a.?.x);
    const h0 = x - a.?.x;
    const h1 = b.?.x - x;
    const s0 = (y - a.?.y) / h0;
    const s1 = (b.?.y - y) / h1;
    if (s0 * s1 <= 0) return 0; // a peak or a dip stays where it is drawn
    const p = (s0 * h1 + s1 * h0) / (h0 + h1);
    const m = 2 * @min(@min(@abs(s0), @abs(s1)), 0.5 * @abs(p));
    return if (s0 < 0) -m else m;
}

fn hermite(t: f64, w: f64, ya: f64, yb: f64, ma: f64, mb: f64) f64 {
    const t2 = t * t;
    const t3 = t2 * t;
    return (2 * t3 - 3 * t2 + 1) * ya + (t3 - 2 * t2 + t) * w * ma + (3 * t2 - 2 * t3) * yb + (t3 - t2) * w * mb;
}

/// Curve value at x ∈ [0, 1) within one cycle (no phase applied).
pub fn eval(s: *const Shape, x: f64) f64 {
    const n: usize = @max(1, @min(s.n, max));
    const pts = s.points[0..n];
    if (n == 1) return pts[0].y;
    var j: usize = 0; // first point with x > position
    while (j < n and @as(f64, pts[j].x) <= x) j += 1;
    const ia = if (j == 0) n - 1 else j - 1;
    const ib = if (j == n) 0 else j;
    const xa = if (j == 0) @as(f64, pts[ia].x) - 1 else @as(f64, pts[ia].x);
    const xb = if (j == n) @as(f64, pts[ib].x) + 1 else @as(f64, pts[ib].x);
    const ya: f64 = pts[ia].y;
    const yb: f64 = pts[ib].y;
    const w = xb - xa;
    if (!(w > 0)) return yb;
    const t = (x - xa) / w;
    const bend: f64 = pts[ib].bend;
    return switch (pts[ib].seg) {
        .curve => ya + (yb - ya) * bendCurve(t, bend),
        .s_curve => ya + (yb - ya) * (if (t < 0.5) 0.5 * bendCurve(t * 2, bend) else 1 - 0.5 * bendCurve((1 - t) * 2, bend)),
        .step => ya + (yb - ya) * @min(1.0, @floor(t * 4) / 3),
        .hold => ya,
        .smooth => std.math.clamp(hermite(t, w, ya, yb, slopeAt(pts, ia), slopeAt(pts, ib)), 0, 1),
    };
}

/// Value just before / after a position (a jump has two).
fn evalEdge(s: *const Shape, x: f32, after: bool) f32 {
    if (after) {
        if (x >= 1) return s.points[s.n - 1].y;
        return @floatCast(eval(s, x));
    }
    for (s.points[0..s.n]) |p| if (p.x == x) return p.y; // the first point there ends the segment before
    return @floatCast(eval(s, @min(x, 0.9999999)));
}

// ------------------------------------------------------------------ sources

fn pt(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}
/// Not inlined: LLVM (zig 0.16, wasm32 with simd128) fails to compile the sine in `bake` otherwise.
noinline fn sm(x: f32, y: f32, slope: f64) Point {
    return .{ .x = x, .y = y, .seg = .smooth, .tan = tanOf(slope) };
}
fn set(s: *Shape, list: []const Point) void {
    s.n = @intCast(list.len);
    for (list, 0..) |p, i| s.points[i] = p;
}

fn rand(seed: u32, i: u32) f32 {
    var z = seed *% 0x9E3779B9 +% i *% 0x85EBCA6B +% 0x9E3779B9;
    z = (z ^ (z >> 16)) *% 0x85EBCA6B;
    z = (z ^ (z >> 13)) *% 0xC2B2AE35;
    z ^= z >> 16;
    return @as(f32, @floatFromInt(z >> 8)) / 16777215.0;
}

/// Switch `s` to source `src` with its default settings (depth, rate and phase stay).
pub fn setSource(s: *Shape, src: Source) void {
    if (s.src == src) return;
    s.src = src;
    s.sp = @splat(0);
    for (params(src), 0..) |q, i| s.sp[i] = q.def;
    bake(s);
}

/// Write the points of the shape's source. `drawn` keeps its own.
pub fn bake(s: *Shape) void {
    for (params(s.src), 0..) |q, i| s.sp[i] = if (std.math.isFinite(s.sp[i])) std.math.clamp(s.sp[i], q.min, q.max) else q.def;
    if (s.src != .drawn) for (params(s.src).len..s.sp.len) |i| {
        s.sp[i] = 0;
    };
    switch (s.src) {
        .drawn => return,
        .lfo => {
            const k = s.sp[0]; // where the wave turns
            const pi = std.math.pi;
            switch (s.wave) {
                .sine => { // skewed by `k`: each half is a quarter-exact sine
                    const a = k / 2;
                    const b = k + (1 - k) / 2;
                    set(s, &.{ sm(0, 0, 0), sm(a, 0.5, pi / 2.0 / k), sm(k, 1, 0), sm(b, 0.5, -pi / 2.0 / (1 - k)), sm(1, 0, 0) });
                },
                .triangle => set(s, &.{ pt(0, 0), pt(k, 1), pt(1, 0) }),
                .saw_up => set(s, &.{ pt(0, 0), .{ .x = 1, .y = 1, .bend = 2 * k - 1 } }),
                .saw_down => set(s, &.{ pt(0, 1), .{ .x = 1, .y = 0, .bend = 1 - 2 * k } }),
                .square => set(s, &.{ pt(0, 1), pt(k, 1), pt(k, 0), pt(1, 0) }),
                .pulse => set(s, &.{ pt(0, 1), .{ .x = k, .y = 0, .bend = -0.6 }, pt(1, 0) }),
            }
        },
        .envelope => {
            const total = @max(1, s.sp[0] + s.sp[1] + s.sp[3]);
            const a = @min(1, s.sp[0] / total);
            const d = @min(1, a + s.sp[1] / total);
            const r = @max(d, 1 - s.sp[3] / total);
            const su = s.sp[2];
            set(s, &.{ pt(0, 0), .{ .x = a, .y = 1, .bend = -0.3 }, .{ .x = d, .y = su, .bend = -0.5 }, pt(r, su), .{ .x = 1, .y = 0, .bend = -0.5 } });
        },
        .random => {
            const n: u32 = @intFromFloat(@round(s.sp[0]));
            const seed: u32 = @intFromFloat(@round(s.sp[1]));
            const glide = s.sp[2] >= 0.5;
            var list: [max]Point = undefined;
            for (0..n) |i| list[i] = .{ .x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)), .y = rand(seed, @intCast(i)), .seg = if (glide) .smooth else .hold };
            list[n] = list[0];
            list[n].x = 1;
            set(s, list[0 .. n + 1]);
        },
    }
}

/// The source a shape really is: an older app may have moved points of an LFO without knowing it.
pub fn sourceOf(s: *const Shape) Source {
    if (s.src == .drawn) return .drawn;
    var b = s.*;
    bake(&b);
    return if (samePoints(&b, s)) s.src else .drawn;
}

fn samePoints(a: *const Shape, b: *const Shape) bool {
    if (a.n != b.n) return false;
    for (a.points[0..a.n], b.points[0..a.n]) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// Every write of a shape goes through here: a source sent without points gets them; one sent with
/// other points than its own is a drawn curve.
pub fn settle(s: *Shape) void {
    if (s.src == .drawn) return;
    var b = s.*;
    bake(&b);
    const empty: Shape = .{};
    if (samePoints(&b, s) or samePoints(&empty, s)) s.* = b else s.src = .drawn;
}

/// `s` played `n` times within one cycle; null = too many points.
pub fn repeated(s: *const Shape, n: u8) ?Shape {
    var o = s.*;
    if (n <= 1) return o;
    o.src = .drawn;
    o.n = 0;
    const w = 1 / @as(f32, @floatFromInt(n));
    for (0..n) |k| for (s.points[0..s.n], 0..) |p, i| {
        var q = p;
        q.x = @min(1, (@as(f32, @floatFromInt(k)) + p.x) * w);
        if (q.tan <= 1) q.tan = tanOf(slopeOf(q.tan) / w);
        if (i == 0 and k > 0) { // the pass before ended here: one point when the value is the same
            q.seg = .curve;
            q.bend = 0;
            if (o.points[o.n - 1].y == q.y) continue;
        }
        if (o.n >= max) return null;
        o.points[o.n] = q;
        o.n += 1;
    };
    return o;
}

// ------------------------------------------------------------------ selections

pub const Mask = u32;

pub fn all(s: *const Shape) Mask {
    return if (s.n >= 32) ~@as(Mask, 0) else (@as(Mask, 1) << @intCast(s.n)) - 1;
}
pub fn has(m: Mask, i: usize) bool {
    return i < 32 and m >> @intCast(i) & 1 == 1;
}
pub fn bit(i: usize) Mask {
    return @as(Mask, 1) << @intCast(i);
}
pub fn inSpan(s: *const Shape, from: f32, to: f32) Mask {
    var m: Mask = 0;
    for (s.points[0..s.n], 0..) |p, i| if (p.x >= from - 1e-6 and p.x <= to + 1e-6) {
        m |= bit(i);
    };
    return m;
}

pub const Box = struct { x0: f32 = 1, x1: f32 = 0, y0: f32 = 1, y1: f32 = 0 };
pub fn bounds(s: *const Shape, m: Mask) Box {
    var b: Box = .{};
    for (s.points[0..s.n], 0..) |p, i| if (has(m, i)) {
        b.x0 = @min(b.x0, p.x);
        b.x1 = @max(b.x1, p.x);
        b.y0 = @min(b.y0, p.y);
        b.y1 = @max(b.y1, p.y);
    };
    return b;
}

// ------------------------------------------------------------------ edits

/// Put the selected points at new places: the cycle's ends keep their x, nobody passes a neighbour
/// that is not selected, values stay in 0..1.
fn place(s: *Shape, m: Mask, comptime f: anytype, ctx: anytype) void {
    const old = s.points;
    const n: usize = s.n;
    for (0..n) |i| if (has(m, i)) {
        const q = f(ctx, old[i]);
        s.points[i].y = std.math.clamp(q[1], 0, 1);
        if (i == 0 or i + 1 == n) continue;
        var lo: f32 = 0;
        var hi: f32 = 1;
        var j = i;
        while (j > 0) {
            j -= 1;
            if (!has(m, j) or j == 0) {
                lo = old[j].x;
                break;
            }
        }
        j = i + 1;
        while (j < n) : (j += 1) if (!has(m, j) or j + 1 == n) {
            hi = old[j].x;
            break;
        };
        s.points[i].x = std.math.clamp(q[0], lo, hi);
    };
    for (1..n) |i| s.points[i].x = @max(s.points[i].x, s.points[i - 1].x);
}

pub fn move(s: *Shape, m: Mask, dx: f32, dy: f32) void {
    const D = struct { dx: f32, dy: f32 };
    // the group keeps its form in value: it stops when its first point meets the edge
    const b = bounds(s, m);
    const d = D{ .dx = dx, .dy = if (b.y1 < b.y0) 0 else std.math.clamp(dy, -b.y0, 1 - b.y1) };
    place(s, m, struct {
        fn f(c: D, p: Point) [2]f32 {
            return .{ p.x + c.dx, p.y + c.dy };
        }
    }.f, d);
}

/// Scale around (cx, cy).
pub fn scale(s: *Shape, m: Mask, cx: f32, cy: f32, sx: f32, sy: f32) void {
    const D = struct { cx: f32, cy: f32, sx: f32, sy: f32 };
    place(s, m, struct {
        fn f(c: D, p: Point) [2]f32 {
            return .{ c.cx + (p.x - c.cx) * c.sx, c.cy + (p.y - c.cy) * c.sy };
        }
    }.f, D{ .cx = cx, .cy = cy, .sx = @max(0, sx), .sy = sy });
}

/// Upside down: around the middle of the selection, or of the whole range for all points.
pub fn flip(s: *Shape, m: Mask) void {
    const b = bounds(s, m);
    const sum: f32 = if (m == all(s)) 1 else b.y0 + b.y1;
    for (s.points[0..s.n], 0..) |*p, i| if (has(m, i)) {
        p.y = std.math.clamp(sum - p.y, 0, 1);
        if (p.tan <= 1) p.tan = -p.tan;
    };
}

/// Backwards in time from the first to the last selected point. false = too many points.
pub fn reverse(s: *Shape, m: Mask) bool {
    var a: usize = max;
    var b: usize = 0;
    for (0..s.n) |i| if (has(m, i)) {
        a = @min(a, i);
        b = @max(b, i);
    };
    if (a >= b) return true;
    var o = s.*;
    // a held value jumps at its end; backwards it has to jump at its start: write the jump out
    var j = a + 1;
    while (j <= b) : (j += 1) if (o.points[j].seg == .hold) {
        if (o.points[j - 1].y != o.points[j].y) {
            if (!insertAt(&o, j, .{ .x = o.points[j].x, .y = o.points[j - 1].y })) return false;
            b += 1;
            o.points[j + 1].seg = .curve;
            o.points[j + 1].bend = 0;
        } else o.points[j].seg = .curve;
    };
    s.* = o;
    const x0 = o.points[a].x;
    const x1 = o.points[b].x;
    for (a..b + 1) |i| {
        const src = o.points[a + b - i];
        s.points[i].x = if (i == a) x0 else if (i == b) x1 else x0 + x1 - src.x;
        s.points[i].y = src.y;
        s.points[i].tan = if (src.tan <= 1) -src.tan else src.tan;
        if (i > a) { // the segment that began at `src` now ends here
            const g = o.points[a + b - i + 1];
            s.points[i].seg = g.seg;
            s.points[i].bend = if (g.seg == .curve) -g.bend else g.bend;
        }
    }
    return true;
}

/// Type of the segments between selected points; of the one that ends at a single point.
pub fn setSeg(s: *Shape, m: Mask, seg: Seg, bend: f32) void {
    const one = @popCount(m) == 1;
    for (1..@as(usize, s.n)) |i| {
        const sel = if (one) has(m, i) or (i == 1 and has(m, 0)) else has(m, i) and has(m, i - 1);
        if (!sel) continue;
        s.points[i].seg = seg;
        s.points[i].bend = if (seg == .curve or seg == .s_curve) bend else 0;
    }
}

/// The type shared by the segments `setSeg` would change, null when they differ.
pub fn segOf(s: *const Shape, m: Mask) ?struct { seg: Seg, bent: bool } {
    const one = @popCount(m) == 1;
    var out: ?Point = null;
    for (1..@as(usize, s.n)) |i| {
        const sel = if (one) has(m, i) or (i == 1 and has(m, 0)) else has(m, i) and has(m, i - 1);
        if (!sel) continue;
        const p = s.points[i];
        if (out) |q| if (q.seg != p.seg or (p.seg == .curve and (q.bend != 0) != (p.bend != 0))) return null;
        out = p;
    }
    const q = out orelse return null;
    return .{ .seg = q.seg, .bent = q.bend != 0 };
}

pub fn insertAt(s: *Shape, at: usize, p: Point) bool {
    if (s.n >= max) return false;
    var i: usize = s.n;
    while (i > at) : (i -= 1) s.points[i] = s.points[i - 1];
    s.points[at] = p;
    s.n += 1;
    return true;
}

fn removeAt(s: *Shape, at: usize) void {
    for (at..@as(usize, s.n) - 1) |i| s.points[i] = s.points[i + 1];
    s.n -= 1;
}

/// Remove the selected points; the cycle's two ends stay.
pub fn remove(s: *Shape, m: Mask) void {
    var i: usize = s.n;
    while (i > 0) {
        i -= 1;
        if (i > 0 and i + 1 < s.n and has(m, i)) removeAt(s, i);
    }
}

/// A point on the curve at `x` that does not change it; its index, null when there is no room.
pub fn pointOn(s: *Shape, x: f32) ?usize {
    for (s.points[0..s.n], 0..) |p, i| if (@abs(p.x - x) < 1e-6) return i;
    if (x <= s.points[0].x or x >= s.points[s.n - 1].x) return null;
    var j: usize = 1;
    while (s.points[j].x < x) j += 1;
    const a = s.points[j - 1];
    const b = s.points[j];
    const f = (x - a.x) / (b.x - a.x);
    var q = Point{ .x = x, .y = @floatCast(eval(s, x)) };
    var e = b;
    switch (b.seg) {
        // part of an exponential is an exponential with a proportional bend
        .curve => {
            q.bend = b.bend * f;
            e.bend = b.bend * (1 - f);
        },
        .hold => q.seg = .hold,
        // part of a cubic is a cubic: pin the slopes at all three points
        .smooth => {
            const ma = slopeAt(s.points[0..s.n], j - 1);
            const mb = slopeAt(s.points[0..s.n], j);
            const h: f64 = 1e-4 * @as(f64, b.x - a.x);
            q.seg = .smooth;
            q.tan = tanOf((eval(s, @as(f64, x) + h) - eval(s, @as(f64, x) - h)) / (2 * h));
            if (s.n >= max) return null;
            s.points[j - 1].tan = tanOf(ma);
            e.tan = tanOf(mb);
        },
        .s_curve, .step => {
            q.seg = .curve;
            e.seg = .curve;
            e.bend = 0;
        },
    }
    if (!insertAt(s, j, q)) return null;
    s.points[j + 1] = e;
    return j;
}

/// Replace the span [x0, x1] with the whole curve `src`. false = it needs too many points.
pub fn insert(s: *Shape, x0: f32, x1: f32, src: *const Shape) bool {
    if (!(x1 - x0 > 1e-4)) return false;
    var o = s.*;
    o.src = .drawn;
    const ya = evalEdge(s, x0, false);
    const yb = evalEdge(s, x1, true);
    const whole = x0 <= 1e-6 and x1 >= 1 - 1e-6;
    if (!whole) {
        // tangents and bends of what stays are kept by points on the curve at both ends
        if (x0 > 1e-6 and pointOn(&o, x0) == null) return false;
        if (x1 < 1 - 1e-6 and pointOn(&o, x1) == null) return false;
    }
    var part = src.*;
    if (part.phase != 0) part.phase = 0;
    var out: Shape = o;
    out.n = 0;
    const add = struct {
        fn f(d: *Shape, p: Point) bool {
            if (d.n >= max) return false;
            d.points[d.n] = p;
            d.n += 1;
            return true;
        }
    }.f;
    if (!whole and x0 > 1e-6) {
        for (o.points[0..o.n]) |p| if (p.x < x0 - 1e-6 and !add(&out, p)) return false;
        for (o.points[0..o.n]) |p| if (@abs(p.x - x0) <= 1e-6) {
            var q = p;
            q.y = ya;
            if (!add(&out, q)) return false;
            break;
        };
    }
    const w = x1 - x0;
    for (part.points[0..part.n], 0..) |p, i| {
        var q = p;
        q.x = std.math.clamp(x0 + p.x * w, x0, x1);
        if (q.tan <= 1) q.tan = tanOf(slopeOf(q.tan) / w);
        if (i == 0) {
            q.seg = .curve;
            q.bend = 0;
            // the same value: one point does for both
            if (out.n > 0 and @abs(out.points[out.n - 1].y - q.y) < 1e-6 and out.points[out.n - 1].x == q.x) {
                if (part.n > 1 and part.points[1].seg == .smooth) out.points[out.n - 1].tan = q.tan;
                continue;
            }
        }
        if (!add(&out, q)) return false;
    }
    if (!whole and x1 < 1 - 1e-6) {
        var k: usize = o.n;
        while (k > 0 and o.points[k - 1].x > x1 - 1e-6) k -= 1;
        // the last of the points at x1 begins what stays
        while (k + 1 < o.n and @abs(o.points[k + 1].x - x1) <= 1e-6) k += 1;
        if (@abs(out.points[out.n - 1].y - yb) >= 1e-6) {
            if (!add(&out, .{ .x = x1, .y = yb, .tan = o.points[k].tan })) return false;
        }
        for (o.points[k + 1 .. o.n]) |p| if (!add(&out, p)) return false;
    }
    if (out.n < 2 or !out.valid()) return false;
    s.* = out;
    return true;
}

/// The span [x0, x1] as a curve of its own (0..1).
pub fn extract(s: *const Shape, x0: f32, x1: f32) ?Shape {
    if (!(x1 - x0 > 1e-4)) return null;
    var o = s.*;
    if (x0 > 1e-6 and pointOn(&o, x0) == null) return null;
    if (x1 < 1 - 1e-6 and pointOn(&o, x1) == null) return null;
    var out = o;
    out.src = .drawn;
    out.n = 0;
    var first = true;
    for (o.points[0..o.n], 0..) |p, i| {
        if (p.x < x0 - 1e-6 or p.x > x1 + 1e-6) continue;
        // of two points at the start the later one begins the span
        if (first and i + 1 < o.n and @abs(o.points[i + 1].x - x0) <= 1e-6 and x0 > 1e-6) continue;
        var q = p;
        q.x = std.math.clamp((p.x - x0) / (x1 - x0), 0, 1);
        if (q.tan <= 1) q.tan = tanOf(slopeOf(q.tan) * (x1 - x0));
        if (first) {
            q.seg = .curve;
            q.bend = 0;
        }
        first = false;
        out.points[out.n] = q;
        out.n += 1;
        if (@abs(p.x - x1) <= 1e-6 and x1 < 1 - 1e-6) break;
    }
    if (out.n < 2) return null;
    out.points[0].x = 0;
    out.points[out.n - 1].x = 1;
    return out;
}

const samples = 193;
fn sample(s: *const Shape, x0: f32, x1: f32) [samples]f32 {
    var o: [samples]f32 = undefined;
    for (&o, 0..) |*y, i| y.* = @floatCast(eval(s, @min(0.9999999, x0 + (x1 - x0) * (@as(f64, @floatFromInt(i)) + 0.5) / samples)));
    return o;
}
fn worst(a: *const [samples]f32, s: *const Shape, x0: f32, x1: f32) f32 {
    const b = sample(s, x0, x1);
    var m: f32 = 0;
    for (a, b) |x, y| m = @max(m, @abs(x - y));
    return m;
}

fn thin(s: *Shape, ref: *const [samples]f32, x0: f32, x1: f32, tol: f32) void {
    while (s.n > 2) {
        var best: usize = 0;
        var err: f32 = tol;
        for (1..@as(usize, s.n) - 1) |i| {
            if (s.points[i].x < x0 - 1e-6 or s.points[i].x > x1 + 1e-6) continue;
            var t = s.*;
            removeAt(&t, i);
            const e = worst(ref, &t, x0, x1);
            if (e <= err) {
                err = e;
                best = i;
            }
        }
        if (best == 0) return;
        removeAt(s, best);
    }
}

/// Fewest points within `tol` of the curve between the first and the last selected point: as it is
/// typed, and with its slanted segments made smooth; the shorter one wins.
pub fn simplify(s: *Shape, m: Mask, tol: f32) void {
    const b = bounds(s, m);
    if (b.x1 <= b.x0) return;
    const ref = sample(s, b.x0, b.x1);
    var plain = s.*;
    thin(&plain, &ref, b.x0, b.x1, tol);
    var spline = s.*;
    for (1..@as(usize, spline.n)) |i| {
        const p = &spline.points[i];
        if (p.x <= b.x0 + 1e-6 or p.x > b.x1 + 1e-6 or p.x - spline.points[i - 1].x < 1e-6) continue;
        if (p.seg == .curve and @abs(p.y - spline.points[i - 1].y) > 1e-6) p.seg = .smooth;
    }
    if (worst(&ref, &spline, b.x0, b.x1) <= tol) {
        thin(&spline, &ref, b.x0, b.x1, tol);
        if (spline.n < plain.n) plain = spline;
    }
    s.* = plain;
}

// ------------------------------------------------------------------ command

pub fn applyEdit(p: *P.Project, a: cmd.EditCurve) P.ApplyError!void {
    for ([_]f32{ a.from, a.to, a.dx, a.dy, a.sx, a.sy, a.bend, a.tolerance }) |x| if (!std.math.isFinite(x)) return error.BadValue;
    if (a.from < 0 or a.to > 1 or a.to < a.from or a.sx <= 0 or @abs(a.bend) > 1 or a.tolerance < 0 or a.tolerance > 1) return error.BadValue;
    const dst = if (P.blocks.find(p, a.target)) |l| &p.tracks.items[l.track].blocks.items[l.index].shape else try p.shapeOf(a.target);
    var s = dst.*;
    s.src = .drawn;
    const m = inSpan(&s, a.from, a.to);
    if (m == 0 and a.op != .preset and a.op != .keyframes) return error.BadValue;
    const b = bounds(&s, m);
    switch (a.op) {
        .move => move(&s, m, a.dx, a.dy),
        .scale => scale(&s, m, b.x0, (b.y0 + b.y1) / 2, a.sx, a.sy),
        .flip => flip(&s, m),
        .reverse => if (!reverse(&s, m)) return error.BadValue,
        .segment => setSeg(&s, m, a.seg, a.bend),
        .simplify => simplify(&s, m, a.tolerance),
        .keyframes => {},
        .preset => {
            if (a.preset >= P.curve_presets.len) return error.BadValue;
            var c: Shape = .{};
            P.curve_presets[a.preset].applyTo(&c);
            if (!insert(&s, a.from, a.to, &c)) return error.BadValue;
        },
    }
    if (!s.valid()) return error.BadValue;
    dst.* = s;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
fn mk(list: []const Point) Shape {
    var s: Shape = .{};
    set(&s, list);
    return s;
}
fn same(a: *const Shape, b: *const Shape, tol: f64) !void {
    for (0..997) |i| {
        const x = (@as(f64, @floatFromInt(i)) + 0.5) / 997;
        try testing.expectApproxEqAbs(eval(a, x), eval(b, x), tol);
    }
}

test "D198 eval: hold, steps, S and smooth; a spline meets its points, does not overshoot, joins across the loop" {
    var s = mk(&.{ pt(0, 0.2), .{ .x = 0.5, .y = 0.8, .seg = .hold }, .{ .x = 1, .y = 0.2, .seg = .step } });
    try testing.expectEqual(@as(f64, @as(f32, 0.2)), eval(&s, 0.499));
    try testing.expectApproxEqAbs(@as(f64, 0.8), eval(&s, 0.5), 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.6), eval(&s, 0.65), 1e-6);
    s = mk(&.{ pt(0, 0), .{ .x = 0.3, .y = 0.9, .seg = .smooth }, .{ .x = 0.6, .y = 1, .seg = .smooth }, .{ .x = 1, .y = 0, .seg = .smooth } });
    var prev = eval(&s, 0);
    for (1..600) |i| {
        const y = eval(&s, @as(f64, @floatFromInt(i)) / 1000);
        try testing.expect(y >= prev - 1e-12 and y <= 1); // rises to the top without a bump
        prev = y;
    }
    for (s.points[0..4]) |p| try testing.expectApproxEqAbs(@as(f64, p.y), eval(&s, @min(p.x, 0.999999)), 1e-3);
    // no corner at a point: the slope from both sides agrees
    const h = 1e-5;
    const l = (eval(&s, 0.3) - eval(&s, 0.3 - h)) / h;
    const r = (eval(&s, 0.3 + h) - eval(&s, 0.3)) / h;
    try testing.expectApproxEqAbs(l, r, 2e-2);
    // a tangent set by hand is the slope there
    s.points[1].tan = tanOf(2);
    try testing.expectApproxEqAbs(@as(f64, 2), (eval(&s, 0.3 + h) - eval(&s, 0.3)) / h, 2e-2);
}

test "D198 sources: every wave and setting is valid; the sine is a sine; random repeats per seed" {
    var s: Shape = .{};
    setSource(&s, .lfo);
    const three = repeated(&s, 3).?;
    try testing.expect(three.valid());
    for (0..300) |i| try testing.expectApproxEqAbs(eval(&s, @mod(@as(f64, @floatFromInt(i)) / 100, 1)), eval(&three, @as(f64, @floatFromInt(i)) / 300), 1e-3);
    for (0..400) |i| {
        const x = @as(f64, @floatFromInt(i)) / 400;
        try testing.expectApproxEqAbs(0.5 - 0.5 * @cos(2 * std.math.pi * x), eval(&s, x), 0.011);
    }
    for ([_]Source{ .lfo, .envelope, .random }) |src| for (std.enums.values(Wave)) |w| for ([_]f32{ 0, 0.3, 1, 7, 1e6, std.math.nan(f32) }) |v| {
        var q: Shape = .{ .src = src, .wave = w, .sp = @splat(v) };
        bake(&q);
        try testing.expect(q.valid());
    };
    var a: Shape = .{ .src = .random, .sp = .{ 8, 3, 0, 0 } };
    bake(&a);
    var b = a;
    bake(&b);
    try testing.expectEqualDeep(a, b);
    b.sp[1] = 4;
    bake(&b);
    try testing.expect(eval(&a, 0.05) != eval(&b, 0.05));
    try testing.expectEqual(eval(&a, 0.01), eval(&a, 0.12)); // held
}

test "D198 edits: move and scale together, flip, reverse and back, segment types, remove" {
    const base = mk(&.{ pt(0, 0.1), .{ .x = 0.2, .y = 0.5, .bend = 0.6 }, .{ .x = 0.4, .y = 0.9, .seg = .smooth }, .{ .x = 0.7, .y = 0.3, .seg = .s_curve, .bend = 0.4 }, pt(1, 0.1) });
    var s = base;
    move(&s, bit(1) | bit(2), 0.5, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.7), s.points[2].x, 1e-6); // stops at the next point
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.points[2].y, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.6), s.points[1].y, 1e-6); // the group keeps its form
    try testing.expect(s.valid());
    s = base;
    scale(&s, bit(1) | bit(2), 0.2, 0.5, 0.5, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.3), s.points[2].x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), s.points[2].y, 1e-6);
    s = base;
    flip(&s, all(&s));
    for (0..50) |i| {
        const x = @as(f64, @floatFromInt(i)) / 50;
        try testing.expectApproxEqAbs(1 - eval(&base, x), eval(&s, x), 1e-6);
    }
    s = base;
    try testing.expect(reverse(&s, all(&s)));
    for (1..50) |i| {
        const x = @as(f64, @floatFromInt(i)) / 50;
        try testing.expectApproxEqAbs(eval(&base, 1 - x), eval(&s, x), 1e-5);
    }
    try testing.expect(reverse(&s, all(&s)));
    try same(&base, &s, 1e-5);
    // held values backwards
    var h = mk(&.{ pt(0, 0.2), .{ .x = 0.5, .y = 0.8, .seg = .hold }, .{ .x = 1, .y = 0.4, .seg = .hold } });
    const h0 = h;
    try testing.expect(reverse(&h, all(&h)));
    for ([_]f64{ 0.1, 0.45, 0.55, 0.9 }) |x| try testing.expectApproxEqAbs(eval(&h0, 1 - x), eval(&h, x), 1e-6);
    s = base;
    setSeg(&s, bit(1) | bit(2) | bit(3), .hold, 0);
    try testing.expectEqual(Seg.curve, s.points[1].seg);
    try testing.expectEqual(Seg.hold, s.points[2].seg);
    try testing.expectEqual(Seg.hold, s.points[3].seg);
    remove(&s, all(&s));
    try testing.expectEqual(@as(u8, 2), s.n);
}

test "D198 a point on the curve changes nothing; insert and extract a span" {
    const base = mk(&.{ pt(0, 0.1), .{ .x = 0.3, .y = 0.9, .bend = 0.7 }, .{ .x = 0.8, .y = 0.2, .seg = .smooth }, .{ .x = 1, .y = 0.1, .seg = .smooth } });
    var s = base;
    try testing.expect(pointOn(&s, 0.17) != null);
    try testing.expect(pointOn(&s, 0.55) != null);
    try same(&base, &s, 1e-3);
    var tri: Shape = .{ .src = .lfo, .wave = .triangle, .sp = .{ 0.5, 0, 0, 0 } };
    bake(&tri);
    s = base;
    try testing.expect(insert(&s, 0.4, 0.6, &tri));
    try testing.expect(s.valid());
    for ([_]f64{ 0.1, 0.29, 0.39, 0.61, 0.9 }) |x| try testing.expectApproxEqAbs(eval(&base, x), eval(&s, x), 2e-3);
    try testing.expectApproxEqAbs(@as(f64, 1), eval(&s, 0.5), 1e-3);
    const cut = extract(&s, 0.4, 0.6).?;
    try testing.expect(cut.valid());
    for (1..20) |i| {
        const x = @as(f64, @floatFromInt(i)) / 20;
        try testing.expectApproxEqAbs(eval(&tri, x), eval(&cut, x), 1e-3);
    }
    s = base;
    try testing.expect(insert(&s, 0, 1, &tri));
    try same(&tri, &s, 1e-6);
}

test "D198 simplify: dense keyframes of a sine become a few smooth ones; steps stay steps" {
    var s: Shape = .{};
    s.n = 31;
    for (0..31) |i| {
        const x = @as(f32, @floatFromInt(i)) / 30;
        s.points[i] = pt(x, 0.5 - 0.5 * @cos(2 * std.math.pi * x));
    }
    const dense = s;
    simplify(&s, all(&s), 0.02);
    try testing.expect(s.n <= 7);
    try same(&dense, &s, 0.03);
    var g: Shape = .{};
    P.curve_presets[P.curvePresetIndex("Gate 16ths").?].applyTo(&g);
    const g0 = g;
    simplify(&g, all(&g), 0.02);
    try testing.expect(g.n < g0.n);
    try same(&g0, &g, 0.03);
}

test "D198 edit_curve and sources through commands: undo, drawn after an edit, bad values" {
    const gpa = testing.allocator;
    var p: P.Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const l = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t } })).created;
    const b = (try p.apply(gpa, .{ .add_block = .{ .lane = l, .start = 0, .length = 1 << 20 } })).created;
    // a source sent without points gets them
    _ = try h.do(gpa, &p, .{ .set_block_shape = .{ .block = b, .shape = .{ .src = .envelope, .sp = .{ 0.1, 0.2, 0.5, 0.2 } } } }, 0);
    try testing.expectEqual(@as(u8, 5), P.blocks.get(&p, b).?.shape.n);
    _ = try h.do(gpa, &p, .{ .edit_curve = .{ .target = b, .op = .flip } }, 0);
    try testing.expectEqual(Source.drawn, P.blocks.get(&p, b).?.shape.src);
    try testing.expectEqual(@as(f32, 1), P.blocks.get(&p, b).?.shape.points[0].y);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(Source.envelope, P.blocks.get(&p, b).?.shape.src);
    _ = try p.apply(gpa, .{ .edit_curve = .{ .target = l, .op = .preset, .preset = 13, .from = 0.25, .to = 0.5 } });
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .edit_curve = .{ .target = b, .op = .move, .from = 0.9, .to = 0.1 } }));
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .edit_curve = .{ .target = 9999, .op = .flip } }));
}
