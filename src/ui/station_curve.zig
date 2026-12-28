//! D194 / D198: the editor of a station's drawn and stepped LFOs, inside the LFO's picture (the
//! LFO section, expanded or not, and the patch view's modules).
//!
//! - Steps: bars. Press and draw across them; fewer or more steps, glide, random, flip, reverse.
//! - Drawn: points. Click adds one, drag moves it, a double-click removes it, Option-drag bends the
//!   line; the line types, flip, reverse and the ready-made shapes are the timeline curve editor's
//!   own (`core/curves.zig`, `rows_curve.zig`).
//! - Shift moves finely, Cmd does not snap. A drag is one undo step (`set_station_curve`).
//!
//! What is drawn is what plays: `station_curves.playing` and `curves.eval` for both.
const std = @import("std");
const core = @import("core");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");
const cbar = @import("rows_curve.zig");
const rows = @import("rows_ui.zig");
const patch = @import("station_patch.zig");
const U = @import("station_ui.zig");

const View = vw.View;
const Rect = draw.Rect;
const S = core.station;
const C = core.project.station_curves;
const curves = core.project.curves;
const Shape = core.project.Shape;
const Ctx = U.Ctx;

const strip_h: f32 = 17;
/// Drawing order = what stays when there is little room.
const Tool = enum(u8) { fewer, more, glide, random, line, bend, s_curve, steps, hold, smooth, flip, reverse, shapes };
const step_tools = [_]Tool{ .fewer, .more, .glide, .random, .flip, .reverse };
const drawn_tools = [_]Tool{ .shapes, .line, .bend, .s_curve, .steps, .hold, .smooth, .flip, .reverse };

fn label(t: Tool) []const u8 {
    return switch (t) {
        .fewer => "\u{2212}",
        .more => "+",
        .glide => "Glide",
        .random => "Random",
        .flip => "Flip",
        .reverse => "Reverse",
        .shapes => "Shapes",
        else => "",
    };
}
pub fn toolName(i: usize) []const u8 {
    const t: Tool = @enumFromInt(i & 0xff);
    return switch (t) {
        .fewer => "Fewer steps",
        .more => "More steps",
        .glide => "Glide from step to step",
        .random => "Random steps",
        .flip => "Flip upside down",
        .reverse => "Reverse in time",
        .shapes => "Ready-made shapes",
        else => cbar.segs[@intFromEnum(t) - @intFromEnum(Tool.line)].name,
    };
}

pub fn is(t: usize) bool {
    return t == C.type_steps or t == C.type_drawn;
}

fn laneOf(v: *const View, dev: core.Id, sc: usize, lfo: usize) ?*const core.project.Lane {
    const p = v.project orelse return null;
    const loc = p.findDevice(dev) orelse return null;
    return C.laneOf(&p.tracks.items[loc.track], dev, C.slotOf(sc, lfo));
}
/// The curve LFO `lfo` plays now.
fn curveOf(v: *const View, sc: usize, lfo: usize) ?Shape {
    const p = U.paramsOf(v) orelse return null;
    const l = laneOf(v, v.station.dev, sc, lfo);
    return C.playing(@intFromFloat(p[S.lfoAt(sc, lfo, 0)]), if (l) |x| &x.shape else null);
}
fn put(v: *View, lfo: usize, s: Shape, key: u64) void {
    v.edit(.{ .set_station_curve = .{ .device = v.station.dev, .scene = v.station.scene, .lfo = @intCast(lfo), .shape = s } }, key);
}

/// What Deform makes of a value -1..1 (the engine's `bend1`).
fn deform(x0: f64, d: f32) f64 {
    const a = 0.5 * @as(f64, d);
    var x = x0;
    for (0..2) |_| x = x - a * x * x + a;
    return x;
}

// ------------------------------------------------------------------ drawing

fn plotArea(r: Rect) Rect {
    var q = r.inset(5);
    if (hasStrip(r)) q.h -= strip_h;
    return q;
}
fn hasStrip(r: Rect) bool {
    return r.h >= 62 and r.w >= 110;
}

pub fn emit(c: *const Ctx, r: Rect, b: usize) void {
    U.well(c, r);
    if (r.h < 16) return;
    const s = c.st();
    const lfo: usize = s.lfo;
    const ty: usize = @intFromFloat(c.p[b]);
    const lane = laneOf(c.v, c.dev, s.scene, lfo);
    const sh = C.playing(ty, if (lane) |x| &x.shape else null);
    const a = plotArea(r);
    const uni = c.p[b + 6] >= 0.5;
    const edit = r.h >= 34;
    const rest = a.y + a.h * @as(f32, if (uni) 1 else 0.5);
    if (edit) c.hit(.curve, lfo << 8, a);
    const n = if (ty == C.type_steps) C.stepCount(&sh) else null;
    if (n) |k| {
        const w = a.w / @as(f32, @floatFromInt(k));
        for (0..k) |i| {
            const y = a.y + a.h * (1 - sh.points[i].y);
            const x = a.x + w * @as(f32, @floatFromInt(i));
            // every fourth step a little apart, to count by
            if (i % 4 == 0 and i > 0) c.e.rect(.{ .x = x - 0.5, .y = a.y, .w = 1, .h = a.h }, c.t.surface_raised, 0, c.clip);
            c.e.rect(.{ .x = x + 1, .y = @min(y, rest), .w = @max(1, w - 2), .h = @max(1, @abs(rest - y)) }, tk.withAlpha(c.acc, 80), 0, c.clip);
            c.e.rect(.{ .x = x + 1, .y = y - 1, .w = @max(1, w - 2), .h = 2 }, c.acc, 0, c.clip);
        }
    } else for (1..4) |i| c.e.rect(.{ .x = a.x + a.w * @as(f32, @floatFromInt(i)) / 4, .y = a.y, .w = 1, .h = a.h }, c.t.surface_raised, 0, c.clip);
    c.e.rect(.{ .x = a.x, .y = rest - 0.5, .w = a.w, .h = 1 }, c.t.surface_hover, 0, c.clip);
    // one value per point of width: a jump stays upright in the wide picture too
    var store: [1200]f32 = undefined;
    const ys = store[0..@intFromFloat(std.math.clamp(a.w, 48, @as(f32, store.len)))];
    const d = c.p[b + 4];
    if (d != 0) { // what Deform makes of it
        for (ys, 0..) |*y, i| y.* = @floatCast(0.5 - 0.5 * deform(2 * curves.eval(&sh, at(i, ys.len)) - 1, d));
        prim.plot(c.e, a, ys, c.mod, .{ .width = 1.2 }, c.clip);
    }
    if (n == null or C.isGlide(&sh)) {
        for (ys, 0..) |*y, i| y.* = @floatCast(1 - curves.eval(&sh, at(i, ys.len)));
        prim.plot(c.e, a, ys, c.acc, .{ .width = 1.8 }, c.clip);
    }
    if (n == null and edit) for (sh.points[0..sh.n], 0..) |q, i| {
        const x = a.x + a.w * q.x;
        const y = a.y + a.h * (1 - q.y);
        const sel = s.lfo == lfo and s.curve_pt == @as(?u8, @intCast(i));
        const z: f32 = if (sel) 5 else 3.5;
        if (sel) c.e.rect(.{ .x = x - 7, .y = y - 7, .w = 14, .h = 14 }, c.t.focus_ring, 7, c.clip);
        c.e.rect(.{ .x = x - z, .y = y - z, .w = 2 * z, .h = 2 * z }, c.ink, z, c.clip);
        c.hit(.curve_pt, lfo << 8 | i, .{ .x = x - 7, .y = y - 7, .w = 14, .h = 14 });
    };
    const amp = c.p[b + 3];
    if (s.live and amp != 0) { // where it is now
        const u = s.srcs[s.scene][S.src_lfo1 + lfo] / amp;
        c.e.rect(.{ .x = r.x + r.w - 5, .y = a.y + a.h * std.math.clamp(1 - (if (uni) u else 0.5 + 0.5 * u), 0, 1) - 2, .w = 4, .h = 4 }, c.mod, 2, c.clip);
    }
    var tb: [48]u8 = undefined;
    const said = readout(s, lfo, &sh, uni, &tb);
    const idle = said.len == 0 and !S.sourceUsed(c.p, @intCast(S.src_lfo1 + lfo), s.scene);
    const note = if (idle) "not cabled" else said;
    if (note.len > 0) { // on its own ground: a bar may be behind it
        const w = @min(c.e.measure(.micro, note) + 8, r.w - 4);
        c.e.rect(.{ .x = r.x + 3, .y = r.y + 2, .w = w, .h = 13 }, c.t.surface_raised, 3, c.clip);
        c.label(note, r.x + 7, r.y + 12, w - 6, c.ink);
    }
    if (hasStrip(r) and edit) strip(c, .{ .x = r.x + 4, .y = r.y + r.h - strip_h - 2, .w = r.w - 8, .h = strip_h - 1 }, &sh, lfo, n);
}
fn at(i: usize, n: usize) f64 {
    return @min(@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1)), 0.99999);
}

/// What is being dragged, in words.
fn readout(s: *const U.State, lfo: usize, sh: *const Shape, uni: bool, buf: []u8) []const u8 {
    const F = std.fmt.bufPrint;
    const pct = struct {
        fn f(y: f32, u: bool) f32 {
            return if (u) y * 100 else (2 * y - 1) * 100;
        }
    }.f;
    return switch (s.drag) {
        .steps => |d| if (d.lfo == lfo and d.last < sh.n) F(buf, "Step {d}: {d:.0} %", .{ d.last + 1, pct(sh.points[d.last].y, uni) }) catch "" else "",
        .curve => |d| if (d.lfo == lfo and d.i < sh.n) (if (d.bend) F(buf, "Bend {d:.0} %", .{sh.points[d.i].bend * 100}) else F(buf, "{d:.0} % at {d:.0} %", .{ pct(sh.points[d.i].y, uni), sh.points[d.i].x * 100 })) catch "" else "",
        else => "",
    };
}

fn strip(c: *const Ctx, r: Rect, sh: *const Shape, lfo: usize, n: ?usize) void {
    const s = c.st();
    var x = r.x;
    const m: curves.Mask = if (s.curve_pt) |i| (if (i < sh.n) curves.bit(i) else curves.all(sh)) else curves.all(sh);
    const now = curves.segOf(sh, m);
    for (if (n != null) &step_tools else &drawn_tools) |t| {
        const seg = @intFromEnum(t) >= @intFromEnum(Tool.line) and @intFromEnum(t) <= @intFromEnum(Tool.smooth);
        const w: f32 = if (seg) 22 else if (t == .fewer or t == .more) 18 else c.e.measure(.micro, label(t)) + 12;
        if (x + w > r.x + r.w) break;
        const q: Rect = .{ .x = x, .y = r.y, .w = w, .h = r.h };
        x += w + 3;
        if (seg) {
            const k = @intFromEnum(t) - @intFromEnum(Tool.line);
            const g = cbar.segs[k];
            const on = if (now) |o| o.seg == g.seg and (g.seg != .curve or o.bent == (g.bend != 0)) else false;
            c.chip(q, "", on, .curve_tool, lfo << 8 | @intFromEnum(t));
            const pic = cbar.segPicture(k);
            var ys: [32]f32 = undefined;
            for (&ys, 0..) |*y, i| y.* = @floatCast(1 - curves.eval(&pic, at(i, ys.len)));
            prim.plot(c.e, q.inset(4), &ys, if (on) U.onColor(c.t, c.acc) else c.ink, .{ .width = 1.3 }, c.clip);
        } else c.chip(q, label(t), t == .glide and C.isGlide(sh), .curve_tool, lfo << 8 | @intFromEnum(t));
        if (t == .fewer) { // the count between its two buttons
            var b: [8]u8 = undefined;
            c.centered(std.fmt.bufPrint(&b, "{d}", .{n.?}) catch "", .{ .x = x, .y = r.y, .w = 18, .h = r.h }, r.y + r.h / 2 + 3.5, c.ink);
            x += 21;
        }
    }
}

/// The ready-made shapes, over the panel.
pub fn shapeList(c: *const Ctx) void {
    const list = &core.project.curve_presets;
    const th: f32 = 38;
    const cols: usize = @max(1, @min(6, @as(usize, @intFromFloat((c.full.w - 16) / 78))));
    const n_rows = (list.len + cols - 1) / cols;
    const h = @min(th, (c.full.h - 16) / @as(f32, @floatFromInt(n_rows)));
    const tw = @min(78, (c.full.w - 16) / @as(f32, @floatFromInt(cols)));
    const box = U.place(c, tw * @as(f32, @floatFromInt(cols)) + 7, h * @as(f32, @floatFromInt(n_rows)) + 7);
    U.sheet(c, box);
    for (list, 0..) |*p, i| {
        const q: Rect = .{ .x = box.x + 5 + tw * @as(f32, @floatFromInt(i % cols)), .y = box.y + 5 + h * @as(f32, @floatFromInt(i / cols)), .w = tw - 3, .h = h - 3 };
        c.box(q, c.t.surface_inset, 3, .chip);
        var s: Shape = .{};
        p.applyTo(&s);
        const name_h: f32 = if (q.h >= 24) 12 else 0;
        var ys: [80]f32 = undefined;
        for (&ys, 0..) |*y, k| y.* = @floatCast(1 - curves.eval(&s, at(k, ys.len)));
        prim.plot(c.e, .{ .x = q.x + 4, .y = q.y + 4, .w = q.w - 8, .h = q.h - 7 - name_h }, &ys, c.acc, .{ .width = 1.3 }, c.clip);
        if (name_h > 0) c.label(p.name, q.x + 4, q.y + q.h - 3.5, q.w - 6, c.ink);
        c.hit(.curve_shape, i, q);
    }
}

// ------------------------------------------------------------------ input

fn valueAt(v: *const View, a: Rect, y: f32) f32 {
    const u = std.math.clamp(1 - (y - a.y) / a.h, 0, 1);
    if (!v.held.cmd and !v.held.shift) for ([_]f32{ 0, 0.5, 1 }) |k| if (@abs(u - k) * a.h < 3) return k;
    return u;
}
/// Sixteenths of the cycle, when near.
fn placeAt(v: *const View, a: Rect, x: f32) f32 {
    const u = std.math.clamp((x - a.x) / a.w, 0, 1);
    const k = @round(u * 16) / 16;
    return if (!v.held.cmd and !v.held.shift and @abs(u - k) * a.w < 4) k else u;
}

/// A press on the curve, a point, a tool or a ready-made shape. `r` = the target's rectangle.
pub fn pointerDown(v: *View, h: U.Hit, i: usize, r: Rect, x: f32, y: f32, clicks: u8, host: u8, key: u64) void {
    const s = &v.station;
    if (h == .curve_shape) {
        const lfo = s.pop.shapes;
        s.pop = .none;
        const k = core.project.curve_presets;
        if (i >= k.len) return;
        var sh = curveOf(v, s.scene, lfo) orelse return;
        k[i].applyTo(&sh);
        s.curve_pt = null;
        return put(v, lfo, sh, key);
    }
    const lfo = i >> 8;
    var sh = curveOf(v, s.scene, lfo) orelse return;
    if (s.lfo != lfo) s.curve_pt = null;
    patch.select(s, patch.lfo + lfo);
    const p = U.paramsOf(v) orelse return;
    const steps = p[S.lfoAt(s.scene, lfo, 0)] == C.type_steps;
    switch (h) {
        .curve_tool => tool(v, @enumFromInt(i & 0xff), &sh, lfo, r, host, key),
        .curve => if (steps) {
            s.drag = .{ .steps = .{ .lfo = @intCast(lfo), .area = r, .shape = sh, .last = 0, .y = 0 } };
            v.drag = .station_drag;
            paint(v, x, y, true);
        } else if (v.held.alt) { // bend the line under the pointer
            const u = (x - r.x) / r.w;
            const k: u8 = for (sh.points[1..sh.n], 1..) |q, j| {
                if (q.x >= u) break @intCast(j);
            } else sh.n - 1;
            beginDrag(v, lfo, r, &sh, k, true, x, y);
        } else {
            const k = rows.insertPoint(&sh, placeAt(v, r, x), valueAt(v, r, y)) orelse
                return vw.av.say(v, "A curve holds {d} points at most", .{core.project.max_shape_points});
            put(v, lfo, sh, key);
            beginDrag(v, lfo, r, &sh, k, false, x, y);
        },
        .curve_pt => {
            const k: u8 = @intCast(i & 0xff);
            if (k >= sh.n) return;
            if (clicks >= 2) {
                const n = sh.n;
                curves.remove(&sh, curves.bit(k));
                s.curve_pt = null;
                if (sh.n != n) put(v, lfo, sh, key); // the ends stay
                return;
            }
            // the whole picture, from the point's own place in it
            const area = areaOf(v, lfo, host) orelse return;
            beginDrag(v, lfo, area, &sh, k, v.held.alt and k > 0, x, y);
        },
        else => {},
    }
}
fn beginDrag(v: *View, lfo: usize, a: Rect, sh: *const Shape, k: u8, bend: bool, x: f32, y: f32) void {
    const s = &v.station;
    s.curve_pt = k;
    s.drag = .{ .curve = .{ .lfo = @intCast(lfo), .area = a, .shape = sh.*, .i = k, .bend = bend, .x0 = x, .y0 = y } };
    v.drag = .station_drag;
}
/// The picture the pointer is in (the panel's own record: a node may be cut by its clip).
fn areaOf(v: *const View, lfo: usize, host: u8) ?Rect {
    const s = &v.station;
    var found: ?Rect = null;
    for (s.rec[host][0..s.n_rec[host]]) |q| if (!q.param and q.code == U.code(.curve, lfo << 8)) {
        if (q.r.inset(-8).contains(v.pointer[0], v.pointer[1])) return q.r;
        found = q.r;
    };
    return found;
}

pub fn pointerDrag(v: *View, x: f32, y: f32) void {
    const s = &v.station;
    switch (s.drag) {
        .steps => paint(v, x, y, false),
        .curve => |d| {
            if (@abs(x - d.x0) + @abs(y - d.y0) < 1) return;
            var sh = d.shape;
            const i = d.i;
            const q = &sh.points[i];
            const k: f32 = if (v.held.shift) 0.1 else 1;
            sh.src = .drawn;
            if (d.bend) {
                const up = (d.y0 - y) / 60 * k;
                q.bend = std.math.clamp(q.bend + if (q.y >= sh.points[i - 1].y) -up else up, -1, 1);
                if (q.seg != .s_curve) q.seg = .curve;
            } else {
                const a = d.area;
                const px = a.x + a.w * q.x + (x - d.x0) * k;
                const py = a.y + a.h * (1 - q.y) + (y - d.y0) * k;
                if (i > 0 and i < sh.n - 1) q.x = std.math.clamp(placeAt(v, a, px), sh.points[i - 1].x, sh.points[i + 1].x);
                q.y = valueAt(v, a, py);
            }
            put(v, d.lfo, sh, s.key);
        },
        else => {},
    }
}
/// Draw across the steps; a fast stroke fills the ones it jumped over.
fn paint(v: *View, x: f32, y: f32, first: bool) void {
    const d = &v.station.drag.steps;
    const n = C.stepCount(&d.shape) orelse return;
    const u = std.math.clamp((x - d.area.x) / d.area.w, 0, 0.99999);
    const i: u8 = @intFromFloat(u * @as(f32, @floatFromInt(n)));
    const to = valueAt(v, d.area, y);
    if (first) {
        d.last = i;
        d.y = to;
    }
    const a = @min(i, d.last);
    const b = @max(i, d.last);
    for (a..b + 1) |k| {
        const w: f32 = if (i == d.last) 1 else @abs(@as(f32, @floatFromInt(k)) - @as(f32, @floatFromInt(d.last))) / @as(f32, @floatFromInt(b - a));
        if (k == d.last and i != d.last) continue; // it has its value
        d.shape.points[k].y = d.y + (to - d.y) * w;
    }
    d.shape.points[n].y = d.shape.points[0].y;
    d.shape.src = .drawn;
    d.last = i;
    d.y = to;
    put(v, d.lfo, d.shape, v.station.key);
}

fn tool(v: *View, t: Tool, sh: *Shape, lfo: usize, r: Rect, host: u8, key: u64) void {
    const s = &v.station;
    const n = C.stepCount(sh) orelse 0;
    const steps = (U.paramsOf(v) orelse return)[S.lfoAt(s.scene, lfo, 0)] == C.type_steps;
    var vals: [C.max_steps]f32 = undefined;
    for (vals[0..n], sh.points[0..n]) |*o, q| o.* = q.y;
    const m: curves.Mask = if (s.curve_pt) |i| (if (i < sh.n) curves.bit(i) else curves.all(sh)) else curves.all(sh);
    switch (t) {
        .fewer, .more => {
            const k = if (t == .more) n + 1 else n -| 1;
            if (k < C.min_steps or k > C.max_steps) return vw.av.say(v, "{d} to {d} steps", .{ C.min_steps, C.max_steps });
            sh.* = C.toSteps(sh, k);
        },
        .glide => sh.* = C.fromSteps(vals[0..n], !C.isGlide(sh)),
        .random => {
            var g: std.Random.DefaultPrng = .init(key);
            for (vals[0..n]) |*o| o.* = @round(g.random().float(f32) * 100) / 100;
            sh.* = C.fromSteps(vals[0..n], C.isGlide(sh));
        },
        .flip => if (steps) {
            for (vals[0..n]) |*o| o.* = 1 - o.*;
            sh.* = C.fromSteps(vals[0..n], C.isGlide(sh));
        } else curves.flip(sh, curves.all(sh)),
        .reverse => if (steps) {
            std.mem.reverse(f32, vals[0..n]);
            sh.* = C.fromSteps(vals[0..n], C.isGlide(sh));
        } else if (!curves.reverse(sh, curves.all(sh))) return,
        .shapes => {
            s.pop = .{ .shapes = @intCast(lfo) };
            s.pop_at = r;
            s.pop_host = host;
            return;
        },
        else => {
            const g = cbar.segs[@intFromEnum(t) - @intFromEnum(Tool.line)];
            curves.setSeg(sh, m, g.seg, g.bend);
        },
    }
    if (t == .flip or t == .reverse) s.curve_pt = null;
    sh.src = .drawn;
    put(v, lfo, sh.*, key);
}

/// Esc lets go of the point; Delete removes it. True when used.
pub fn keyDown(v: *View, key: @import("types.zig").Key) bool {
    const s = &v.station;
    const i = s.curve_pt orelse return false;
    const p = U.paramsOf(v) orelse return false;
    if (p[S.lfoAt(s.scene, s.lfo, 0)] != C.type_drawn) return false;
    switch (key) {
        .escape => {},
        .delete, .backspace => {
            var sh = curveOf(v, s.scene, s.lfo) orelse return false;
            const n = sh.n;
            if (i < n) curves.remove(&sh, curves.bit(i));
            if (sh.n != n) put(v, s.lfo, sh, U.nextKey(v)) else vw.av.say(v, "The first and last points stay", .{});
        },
        else => return false,
    }
    s.curve_pt = null;
    return true;
}

// ------------------------------------------------------------------ tree

pub fn writeValue(v: *const View, w: *std.Io.Writer, dev: core.Id, lfo: usize) !void {
    const s = &v.station;
    const p = v.project orelse return;
    const loc = p.findDevice(dev) orelse return;
    const ty: usize = @intFromFloat(p.tracks.items[loc.track].devices.items[loc.device].fx[S.lfoAt(s.scene, lfo, 0)]);
    const l = laneOf(v, dev, s.scene, lfo);
    const sh = C.playing(ty, if (l) |x| &x.shape else null);
    try w.print("{{\"scene\":{d},\"lfo\":{d},\"lane\":{d},\"steps\":{d},\"glide\":{}", .{ s.scene, lfo, if (l) |x| x.id else 0, if (ty == C.type_steps) C.stepCount(&sh) orelse 0 else 0, ty == C.type_steps and C.isGlide(&sh) });
    try rows.writePoints(w, &sh);
    try w.writeAll("}");
}
