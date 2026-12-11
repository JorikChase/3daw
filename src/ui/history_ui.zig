//! R27 H3 / D131: the History panel. A horizontal timeline of the project's history drawn as
//! splines: the main line, every branch (Save As, Save a Copy, forks) curving off it with its
//! name, unnamed side lines (steps undone and then edited past) thinner. Milestones (saves,
//! named versions, Save As / copy points, sessions, recoveries, forks, merges, the head) are
//! large markers; the individual actions between two milestones are small dots, folded into a
//! "+n" pill when they would sit closer than `dot_min` and unfolded by zooming in or clicking
//! the pill. The time axis is wall-clock time with long pauses shortened (core graph.zig).
//!
//! Click a step: the project jumps there (direct, no preview: provisional, see the H3 report;
//! ⌘Z right after it jumps back). Branch chips switch branches (double-click renames). Fork ⑂
//! starts a named branch at the selected step; Name ✎ names it as a version. ◀ ▶ = ⌥⌘Z / ⇧⌥⌘Z
//! (every state in time order, across branches). Wheel scrolls in time, ⌥/⌘-wheel zooms,
//! ⇧-wheel scrolls the lanes.
//!
//! A dockable area editor (`history`, D27); closed by default in every workspace (Live has no
//! history view, D117/D122); shown from the workspace menu, ⇧Space "History" and ⇧⌘H.
const std = @import("std");
const core = @import("core");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const T = @import("types.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const G = core.history.graph;
const Flag = G.Flag;
const View = vw.View;
const Rect = draw.Rect;
const nil: u32 = std.math.maxInt(u32);

pub const header_h: f32 = 26;
pub const chips_h: f32 = 24;
pub const edit_h: f32 = 26;
pub const axis_h: f32 = 18;
pub const row_h: f32 = 30;
pub const pad_l: f32 = 28;
pub const pad_r: f32 = 90;
/// Below this spacing (points) the actions of a segment fold into a "+n" pill.
pub const dot_min: f32 = 9;
/// Most step hit targets per frame (milestones first).
const max_hits = 700;

pub const Btn = enum(u8) { fit, zoom_in, zoom_out, back, fwd, fork, name, edit_ok, edit_cancel };
pub const Edit = enum(u8) { none, name, fork, rename_branch };

pub const State = struct {
    /// Set by the shell every frame (null: no history, e.g. a fresh project before its first step).
    graph: ?*const G.Graph = null,
    /// Points per second of display time; 0 = fit at the next draw.
    px_per_s: f32 = 0,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    /// The graph generation last drawn (a new step scrolls the head into view).
    seen_gen: u64 = std.math.maxInt(u64),
    seen_head: u32 = nil,
    /// Selected step (Fork / Name act on it; else on the head).
    sel: u32 = nil,
    edit: Edit = .none,
    edit_node: u32 = nil,
    edit_branch: u32 = nil,
    buf: [48]u8 = undefined,
    len: u8 = 0,
    /// Local time offset for the axis and tooltips (the shell sets it).
    tz_offset_ms: i64 = 0,
    /// The canvas as last laid out (wheel zoom anchor, tests).
    canvas: Rect = .{},
    canvas_w: f32 = 0,
    /// Lane spacing: `row_h`, closer when many lanes would not fit the canvas.
    row: f32 = row_h,
    /// D132: bit i = link i's project is where the link says (the shell sets it every frame).
    link_ok: u64 = std.math.maxInt(u64),

    pub fn text(s: *const State) []const u8 {
        return s.buf[0..s.len];
    }
    fn setText(s: *State, t: []const u8) void {
        const l = @min(t.len, s.buf.len);
        @memcpy(s.buf[0..l], t[0..l]);
        s.len = @intCast(l);
    }
};

fn st(v: *View) *State {
    return &v.hist;
}

// ------------------------------------------------------------------ geometry

/// x (points, canvas-local) of display time `x_ms`.
pub fn xOf(s: *const State, x_ms: i64) f32 {
    return pad_l + @as(f32, @floatFromInt(x_ms)) / 1000 * s.px_per_s - s.scroll_x;
}

/// y (points, canvas-local) of a lane row.
pub fn yOf(s: *const State, row: u16) f32 {
    return axis_h + 32 + @as(f32, @floatFromInt(row)) * s.row - s.scroll_y;
}

fn fitScale(g: *const G.Graph, w: f32) f32 {
    const span_s = @max(1, @as(f32, @floatFromInt(g.x_max_ms)) / 1000);
    return std.math.clamp((w - pad_l - pad_r) / span_s, 0.0005, 400);
}

pub fn fit(s: *State) void {
    const g = s.graph orelse return;
    s.px_per_s = fitScale(g, @max(120, s.canvas_w));
    s.scroll_x = 0;
}

/// Zoom by `f` keeping canvas-local x `ax` fixed.
pub fn zoomAt(s: *State, ax: f32, f: f32) void {
    const old = s.px_per_s;
    const nw = std.math.clamp(old * f, 0.0005, 400);
    // time under the anchor stays under it
    const t = (ax - pad_l + s.scroll_x) / old;
    s.px_per_s = nw;
    s.scroll_x = t * nw - (ax - pad_l);
    clampScroll(s);
}

fn clampScroll(s: *State) void {
    const g = s.graph orelse return;
    const span_pt = @as(f32, @floatFromInt(g.x_max_ms)) / 1000 * s.px_per_s;
    s.scroll_x = std.math.clamp(s.scroll_x, -s.canvas_w * 0.5, @max(0, span_pt - s.canvas_w * 0.5 + pad_r));
    const rows_h = @as(f32, @floatFromInt(g.rows)) * s.row;
    s.scroll_y = std.math.clamp(s.scroll_y, 0, @max(0, rows_h - 3 * s.row));
}

/// Scroll so display time `x_ms` is visible (with a margin).
fn reveal(s: *State, x_ms: i64) void {
    const x = xOf(s, x_ms);
    if (x < pad_l) s.scroll_x -= pad_l - x + 20;
    if (x > s.canvas_w - pad_r) s.scroll_x += x - (s.canvas_w - pad_r) + 20;
}

// ------------------------------------------------------------------ labels

/// "set_track_gain" → "Set track gain".
pub fn prettyLabel(raw: []const u8, buf: []u8) []const u8 {
    const n = @min(raw.len, buf.len);
    for (raw[0..n], 0..) |c, i| buf[i] = if (c == '_') ' ' else c;
    if (n > 0) buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..n];
}

fn clock(ms: i64, tz: i64, secs: bool, buf: []u8) []const u8 {
    const t = @mod(@divFloor(ms + tz, 1000), 86400);
    const hh: u32 = @intCast(@divFloor(t, 3600));
    const mm: u32 = @intCast(@mod(@divFloor(t, 60), 60));
    const ss: u32 = @intCast(@mod(t, 60));
    return if (secs) std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ hh, mm, ss }) catch "" else std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ hh, mm }) catch "";
}

fn span(ms: i64, buf: []u8) []const u8 {
    const s = @divFloor(ms, 1000);
    if (s < 3600) return std.fmt.bufPrint(buf, "{d} min", .{@divFloor(s, 60)}) catch "";
    if (s < 86400 * 2) return std.fmt.bufPrint(buf, "{d} h", .{@divFloor(s, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "{d} days", .{@divFloor(s, 86400)}) catch "";
}

/// Branch colours: the main line in the accent, the others from a fixed ring.
pub fn branchColor(t: *const tk.Tokens, b: u32) tk.Rgba {
    if (b == nil) return t.text_dim;
    if (b == 0) return t.accent;
    const palette = [_]tk.Rgba{ tk.rgba(76, 194, 214, 255), tk.rgba(170, 120, 255, 255), tk.rgba(98, 210, 111, 255), tk.rgba(240, 110, 170, 255), tk.rgba(245, 197, 66, 255), tk.rgba(120, 160, 255, 255) };
    return palette[(b - 1) % palette.len];
}

/// The name a node shows (a named version, else its mark's name), or "".
fn nodeName(g: *const G.Graph, id: u32) []const u8 {
    const n = g.nodes[id];
    if (n.mark != nil and n.mark < g.marks.len) return g.marks[n.mark].name.slice();
    return "";
}

/// The node's version name (a named mark), or "" (the Name field starts from it).
fn versionName(g: *const G.Graph, id: u32) []const u8 {
    const n = g.nodes[id];
    if (n.mark != nil and n.mark < g.marks.len and g.marks[n.mark].kind == .named) return g.marks[n.mark].name.slice();
    return "";
}

// ------------------------------------------------------------------ drawing

const Ctx = struct {
    g: *const G.Graph,
    t: *const tk.Tokens,
    s: State,
    hover: u32,
};

fn laneColor(c: *const Ctx, l: G.Lane) tk.Rgba {
    return branchColor(c.t, l.branch);
}

/// A smooth S from (x0,y0) to (x1,y1) with horizontal tangents (a cubic Bézier in segments).
fn spline(e: *draw.Emitter, x0: f32, y0: f32, x1: f32, y1: f32, w: f32, col: tk.Rgba, clip: Rect) void {
    if (@abs(y1 - y0) < 0.5) return e.segment(x0, y0, x1, y1, w, col, clip);
    const dx = @max(14, (x1 - x0) * 0.5);
    const c1x = x0 + dx;
    const c2x = x1 - dx;
    const n: usize = 14;
    var px = x0;
    var py = y0;
    for (1..n + 1) |k| {
        const u: f32 = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
        const a = (1 - u) * (1 - u) * (1 - u);
        const b = 3 * (1 - u) * (1 - u) * u;
        const cc = 3 * (1 - u) * u * u;
        const d = u * u * u;
        const x = a * x0 + b * c1x + cc * c2x + d * x1;
        const y = a * y0 + b * y0 + cc * y1 + d * y1;
        e.segment(px, py, x, y, w, col, clip);
        px = x;
        py = y;
    }
}

fn dot(e: *draw.Emitter, x: f32, y: f32, d: f32, col: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = x - d / 2, .y = y - d / 2, .w = d, .h = d }, col, d / 2, clip);
}

fn ring(e: *draw.Emitter, x: f32, y: f32, d: f32, w: f32, col: tk.Rgba, fill: tk.Rgba, clip: Rect) void {
    dot(e, x, y, d, col, clip);
    dot(e, x, y, d - 2 * w, fill, clip);
}

fn drawGraph(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip_in: Rect) void {
    const c: *const Ctx = @ptrCast(@alignCast(ctx));
    const g = c.g;
    const t = c.t;
    const s = &c.s;
    const clip = r.intersect(clip_in);
    e.rect(r, t.surface_inset, 0, clip);
    // ---- time axis
    const ax = Rect{ .x = r.x, .y = r.y, .w = r.w, .h = axis_h };
    e.rect(ax, t.surface_panel, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + axis_h - 1, .w = r.w, .h = 1 }, t.line_divider, 0, clip);
    const steps_s = [_]f32{ 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 21600, 43200, 86400 };
    var every: f32 = steps_s[steps_s.len - 1];
    for (steps_s) |x| if (x * s.px_per_s >= 76) {
        every = x;
        break;
    };
    const t0 = (s.scroll_x - pad_l) / s.px_per_s;
    var k: f32 = @floor(t0 / every);
    var guard: usize = 0;
    var last_lbl: [16]u8 = undefined;
    var last_len: usize = 0;
    while (guard < 200) : ({
        k += 1;
        guard += 1;
    }) {
        const x_ms: i64 = @intFromFloat(k * every * 1000);
        const x = r.x + xOf(s, x_ms);
        if (x > r.x + r.w) break;
        if (x < r.x - 80) continue;
        e.rect(.{ .x = x, .y = r.y + axis_h - 5, .w = 1, .h = 5 }, t.text_dim, 0, clip);
        e.rect(.{ .x = x, .y = r.y + axis_h, .w = 1, .h = r.h - axis_h }, tk.withAlpha(t.line_grid, 120), 0, clip);
        var b: [16]u8 = undefined;
        const lbl = clock(g.realAt(x_ms), s.tz_offset_ms, every < 60, &b);
        // steps faster than the minimum spacing share a clock second: label it once
        if (!std.mem.eql(u8, lbl, last_lbl[0..last_len])) e.text(.micro, lbl, x + 3, r.y + 12, t.text_secondary, clip);
        @memcpy(last_lbl[0..lbl.len], lbl);
        last_len = lbl.len;
    }
    // shortened pauses: a break mark on every lane height
    for (g.breaks) |bk| {
        const x = r.x + xOf(s, bk.x_ms);
        if (x < r.x - 40 or x > r.x + r.w + 40) continue;
        e.rect(.{ .x = x - 3, .y = r.y + axis_h, .w = 6, .h = r.h - axis_h }, tk.withAlpha(t.bg_app, 200), 0, clip);
        e.segment(x - 4, r.y + axis_h + 2, x, r.y + axis_h + 10, 1, t.text_dim, clip);
        e.segment(x, r.y + axis_h + 2, x + 4, r.y + axis_h + 10, 1, t.text_dim, clip);
        var b: [24]u8 = undefined;
        const lbl = span(bk.real_ms, &b);
        e.text(.micro, lbl, x - e.measure(.micro, lbl) / 2, r.y + axis_h + 20, t.text_dim, clip);
    }
    const body = Rect{ .x = r.x, .y = r.y + axis_h, .w = r.w, .h = r.h - axis_h };
    const bclip = body.intersect(clip);
    const P = struct {
        fn x(cc: *const Ctx, rr: Rect, id: u32) f32 {
            return rr.x + xOf(&cc.s, cc.g.nodes[id].x_ms);
        }
        fn y(cc: *const Ctx, rr: Rect, id: u32) f32 {
            return rr.y + yOf(&cc.s, cc.g.lanes[cc.g.nodes[id].lane].row);
        }
    };
    // ---- lines (side lines first, the current branch last = on top)
    var order: [256]u16 = undefined;
    var no: usize = 0;
    for (g.lanes, 0..) |l, li| if (no < order.len and l.branch != g.cur) {
        order[no] = @intCast(li);
        no += 1;
    };
    for (g.lanes, 0..) |l, li| if (no < order.len and l.branch == g.cur) {
        order[no] = @intCast(li);
        no += 1;
    };
    for (order[0..no]) |li| {
        const l = g.lanes[li];
        const col = laneColor(c, l);
        const cur = l.branch == g.cur and l.branch != nil;
        const w: f32 = if (cur) 3 else if (l.branch == nil) 1.25 else 2;
        const ly = r.y + yOf(s, l.row);
        if (l.nodes.len == 0) {
            // a stub (Save a Copy, a Save As before its first edit): a short curve and its flag
            if (l.from == nil or l.from >= g.nodes.len) continue;
            const fx = P.x(c, r, l.from);
            const fy = P.y(c, r, l.from);
            spline(e, fx, fy, fx + 46, ly, w, col, bclip);
            ring(e, fx + 46, ly, 9, 2, col, t.surface_inset, bclip);
            continue;
        }
        var px: f32 = undefined;
        var py: f32 = undefined;
        if (l.from != nil and l.from < g.nodes.len) {
            px = P.x(c, r, l.from);
            py = P.y(c, r, l.from);
        } else {
            px = P.x(c, r, l.nodes[0]);
            py = ly;
        }
        // nodes in a lane are on one row: straight from the first, a spline from the fork point
        const x1 = P.x(c, r, l.nodes[0]);
        if (x1 - px > 64) {
            spline(e, px, py, px + 48, ly, w, col, bclip);
            e.segment(px + 48, ly, x1, ly, w, col, bclip);
        } else spline(e, px, py, x1, ly, w, col, bclip);
        const xl = P.x(c, r, l.nodes[l.nodes.len - 1]);
        if (xl > x1) e.segment(x1, ly, xl, ly, w, col, bclip);
        // merges: a spline from the second parent
        for (l.nodes) |id| {
            const n = g.nodes[id];
            if (n.merge != nil and n.merge < g.nodes.len) spline(e, P.x(c, r, n.merge), P.y(c, r, n.merge), P.x(c, r, id), ly, 1.5, col, bclip);
        }
    }
    // ---- actions: dots, or a "+n" pill when they would crowd
    for (g.segments) |sg| {
        const l = g.lanes[sg.lane];
        const col = laneColor(c, l);
        const ly = r.y + yOf(s, l.row);
        const xa = if (sg.a != nil and sg.a < g.nodes.len) P.x(c, r, sg.a) else P.x(c, r, sg.first);
        const xb = if (sg.b != nil and sg.b < g.nodes.len) P.x(c, r, sg.b) else P.x(c, r, sg.last);
        if (xb < r.x - 20 or xa > r.x + r.w + 20) continue;
        if (folded(s, g, sg)) {
            var b: [16]u8 = undefined;
            const lbl = std.fmt.bufPrint(&b, "+{d}", .{sg.actions}) catch "";
            const pw = e.measure(.micro, lbl) + 10;
            const mx = (P.x(c, r, sg.first) + P.x(c, r, sg.last)) / 2;
            const pr = Rect{ .x = mx - pw / 2, .y = ly - 7, .w = pw, .h = 14 };
            e.rect(pr, t.surface_raised, 7, bclip);
            e.rect(.{ .x = pr.x, .y = pr.y, .w = pr.w, .h = 1 }, tk.withAlpha(col, 160), 0, bclip);
            e.text(.micro, lbl, pr.x + 5, pr.y + 10.5, t.text_secondary, bclip);
            continue;
        }
        const j0 = indexIn(l.nodes, sg.first) orelse continue;
        const j1 = indexIn(l.nodes, sg.last) orelse continue;
        for (l.nodes[j0 .. j1 + 1]) |id| {
            const n = g.nodes[id];
            if (n.silent or n.milestone()) continue;
            const x = P.x(c, r, id);
            if (x < r.x - 4 or x > r.x + r.w + 4) continue;
            const hot = id == c.hover or id == s.sel;
            dot(e, x, ly, if (hot) 7 else 5, if (hot) t.text_primary else col, bclip);
        }
    }
    // ---- milestones
    for (g.lanes) |l| for (l.nodes) |id| {
        const n = g.nodes[id];
        if (!n.milestone()) continue;
        const x = P.x(c, r, id);
        if (x < r.x - 60 or x > r.x + r.w + 60) continue;
        const y = r.y + yOf(s, l.row);
        const col = laneColor(c, l);
        const f = n.flags;
        const hot = id == c.hover or id == s.sel;
        if (f & Flag.head != 0) dot(e, x, y, 20, tk.withAlpha(t.text_primary, 60), bclip);
        if (f & Flag.named != 0) {
            // a version: a diamond-ish tag (two triangles) in the warn colour
            dot(e, x, y, 14, t.state_warn, bclip);
            dot(e, x, y, 6, t.surface_inset, bclip);
        } else if (f & (Flag.save_as | Flag.copy) != 0) {
            ring(e, x, y, 14, 3, col, t.text_primary, bclip);
        } else if (f & Flag.save != 0) {
            e.rect(.{ .x = x - 6, .y = y - 6, .w = 12, .h = 12 }, col, 2, bclip);
            e.rect(.{ .x = x - 3, .y = y - 6, .w = 6, .h = 4 }, t.surface_inset, 1, bclip);
        } else if (f & (Flag.session | Flag.recovered) != 0) {
            ring(e, x, y, 13, 2, if (f & Flag.recovered != 0) t.state_record else t.modulation, t.surface_inset, bclip);
        } else if (f & Flag.root != 0) {
            e.rect(.{ .x = x - 5, .y = y - 5, .w = 10, .h = 10 }, col, 1, bclip);
        } else if (f & (Flag.fork | Flag.merge | Flag.base) != 0) {
            ring(e, x, y, 10, 2.5, col, t.surface_inset, bclip);
        } else {
            dot(e, x, y, 9, col, bclip);
        }
        if (f & Flag.head != 0) ring(e, x, y, 18, 2, t.text_primary, tk.withAlpha(t.text_primary, 0), bclip);
        if (hot) ring(e, x, y, 22, 1.5, t.focus_ring, 0, bclip);
        // names: versions above, sessions/recoveries below (time)
        const nm = nodeName(g, id);
        if (nm.len > 0 and f & Flag.named != 0) e.text(.micro, nm, x - e.measure(.micro, nm) / 2, y - 11, t.state_warn, bclip);
        if (f & (Flag.session | Flag.recovered) != 0) {
            var b: [24]u8 = undefined;
            var cb: [12]u8 = undefined;
            const lbl = std.fmt.bufPrint(&b, "{s} {s}", .{ if (f & Flag.recovered != 0) "Recovered" else "Session", clock(n.time_ms, s.tz_offset_ms, false, &cb) }) catch "";
            e.text(.micro, lbl, x - e.measure(.micro, lbl) / 2, y + 17, t.text_dim, bclip);
        }
    };
    // ---- branch names: at the start of each named lane (stubs: after the flag)
    for (g.lanes) |l| {
        if (l.branch == nil or l.branch >= g.branches.len) continue;
        const nm = g.branches[l.branch].name.slice();
        const col = laneColor(c, l);
        const ly = r.y + yOf(s, l.row);
        var x: f32 = undefined;
        if (l.nodes.len == 0) {
            if (l.from == nil or l.from >= g.nodes.len) continue;
            x = P.x(c, r, l.from) + 54;
        } else if (l.from == nil) {
            x = P.x(c, r, l.nodes[0]) + 10;
        } else {
            x = P.x(c, r, l.nodes[0]) + 8;
        }
        var b: [64]u8 = undefined;
        const kind = g.branches[l.branch].kind;
        const lbl = if (kind == .copy and std.ascii.indexOfIgnoreCase(nm, "copy") == null) std.fmt.bufPrint(&b, "{s} (copy)", .{nm}) catch nm else nm;
        const lw = e.measure(.micro, lbl) + 8;
        // a stub's flag sits beside its ring; a lane's above where it starts
        const lr = if (l.nodes.len == 0) Rect{ .x = x, .y = ly - 6.5, .w = lw, .h = 13 } else Rect{ .x = x, .y = ly - 22, .w = lw, .h = 13 };
        e.rect(lr, tk.withAlpha(col, if (l.branch == g.cur) 255 else 70), 3, bclip);
        e.text(.micro, lbl, lr.x + 4, lr.y + 9.5, if (l.branch == g.cur) tk.rgba(0, 0, 0, 255) else t.text_primary, bclip);
    }
    // ---- D132 links to other projects: a dashed curve from the step to a tag with the name
    for (g.links, 0..) |l, li| {
        const ok = linkOk(s, li);
        var b: [96]u8 = undefined;
        const lbl = linkLabel(&l, ok, &b);
        const tr = linkTag(s, g, li, e.measure(.micro, lbl) + 12) orelse continue;
        const rr = Rect{ .x = r.x + tr.x, .y = r.y + tr.y, .w = tr.w, .h = tr.h };
        if (rr.x > r.x + r.w + 40 or rr.x + rr.w < r.x - 60) continue;
        const nx = rr.x - 10;
        const ny = r.y + yOf(s, g.lanes[g.nodes[l.node].lane].row);
        const col = if (ok) t.accent else t.text_dim;
        // dashes along the curve: the other project is not part of this one
        var dk: usize = 0;
        while (dk < 6) : (dk += 2) {
            const f0: f32 = @as(f32, @floatFromInt(dk)) / 6;
            const f1: f32 = @as(f32, @floatFromInt(dk + 1)) / 6;
            const ty = rr.y + rr.h / 2;
            e.segment(nx + (rr.x - nx) * f0, ny + (ty - ny) * f0, nx + (rr.x - nx) * f1, ny + (ty - ny) * f1, 1.5, col, bclip);
        }
        e.rect(rr, tk.withAlpha(if (ok) t.surface_raised else t.surface_panel, 235), 7, bclip);
        e.rect(.{ .x = rr.x, .y = rr.y, .w = 3, .h = rr.h }, col, 1.5, bclip);
        e.text(.micro, lbl, rr.x + 7, rr.y + 10.5, if (ok) t.text_primary else t.text_dim, bclip);
        if (l.node < g.nodes.len) ring(e, nx, ny, 12, 1.5, col, tk.withAlpha(col, 0), bclip);
    }
}

/// D132: link `i` points at a project that is there.
pub fn linkOk(s: *const State, i: usize) bool {
    return i >= 64 or (s.link_ok >> @intCast(i)) & 1 != 0;
}

/// A link marker's label: "↗ Song copy" (a copy made here), "↙ from Song" (where this came
/// from); a missing project says so.
pub fn linkLabel(l: *const core.history.meta.Link, ok: bool, buf: []u8) []const u8 {
    const nm = l.name.slice();
    return switch (l.kind) {
        .copy => std.fmt.bufPrint(buf, "Copy: {s}{s}", .{ nm, if (ok) "" else " (missing: Locate…)" }) catch nm,
        .origin => std.fmt.bufPrint(buf, "From: {s}{s}", .{ nm, if (ok) "" else " (missing: Locate…)" }) catch nm,
    };
}

/// Where link `i`'s tag sits (canvas-local): above the node for copies, below for the origin.
pub fn linkTag(s: *const State, g: *const G.Graph, i: usize, w: f32) ?Rect {
    const l = g.links[i];
    if (l.node >= g.nodes.len) return null;
    const n = g.nodes[l.node];
    const x = xOf(s, n.x_ms);
    const y = yOf(s, g.lanes[n.lane].row);
    // several links on one step stack up
    var k: f32 = 0;
    for (g.links[0..i]) |o| k += @floatFromInt(@intFromBool(o.node == l.node and o.kind == l.kind));
    const dy: f32 = if (l.kind == .copy) -30 - k * 16 else 16 + k * 16;
    return .{ .x = x + 10, .y = y + dy, .w = w, .h = 14 };
}

fn indexIn(ids: []const u32, id: u32) ?usize {
    // a lane's ids ascend (a child is recorded after its parent)
    var lo: usize = 0;
    var hi: usize = ids.len;
    while (lo < hi) {
        const m = (lo + hi) / 2;
        if (ids[m] < id) lo = m + 1 else hi = m;
    }
    return if (lo < ids.len and ids[lo] == id) lo else null;
}

/// Does this segment fold into a pill at the current zoom?
pub fn folded(s: *const State, g: *const G.Graph, sg: G.Segment) bool {
    const xa = if (sg.a != nil and sg.a < g.nodes.len) g.nodes[sg.a].x_ms else g.nodes[sg.first].x_ms;
    const xb = if (sg.b != nil and sg.b < g.nodes.len) g.nodes[sg.b].x_ms else g.nodes[sg.last].x_ms + G.min_step_ms;
    const w = @as(f32, @floatFromInt(xb - xa)) / 1000 * s.px_per_s;
    return w / @as(f32, @floatFromInt(sg.actions + 1)) < dot_min;
}

// ------------------------------------------------------------------ the panel

pub fn draw_(v: *View, e: *draw.Emitter, b: Rect) void {
    const s = st(v);
    const t = &v.tok;
    const k = &v.lk;
    const editing = s.edit != .none;
    s.canvas_w = b.w;
    const canvas_h = @max(0, b.h - header_h - chips_h - (if (editing) edit_h else 0));
    if (s.graph) |g| if (g.nodes.len == 0) {
        s.graph = null;
    };
    if (s.graph) |g| {
        if (s.px_per_s <= 0) fit(s);
        s.row = std.math.clamp((canvas_h - axis_h - 40) / @as(f32, @floatFromInt(@max(1, g.rows))), 20, row_h);
        // a new step (or a jump): keep the head in view
        if (g.gen != s.seen_gen or g.head != s.seen_head) {
            if (g.head < g.nodes.len) reveal(s, g.nodes[g.head].x_ms);
            // the selection follows a jump to it; an edit elsewhere clears it
            if (s.sel != g.head) s.sel = nil;
            s.seen_gen = g.gen;
            s.seen_head = g.head;
        }
        clampScroll(s);
        if (s.sel != nil and s.sel >= g.nodes.len) s.sel = nil;
    }
    _ = k.begin(b, b);
    {
        const g_opt = s.graph;
        const n_steps: usize = if (g_opt) |g| g.stepCount() else 0;
        const n_br: usize = if (g_opt) |g| g.branches.len else 0;
        k.box(.{ .id = "history", .role = "group", .name = "History", .value = k.fmt("{{\"steps\":{d},\"branches\":{d},\"head\":{d},\"current\":{d}}}", .{ n_steps, n_br, if (g_opt) |g| g.head else 0, if (g_opt) |g| g.cur else 0 }), .dir = .column, .w = .grow, .h = .grow, .clip = true });
        defer k.end();
        // header: what it is, then the tools
        k.box(.{ .w = .grow, .h = .fixed, .hv = header_h, .gap = 4, .cross = .center, .pad = .{ .l = 8, .r = 6 } });
        k.box(.{ .w = .grow, .h = .fixed, .hv = header_h, .cross = .center });
        k.text(if (g_opt == null) "History: no steps yet" else k.fmt("{d} steps · {d} branch{s}", .{ n_steps, n_br, if (n_br == 1) "" else "es" }), .{ .face = .micro, .color = t.text_secondary });
        k.end();
        btn(k, t, "history.back", .back, "Back", false, 54, "Previous state in time (⌥⌘Z)");
        btn(k, t, "history.fwd", .fwd, "Fwd", false, 50, "Next state in time (⇧⌥⌘Z)");
        btn(k, t, "history.fork", .fork, "Fork", s.edit == .fork, 54, "Start a branch at the selected step");
        btn(k, t, "history.name", .name, "Name", s.edit == .name, 56, "Name the selected step as a version");
        btn(k, t, "history.zoom_out", .zoom_out, "−", false, 22, "Zoom out");
        btn(k, t, "history.zoom_in", .zoom_in, "+", false, 22, "Zoom in");
        btn(k, t, "history.fit", .fit, "Fit", false, 34, "Show the whole history");
        k.end();
        if (editing) editRow(v, k, t);
        // branch chips
        k.box(.{ .id = "history.branches", .role = "tablist", .name = "Branches", .w = .grow, .h = .fixed, .hv = chips_h, .gap = 4, .cross = .center, .pad = .{ .l = 8, .r = 6 }, .clip = true });
        if (g_opt) |g| for (g.branches, 0..) |br, bi| {
            const on = bi == g.cur;
            const lbl = k.fmt("{s}", .{br.name.slice()}); // the graph may be rebuilt before the tree is read
            const w = @max(40, measureMicro(v, lbl) + 16 + (if (br.kind == .copy and std.ascii.indexOfIgnoreCase(lbl, "copy") == null) @as(f32, 30) else 0));
            const kind_s = @tagName(br.kind);
            wg.button(k, t, vw.LK.Opts{ .id = "history.branch", .idx = @intCast(bi), .tag = .{ .hist_branch = @intCast(bi) }, .role = "tab", .name = lbl, .value = k.fmt("{{\"kind\":\"{s}\",\"tip\":{d},\"base\":{d}}}", .{ kind_s, br.tip, br.base }), .states = k.fmt(",\"selected\":{}", .{on}), .actions = "[\"click\",\"double_click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 18 }, if (br.kind == .copy and std.ascii.indexOfIgnoreCase(lbl, "copy") == null) k.fmt("{s} (copy)", .{lbl}) else lbl, on, branchColor(t, @intCast(bi)));
        };
        k.end();
        // the graph
        k.box(.{ .id = "history.graph", .tag = .hist_canvas, .role = "graph", .name = "Timeline", .w = .grow, .h = .fixed, .hv = canvas_h, .clip = true, .custom = if (g_opt != null) drawGraph else null, .custom_ctx = if (g_opt) |g| k.keep(Ctx, .{ .g = g, .t = t, .s = s.*, .hover = hoverNode(v) }) else null, .actions = "[\"scroll\"]" });
        if (g_opt) |g| hits(v, k, g, b.w, canvas_h) else {
            k.box(.{ .w = .grow, .h = .grow, .main = .center, .cross = .center });
            k.text("Edit the project: every step shows here, with its branches.", .{ .face = .micro, .color = t.text_dim });
            k.end();
        }
        k.end();
    }
    k.finish();
    if (k.byId("history.graph", null)) |el| s.canvas = vw.LK.rectOf(el);
    k.emit(e, v.kitSink());
}

fn btn(k: *vw.LK, t: *const tk.Tokens, id: []const u8, b: Btn, label: []const u8, on: bool, w: f32, tip: []const u8) void {
    _ = tip;
    wg.button(k, t, vw.LK.Opts{ .id = id, .tag = .{ .hist_btn = @intFromEnum(b) }, .role = "button", .name = label, .states = k.fmt(",\"checked\":{}", .{on}), .actions = "[\"click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 18 }, label, on, t.accent);
}

fn editRow(v: *View, k: *vw.LK, t: *const tk.Tokens) void {
    const s = st(v);
    const what = switch (s.edit) {
        .name => "Version name:",
        .fork => "New branch:",
        .rename_branch => "Rename branch:",
        .none => "",
    };
    k.box(.{ .w = .grow, .h = .fixed, .hv = edit_h, .gap = 6, .cross = .center, .pad = .{ .l = 8, .r = 6 } });
    k.text(what, .{ .face = .micro, .color = t.text_secondary });
    k.box(.{ .id = "history.edit", .tag = .{ .hist_btn = @intFromEnum(Btn.edit_ok) }, .role = "textbox", .name = what, .value = k.fmt("\"{s}\"", .{jsonSafe(k, s.text())}), .states = ",\"focused\":true", .w = .fixed, .wv = 220, .h = .fixed, .hv = 18, .bg = t.surface_inset, .border = t.accent, .radius = t.radius_sm, .cross = .center, .pad = .{ .l = 5 } });
    k.text(k.fmt("{s}|", .{s.text()}), .{ .face = .micro, .color = t.text_primary });
    k.end();
    btn(k, t, "history.edit.ok", .edit_ok, "OK", true, 34, "");
    btn(k, t, "history.edit.cancel", .edit_cancel, "Cancel", false, 50, "");
    k.end();
}

fn jsonSafe(k: *vw.LK, s: []const u8) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(k.arena.allocator());
    std.json.Stringify.value(s, .{}, &aw.writer) catch return "";
    const w = aw.written();
    return if (w.len >= 2) w[1 .. w.len - 1] else "";
}

fn hoverNode(v: *const View) u32 {
    return switch (v.hover) {
        .hist_node => |id| id,
        else => nil,
    };
}

/// Hit targets (and MCP tree entries) for the steps in view: milestones always, actions where
/// they are unfolded, a pill per folded segment; then the hover tooltip.
fn hits(v: *View, k: *vw.LK, g: *const G.Graph, cw: f32, ch: f32) void {
    const s = st(v);
    var n: usize = 0;
    const inView = struct {
        fn f(x: f32, y: f32, w: f32, h: f32) bool {
            return x >= -6 and x <= w + 6 and y >= axis_h and y <= h - 4;
        }
    }.f;
    for (g.lanes) |l| for (l.nodes) |id| {
        if (n >= max_hits) break;
        const nd = g.nodes[id];
        if (!nd.milestone()) continue;
        const x = xOf(s, nd.x_ms);
        const y = yOf(s, l.row);
        if (!inView(x, y, cw, ch)) continue;
        nodeHit(k, g, id, x, y, 18);
        n += 1;
    };
    for (g.segments, 0..) |sg, si| {
        const l = g.lanes[sg.lane];
        const y = yOf(s, l.row);
        if (folded(s, g, sg)) {
            const mx = (xOf(s, g.nodes[sg.first].x_ms) + xOf(s, g.nodes[sg.last].x_ms)) / 2;
            if (!inView(mx, y, cw, ch) or n >= max_hits) continue;
            k.box(.{ .id = "history.seg", .idx = @intCast(si), .tag = .{ .hist_seg = @intCast(si) }, .role = "button", .name = k.fmt("{d} steps", .{sg.actions}), .value = k.fmt("{{\"from\":{d},\"to\":{d},\"lane\":{d}}}", .{ sg.first, sg.last, sg.lane }), .actions = "[\"click\"]", .w = .fixed, .wv = 30, .h = .fixed, .hv = 16, .floating = .{ .offset = .{ mx - 15, y - 8 }, .z = 5 } });
            k.end();
            n += 1;
            continue;
        }
        const j0 = indexIn(l.nodes, sg.first) orelse continue;
        const j1 = indexIn(l.nodes, sg.last) orelse continue;
        for (l.nodes[j0 .. j1 + 1]) |id| {
            const nd = g.nodes[id];
            if (nd.silent or nd.milestone() or n >= max_hits) continue;
            const x = xOf(s, nd.x_ms);
            if (!inView(x, y, cw, ch)) continue;
            nodeHit(k, g, id, x, y, 10);
            n += 1;
        }
    }
    // D132 link tags
    for (g.links, 0..) |l, li| {
        const ok = linkOk(s, li);
        var b: [96]u8 = undefined;
        const lbl = linkLabel(&l, ok, &b);
        const tr = linkTag(s, g, li, measureMicro(v, lbl) + 12) orelse continue;
        if (tr.x > cw + 20 or tr.x + tr.w < -20) continue;
        k.box(.{ .id = "history.link", .idx = @intCast(li), .tag = .{ .hist_link = @intCast(li) }, .role = "button", .name = k.fmt("{s}", .{lbl}), .value = k.fmt("{{\"kind\":\"{s}\",\"node\":{d},\"other_node\":{d},\"missing\":{},\"path\":\"{s}\"}}", .{ @tagName(l.kind), l.node, l.other_node, !ok, jsonSafe(k, l.path.slice()) }), .actions = "[\"click\"]", .w = .fixed, .wv = tr.w, .h = .fixed, .hv = tr.h, .floating = .{ .offset = .{ tr.x, tr.y }, .z = 6 } });
        k.end();
    }
    // tooltip
    const hv = hoverNode(v);
    if (hv != nil and hv < g.nodes.len) {
        const nd = g.nodes[hv];
        const x = xOf(s, nd.x_ms);
        const y = yOf(s, g.lanes[nd.lane].row);
        var lb: [32]u8 = undefined;
        var cb: [16]u8 = undefined;
        const nm = nodeName(g, hv);
        const what = if (hv == 0) "Start" else prettyLabel(nd.labelSlice(), &lb);
        const txt = if (nm.len > 0) k.fmt("{s} · {s} · {s}", .{ nm, what, clock(nd.time_ms, s.tz_offset_ms, true, &cb) }) else k.fmt("{s} · {s}", .{ what, clock(nd.time_ms, s.tz_offset_ms, true, &cb) });
        const tw = measureMicro(v, txt) + 14;
        const tx = std.math.clamp(x - tw / 2, 2, @max(2, cw - tw - 2));
        const ty = if (y - 34 > axis_h) y - 34 else y + 14;
        k.box(.{ .id = "history.tip", .role = "tooltip", .name = txt, .w = .fixed, .wv = tw, .h = .fixed, .hv = 18, .bg = v.tok.surface_raised, .border = v.tok.overlay_border, .radius = 4, .main = .center, .cross = .center, .floating = .{ .offset = .{ tx, ty }, .z = 9 } });
        k.text(txt, .{ .face = .micro, .color = v.tok.text_primary });
        k.end();
    }
}

fn nodeHit(k: *vw.LK, g: *const G.Graph, id: u32, x: f32, y: f32, d: f32) void {
    const nd = g.nodes[id];
    var lb: [32]u8 = undefined;
    const nm = nodeName(g, id);
    const name = if (nm.len > 0) nm else if (id == 0) "Start" else prettyLabel(nd.labelSlice(), &lb);
    k.box(.{ .id = "history.node", .idx = id, .tag = .{ .hist_node = id }, .role = "button", .name = k.fmt("{s}", .{name}), .value = k.fmt("{{\"lane\":{d},\"flags\":{d},\"milestone\":{},\"head\":{},\"time_ms\":{d}}}", .{ nd.lane, nd.flags, nd.milestone(), id == g.head, nd.time_ms }), .actions = "[\"click\",\"hover\"]", .w = .fixed, .wv = d, .h = .fixed, .hv = d, .floating = .{ .offset = .{ x - d / 2, y - d / 2 }, .z = if (nd.milestone()) 4 else 3 } });
    k.end();
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, target: vw.Target, x: f32, clicks: u8) void {
    const s = st(v);
    const g = s.graph orelse return;
    switch (target) {
        .hist_node => |id| {
            if (id >= g.nodes.len) return;
            s.sel = id;
            v.req(.{ .history = .{ .op = .jump, .node = id } });
        },
        .hist_seg => |si| {
            if (si >= g.segments.len) return;
            // unfold: zoom so its steps sit `dot_min * 2` apart, centred
            const sg = g.segments[si];
            const xa = g.nodes[sg.first].x_ms;
            const xb = g.nodes[sg.last].x_ms;
            const span_s = @max(0.05, @as(f32, @floatFromInt(xb - xa + G.min_step_ms)) / 1000);
            const want = dot_min * 2.2 * @as(f32, @floatFromInt(sg.actions + 1)) / span_s;
            s.px_per_s = std.math.clamp(@max(s.px_per_s, want), 0.0005, 400);
            const mid: f32 = @as(f32, @floatFromInt(xa + xb)) / 2000 * s.px_per_s;
            s.scroll_x = mid - (s.canvas_w - pad_l - pad_r) / 2;
            clampScroll(s);
        },
        .hist_branch => |bi| {
            if (bi >= g.branches.len) return;
            if (clicks >= 2) return startEdit(v, .rename_branch, nil, bi, g.branches[bi].name.slice());
            if (bi != g.cur) v.req(.{ .history = .{ .op = .switch_branch, .branch = bi } });
        },
        .hist_link => |li| {
            if (li >= g.links.len) return;
            v.req(.{ .history = .{ .op = if (linkOk(s, li)) .open_link else .locate_link, .branch = li } });
        },
        .hist_btn => |bb| switch (@as(Btn, @enumFromInt(bb))) {
            .fit => fit(s),
            .zoom_in => zoomAt(s, (s.canvas_w - pad_r) / 2, 1.6),
            .zoom_out => zoomAt(s, (s.canvas_w - pad_r) / 2, 1.0 / 1.6),
            .back => v.req(.{ .history = .{ .op = .chrono_back } }),
            .fwd => v.req(.{ .history = .{ .op = .chrono_fwd } }),
            .fork => if (s.edit == .fork) cancelEdit(s) else startEdit(v, .fork, target_node(s, g), nil, ""),
            .name => if (s.edit == .name) cancelEdit(s) else {
                const id = target_node(s, g);
                startEdit(v, .name, id, nil, versionName(g, id));
            },
            .edit_ok => commitEdit(v),
            .edit_cancel => cancelEdit(s),
        },
        .hist_canvas => s.sel = nil,
        else => {},
    }
    _ = x;
}

fn target_node(s: *const State, g: *const G.Graph) u32 {
    return if (s.sel != nil and s.sel < g.nodes.len) s.sel else g.head;
}

fn startEdit(v: *View, what: Edit, node: u32, branch: u32, init: []const u8) void {
    const s = st(v);
    s.edit = what;
    s.edit_node = node;
    s.edit_branch = branch;
    s.setText(init);
}

fn cancelEdit(s: *State) void {
    s.edit = .none;
    s.len = 0;
}

fn commitEdit(v: *View) void {
    const s = st(v);
    const name = v.arenas[v.arena_in].allocator().dupe(u8, s.text()) catch return;
    switch (s.edit) {
        .name => v.req(.{ .history = .{ .op = .name, .node = s.edit_node, .name = name } }),
        .fork => v.req(.{ .history = .{ .op = .fork, .node = s.edit_node, .name = name } }),
        .rename_branch => v.req(.{ .history = .{ .op = .rename_branch, .branch = s.edit_branch, .name = name } }),
        .none => {},
    }
    cancelEdit(s);
}

/// The name field has the keyboard while it is open.
pub fn hasFocus(v: *const View) bool {
    return v.hist.edit != .none;
}

pub fn text(v: *View, txt: []const u8) void {
    const s = st(v);
    for (txt) |c| {
        if (c < 0x20) continue;
        if (s.len < s.buf.len) {
            s.buf[s.len] = c;
            s.len += 1;
        }
    }
}

pub fn key(v: *View, kk: T.Key, mods: T.Mods) bool {
    const s = st(v);
    _ = mods;
    switch (kk) {
        .escape => cancelEdit(s),
        .enter => commitEdit(v),
        .backspace => {
            // drop one UTF-8 code point
            while (s.len > 0) {
                s.len -= 1;
                if ((s.buf[s.len] & 0xc0) != 0x80) break;
            }
        },
        else => return false,
    }
    return true;
}

/// Wheel over the panel: time scroll; ⌥/⌘ zoom at the pointer; ⇧ scrolls the lanes.
pub fn wheel(v: *View, x: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    const s = st(v);
    if (s.graph == null or s.px_per_s <= 0) return false;
    if (mods.alt or mods.cmd) {
        zoomAt(s, x - s.canvas.x, @exp(-dy * 0.01));
        return true;
    }
    if (mods.shift) s.scroll_y += dy else {
        s.scroll_x += dx + dy;
    }
    clampScroll(s);
    return true;
}

// ------------------------------------------------------------------ golden text

/// A text picture of what the panel shows (headless goldens): lanes, milestones, folded
/// segments, in display order. Positions are rounded to whole points.
pub fn goldenText(v: *const View, w: *std.Io.Writer) !void {
    const s = &v.hist;
    const g = s.graph orelse return w.writeAll("(no history)\n");
    try w.print("history: {d} steps, {d} branches, head {d}, current {s}\n", .{ g.stepCount(), g.branches.len, g.head, if (g.cur < g.branches.len) g.branches[g.cur].name.slice() else "-" });
    for (g.branches, 0..) |br, bi| try w.print("branch {d} {s} \"{s}\" base {d} tip {d}{s}\n", .{ bi, @tagName(br.kind), br.name.slice(), br.base, br.tip, if (bi == g.cur) " (current)" else "" });
    for (g.lanes, 0..) |l, li| {
        try w.print("lane {d} row {d} \"{s}\" from ", .{ li, l.row, if (l.branch != std.math.maxInt(u32)) g.branches[l.branch].name.slice() else "(side line)" });
        if (l.from != std.math.maxInt(u32)) try w.print("{d}:", .{l.from}) else try w.writeAll("-:");
        if (l.nodes.len == 0) try w.writeAll(" (stub)");
        try w.writeAll(" ");
        for (l.nodes) |id| {
            const n = g.nodes[id];
            if (n.silent) continue;
            if (n.milestone()) {
                try w.print("[{d}", .{id});
                inline for (.{ .{ Flag.root, "root" }, .{ Flag.head, "head" }, .{ Flag.save, "save" }, .{ Flag.named, "named" }, .{ Flag.session, "session" }, .{ Flag.save_as, "save_as" }, .{ Flag.copy, "copy" }, .{ Flag.recovered, "recovered" }, .{ Flag.fork, "fork" }, .{ Flag.merge, "merge" }, .{ Flag.tip, "tip" }, .{ Flag.base, "base" }, .{ Flag.link, "link" } }) |fl| {
                    if (n.flags & fl[0] != 0) try w.print(" {s}", .{fl[1]});
                }
                const nm = nodeName(g, id);
                if (nm.len > 0) try w.print(" \"{s}\"", .{nm});
                try w.print(" @{d}] ", .{@as(i32, @intFromFloat(@round(xOf(s, n.x_ms))))});
            }
        }
        try w.writeAll("\n");
    }
    for (g.segments) |sg| try w.print("segment lane {d}: {d} actions {d}..{d} {s}\n", .{ sg.lane, sg.actions, sg.first, sg.last, if (folded(s, g, sg)) "folded" else "dots" });
    for (g.links, 0..) |l, li| try w.print("link {d} {s} \"{s}\" at {d} (theirs {d}){s}\n", .{ li, @tagName(l.kind), l.name.slice(), l.node, l.other_node, if (linkOk(s, li)) "" else " missing" });
}

fn measureMicro(v: *const View, s: []const u8) f32 {
    return v.emitter(&.{}).measure(.micro, s);
}

/// ⇧Space "History", the workspace menu: show (focus) the panel.
pub fn showPanel(v: *View) void {
    @import("settings_menu.zig").showHistory(v);
}

pub fn panelShown(v: *const View) bool {
    return @import("settings_menu.zig").historyShown(v);
}

pub fn togglePanel(v: *View) void {
    @import("settings_menu.zig").toggleHistory(v);
}
