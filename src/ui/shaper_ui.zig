//! Shaper (D17) and fades in the timeline: shaper lanes drawn over track rows (track lanes) and
//! over clip bodies (clip-pinned lanes), the shared point editor (add / move / bend / delete),
//! target + rate chips, and clip fade handles with their curves. All edits are core.Commands
//! (`set_shape`, `set_lane_on`, `add_shaper_lane`, `set_clip_fades`). D36: everything instant.
//!
//! D62 shaper modules: every module kind has its colour (`tokens.shaper_module`) and label; the
//! shaper device shows its modules as R16's **Lane Stack** (devices_ui.shaperBody, helpers here):
//! one lane per module with the before/after scope behind the curve, a "+ Module" menu,
//! module params as sliders (`set_shaper_param`), on/off and remove per module.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const automation = @import("automation_ui.zig");
const devices = @import("devices_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const Shape = core.project.Shape;
const tpq_f: f64 = @floatFromInt(core.time.ticks_per_quarter);

pub const target_label = [_][]const u8{ "VOL", "PAN", "FILT", "TIME", "WIDTH", "DRIVE", "CRUSH", "LIQUID", "PITCH", "NOISE" };

pub fn moduleColor(t: *const tk.Tokens, k: core.project.ShapeTarget) tk.Rgba {
    return t.shaper_module[@intFromEnum(k)];
}

/// The next (or previous) module kind; params reset to the new kind's defaults, curve kept.
pub fn cycleTarget(s: *Shape, back: bool) void {
    const n: u8 = @typeInfo(core.project.ShapeTarget).@"enum".fields.len;
    const cur: u8 = @intFromEnum(s.target);
    s.target = @enumFromInt(if (back) (cur + n - 1) % n else (cur + 1) % n);
    s.p = core.project.moduleDefaults(s.target);
}

/// A shaper device's modules in processing order: the device itself (first module), then its
/// hosted lanes.
pub fn deviceModules(tr: *const core.Track, dev: Id, buf: []Id) []Id {
    var n: usize = 0;
    buf[0] = dev;
    n = 1;
    for (tr.lanes.items) |l| if (l.host == dev and n < buf.len) {
        buf[n] = l.id;
        n += 1;
    };
    return buf[0..n];
}

/// The module of `dev` being edited: the selected shape if it is one of its modules, else the
/// device's first module.
pub fn selectedModule(v: *const View, p: *const core.Project, dev: Id) Id {
    const sid = v.sel_shape orelse return dev;
    if (sid == dev) return dev;
    if (p.findLane(sid)) |loc| if (p.tracks.items[loc.track].lanes.items[loc.lane].host == dev) return sid;
    return dev;
}

/// D63: the curve inputs a shape on `id`'s track can take, in cycling order: none (own curve),
/// timeline lanes and other modules, LFO modulators, automation lanes.
pub fn inputCandidates(p: *const core.Project, id: Id, buf: []Id) []Id {
    const ti = if (p.findDevice(id)) |l| l.track else if (p.findLane(id)) |l| l.track else return buf[0..0];
    const tr = &p.tracks.items[ti];
    var n: usize = 0;
    buf[0] = core.project.none;
    n = 1;
    for (tr.lanes.items) |l| if (l.id != id and n < buf.len) {
        buf[n] = l.id;
        n += 1;
    };
    for (tr.modulators.items) |m| if (m.kind == .lfo and n < buf.len) {
        buf[n] = m.id;
        n += 1;
    };
    for (tr.auto_lanes.items) |l| if (n < buf.len) {
        buf[n] = l.id;
        n += 1;
    };
    return buf[0..n];
}

fn nextInput(p: *const core.Project, id: Id, cur: Id, back: bool) Id {
    var buf: [64]Id = undefined;
    const c = inputCandidates(p, id, &buf);
    const i = std.mem.indexOfScalar(Id, c, cur) orelse 0;
    return c[if (back) (i + c.len - 1) % c.len else (i + 1) % c.len];
}

/// Short label of a curve input ("own", "lane VOL", "LFO", "auto").
pub fn inputLabel(p: *const core.Project, input: Id, buf: []u8) []const u8 {
    if (input == core.project.none) return "IN own";
    if (p.findLane(input)) |l| return std.fmt.bufPrint(buf, "IN {s}", .{target_label[@intFromEnum(p.tracks.items[l.track].lanes.items[l.lane].shape.target)]}) catch "IN lane";
    if (p.findModulator(input) != null) return "IN LFO";
    if (p.findAutoLane(input) != null) return "IN auto";
    return "IN ?";
}

pub fn moduleOn(p: *const core.Project, id: Id) bool {
    if (p.findLane(id)) |loc| return p.tracks.items[loc.track].lanes.items[loc.lane].on;
    if (p.findDevice(id)) |loc| return p.tracks.items[loc.track].devices.items[loc.device].shape_on;
    return false;
}
pub const rate_label = [_][]const u8{ "4 bar", "2 bar", "1 bar", "1/2", "1/4", "1/8", "1/16", "1/32", "1/8T", "1/16T", "1/8.", "1/16.", "Free" };

/// The shape of a shaper device or a lane, by id.
pub fn shapeOf(p: *const core.Project, id: Id) ?Shape {
    if (p.findDevice(id)) |loc| {
        const d = p.tracks.items[loc.track].devices.items[loc.device];
        return if (d.kind == .shaper) d.shape else null;
    }
    if (p.findLane(id)) |loc| return p.tracks.items[loc.track].lanes.items[loc.lane].shape;
    if (p.findModulator(id)) |loc| { // M3: LFO / random cycle, edited with the same editor
        const m = p.tracks.items[loc.track].modulators.items[loc.index];
        return if (m.kind == .lfo or m.kind == .random) m.shape else null;
    }
    return null;
}

pub fn rateQuarters(r: core.project.ShapeRate, bpb: u8) f64 {
    const bar: f64 = @floatFromInt(bpb);
    return switch (r) {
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
        .free => 0, // see cycleTicks
    };
}

/// Cycle length in ticks (free rate: 1/free_hz seconds at the project tempo).
pub fn cycleTicks(s: *const Shape, p: *const core.Project) f64 {
    if (s.rate == .free) return 1.0 / @as(f64, s.free_hz) * p.tempo_bpm / 60.0 * tpq_f;
    return rateQuarters(s.rate, p.beats_per_bar) * tpq_f;
}

/// Built-in curve: segment ending at point i bends by `bend` (−1..1) as a power curve.
/// `dsp.shaper` should hand the UI its own evaluator (Options.shape_eval) so pixels match audio.
pub fn evalDefault(s: *const Shape, u: f32) f32 {
    const pts = s.points[0..s.n];
    if (u <= pts[0].x) return pts[0].y;
    var i: usize = 1;
    while (i < pts.len) : (i += 1) {
        if (u <= pts[i].x) {
            const a = pts[i - 1];
            const b = pts[i];
            if (b.x - a.x <= 1e-6) return b.y;
            const t = (u - a.x) / (b.x - a.x);
            const tb = if (b.bend >= 0) std.math.pow(f32, t, 1 + 3 * b.bend) else 1 - std.math.pow(f32, 1 - t, 1 - 3 * b.bend);
            return a.y + (b.y - a.y) * tb;
        }
    }
    return pts[pts.len - 1].y;
}

pub fn eval(v: *const View, s: *const Shape, u: f32) f32 {
    if (v.shape_eval) |e| return e.call(e.ctx, s, u);
    return evalDefault(s, u);
}

/// Shape including edits already emitted this frame (several events per frame).
pub fn pendingShape(v: *const View, target: Id, model: Shape) Shape {
    var s = model;
    for (v.requests.items) |r| {
        if (r != .edit) continue;
        switch (r.edit.cmd) {
            .set_shape => |a| if (a.target == target) {
                s = a.shape;
            },
            .set_modulator_shape => |a| if (a.modulator == target) {
                s = a.shape;
            },
            .set_shaper_param => |a| if (a.target == target) { // D62
                const ss = core.project.moduleSpecs(s.target);
                if (a.param < ss.len) s.p[a.param] = core.fx.clampReal(ss[a.param], a.value);
            },
            else => {},
        }
    }
    return s;
}

fn setShape(v: *View, target: Id, s: Shape, coalesce: u64) void {
    if (!s.valid()) return;
    if (v.project) |p| if (p.findModulator(target) != null) return v.edit(.{ .set_modulator_shape = .{ .modulator = target, .shape = s } }, coalesce);
    v.edit(.{ .set_shape = .{ .target = target, .shape = s } }, coalesce);
}

// ------------------------------------------------------------------ geometry

const Origin = struct { area: Rect, origin: f64, device: bool };

fn laneArea(L: Layout, row: Rect) Rect {
    return .{ .x = L.lanes.x, .y = row.y + 3, .w = L.lanes.w, .h = row.h - 6 };
}

fn clipBody(v: *const View, L: Layout, ti: usize, c: *const core.Clip) Rect {
    const r = v.clipRect(L, ti, c);
    return .{ .x = r.x, .y = r.y + 14, .w = r.w, .h = r.h - 15 };
}

/// Where a shape is drawn/edited: the panel graph (device) or a lane area + its time origin.
fn origin(v: *const View, L: Layout, p: *const core.Project, id: Id) ?Origin {
    if (p.findDevice(id)) |_| {
        // D62: the module's lane in the device's Lane Stack (laid out last frame)
        if (nodeRect(v, .{ .shape_area = id })) |r| return .{ .area = r, .origin = 0, .device = true };
        return .{ .area = devices.shaperParts(devices.devLayout(v, L, p, id)).graph, .origin = 0, .device = true };
    }
    if (p.findModulator(id) != null) return .{ .area = automation.modGraph(v, L, p, id) orelse return null, .origin = 0, .device = true };
    const loc = p.findLane(id) orelse return null;
    const lane = p.tracks.items[loc.track].lanes.items[loc.lane];
    if (lane.host != core.project.none) return .{ .area = nodeRect(v, .{ .shape_area = id }) orelse return null, .origin = 0, .device = true };
    if (lane.clip == core.project.none) return .{ .area = laneArea(L, v.trackRow(L, loc.track)), .origin = 0, .device = false };
    const cl = p.findClip(lane.clip) orelse return null;
    const c = &p.tracks.items[cl.track].clips.items[cl.clip];
    return .{ .area = clipBody(v, L, cl.track, c), .origin = @floatFromInt(c.start), .device = false };
}

fn xToTickF(v: *const View, L: Layout, x: f32) f64 {
    return @as(f64, x - L.lanes.x + v.scroll_x) / v.ppq * tpq_f;
}
fn tickToXF(v: *const View, L: Layout, t: f64) f32 {
    return L.lanes.x + @as(f32, @floatCast(t / tpq_f)) * v.ppq - v.scroll_x;
}

/// The one-cycle rect under `x` (for a device: the whole graph).
fn cycleRect(v: *const View, L: Layout, p: *const core.Project, o: Origin, s: *const Shape, x: f32) Rect {
    if (o.device) return o.area;
    const C = cycleTicks(s, p);
    const k = @floor((xToTickF(v, L, x) - o.origin) / C + s.phase);
    const start = o.origin + (k - s.phase) * C;
    return .{ .x = tickToXF(v, L, start), .y = o.area.y, .w = @floatCast(C / tpq_f * v.ppq), .h = o.area.h };
}

// ------------------------------------------------------------------ drawing

/// Curve + fill over `area` (clipped to `clip`), 1 column per point.
fn drawCurve(v: *const View, e: *draw.Emitter, L: Layout, p: *const core.Project, o: Origin, clip: Rect, s: *const Shape, color: tk.Rgba) void {
    const vis = o.area.intersect(clip);
    if (vis.w <= 0 or vis.h <= 0) return;
    const C = cycleTicks(s, p);
    if (v.tok.look.skinned()) return drawCurveConsole(v, e, L, o, vis, clip, s, C, color);
    const bottom = o.area.y + o.area.h;
    var x = vis.x;
    var prev: f32 = -1;
    while (x < vis.x + vis.w) : (x += 1) {
        const u: f32 = if (o.device) (x - o.area.x) / o.area.w else blk: {
            const ph = (xToTickF(v, L, x) - o.origin) / C + s.phase;
            break :blk @floatCast(ph - @floor(ph));
        };
        const y = o.area.y + (1 - std.math.clamp(eval(v, s, u), 0, 1)) * o.area.h;
        e.rect(.{ .x = x, .y = y, .w = 1, .h = bottom - y }, tk.withAlpha(color, 34), 0, clip);
        const py = if (prev < 0) y else prev;
        e.rect(.{ .x = x - 0.5, .y = @min(py, y) - 0.75, .w = 1.5, .h = @abs(py - y) + 1.5 }, color, 0, clip);
        prev = y;
    }
}

/// D76 Console: the shape as LED cells under a glowing dotted curve (R14 shaper), sampled
/// every 2 pt over the visible part of the lane.
fn drawCurveConsole(v: *const View, e: *draw.Emitter, L: Layout, o: Origin, vis: Rect, clip: Rect, s: *const Shape, C: f64, color: tk.Rgba) void {
    const prim = @import("prim.zig");
    const t = &v.tok;
    const n: usize = @intFromFloat(std.math.clamp(@ceil(vis.w / 2) + 1, 2, 2048));
    const h = prim.plotBegin(e, n) orelse return;
    for (h.s, 0..) |*y, i| {
        const x = vis.x + vis.w * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
        const u: f32 = if (o.device) (x - o.area.x) / o.area.w else blk: {
            const ph = (xToTickF(v, L, x) - o.origin) / C + s.phase;
            break :blk @floatCast(ph - @floor(ph));
        };
        y.* = 1 - std.math.clamp(eval(v, s, u), 0, 1);
    }
    const area = Rect{ .x = vis.x, .y = o.area.y, .w = vis.w, .h = o.area.h };
    const cell = t.look.viz.cell;
    const l = &t.look;
    const W = @import("skin.zig").well(t, color);
    // the shape's mass in the theme's data style: Console cells, Field a neon terrain, the
    // line looks a faint fill
    switch (l.viz.spectrum) {
        .cells => if (area.h >= cell[1] * 3) prim.plotDraw(e, area, h, tk.withAlpha(color, 95), .{ .mode = .cells, .cell = .{ cell[0], @max(3, @min(cell[1], area.h / 8)) }, .fill = 0.06 }, clip),
        .terrain => prim.plotDraw(e, area, h, tk.withAlpha(color, 150), .{ .mode = .fill, .fill = 1, .no_line = true }, clip),
        .line, .dots => prim.plotDraw(e, area, h, color, .{ .mode = .fill, .fill = 0.12, .no_line = true }, clip),
    }
    const big = area.h >= 40;
    const curve_c = if (l.viz.curve_ink == .tool and !W.field) color else W.curve;
    prim.plotDraw(e, area, h, curve_c, .{ .mode = if (big and l.viz.curve == .dots) .dots else .line, .cell = .{ cell[0] * 0.75, 0 }, .width = if (big) l.viz.curve_width else 1.2, .glow = l.glowOf(4) }, clip);
}

/// Point handles in every visible cycle (if cycles are wide enough to edit), as hit nodes.
fn drawHandles(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, id: Id, o: Origin, clip: Rect, s: *const Shape, color: tk.Rgba) void {
    const t = &v.tok;
    var cyc = cycleRect(v, L, p, o, s, @max(o.area.x, clip.x));
    if (cyc.w < 24) return;
    var guard: usize = 0;
    while (cyc.x < clip.x + clip.w and guard < 256) : (guard += 1) {
        for (s.points[0..s.n], 0..) |pt, i| {
            const hx = cyc.x + pt.x * cyc.w;
            const hy = cyc.y + (1 - pt.y) * cyc.h;
            const hr = Rect{ .x = hx - 4, .y = hy - 4, .w = 8, .h = 8 };
            if (hr.intersect(clip).w <= 0) continue;
            const sel = v.sel_point != null and v.sel_point.? == i;
            if (t.look.skinned()) {
                @import("skin.zig").handle(e, t, hx, hy, 8, color, sel, false, clip);
            } else {
                if (sel) e.rect(hr.inset(-2), t.focus_ring, 6, clip);
                e.rect(hr, color, 4, clip);
            }
            v.node(.{ .shape_point = .{ .target = id, .idx = @intCast(i) } }, hr.inset(-2), clip);
        }
        if (o.device) break;
        cyc.x += cyc.w;
    }
}

/// [~ | VOL | 1/4 | ●] — select/activate, target, rate, on/off.
fn chips(v: *View, e: *draw.Emitter, id: Id, x: f32, y: f32, s: *const Shape, on: ?bool, active: bool, clip: Rect, color: tk.Rgba) void {
    const t = &v.tok;
    var cx = x;
    const sel = Rect{ .x = cx, .y = y, .w = 14, .h = 12 };
    e.rect(sel, if (active) color else t.surface_raised, 2, clip);
    e.text(.micro, "~", sel.x + 3.5, sel.y + 9, if (active) tk.rgba(0, 0, 0, 255) else color, clip);
    v.node(.{ .shape_select = id }, sel, clip);
    cx += 16;
    const tg = Rect{ .x = cx, .y = y, .w = 42, .h = 12 };
    e.rect(tg, t.surface_raised, 2, clip);
    e.text(.micro, target_label[@intFromEnum(s.target)], tg.x + 3, tg.y + 9, t.text_primary, clip);
    v.node(.{ .shape_chip_target = id }, tg, clip);
    cx += 44;
    const rt = Rect{ .x = cx, .y = y, .w = 34, .h = 12 };
    e.rect(rt, t.surface_raised, 2, clip);
    e.text(.micro, rate_label[@intFromEnum(s.rate)], rt.x + 3, rt.y + 9, t.text_primary, clip);
    v.node(.{ .shape_chip_rate = id }, rt, clip);
    cx += 36;
    if (on) |o| {
        const tr = Rect{ .x = cx, .y = y, .w = 12, .h = 12 };
        e.rect(tr, t.surface_raised, 2, clip);
        e.rect(tr.inset(3), if (o) color else t.text_dim, 3, clip);
        v.node(.{ .shape_toggle = id }, tr, clip);
    }
}

pub fn emitTrackLanes(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize, row: Rect) void {
    const t = &v.tok;
    var k: usize = 0;
    for (tr.lanes.items) |*lane| {
        if (lane.clip != core.project.none or lane.host != core.project.none) continue;
        if (core.blocks.hasAny(tr, lane.id)) continue; // D192: its curves are in its row's blocks
        const active = v.sel_shape != null and v.sel_shape.? == lane.id;
        const s = pendingShape(v, lane.id, lane.shape);
        const kc = moduleColor(t, s.target);
        const color = if (!lane.on) t.text_dim else if (active) kc else tk.mix(kc, t.surface_inset, 0.35);
        const o = Origin{ .area = laneArea(L, row), .origin = 0, .device = false };
        drawCurve(v, e, L, p, o, L.lanes, &s, color);
        if (active) {
            v.node(.{ .shape_area = lane.id }, o.area.intersect(L.lanes), L.lanes);
            drawHandles(v, e, L, p, lane.id, o, L.lanes, &s, color);
        }
        chips(v, e, lane.id, L.lanes.x + 4 + @as(f32, @floatFromInt(k)) * 124, row.y + row.h - 15, &s, lane.on, active, L.lanes, kc);
        k += 1;
    }
    _ = i;
}

pub fn emitClipLanes(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, c: *const core.Clip, body: Rect) void {
    const t = &v.tok;
    if (body.h < 8) return;
    const clip = body.intersect(L.lanes);
    for (tr.lanes.items) |*lane| {
        if (lane.clip != c.id or core.blocks.hasAny(tr, lane.id)) continue;
        const active = v.sel_shape != null and v.sel_shape.? == lane.id;
        const s = pendingShape(v, lane.id, lane.shape);
        const kc = moduleColor(t, s.target);
        const color = if (!lane.on) t.text_dim else if (active) kc else tk.mix(kc, t.waveform_body, 0.25);
        const o = Origin{ .area = body, .origin = @floatFromInt(c.start), .device = false };
        drawCurve(v, e, L, p, o, clip, &s, color);
        if (active) {
            v.node(.{ .shape_area = lane.id }, clip, clip);
            drawHandles(v, e, L, p, lane.id, o, clip, &s, color);
        }
        if (body.w > 132 and body.h >= 14) chips(v, e, lane.id, body.x + 4, body.y + body.h - 13, &s, lane.on, active, clip, kc);
        break; // one clip lane drawn per clip in M2
    }
}

/// The shaper device editor's curve (one cycle across the graph), used by devices_ui.
pub fn emitDeviceCurve(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, dev: *const core.Device, g: Rect) void {
    const t = &v.tok;
    const s = pendingShape(v, dev.id, dev.shape);
    const o = Origin{ .area = g, .origin = 0, .device = true };
    v.node(.{ .shape_area = dev.id }, g, g);
    drawCurve(v, e, L, p, o, g, &s, if (dev.bypass) t.text_dim else t.modulation);
    drawHandles(v, e, L, p, dev.id, o, g, &s, if (dev.bypass) t.text_dim else t.modulation);
}

/// Curve only (the kit lays out the graph and point handles of the shaper device, D55).
pub fn drawDeviceCurveOnly(v: *const View, e: *draw.Emitter, p: *const core.Project, dev: *const core.Device, g: Rect) void {
    const s = pendingShape(v, dev.id, dev.shape);
    drawCurve(v, e, v.layout(), p, .{ .area = g, .origin = 0, .device = true }, g, &s, if (dev.bypass) v.tok.text_dim else v.tok.modulation);
}

/// D62: one module's curve across a Lane Stack graph (one cycle).
pub fn drawModuleCurve(v: *const View, e: *draw.Emitter, p: *const core.Project, s: *const Shape, g: Rect, clip: Rect, color: tk.Rgba) void {
    drawCurve(v, e, v.layout(), p, .{ .area = g, .origin = 0, .device = true }, clip, s, color);
}

/// A modulator's one-cycle editor (strip card graph): curve, handles and the area node.
pub fn emitModCurve(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, id: Id, g: Rect, clip: Rect, color: tk.Rgba) void {
    const m = shapeOf(p, id) orelse return;
    const s = pendingShape(v, id, m);
    const o = Origin{ .area = g, .origin = 0, .device = true };
    v.node(.{ .shape_area = id }, g, g.intersect(clip));
    drawCurve(v, e, L, p, o, g.intersect(clip), &s, color);
    if (v.sel_shape != null and v.sel_shape.? == id) drawHandles(v, e, L, p, id, o, g.intersect(clip), &s, color);
}

pub fn emitDeviceChips(v: *View, e: *draw.Emitter, dev: *const core.Device, x: f32, y: f32, clip: Rect) void {
    const s = pendingShape(v, dev.id, dev.shape);
    chips(v, e, dev.id, x, y, &s, null, true, clip, v.tok.modulation);
}

// ------------------------------------------------------------------ fades

pub fn fadeGain(shape: core.project.FadeShape, t: f32) f32 {
    const x = std.math.clamp(t, 0, 1);
    return switch (shape) {
        .linear => x,
        .equal_power => @sin(x * std.math.pi / 2),
        .s_curve => 0.5 - 0.5 * @cos(std.math.pi * x),
    };
}

pub fn fadeHandles(v: *const View, c: *const core.Clip, r: Rect, body: Rect) struct { in: Rect, out: Rect } {
    const fi: f32 = @floatCast(@as(f64, @floatFromInt(c.fade_in)) / tpq_f * v.ppq);
    const fo: f32 = @floatCast(@as(f64, @floatFromInt(c.fade_out)) / tpq_f * v.ppq);
    // at least 6 pt inside the clip so the handle never sits on the (excluded) clip edge
    return .{
        .in = .{ .x = r.x + @max(fi, 6) - 6, .y = body.y - 6, .w = 12, .h = 12 },
        .out = .{ .x = r.x + r.w - @max(fo, 6) - 6, .y = body.y - 6, .w = 12, .h = 12 },
    };
}

pub fn emitFades(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, c: *const core.Clip, r: Rect, body: Rect) void {
    _ = p;
    const t = &v.tok;
    if (r.w < 24 or body.h < 6) return;
    const clip = body.intersect(L.lanes);
    const H = fadeHandles(v, c, r, body);
    const shade = tk.rgba(0, 0, 0, 110);
    const sides = [_]struct { len: Tick, out: bool }{ .{ .len = c.fade_in, .out = false }, .{ .len = c.fade_out, .out = true } };
    for (sides) |sd| {
        if (sd.len <= 0) continue;
        const w: f32 = @floatCast(@as(f64, @floatFromInt(sd.len)) / tpq_f * v.ppq);
        const x0 = if (sd.out) r.x + r.w - w else r.x;
        var x = @max(x0, clip.x);
        var prev: f32 = -1;
        while (x < @min(x0 + w, clip.x + clip.w)) : (x += 1) {
            const u = (x - x0) / w;
            const gn = fadeGain(c.fade_shape, if (sd.out) 1 - u else u);
            const y = body.y + (1 - gn) * body.h;
            e.rect(.{ .x = x, .y = body.y, .w = 1, .h = y - body.y }, shade, 0, clip);
            const py = if (prev < 0) y else prev;
            e.rect(.{ .x = x - 0.5, .y = @min(py, y) - 0.5, .w = 1.2, .h = @abs(py - y) + 1 }, tk.withAlpha(t.text_primary, 170), 0, clip);
            prev = y;
        }
    }
    const lc = r.intersect(L.lanes);
    for ([_]Rect{ H.in, H.out }, 0..) |h, k| {
        e.rect(h.inset(3), t.text_primary, 1, lc);
        v.node(if (k == 0) .{ .fade_in = c.id } else .{ .fade_out = c.id }, h, lc);
    }
}

// ------------------------------------------------------------------ input

fn nodeRect(v: *const View, target: vw.Target) ?Rect {
    const n = v.findNode(target) orelse return null;
    return n.rect;
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) void {
    switch (target) {
        .shape_select => |id| {
            v.sel_point = null;
            v.sel_shape = if (v.sel_shape != null and v.sel_shape.? == id) null else id;
        },
        .shape_toggle => |id| if (p.findLane(id) != null or p.findDevice(id) != null) {
            v.edit(.{ .set_lane_on = .{ .lane = id, .on = !moduleOn(p, id) } }, 0);
        },
        .shape_chip_target => |id| if (shapeOf(p, id)) |m| {
            var s = pendingShape(v, id, m);
            if (p.findModulator(id) != null) { // LFO / random: the target is unused, keep the 4 M2 kinds
                s.target = @enumFromInt((@as(u8, @intFromEnum(s.target)) + 1) % 4);
            } else cycleTarget(&s, mods.shift);
            setShape(v, id, s, 0);
        },
        // ---- Shaper modules (D62)
        .shaper_param => |sp| if (shapeOf(p, sp.target)) |m| {
            const s = pendingShape(v, sp.target, m);
            const ss = core.project.moduleSpecs(s.target);
            if (sp.param >= ss.len) return;
            const spec = ss[sp.param];
            if (clicks >= 2) return v.edit(.{ .set_shaper_param = .{ .target = sp.target, .param = sp.param, .value = spec.def } }, 0);
            switch (spec.scale) {
                .toggle => return v.edit(.{ .set_shaper_param = .{ .target = sp.target, .param = sp.param, .value = if (s.p[sp.param] >= 0.5) 0 else 1 } }, 0),
                .choice => {
                    const n: f32 = @floatFromInt(spec.choices.len);
                    return v.edit(.{ .set_shaper_param = .{ .target = sp.target, .param = sp.param, .value = @mod(s.p[sp.param] + 1, n) } }, 0);
                },
                else => {},
            }
            const r = nodeRect(v, target) orelse return;
            const u = std.math.clamp((x - r.x) / r.w, 0, 1); // click sets, drag adjusts
            const key = v.dragKey(13, sp.target ^ (@as(u64, sp.param) << 48));
            v.edit(.{ .set_shaper_param = .{ .target = sp.target, .param = sp.param, .value = core.fx.fromNorm(spec, u) } }, key);
            v.drag = .{ .shaper_param = .{ .target = sp.target, .param = sp.param, .x0 = x, .v0 = u, .w = r.w, .key = key } };
        },
        .shaper_add => |dev| v.shaper_menu = if (v.shaper_menu != null and v.shaper_menu.? == dev) null else dev,
        .shaper_add_kind => |a| {
            v.shaper_menu = null;
            v.edit(.{ .add_shaper_module = .{ .device = a.device, .target = a.kind } }, 0);
        },
        // ---- D63
        .shaper_preset_menu => |id| {
            v.shaper_menu = null;
            v.shaper_preset_for = if (v.shaper_preset_for != null and v.shaper_preset_for.? == id) null else id;
        },
        .shaper_preset_cat => {
            const n: u8 = @typeInfo(core.project.CurveCategory).@"enum".fields.len;
            v.shaper_preset_cat = if (mods.shift) (v.shaper_preset_cat + n - 1) % n else (v.shaper_preset_cat + 1) % n;
        },
        .shaper_preset => |sp| v.edit(.{ .set_shape_preset = .{ .target = sp.target, .preset = sp.preset } }, 0),
        .shaper_input => |id| if (shapeOf(p, id)) |m| {
            const cur = pendingShape(v, id, m).input;
            v.edit(.{ .set_shape_input = .{ .target = id, .input = nextInput(p, id, cur, mods.shift) } }, 0);
        },
        .shaper_module_remove => |id| {
            if (v.sel_shape != null and v.sel_shape.? == id) v.sel_shape = null;
            v.edit(.{ .remove_lane = .{ .lane = id } }, 0);
        },
        .shape_chip_rate => |id| if (shapeOf(p, id)) |m| {
            var s = pendingShape(v, id, m);
            const n: u8 = rate_label.len;
            const cur: u8 = @intFromEnum(s.rate);
            s.rate = @enumFromInt(if (mods.shift) (cur + n - 1) % n else (cur + 1) % n);
            setShape(v, id, s, 0);
        },
        .shape_depth, .shape_phase => |id| if (shapeOf(p, id)) |m| {
            const s = pendingShape(v, id, m);
            const r = nodeRect(v, target) orelse return;
            const phase = target == .shape_phase;
            v.drag = .{ .shape_param = .{ .target = id, .phase = phase, .x0 = x, .v0 = if (phase) s.phase else s.depth, .w = r.w, .shape0 = s } };
        },
        .shape_area => |id| if (shapeOf(p, id)) |m| {
            var s = pendingShape(v, id, m);
            v.sel_shape = id;
            const o = origin(v, L, p, id) orelse return;
            const cyc = cycleRect(v, L, p, o, &s, x);
            if (s.n >= core.project.max_shape_points) return;
            const u = std.math.clamp((x - cyc.x) / cyc.w, 0, 1);
            const val = std.math.clamp(1 - (y - cyc.y) / cyc.h, 0, 1);
            var at: usize = s.n;
            for (s.points[0..s.n], 0..) |pt, i| if (pt.x > u) {
                at = i;
                break;
            };
            if (at == 0) at = 1; // keep the first point first
            if (at >= s.n) at = s.n - 1; // and the last point last
            var i: usize = s.n;
            while (i > at) : (i -= 1) s.points[i] = s.points[i - 1];
            s.points[at] = .{ .x = std.math.clamp(u, s.points[at - 1].x, s.points[at + 1].x), .y = val, .bend = 0 };
            s.n += 1;
            v.sel_point = @intCast(at);
            setShape(v, id, s, v.dragKey(9, id));
            v.drag = .{ .shape_point = .{ .target = id, .idx = @intCast(at), .rect = cyc, .shape0 = s, .bend = false, .y0 = y } };
        },
        .shape_point => |pr| if (shapeOf(p, pr.target)) |m| {
            const s = pendingShape(v, pr.target, m);
            v.sel_shape = pr.target;
            if (pr.idx >= s.n) return;
            if (clicks >= 2) {
                v.sel_point = pr.idx;
                return deleteSelectedPoint(v, p);
            }
            v.sel_point = pr.idx;
            const o = origin(v, L, p, pr.target) orelse return;
            const cyc = cycleRect(v, L, p, o, &s, x); // the cycle under the pointer
            v.drag = .{ .shape_point = .{ .target = pr.target, .idx = pr.idx, .rect = cyc, .shape0 = s, .bend = mods.alt, .y0 = y } };
        },
        else => {},
    }
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .shape_point => |d| {
            var s = d.shape0;
            const i = d.idx;
            if (d.bend) {
                if (i == 0) return;
                s.points[i].bend = std.math.clamp(d.shape0.points[i].bend + (d.y0 - y) / 60, -1, 1);
            } else {
                const last = s.n - 1;
                if (i != 0 and i != last) {
                    const lo = s.points[i - 1].x;
                    const hi = s.points[i + 1].x;
                    s.points[i].x = std.math.clamp((x - d.rect.x) / d.rect.w, lo, hi);
                }
                const k: f32 = if (mods.shift) 0.1 else 1;
                const val = if (mods.shift) d.shape0.points[i].y + (d.y0 - y) / d.rect.h * k else 1 - (y - d.rect.y) / d.rect.h;
                s.points[i].y = std.math.clamp(val, 0, 1);
            }
            setShape(v, d.target, s, v.dragKey(9, d.target));
        },
        .shaper_param => |d| if (shapeOf(p, d.target)) |m| {
            const s = pendingShape(v, d.target, m);
            const ss = core.project.moduleSpecs(s.target);
            if (d.param >= ss.len) return;
            const k: f32 = if (mods.shift) 0.1 else 1;
            const u = std.math.clamp(d.v0 + (x - d.x0) / d.w * k, 0, 1);
            v.edit(.{ .set_shaper_param = .{ .target = d.target, .param = d.param, .value = core.fx.fromNorm(ss[d.param], u) } }, d.key);
        },
        .shape_param => |d| {
            var s = d.shape0;
            const k: f32 = if (mods.shift) 0.1 else 1;
            const val = d.v0 + (x - d.x0) / d.w * k;
            if (d.phase) s.phase = val - @floor(val) else s.depth = std.math.clamp(val, 0, 1);
            if (s.phase >= 1) s.phase = 0;
            setShape(v, d.target, s, v.dragKey(10, d.target));
        },
        else => {},
    }
}

pub fn deleteSelectedPoint(v: *View, p: *const core.Project) void {
    const id = v.sel_shape orelse return;
    const i = v.sel_point orelse return;
    const m = shapeOf(p, id) orelse return;
    var s = pendingShape(v, id, m);
    if (i == 0 or i + 1 >= s.n or s.n <= 2) return; // endpoints stay
    var k: usize = i;
    while (k + 1 < s.n) : (k += 1) s.points[k] = s.points[k + 1];
    s.n -= 1;
    v.sel_point = null;
    setShape(v, id, s, 0);
}

/// Cmd+Shift+L: a clip-pinned lane on the selected clip, else a track lane on the selected track.
pub fn addLaneForSelection(v: *View, p: *const core.Project) void {
    if (v.sel_clip) |cid| if (p.findClip(cid)) |loc| {
        vw.rows.openNew(v, p);
        v.edit(.{ .add_shaper_lane = .{ .track = p.tracks.items[loc.track].id, .clip = cid } }, 0);
        return;
    };
    if (v.sel_track) |tid| {
        vw.rows.openNew(v, p);
        v.edit(.{ .add_shaper_lane = .{ .track = tid } }, 0);
    }
}

// ------------------------------------------------------------------ tree

pub fn writeTrackTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project, tr: *const core.Track, ti: usize, tid: []const u8) !void {
    var idb: [160]u8 = undefined;
    var pidb: [160]u8 = undefined;
    var b1: [256]u8 = undefined;
    var b2: [1600]u8 = undefined;
    const F = std.fmt.bufPrint;
    for (tr.lanes.items) |*lane| {
        if (lane.host != core.project.none or core.blocks.hasAny(tr, lane.id)) continue; // D62: in the device panel's tree; D192
        const o = origin(v, L, p, lane.id) orelse continue;
        const lid = try F(&pidb, "{s}.lane.{d}", .{ tid, lane.id });
        const s = &lane.shape;
        var pw: std.Io.Writer = .fixed(&b2);
        try pw.print("{{\"target\":\"{s}\",\"rate\":\"{s}\",\"depth\":{d:.3},\"phase\":{d:.3},\"clip\":{d},\"cycle_ticks\":{d:.0},\"points\":[", .{ @tagName(s.target), @tagName(s.rate), s.depth, s.phase, lane.clip, cycleTicks(s, p) });
        for (s.points[0..s.n], 0..) |pt, i| try pw.print("{s}[{d:.3},{d:.3},{d:.2}]", .{ if (i == 0) "" else ",", pt.x, pt.y, pt.bend });
        try pw.writeAll("]}");
        const active = v.sel_shape != null and v.sel_shape.? == lane.id;
        try View.put(w, first, filter, .{ .id = lid, .parent = tid, .role = "lane", .name = "Shaper lane", .rect = o.area, .visible = View.vis(o.area, L.lanes), .extra = try F(&b1, ",\"checked\":{},\"selected\":{}", .{ lane.on, active }), .value = pw.buffered(), .actions = "[\"click\",\"drag\",\"double_click\"]" });
        const cyc = cycleRect(v, L, p, o, s, @max(o.area.x, L.lanes.x));
        for (s.points[0..s.n], 0..) |pt, i| {
            const hr = Rect{ .x = cyc.x + pt.x * cyc.w - 4, .y = cyc.y + (1 - pt.y) * cyc.h - 4, .w = 8, .h = 8 };
            try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.point.{d}", .{ lid, i }), .parent = lid, .role = "handle", .name = "Point", .rect = hr, .visible = active and View.vis(hr, L.lanes), .value = try F(&b1, "{{\"x\":{d:.3},\"y\":{d:.3},\"bend\":{d:.2}}}", .{ pt.x, pt.y, pt.bend }), .actions = "[\"drag\",\"double_click\"]" });
        }
    }
    _ = ti;
}

pub fn writeFadeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, c: *const core.Clip, r: Rect, cid: []const u8) !void {
    var idb: [160]u8 = undefined;
    var b1: [160]u8 = undefined;
    const body = Rect{ .x = r.x, .y = r.y + 14, .w = r.w, .h = r.h - 15 };
    const H = fadeHandles(v, c, r, body);
    const F = std.fmt.bufPrint;
    try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.fade_in", .{cid}), .parent = cid, .role = "handle", .name = "Fade in", .rect = H.in, .visible = View.vis(H.in, L.lanes) and r.w >= 24, .value = try F(&b1, "{{\"current\":{d},\"shape\":\"{s}\",\"unit\":\"tick\"}}", .{ c.fade_in, @tagName(c.fade_shape) }), .actions = "[\"drag\",\"double_click\"]" });
    try View.put(w, first, filter, .{ .id = try F(&idb, "{s}.fade_out", .{cid}), .parent = cid, .role = "handle", .name = "Fade out", .rect = H.out, .visible = View.vis(H.out, L.lanes) and r.w >= 24, .value = try F(&b1, "{{\"current\":{d},\"shape\":\"{s}\",\"unit\":\"tick\"}}", .{ c.fade_out, @tagName(c.fade_shape) }), .actions = "[\"drag\",\"double_click\"]" });
}
