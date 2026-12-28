//! D198: the open row's curve bar (docs/timeline-tools.md): pick what drives a block or a selected
//! span (drawn points, LFO, envelope, random, a preset or a curve of your own), set it, change the
//! segment types, flip, reverse, simplify. One line under the open curve, and a tray with
//! thumbnails when "Presets" is on.
//!
//! Every control is an `Item` with an id. `change` answers "what would the curve be after a click
//! on it": hovering draws that answer, a click writes it, so a preview never differs from the edit.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");
const shaper = @import("shaper_ui.zig");
const rows = @import("rows_ui.zig");
const units = @import("rows_units.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const P = core.project;
const curves = P.curves;
const Shape = P.Shape;
const Cur = rows.Cur;
const none = P.none;
const tpq_f: f64 = @floatFromInt(core.time.ticks_per_quarter);

/// Ink on the silver gel keys of the aero looks (aero_ui.gelKey).
const gel_ink = tk.rgba(0x0b, 0x2a, 0x40, 255);

pub const bar_h: f32 = 21;
pub const tray_h: f32 = 64;
pub const sets_h: f32 = 20;
pub const max_saved = 64;

/// A curve the user kept (`<prefs>/curves.zon`, every project).
pub const Saved = struct { name: core.Name = .{}, shape: Shape = .{} };

/// A source placed into a span stays adjustable until the curve changes some other way.
pub const LiveSpan = struct { lane: Id, block: Id, q: Shape, cycles: u8, base: Shape, out: Shape, span: [2]f32 };

/// A copied curve and what its values meant where it came from.
pub const Clip = struct { shape: Shape, unit: units.Ctx, auto: bool = false };

// item ids
pub const id_src = 0; // + Source
pub const id_tray = 4;
pub const id_sets = 5;
pub const id_wave = 8; // + Wave
pub const id_sp = 16; // + 0..3
pub const id_phase = 20;
pub const id_hz = 21;
pub const id_cycles = 22;
pub const id_rate = 23;
pub const id_again = 24;
pub const id_points = 25;
pub const id_seg = 32; // + 0..5
pub const id_flip = 40;
pub const id_reverse = 41;
pub const id_simplify = 42;
pub const id_cat = 48; // + CurveCategory, then "Mine"
const cat_mine = @typeInfo(P.CurveCategory).@"enum".fields.len;
pub const id_save = 56;
pub const id_rename = 57;
pub const id_remove = 58;
pub const id_page = 59;
pub const id_own = 60;
pub const id_preset = 64;
pub const id_saved = 128;
pub const id_param = 200; // + module param

pub const Kind = enum { text, icon, slider, thumb };
pub const Item = struct { id: u8, r: Rect, label: []const u8, name: []const u8, kind: Kind = .text, on: bool = false, frac: f32 = 0 };
pub const max_items = 48;

const Seg = struct { name: []const u8, seg: curves.Seg, bend: f32 };
pub const segs = [_]Seg{
    .{ .name = "Line (1)", .seg = .curve, .bend = 0 },
    .{ .name = "Bend (2)", .seg = .curve, .bend = 0.5 },
    .{ .name = "S curve (3)", .seg = .s_curve, .bend = 0.5 },
    .{ .name = "Steps (4)", .seg = .step, .bend = 0 },
    .{ .name = "Hold (5)", .seg = .hold, .bend = 0 },
    .{ .name = "Smooth spline (6)", .seg = .smooth, .bend = 0 },
};
const short_names = [_][2][]const u8{ .{ "Envelope", "Env" }, .{ "Random", "Rnd" }, .{ "Presets", "Pre" }, .{ "Settings", "Set" }, .{ "To points", "Pts" }, .{ "Reverse", "Rev" }, .{ "Simplify", "Simp" } };
const src_names = [_][2][]const u8{ .{ "Draw", "Drawn points" }, .{ "LFO", "LFO" }, .{ "Envelope", "Envelope" }, .{ "Random", "Random steps" } };
const wave_names = [_][]const u8{ "Sine", "Triangle", "Saw up", "Saw down", "Square", "Pulse" };

// ------------------------------------------------------------------ what is edited

/// The curve the bar acts on: the selected block, or the lane's endless curve.
pub fn target(v: *const View, p: *const core.Project) ?Cur {
    if (v.rows.open == none) return null;
    return rows.curOf(v, p, v.rows.open, v.rows.sel);
}

/// Selected points of the open curve.
pub fn mask(v: *const View) curves.Mask {
    const s = &v.rows;
    const i = s.pt orelse return s.mask;
    return if (curves.has(s.mask, i)) s.mask else curves.bit(i);
}

/// The selected part of the cycle; null = no part, the whole curve.
pub fn span(v: *const View, s: *const Shape) ?[2]f32 {
    var r: [2]f32 = undefined;
    if (v.rows.span) |q| r = q else {
        const m = mask(v);
        if (@popCount(m) < 2) return null;
        const b = curves.bounds(s, m);
        r = .{ b.x0, b.x1 };
    }
    if (r[1] - r[0] < 1e-3 or (r[0] <= 1e-4 and r[1] >= 1 - 1e-4)) return null;
    return r;
}

fn liveOf(v: *const View, c: *const Cur) ?*const LiveSpan {
    const l = if (v.rows.live) |*x| x else return null;
    if (l.lane != c.lane or l.block != c.block or l.out.n != c.shape.n) return null;
    const sp = span(v, &c.shape) orelse return null;
    if (!std.meta.eql(sp, l.span)) return null;
    for (l.out.points[0..l.out.n], c.shape.points[0..l.out.n]) |a, b| if (!std.meta.eql(a, b)) return null;
    return l;
}

/// The shape whose source settings the bar shows.
fn subject(v: *const View, c: *const Cur) Shape {
    if (liveOf(v, c)) |l| return l.q;
    var s = c.shape;
    s.src = curves.sourceOf(&s);
    return s;
}

/// `q` as the curve: whole, or `cycles` times inside the selected span. null = too many points.
fn placed(v: *const View, c: *const Cur, q: *const Shape, cycles: u8, live_out: ?*LiveSpan) ?Shape {
    const sp = span(v, &c.shape) orelse {
        var s = c.shape;
        s.n = q.n;
        s.points = q.points;
        s.src = q.src;
        s.wave = q.wave;
        s.sp = q.sp;
        return s;
    };
    const base = if (liveOf(v, c)) |l| l.base else c.shape;
    const many = curves.repeated(q, cycles) orelse return null;
    var s = base;
    if (!curves.insert(&s, sp[0], sp[1], &many)) return null;
    if (live_out) |l| l.* = .{ .lane = c.lane, .block = c.block, .q = q.*, .cycles = cycles, .base = base, .out = s, .span = sp };
    return s;
}

/// The points the segment and shape tools act on: the selected ones, else the selected span (its
/// ends become points), else all.
fn acted(v: *const View, s: *Shape) curves.Mask {
    s.src = .drawn;
    const m = mask(v);
    if (m != 0) return m;
    if (v.rows.span) |q| {
        _ = curves.pointOn(s, q[0]);
        _ = curves.pointOn(s, q[1]);
        return curves.inSpan(s, q[0], q[1]);
    }
    return curves.all(s);
}

fn cyclesOf(v: *const View, c: *const Cur) u8 {
    return if (liveOf(v, c)) |l| l.cycles else 1;
}

/// The curve after a click on item `id`; null when the item does not change the curve (or it
/// would need more points than a curve can have).
pub fn change(v: *const View, c: *const Cur, id: u8, live_out: ?*LiveSpan) ?Shape {
    var s = c.shape;
    switch (id) {
        id_src => {
            s.src = .drawn;
            return s;
        },
        id_src + 1...id_src + 3 => {
            var q = subject(v, c);
            if (liveOf(v, c) == null and span(v, &c.shape) != null) q = .{};
            curves.setSource(&q, @enumFromInt(id - id_src));
            return placed(v, c, &q, cyclesOf(v, c), live_out);
        },
        id_wave...id_wave + wave_names.len - 1 => {
            var q = subject(v, c);
            if (q.src != .lfo) return null;
            q.wave = @enumFromInt(id - id_wave);
            curves.bake(&q);
            return placed(v, c, &q, cyclesOf(v, c), live_out);
        },
        id_again => {
            var q = subject(v, c);
            if (q.src != .random) return null;
            q.sp[1] = @mod(@round(q.sp[1]) + 1, 1000);
            curves.bake(&q);
            return placed(v, c, &q, cyclesOf(v, c), live_out);
        },
        id_points => {
            s.src = .drawn;
            return s;
        },
        id_seg...id_seg + segs.len - 1 => {
            const g = segs[id - id_seg];
            curves.setSeg(&s, acted(v, &s), g.seg, g.bend);
            return s;
        },
        id_flip => curves.flip(&s, acted(v, &s)),
        id_reverse => if (!curves.reverse(&s, acted(v, &s))) return null,
        id_simplify => curves.simplify(&s, acted(v, &s), 0.02),
        id_preset...id_saved - 1 => {
            const i = id - id_preset;
            if (i >= P.curve_presets.len) return null;
            var q: Shape = .{};
            P.curve_presets[i].applyTo(&q);
            var o = placed(v, c, &q, 1, null) orelse return null;
            if (c.block == none and span(v, &s) == null) o.rate = q.rate; // a block keeps its loop length
            return o;
        },
        id_saved...id_saved + max_saved - 1 => {
            const i = id - id_saved;
            if (i >= v.rows.saved.items.len) return null;
            const q = v.rows.saved.items[i].shape;
            var o = placed(v, c, &q, 1, null) orelse return null;
            if (c.block == none and span(v, &s) == null) {
                o.rate = q.rate;
                o.free_hz = q.free_hz;
            }
            return o;
        },
        else => return null,
    }
    return s;
}

/// The item under the pointer or picked with the keys, as the curve it would make.
pub fn preview(v: *const View, p: *const core.Project) ?rows.Preview {
    if (v.drag != .none) return null;
    const id = v.rows.pick orelse if (v.hover == .row and v.hover.row.part == .tool) v.hover.row.idx else return null;
    if (v.rows.quiet == id) return null; // just clicked: show what it made
    const c = target(v, p) orelse return null;
    return .{ .lane = c.lane, .block = c.block, .shape = change(v, &c, id, null) orelse return null };
}

pub fn isSlider(id: u8) bool {
    return switch (id) {
        id_sp...id_sp + 3, id_phase, id_hz, id_cycles => true,
        else => false,
    };
}

fn hzOf(c: *const Cur, p: *const core.Project) f64 {
    return p.tempo_bpm / 60 / (c.w / tpq_f);
}
const hz_lo = 0.05;
const hz_hi = 40.0;

/// Setting `id` of the tool (null: another item).
fn specOf(c: *const Cur, id: u8) ?core.fx.Spec {
    if (c.auto != null) return null;
    const ss = P.moduleSpecs(c.shape.target);
    return if (id >= id_param and id - id_param < ss.len) ss[id - id_param] else null;
}

/// A setting of the tool, or of the block when it has its own.
fn setParam(v: *View, c: *const Cur, id: u8, x: f32, key: u64) void {
    const i = id - id_param;
    if (!c.own) return v.edit(.{ .set_shaper_param = .{ .target = c.lane, .param = i, .value = x } }, key);
    var s = c.shape;
    s.p = c.p;
    s.p[i] = x;
    rows.setCurve(v, c.block, c.lane, s, key);
}

/// Slider place 0..1 of a setting, and its text.
fn fracOf(v: *const View, p: *const core.Project, c: *const Cur, q: *const Shape, id: u8) f32 {
    return switch (id) {
        id_sp...id_sp + 3 => blk: {
            const ps = curves.params(q.src);
            const i = id - id_sp;
            if (i >= ps.len) break :blk 0;
            break :blk (q.sp[i] - ps[i].min) / (ps[i].max - ps[i].min);
        },
        id_phase => c.shape.phase,
        id_hz => @floatCast(std.math.clamp(@log(hzOf(c, p) / hz_lo) / @log(hz_hi / hz_lo), 0, 1)),
        id_cycles => @as(f32, @floatFromInt(cyclesOf(v, c) - 1)) / 7,
        else => 0,
    };
}

pub fn itemText(v: *const View, p: *const core.Project, c: *const Cur, it: *const Item, buf: []u8) []const u8 {
    const q = subject(v, c);
    const F = std.fmt.bufPrint;
    if (specOf(c, it.id)) |sp| {
        var b: [24]u8 = undefined;
        return F(buf, "{s} {s}", .{ sp.name, core.fx.formatSpec(sp, c.p[it.id - id_param], &b) }) catch it.label;
    }
    return (switch (it.id) {
        id_sp...id_sp + 3 => blk: {
            const ps = curves.params(q.src);
            const i = it.id - id_sp;
            if (i >= ps.len) break :blk it.label;
            if (q.src == .random and i == 2) break :blk F(buf, "{s}", .{if (q.sp[2] >= 0.5) "Glide" else "Jump"});
            break :blk if (ps[i].percent) F(buf, "{s} {d:.0} %", .{ ps[i].name, q.sp[i] * 100 }) else F(buf, "{s} {d:.0}", .{ ps[i].name, q.sp[i] });
        },
        id_phase => F(buf, "Phase {d:.0} %", .{c.shape.phase * 100}),
        id_hz => F(buf, "{d:.2} Hz", .{hzOf(c, p)}),
        id_cycles => F(buf, "Cycles {d}", .{cyclesOf(v, c)}),
        else => it.label,
    }) catch it.label;
}

// ------------------------------------------------------------------ layout

const List = struct {
    buf: *[max_items]Item,
    n: usize = 0,
    fn add(l: *List, it: Item) void {
        if (l.n >= max_items) return;
        l.buf[l.n] = it;
        l.n += 1;
    }
    fn text(l: *List, id: u8, label: []const u8, name: []const u8, on: bool) void {
        l.add(.{ .id = id, .r = .{ .w = @as(f32, @floatFromInt(label.len)) * 5 + 12 }, .label = label, .name = name, .on = on });
    }
    fn icon(l: *List, id: u8, name: []const u8, on: bool) void {
        l.add(.{ .id = id, .r = .{ .w = 25 }, .label = "", .name = name, .kind = .icon, .on = on });
    }
    fn slider(l: *List, id: u8, name: []const u8, frac: f32, w: f32) void {
        l.add(.{ .id = id, .r = .{ .w = w }, .label = name, .name = name, .kind = .slider, .frac = frac });
    }
};

/// How many thumbnails fit the tray.
fn perPage(L: Layout) usize {
    return @max(1, @as(usize, @intFromFloat(@max(0, (L.lanes.w - 60) / 78))));
}

/// Everything in the bar (and the tray) of the open row at `rr`, in reading order.
pub fn items(v: *const View, L: Layout, p: *const core.Project, rr: Rect, buf: *[max_items]Item) []Item {
    var l = List{ .buf = buf };
    const c = target(v, p) orelse return buf[0..0];
    const q = subject(v, &c);
    const live = liveOf(v, &c) != null;
    const part = span(v, &c.shape) != null;
    for (src_names, 0..) |n, i| l.text(@intCast(id_src + i), n[0], n[1], (!part or live) and @intFromEnum(q.src) == i);
    l.text(id_tray, "Presets", "Preset curves and your own", v.rows.tray);
    const ss = P.moduleSpecs(c.shape.target);
    if (ss.len > 0 and c.auto == null) l.text(id_sets, "Settings", "The tool's settings, and a block's own", v.rows.sets);
    const first = l.n;
    if (q.src == .drawn or (mask(v) != 0 and !live)) {
        const m = mask(v);
        const g = curves.segOf(&c.shape, if (m == 0) curves.all(&c.shape) else m);
        for (segs, 0..) |sg, i| l.icon(@intCast(id_seg + i), sg.name, if (g) |x| x.seg == sg.seg and (sg.seg != .curve or x.bent == (sg.bend != 0)) else false);
        l.text(id_flip, "Flip", "Flip upside down (F)", false);
        l.text(id_reverse, "Reverse", "Reverse in time (R)", false);
        l.text(id_simplify, "Simplify", "Fewer points, same curve (S)", false);
    } else {
        if (q.src == .lfo) for (wave_names, 0..) |n, i| l.icon(@intCast(id_wave + i), n, @intFromEnum(q.wave) == i);
        if (q.src == .random) l.text(id_again, "Again", "Another random pattern", false);
        for (curves.params(q.src), 0..) |x, i| if (q.src != .random or i != 1) l.slider(@intCast(id_sp + i), x.name, fracOf(v, p, &c, &q, @intCast(id_sp + i)), 74);
        if (live) l.slider(id_cycles, "Cycles in the selection", fracOf(v, p, &c, &q, id_cycles), 62) else {
            if (q.src != .envelope) l.slider(id_phase, "Phase", fracOf(v, p, &c, &q, id_phase), 70);
            if (q.src == .lfo) {
                l.text(id_rate, "Rate", "Next synced rate (shift: previous)", false);
                l.slider(id_hz, "Free rate", fracOf(v, p, &c, &q, id_hz), 62);
            }
        }
        l.text(id_points, "To points", "Turn into points you can edit", false);
    }
    // one line, squeezed when the window is narrow
    var need: f32 = 12;
    for (buf[0..l.n]) |it| need += it.r.w + 3;
    if (need > L.lanes.w - 16) { // short names, so that they stay whole
        need = 12;
        for (buf[0..l.n]) |*it| {
            for (short_names) |n| if (std.mem.eql(u8, it.label, n[0])) {
                it.label = n[1];
            };
            it.r.w = switch (it.kind) {
                .icon => 21,
                .slider => it.r.w,
                else => @as(f32, @floatFromInt(it.label.len)) * 5 + 8,
            };
            need += it.r.w + 3;
        }
    }
    const k = std.math.clamp((L.lanes.w - 16) / need, 0.55, 1);
    var x = L.lanes.x + 6;
    for (buf[0..l.n], 0..) |*it, i| {
        if (i == first) x += 10 * k;
        it.r = .{ .x = x, .y = rr.y + rows.open_h + 2, .w = it.r.w * k, .h = 16 };
        x += it.r.w + 3 * k;
    }
    if (v.rows.sets and ss.len > 0) {
        const y1 = rr.y + rows.open_h + bar_h;
        const room = L.lanes.w - 16;
        var x1 = L.lanes.x + 6;
        if (c.block != none) {
            const w1 = @min(92, room * 0.24);
            l.add(.{ .id = id_own, .r = .{ .x = x1, .y = y1, .w = w1, .h = 16 }, .label = if (w1 < 80) "Own" else "Own settings", .name = "This block has its own settings", .on = c.own });
            x1 += w1 + 10;
        }
        const each = @min(130, (L.lanes.x + 6 + room - x1) / @as(f32, @floatFromInt(ss.len)) - 3);
        for (ss, 0..) |sp, i| {
            const stepped = sp.scale == .choice or sp.scale == .toggle;
            l.add(.{ .id = @intCast(id_param + i), .r = .{ .x = x1, .y = y1, .w = each, .h = 16 }, .label = sp.name, .name = sp.name, .kind = if (stepped) .text else .slider, .on = sp.scale == .toggle and c.p[i] >= 0.5, .frac = core.fx.toNorm(sp, c.p[i]) });
            x1 += each + 3;
        }
    }
    if (!v.rows.tray) return buf[0..l.n];

    // ---- tray: categories, then thumbnails
    const t0 = l.n;
    const mine = v.rows.cat == cat_mine;
    for (0..cat_mine) |i| {
        const nm = P.curveCategoryName(@enumFromInt(i));
        l.text(@intCast(id_cat + i), nm, nm, v.rows.cat == i);
    }
    l.text(id_cat + cat_mine, "Mine", "Your own curves", mine);
    l.text(id_save, if (part) "Save selection" else "Save curve", "Keep this curve as your own", false);
    if (mine and v.rows.saved_sel != null) {
        l.text(id_rename, "Rename", "Rename the marked curve", v.rows.naming);
        l.text(id_remove, "Remove", "Remove the marked curve", false);
    }
    need = 12;
    for (buf[t0..l.n]) |it| need += it.r.w + 3;
    const k2 = std.math.clamp((L.lanes.w - 16) / need, 0.55, 1);
    x = L.lanes.x + 6;
    const y = rr.y + rows.open_h + bar_h;
    for (buf[t0..l.n]) |*it| {
        it.r = .{ .x = x, .y = y + 1, .w = it.r.w * k2, .h = 15 };
        x += it.r.w + 3 * k2;
    }
    const per = perPage(L);
    var total: usize = 0;
    if (mine) total = v.rows.saved.items.len else for (P.curve_presets) |cp| {
        total += @intFromBool(@intFromEnum(cp.category) == v.rows.cat);
    }
    const from = if (total > 0) (@as(usize, v.rows.page) * per) % (((total + per - 1) / per) * per) else 0;
    x = L.lanes.x + 6;
    const thumb = struct {
        fn f(ll: *List, id: u8, nm: []const u8, xx: *f32, yy: f32, on: bool) void {
            ll.add(.{ .id = id, .r = .{ .x = xx.*, .y = yy, .w = 74, .h = 41 }, .label = nm, .name = nm, .kind = .thumb, .on = on });
            xx.* += 78;
        }
    }.f;
    if (mine) {
        for (v.rows.saved.items, 0..) |*s, i| if (i >= from and i < from + per) thumb(&l, @intCast(id_saved + i), s.name.slice(), &x, y + 19, v.rows.saved_sel == @as(?u8, @intCast(i)));
    } else {
        var nth: usize = 0;
        for (P.curve_presets, 0..) |cp, i| if (@intFromEnum(cp.category) == v.rows.cat) {
            if (nth >= from and nth < from + per) thumb(&l, @intCast(id_preset + i), cp.name, &x, y + 19, false);
            nth += 1;
        };
    }
    if (total > per) l.add(.{ .id = id_page, .r = .{ .x = x, .y = y + 19, .w = 36, .h = 41 }, .label = "More", .name = "More curves" });
    return buf[0..l.n];
}

/// A line type's icon.
pub fn segPicture(k: usize) Shape {
    const g = segs[k];
    var s: Shape = .{};
    s.points[0] = .{ .x = 0, .y = 0 };
    s.points[1] = .{ .x = 1, .y = 1, .seg = g.seg, .bend = g.bend, .tan = 0 };
    if (g.seg == .smooth) { // a wave through points, not the S
        s.n = 4;
        s.points[1] = .{ .x = 0.3, .y = 0.95, .seg = .smooth };
        s.points[2] = .{ .x = 0.7, .y = 0.1, .seg = .smooth };
        s.points[3] = .{ .x = 1, .y = 0.7, .seg = .smooth, .tan = 0.6 };
        s.points[0].tan = 0.8;
    }
    if (g.seg == .hold) {
        s.n = 3;
        s.points[1] = .{ .x = 0.6, .y = 1, .seg = .hold };
        s.points[2] = .{ .x = 1, .y = 1 };
    }
    return s;
}

/// The picture on an icon or a thumbnail.
fn picture(v: *const View, it: *const Item) ?Shape {
    var s: Shape = .{};
    switch (it.id) {
        id_wave...id_wave + wave_names.len - 1 => {
            s.src = .lfo;
            s.sp[0] = 0.5;
            s.wave = @enumFromInt(it.id - id_wave);
            curves.bake(&s);
        },
        id_seg...id_seg + segs.len - 1 => {
            s = segPicture(it.id - id_seg);
        },
        id_preset...id_saved - 1 => P.curve_presets[it.id - id_preset].applyTo(&s),
        id_saved...id_saved + max_saved - 1 => {
            if (it.id - id_saved >= v.rows.saved.items.len) return null;
            s = v.rows.saved.items[it.id - id_saved].shape;
        },
        else => return null,
    }
    return s;
}

// ------------------------------------------------------------------ drawing

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, rr: Rect, kc: tk.Rgba) void {
    const t = &v.tok;
    const y = rr.y + rows.open_h;
    const box = Rect{ .x = L.lanes.x, .y = y, .w = L.lanes.w, .h = rr.h - rows.open_h - 1 / v.scale };
    const bg = t.surface_raised;
    e.rect(box, bg, 0, L.lanes);
    e.rect(.{ .x = box.x, .y = box.y, .w = box.w, .h = 1 / v.scale }, t.line_divider, 0, L.lanes);
    v.node(.{ .row = .{ .part = .bar, .lane = v.rows.open } }, box, L.lanes);
    const c = target(v, p) orelse {
        rows.fit(e, .micro, "Click a block to change its curve.", box.x + 8, box.y + 13.5, t.text_secondary, box.w - 16, L.lanes);
        return;
    };
    var buf: [max_items]Item = undefined;
    const its = items(v, L, p, rr, &buf);
    for (its) |*it| {
        var tb: [40]u8 = undefined;
        const txt = itemText(v, p, &c, it, &tb);
        switch (it.kind) {
            .text => {
                if (e.measure(.micro, txt) <= it.r.w - 4) { // the look's own label
                    v.button(e, it.r, txt, it.on, kc, L.lanes);
                } else {
                    v.button(e, it.r, "", it.on, kc, L.lanes);
                    const face_on = if (it.on) skin.onColor(kc) else if (t.look.aeroOn()) gel_ink else if (t.control_text != 0) t.control_text else t.text_secondary;
                    const w = @min(e.measure(.micro, txt), it.r.w - 4);
                    rows.fit(e, .micro, txt, it.r.x + (it.r.w - w) / 2, it.r.y + it.r.h / 2 + 3.5, face_on, it.r.w - 2, L.lanes);
                }
            },
            .slider => {
                e.rect(it.r, t.surface_inset, t.radius_sm, L.lanes);
                const fill = tk.mix(t.surface_inset, kc, 0.35);
                e.rect(.{ .x = it.r.x, .y = it.r.y, .w = it.r.w * std.math.clamp(it.frac, 0, 1), .h = it.r.h }, fill, t.radius_sm, L.lanes);
                rows.fit(e, .micro, txt, it.r.x + 5, it.r.y + 11, skin.legibleAt(t, t.text_primary, fill, 4.5), it.r.w - 7, L.lanes);
            },
            .icon, .thumb => {
                var pic = it.r.inset(4);
                if (it.kind == .icon) {
                    v.button(e, it.r, "", it.on, kc, L.lanes);
                } else {
                    e.rect(it.r, t.surface_inset, t.radius_sm, L.lanes);
                    if (it.on) e.rect(.{ .x = it.r.x, .y = it.r.y + it.r.h - 2, .w = it.r.w, .h = 2 }, kc, 0, L.lanes);
                    pic.h = it.r.h - 19;
                    var nb: [32]u8 = undefined;
                    const nm = if (v.rows.naming and it.on) std.fmt.bufPrint(&nb, "{s}\u{2502}", .{v.rows.buf[0..v.rows.len]}) catch "" else it.label;
                    rows.fit(e, .micro, nm, it.r.x + 4, it.r.y + it.r.h - 5, t.text_secondary, it.r.w - 6, L.lanes);
                }
                const s = picture(v, it) orelse continue;
                const n: usize = @intFromFloat(@max(2, @ceil(pic.w * 1.5)));
                const h = prim.plotBegin(e, n) orelse continue;
                for (h.s, 0..) |*o, i| o.* = 1 - shaper.eval(v, &s, @min(0.99999, @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1))));
                const under = if (it.kind == .thumb) t.surface_inset else if (it.on) kc else t.surface_hover;
                const ink = if (it.on and it.kind == .icon) skin.onColor(kc) else if (it.kind == .icon and t.look.aeroOn()) gel_ink else skin.legibleAt(t, kc, under | 0xff000000, 3);
                prim.plotDraw(e, pic, h, ink, .{ .mode = .line, .width = 1.3 }, L.lanes);
            },
        }
        if (v.rows.pick == it.id) for ([_]Rect{ .{ .x = it.r.x, .y = it.r.y, .w = it.r.w, .h = 1.5 }, .{ .x = it.r.x, .y = it.r.y + it.r.h - 1.5, .w = it.r.w, .h = 1.5 }, .{ .x = it.r.x, .y = it.r.y, .w = 1.5, .h = it.r.h }, .{ .x = it.r.x + it.r.w - 1.5, .y = it.r.y, .w = 1.5, .h = it.r.h } }) |q| e.rect(q, t.focus_ring, 0, L.lanes);
        v.node(.{ .row = .{ .part = .tool, .idx = it.id, .lane = c.lane, .block = c.block } }, it.r, L.lanes);
    }
    if (v.rows.tray and v.rows.cat == cat_mine and v.rows.saved.items.len == 0) rows.fit(e, .micro, "Curves you save show here, in every project.", box.x + 8, y + bar_h + 38, t.text_secondary, box.w - 16, L.lanes);
}

// ------------------------------------------------------------------ actions

/// Write a changed curve; a span stays selected.
fn write(v: *View, c: *const Cur, s: Shape, key: u64, same_points: bool) void {
    const sp = span(v, &c.shape);
    rows.setCurve(v, c.block, c.lane, s, key);
    if (same_points and s.n == c.shape.n) return;
    if (sp) |q| {
        v.rows.pt = null;
        v.rows.span = q;
        v.rows.mask = curves.inSpan(&s, q[0], q[1]);
    } else if (s.n != c.shape.n) rows.clearPts(v);
}

pub fn activate(v: *View, p: *const core.Project, id: u8, mods: T.Mods) void {
    const st = &v.rows;
    const c = target(v, p) orelse return;
    st.quiet = id;
    switch (id) {
        id_tray => {
            st.tray = !st.tray;
            st.sets = false;
            st.naming = false;
        },
        id_cat...id_cat + cat_mine => {
            st.cat = id - id_cat;
            st.page = 0;
            st.naming = false;
        },
        id_page => st.page +%= 1,
        id_sets => {
            st.sets = !st.sets;
            st.tray = false;
            st.naming = false;
        },
        id_own => if (c.block != none) {
            var s = c.shape;
            s.p = c.p; // starts as it sounds now
            v.edit(.{ .set_block_shape = .{ .block = c.block, .shape = s, .own = !c.own } }, 0);
            vw.av.say(v, "{s}", .{if (c.own) "The block follows the tool's settings" else "The block has its own settings"});
        },
        id_param...id_param + P.module_params - 1 => {
            const sp = specOf(&c, id) orelse return;
            if (sp.scale != .choice and sp.scale != .toggle) return;
            const n = @round(sp.max - sp.min) + 1;
            setParam(v, &c, id, sp.min + @mod(c.p[id - id_param] - sp.min + (if (mods.shift) n - 1 else 1), n), 0);
        },
        id_rate => rows.stepLoop(v, p, c.lane, mods.shift),
        id_save => save(v, &c),
        id_rename => if (st.saved_sel != null) {
            st.naming = true;
            st.len = 0;
        },
        id_remove => if (st.saved_sel) |i| {
            if (i < st.saved.items.len) _ = st.saved.orderedRemove(i);
            st.saved_sel = null;
            st.naming = false;
            savePrefs(v);
        },
        id_phase, id_hz, id_cycles, id_sp...id_sp + 3 => {},
        else => {
            var live: ?LiveSpan = null;
            var l: LiveSpan = undefined;
            l.lane = none;
            const s = change(v, &c, id, &l) orelse {
                vw.av.say(v, "A curve holds {d} points at most", .{P.max_shape_points});
                return;
            };
            if (l.lane != none) live = l;
            if (id >= id_saved and id < id_saved + max_saved) st.saved_sel = id - id_saved;
            const before = c.shape.n;
            write(v, &c, s, 0, id >= id_seg and id < id_simplify);
            st.live = live;
            if (id == id_simplify) vw.av.say(v, "{d} points, was {d}", .{ s.n, before });
        },
    }
}

/// Set a slider to `f` (0..1).
pub fn setFrac(v: *View, p: *const core.Project, id: u8, f_in: f32, key: u64) void {
    const c = target(v, p) orelse return;
    const f = std.math.clamp(f_in, 0, 1);
    if (specOf(&c, id)) |sp| return setParam(v, &c, id, core.fx.fromNorm(sp, f), key);
    var q = subject(v, &c);
    var cycles = cyclesOf(v, &c);
    switch (id) {
        id_phase => {
            var s = c.shape;
            s.phase = @min(f, 0.999);
            return rows.setCurve(v, c.block, c.lane, s, key);
        },
        id_hz => {
            const hz = hz_lo * std.math.pow(f64, hz_hi / hz_lo, f);
            if (core.blocks.get(p, c.block)) |b| {
                const loop: core.Tick = @intFromFloat(@round(p.tempo_bpm / 60 / hz * tpq_f));
                return v.edit(.{ .set_block = .{ .block = b.id, .start = b.start, .length = b.length, .loop = @max(core.blocks.min_len, loop), .offset = b.offset } }, key);
            }
            var s = c.shape;
            s.rate = .free;
            s.free_hz = @floatCast(hz);
            return rows.setCurve(v, c.block, c.lane, s, key);
        },
        id_cycles => cycles = @intFromFloat(1 + @round(f * 7)),
        id_sp...id_sp + 3 => {
            const ps = curves.params(q.src);
            const i = id - id_sp;
            if (i >= ps.len) return;
            q.sp[i] = ps[i].min + f * (ps[i].max - ps[i].min);
            if (!ps[i].percent or (q.src == .random and i == 2)) q.sp[i] = @round(q.sp[i]);
            curves.bake(&q);
        },
        else => return,
    }
    var l: LiveSpan = undefined;
    l.lane = none;
    const s = placed(v, &c, &q, cycles, &l) orelse return;
    write(v, &c, s, key, false);
    if (l.lane != none) v.rows.live = l;
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, h: rows.Hit, x: f32, mods: T.Mods, clicks: u8) void {
    v.rows.pick = null;
    var buf: [max_items]Item = undefined;
    const it = find(v, L, p, h.idx, &buf) orelse return;
    if (it.kind != .slider) return activate(v, p, h.idx, mods);
    const c = target(v, p) orelse return;
    const key = v.dragKey(192, c.lane ^ c.block);
    if (clicks >= 2) { // back to its default
        if (specOf(&c, h.idx)) |sp| return setParam(v, &c, h.idx, sp.def, 0);
        const q = subject(v, &c);
        const ps = curves.params(q.src);
        if (h.idx >= id_sp and h.idx < id_sp + ps.len) {
            const x0 = ps[h.idx - id_sp];
            return setFrac(v, p, h.idx, (x0.def - x0.min) / (x0.max - x0.min), 0);
        }
        if (h.idx == id_phase or h.idx == id_cycles) return setFrac(v, p, h.idx, 0, 0);
    }
    v.drag = .{ .row = .{ .param = .{ .id = h.idx, .raw = it.frac, .lx = x, .w = @max(60, it.r.w), .key = key } } };
}

fn find(v: *const View, L: Layout, p: *const core.Project, id: u8, buf: *[max_items]Item) ?*Item {
    const rr = rows.openRect(v, L, p) orelse return null;
    for (items(v, L, p, rr, buf)) |*it| if (it.id == id) return it;
    return null;
}

/// Keys while an item is picked (P): ←/→ walk, ↑/↓ change a slider or the line, ⏎ clicks.
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    const st = &v.rows;
    const L = v.layout();
    var buf: [max_items]Item = undefined;
    const rr = rows.openRect(v, L, p) orelse return false;
    const its = items(v, L, p, rr, &buf);
    if (its.len == 0) return false;
    if (st.pick == null) {
        if (key != .p) return false;
        st.pick = for (its) |it| {
            if (it.on and it.id < id_tray) break it.id;
        } else its[0].id;
        return true;
    }
    const at = for (its, 0..) |it, i| {
        if (it.id == st.pick.?) break i;
    } else 0;
    const it = its[at];
    switch (key) {
        .escape, .p => st.pick = null,
        .left => st.pick = its[(at + its.len - 1) % its.len].id,
        .right => st.pick = its[(at + 1) % its.len].id,
        .enter => if (it.kind != .slider) activate(v, p, it.id, mods),
        .up, .down => if (it.kind == .slider) {
            const d: f32 = if (it.id == id_cycles) 1.0 / 7.0 else if (mods.shift) 0.01 else 0.05;
            setFrac(v, p, it.id, it.frac + (if (key == .up) d else -d), 0);
        } else { // the nearest item of the next line
            var best: ?Item = null;
            for (its) |o| {
                if (if (key == .up) o.r.y >= it.r.y - 1 else o.r.y <= it.r.y + 1) continue;
                const better = if (best) |b| blk: {
                    if (@abs(o.r.y - it.r.y) != @abs(b.r.y - it.r.y)) break :blk @abs(o.r.y - it.r.y) < @abs(b.r.y - it.r.y);
                    break :blk @abs(o.r.x - it.r.x) < @abs(b.r.x - it.r.x);
                } else true;
                if (better) best = o;
            }
            if (best) |b| st.pick = b.id;
        },
        else => return false,
    }
    return true;
}

// ------------------------------------------------------------------ copy between tools

/// The selected part (or the whole curve) with the meaning of its values.
pub fn copy(v: *View, p: *const core.Project) bool {
    const c = target(v, p) orelse return false;
    const s = if (span(v, &c.shape)) |q| curves.extract(&c.shape, q[0], q[1]) orelse return false else c.shape;
    v.rows.curve = .{ .shape = s, .unit = c.unit(p.tempo_bpm), .auto = c.auto != null };
    v.rows.clip = null;
    vw.av.say(v, "Curve copied", .{});
    return true;
}

/// Into the selected span, else the whole curve. The same kind of tool keeps the real values
/// (-6 dB stays -6 dB); another kind takes the same place in its own range.
pub fn paste(v: *View, p: *const core.Project) void {
    const k = v.rows.curve orelse return;
    const c = target(v, p) orelse return;
    var q = k.shape;
    const to = c.unit(p.tempo_bpm);
    // (a time curve that follows its own cycle has no fixed value to keep)
    const cycle = to.kind == .time and @round(to.p[0]) == 0;
    if (!k.auto and c.auto == null and k.unit.kind == to.kind and !cycle and !std.meta.eql(k.unit, to)) {
        q.src = .drawn;
        for (q.points[0..q.n]) |*pt| {
            const r = units.real(k.unit, pt.y, pt.x);
            if (!std.math.isFinite(r)) {
                pt.y = units.parse(to, "-inf", pt.x) orelse 0;
                continue;
            }
            var b: [48]u8 = undefined;
            pt.y = units.parse(to, std.fmt.bufPrint(&b, "{d:.5}", .{r}) catch continue, pt.x) orelse pt.y;
        }
    }
    const s = placed(v, &c, &q, 1, null) orelse {
        vw.av.say(v, "A curve holds {d} points at most", .{P.max_shape_points});
        return;
    };
    write(v, &c, s, 0, false);
}

// ------------------------------------------------------------------ your own curves

fn save(v: *View, c: *const Cur) void {
    const st = &v.rows;
    if (st.saved.items.len >= max_saved) {
        vw.av.say(v, "{d} saved curves at most: remove one first", .{max_saved});
        return;
    }
    var s = if (span(v, &c.shape)) |q| curves.extract(&c.shape, q[0], q[1]) orelse return else c.shape;
    s.depth = 1;
    s.phase = 0;
    s.input = none;
    var b: [24]u8 = undefined;
    var n = st.saved.items.len + 1;
    const nm = while (true) : (n += 1) {
        const x = std.fmt.bufPrint(&b, "Curve {d}", .{n}) catch return;
        for (st.saved.items) |*o| {
            if (std.mem.eql(u8, o.name.slice(), x)) break;
        } else break x;
    };
    st.saved.append(v.gpa, .{ .name = .from(nm), .shape = s }) catch return;
    st.saved_sel = @intCast(st.saved.items.len - 1);
    st.tray = true;
    st.sets = false;
    st.cat = cat_mine;
    st.page = @intCast(@min(255, (st.saved.items.len - 1) / perPage(v.layout())));
    savePrefs(v);
    vw.av.say(v, "Saved as {s}", .{nm});
}

pub fn finishName(v: *View) void {
    const st = &v.rows;
    st.naming = false;
    const i = st.saved_sel orelse return;
    const nm = std.mem.trim(u8, st.buf[0..st.len], " ");
    if (i >= st.saved.items.len or nm.len == 0) return;
    st.saved.items[i].name = .from(nm);
    savePrefs(v);
}

const CurveZ = struct {
    name: []const u8 = "",
    rate: P.ShapeRate = .quarter,
    free_hz: f32 = 1,
    src: curves.Source = .drawn,
    wave: curves.Wave = .sine,
    sp: [4]f32 = @splat(0),
    points: []const P.ShapePoint = &.{},
};
const Prefs = struct { curves: []const CurveZ = &.{} };

pub fn loadPrefs(v: *View, prefs_dir: ?[]const u8) void {
    const st = &v.rows;
    const d = prefs_dir orelse return;
    if (st.prefs_path) |x| v.gpa.free(x);
    st.prefs_path = std.fmt.allocPrint(v.gpa, "{s}/curves.zon", .{d}) catch null;
    const path = st.prefs_path orelse return;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = av.readFileZ(a, path) catch return;
    const pf = std.zon.parse.fromSliceAlloc(Prefs, a, text, null, .{ .ignore_unknown_fields = true }) catch {
        // never write over a file this build cannot read
        std.log.warn("ui: {s} did not parse; saved curves are off", .{path});
        v.gpa.free(path);
        st.prefs_path = null;
        return;
    };
    st.saved.clearRetainingCapacity();
    for (pf.curves) |z| {
        if (st.saved.items.len >= max_saved or z.points.len < 2 or z.points.len > P.max_shape_points) continue;
        var s: Shape = .{ .rate = z.rate, .free_hz = z.free_hz, .src = z.src, .wave = z.wave, .sp = z.sp, .n = @intCast(z.points.len) };
        for (z.points, 0..) |q, i| s.points[i] = q;
        if (s.valid()) st.saved.append(v.gpa, .{ .name = .from(z.name), .shape = s }) catch return;
    }
}

fn savePrefs(v: *View) void {
    const st = &v.rows;
    const path = st.prefs_path orelse return;
    var arena = std.heap.ArenaAllocator.init(v.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const list = a.alloc(CurveZ, st.saved.items.len) catch return;
    for (list, st.saved.items) |*z, *s| z.* = .{ .name = s.name.slice(), .rate = s.shape.rate, .free_hz = s.shape.free_hz, .src = s.shape.src, .wave = s.shape.wave, .sp = s.shape.sp, .points = s.shape.points[0..s.shape.n] };
    var aw: std.Io.Writer.Allocating = .init(a);
    aw.writer.writeAll("// 3DAW: your own curves (D198). Written by 3DAW.\n") catch return;
    std.zon.stringify.serializeArbitraryDepth(Prefs{ .curves = list }, .{}, &aw.writer) catch return;
    av.writePrefsFile(a, path, aw.written()) catch |e| {
        std.log.warn("ui: curves not saved: {t}", .{e});
        vw.av.say(v, "Your curves could not be saved to disk", .{});
    };
}

// ------------------------------------------------------------------ tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project, rr: Rect, rid: []const u8, lc: Rect) !void {
    const c = target(v, p) orelse return;
    var buf: [max_items]Item = undefined;
    for (items(v, L, p, rr, &buf)) |*it| {
        var idb: [240]u8 = undefined;
        var tb: [40]u8 = undefined;
        var vb: [96]u8 = undefined;
        try View.put(w, first, filter, .{
            .id = try std.fmt.bufPrint(&idb, "{s}.tool.{d}", .{ rid, it.id }),
            .parent = rid,
            .role = if (it.kind == .slider) "slider" else "button",
            .name = it.name,
            .rect = it.r,
            .visible = View.vis(it.r, lc),
            .extra = if (it.on) ",\"checked\":true" else "",
            .value = if (it.kind == .slider) try std.fmt.bufPrint(&vb, "{{\"text\":\"{s}\",\"at\":{d:.3}}}", .{ itemText(v, p, &c, it, &tb), it.frac }) else "",
            .actions = if (it.kind == .slider) "[\"drag\",\"double_click\"]" else "[\"click\",\"hover\"]",
        });
    }
}
