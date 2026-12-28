//! D192: tools as rows of blocks under each track (docs/timeline-tools.md).
//!
//! - Every tool of a track has a slim **ribbon** in its module colour under the track: clip tools
//!   (one ribbon per kind, drawn inside their clips), track lanes, then the shaper devices with
//!   their hosted modules, in the order the sound passes through them.
//! - One row is **open** at a time and tall: a title strip per block (drag = move, ⌥ = copy, its
//!   edges = stretch) over the curve (click adds a point, drag moves, ⌥ bends, double-click
//!   deletes; the block's edges there make it longer or shorter, the curve repeats).
//! - The curve can also be shown and edited **over the audio** (key O or the row's button).
//! - Block moves are previewed and written once on release: what they pass over is not cut.
//! - Values read in real units (rows_units.zig) and can be typed.
//! Everything edits through core.Commands; D36: every state shows at once.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const shaper = @import("shaper_ui.zig");
const units = @import("rows_units.zig");
const live = @import("live_hdr_ui.zig");
/// D198: the curve bar of the open row.
pub const cbar = @import("rows_curve.zig");
const curves = P.curves;
/// Step 4: rows of any other parameter.
pub const autos = @import("rows_auto.zig");
/// Step 5: the handle on a selected range of audio.
pub const grips = @import("rows_grip.zig");
const prm = @import("params_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const P = core.project;
const Block = core.Block;
const Shape = P.Shape;
const none = P.none;
const tpq = core.time.ticks_per_quarter;
const tpq_f: f64 = @floatFromInt(tpq);
const far: Tick = 1 << 58;

pub const ribbon_h: f32 = 17;
pub const open_h: f32 = 118;
/// All rows of a track folded into one line.
pub const stack_h: f32 = 13;
const strip_h: f32 = 13;
pub const max_rows = 64;

pub const Part = enum(u8) { name, on, fold, plus, value, amount, loop, add, split, copy, whole, over, heard, strip, body, block, block_body, stretch_l, stretch_r, trim_l, trim_r, point, bar, tool, tan_l, tan_r, scale_l, scale_r, scale_t, scale_b, grip, grip_menu };

/// `lane`: the tool (shaper lane or device id; the track's id for `.fold`, `.plus`, `.grip`).
pub const Hit = struct { part: Part, idx: u8 = 0, over: bool = false, lane: Id, block: Id = none };

pub const State = struct {
    /// Rows of every track folded away (⇧O).
    all_hidden: bool = false,
    /// Step 3: clips are drawn as they sound after the tools (⌥O).
    heard: bool = true,
    /// Tracks whose rows are folded into one line.
    hidden: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// Extra height per track index, from `computeHeights`.
    h: std.ArrayList(f32) = .empty,
    /// Automation lanes with a row this frame, and those opened as one.
    autos: autos.Set = .empty,
    pins: autos.Set = .empty,
    touched: autos.Touched = .{},
    grip: grips.State = .{},
    /// The open row and its height when it was last brought into view.
    seen: struct { lane: Id = none, h: f32 = 0 } = .{},
    /// As `want_lane`, for automation lanes.
    want_auto: ?Id = null,
    /// A lane of the open row.
    open: Id = none,
    over: bool = false,
    /// The last click was in a row: keys go to it.
    focus: bool = false,
    sel: Id = none,
    /// The point last touched (its value is shown and typed).
    pt: ?u8 = null,
    // ---- D198
    /// Selected points (read it with `cbar.mask`), and the selected part of the cycle.
    mask: curves.Mask = 0,
    span: ?[2]f32 = null,
    live: ?cbar.LiveSpan = null,
    tray: bool = false,
    /// The tool's settings, under the bar.
    sets: bool = false,
    cat: u8 = 0,
    page: u8 = 0,
    /// The bar's item under the keys (P).
    pick: ?u8 = null,
    /// The item just clicked: no preview until the pointer goes elsewhere.
    quiet: ?u8 = null,
    prev: ?Preview = null,
    saved: std.ArrayList(cbar.Saved) = .empty,
    saved_sel: ?u8 = null,
    naming: bool = false,
    prefs_path: ?[]u8 = null,
    curve: ?cbar.Clip = null,
    /// The block being dragged as it will be (its model stays put until release).
    draft: ?Block = null,
    draft_copy: bool = false,
    /// Select the block with the smallest id above this one once it exists.
    want: ?Id = null,
    /// Open the row of the lane with the smallest id above this one once it exists.
    want_lane: ?Id = null,
    clip: ?Block = null,
    typing: bool = false,
    buf: [16]u8 = undefined,
    len: u8 = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.hidden.deinit(gpa);
        s.h.deinit(gpa);
        s.autos.deinit(gpa);
        s.pins.deinit(gpa);
        s.saved.deinit(gpa);
        if (s.prefs_path) |x| gpa.free(x);
    }
    pub fn forget(s: *State) void {
        s.hidden.clearRetainingCapacity();
        s.pins.clearRetainingCapacity();
        s.touched = .{};
        s.grip = .{};
        s.want_auto = null;
        s.open = none;
        s.sel = none;
        s.pt = null;
        s.draft = null;
        s.want = null;
        s.want_lane = null;
        s.clip = null;
        s.focus = false;
        s.typing = false;
        s.mask = 0;
        s.span = null;
        s.live = null;
        s.pick = null;
        s.naming = false;
    }
};

/// A curve shown in place of the real one while an item is only pointed at.
pub const Preview = struct { lane: Id, block: Id, shape: Shape };

pub fn clearPts(v: *View) void {
    v.rows.pt = null;
    v.rows.mask = 0;
    v.rows.span = null;
}

fn openHeight(v: *const View) f32 {
    return open_h + cbar.bar_h + (if (v.rows.tray) cbar.tray_h else 0) + (if (v.rows.sets) cbar.sets_h else 0);
}

pub const Mode = enum { move, stretch_l, stretch_r, trim_l, trim_r };

pub const Drag = union(enum) {
    point: struct { lane: Id, block: Id, idx: u8, w: f64, h: f32, shape0: Shape, bend: bool, x: f64, y: f64, lx: f32, ly: f32, toggle: ?curves.Mask = null },
    block: struct { b0: Block, mode: Mode, raw: f64 = 0, lx: f32, x0: f32, moved: bool = false },
    new: struct { lane: Id, t0: Tick, x0: f32, moved: bool = false },
    amount: struct { lane: Id, block: Id, raw: f64, lx: f32, w: f32, key: u64 },
    // ---- D198
    /// Several points at once; `x`, `y` = the grabbed point.
    group: struct { lane: Id, block: Id, idx: u8, mask: curves.Mask, w: f64, h: f32, shape0: Shape, x: f64, y: f64, lx: f32, ly: f32, moved: bool = false, toggle: ?curves.Mask = null },
    scale: struct { lane: Id, block: Id, edge: Part, mask: curves.Mask, w: f64, h: f32, shape0: Shape, box: curves.Box, x: f64, y: f64, lx: f32, ly: f32 },
    tan: struct { lane: Id, block: Id, idx: u8, side: f32, cx: f32, cy: f32, w_px: f32, h: f32, shape0: Shape },
    /// A box over the curve: `x0`, `y0` in window points; `add` keeps what was selected.
    box: struct { lane: Id, block: Id, over: bool, x0: f32, y0: f32, moved: bool = false },
    param: struct { id: u8, raw: f32, lx: f32, w: f32, key: u64 },
    grip: struct { y0: f32, ly: f32 },
};

// ------------------------------------------------------------------ the rows of a track

/// `auto`: a parameter's automation lane (its `kind` means nothing).
const Src = enum { clip, track, device, module, auto };

pub const Row = struct {
    /// Its lane (a clip row: the first of them).
    lane: Id,
    kind: P.ShapeTarget,
    src: Src,
    /// Clip rows: the nth lane of this kind on its clip.
    nth: u8 = 0,
    auto: ?P.ParamAddr = null,
};

fn nthOf(tr: *const core.Track, l: *const P.Lane) u8 {
    var n: u8 = 0;
    for (tr.lanes.items) |*o| {
        if (o.id == l.id) break;
        if (o.clip == l.clip and o.shape.target == l.shape.target) n +|= 1;
    }
    return n;
}

pub fn rowsOf(v: *const View, tr: *const core.Track, buf: *[max_rows]Row) []Row {
    var n: usize = 0;
    for (tr.lanes.items) |*l| if (l.clip != none and l.host == none) {
        const nth = nthOf(tr, l);
        const seen = for (buf[0..n]) |r| {
            if (r.kind == l.shape.target and r.nth == nth) break true;
        } else false;
        if (!seen and n < max_rows) {
            buf[n] = .{ .lane = l.id, .kind = l.shape.target, .src = .clip, .nth = nth };
            n += 1;
        }
    };
    for (tr.lanes.items) |*l| if (l.clip == none and l.host == none and n < max_rows) {
        buf[n] = .{ .lane = l.id, .kind = l.shape.target, .src = .track };
        n += 1;
    };
    for (tr.devices.items) |*d| if (d.kind == .shaper) {
        if (n < max_rows) {
            buf[n] = .{ .lane = d.id, .kind = d.shape.target, .src = .device };
            n += 1;
        }
        for (tr.lanes.items) |*l| if (l.host == d.id and n < max_rows) {
            buf[n] = .{ .lane = l.id, .kind = l.shape.target, .src = .module };
            n += 1;
        };
    };
    if (v.rows.autos.count() > 0) for (tr.auto_lanes.items) |*l| if (n < max_rows and v.rows.autos.contains(l.id)) {
        buf[n] = .{ .lane = l.id, .kind = .volume, .src = .auto, .auto = l.addr };
        n += 1;
    };
    return buf[0..n];
}

/// Has shaper tools (what `heard_ui` draws after).
pub fn anyTool(tr: *const core.Track) bool {
    for (tr.lanes.items) |*l| if (l.slot == 0) return true; // D194: a synth's LFO curve is no tool
    for (tr.devices.items) |*d| if (d.kind == .shaper) return true;
    return false;
}

fn hasLane(tr: *const core.Track, r: Row, lane: Id) bool {
    if (r.src != .clip) return r.lane == lane;
    for (tr.lanes.items) |*l| if (l.id == lane) return l.clip != none and l.shape.target == r.kind and nthOf(tr, l) == r.nth;
    return false;
}

/// The rows of a track are laid out one by one (else one folded line).
pub fn shown(v: *const View, tr: *const core.Track) bool {
    if (v.rows.all_hidden or v.rows.hidden.contains(tr.id)) return false;
    return !live.isFolded(v, tr.id) or (v.rows.open != none and trackHas(tr, v.rows.open));
}

fn trackHas(tr: *const core.Track, lane: Id) bool {
    for (tr.lanes.items) |*l| if (l.id == lane) return true;
    for (tr.devices.items) |*d| if (d.id == lane) return d.kind == .shaper;
    for (tr.auto_lanes.items) |*l| if (l.id == lane) return true;
    return false;
}

fn isOpen(v: *const View, tr: *const core.Track, r: Row) bool {
    return v.rows.open != none and hasLane(tr, r, v.rows.open);
}

/// Height of the rows under track `i` (view.zig row layout; 0 before the first frame).
pub fn extraHeight(v: *const View, i: usize) f32 {
    return if (i < v.rows.h.items.len) v.rows.h.items[i] else 0;
}

/// Refreshes `extraHeight` for every track; false = no track has tools.
pub fn computeHeights(v: *View, p: *const core.Project) bool {
    v.rows.h.clearRetainingCapacity();
    v.rows.h.ensureTotalCapacity(v.gpa, p.tracks.items.len) catch return false;
    autos.refresh(v, p);
    var any = false;
    var buf: [max_rows]Row = undefined;
    for (p.tracks.items) |*tr| {
        var h: f32 = 0;
        const rs = rowsOf(v, tr, &buf);
        if (rs.len > 0) {
            any = true;
            if (shown(v, tr)) {
                for (rs) |r| h += if (isOpen(v, tr, r)) openHeight(v) else ribbon_h;
            } else if (!v.rows.all_hidden) h = stack_h;
        }
        v.rows.h.appendAssumeCapacity(h);
    }
    return any;
}

/// Once per frame, before events: what the last frame's edits made, and what is gone.
pub fn sync(v: *View, p: *const core.Project) void {
    const s = &v.rows;
    s.draft = null;
    if (s.want) |top| {
        var best: Id = std.math.maxInt(Id);
        for (p.tracks.items) |*t| for (t.blocks.items) |*b| if (b.id > top and b.id < best) {
            best = b.id;
        };
        if (best != std.math.maxInt(Id)) {
            s.sel = best;
            s.open = core.blocks.get(p, best).?.lane;
            clearPts(v);
        }
        s.want = null;
    }
    if (s.want_lane) |top| {
        var best: Id = std.math.maxInt(Id);
        for (p.tracks.items) |*t| for (t.lanes.items) |*l| if (l.slot == 0 and l.id > top and l.id < best) {
            best = l.id;
        };
        if (best != std.math.maxInt(Id) and !s.all_hidden) openLane(v, p, best);
        s.want_lane = null;
    }
    if (s.want_auto) |top| {
        for (p.tracks.items) |*t| for (t.auto_lanes.items) |*l| if (l.id > top) openLane(v, p, l.id);
        s.want_auto = null;
    }
    if (s.open != none and laneView(p, s.open) == null) s.open = none;
    if (s.sel != none and core.blocks.get(p, s.sel) == null) {
        s.sel = none;
        clearPts(v);
    }
    if (s.open == none) {
        s.focus = false;
        s.sel = none;
        clearPts(v);
        s.typing = false;
        s.pick = null;
        s.naming = false;
    }
    if (s.pt != null or s.mask != 0 or s.span != null) {
        const c = curOf(v, p, s.open, s.sel);
        if (c == null or (s.pt orelse 0) >= c.?.shape.n or s.mask & ~curves.all(&c.?.shape) != 0) clearPts(v);
    }
    if (s.quiet) |q| if (s.pick != q and !(v.hover == .row and v.hover.row.part == .tool and v.hover.row.idx == q)) {
        s.quiet = null;
    };
    if (s.pt == null) s.typing = false;
    grips.step(v, p);
}

fn topBlock(p: *const core.Project) Id {
    var top: Id = 0;
    for (p.tracks.items) |*t| for (t.blocks.items) |*b| {
        top = @max(top, b.id);
    };
    return top;
}

/// One tool's place in the song: `origin` = tick 0 of its blocks, [lo, hi) = where it can act.
pub const LaneView = struct { id: Id, track: usize, origin: Tick = 0, lo: Tick = 0, hi: Tick = far, on: bool, shape: Shape, auto: ?P.ParamAddr = null };

pub fn laneView(p: *const core.Project, id: Id) ?LaneView {
    if (p.findDevice(id)) |l| {
        const d = &p.tracks.items[l.track].devices.items[l.device];
        if (d.kind != .shaper) return null;
        return .{ .id = id, .track = l.track, .on = d.shape_on and !d.bypass, .shape = d.shape };
    }
    if (p.findAutoLane(id)) |l| {
        const ln = &p.tracks.items[l.track].auto_lanes.items[l.index];
        return .{ .id = id, .track = l.track, .on = ln.on, .shape = .{}, .auto = ln.addr };
    }
    const l = p.findLane(id) orelse return null;
    const tr = &p.tracks.items[l.track];
    const ln = &tr.lanes.items[l.lane];
    if (ln.slot != 0) return null;
    var o: LaneView = .{ .id = id, .track = l.track, .on = ln.on, .shape = ln.shape };
    if (ln.host != none) {
        for (tr.devices.items) |*d| if (d.id == ln.host and d.bypass) {
            o.on = false;
        };
    } else if (ln.clip != none) {
        const c = p.findClip(ln.clip) orelse return null;
        const cl = &p.tracks.items[c.track].clips.items[c.clip];
        o.origin = cl.start;
        o.lo = cl.start;
        o.hi = cl.start + cl.length;
    }
    return o;
}

/// A curve on the ruler: a block, or a lane's own endless one (`block` none). Song ticks.
pub const Cur = struct {
    lane: Id,
    block: Id,
    /// Where a pass starts, and its length.
    org: f64,
    w: f64,
    a: f64,
    b: f64,
    on: bool,
    /// As drawn and edited (its own depth).
    shape: Shape,
    /// Depth and params as heard.
    depth: f64,
    p: [P.module_params]f32,
    /// The block has its own `p`.
    own: bool = false,
    auto: ?P.ParamAddr = null,

    fn posAt(c: *const Cur, t: f64) f64 {
        const x = (t - c.org) / c.w;
        return x - @floor(x);
    }
    /// Curve value `y` at curve position `x`, as text.
    pub fn text(c: *const Cur, v: *const View, p: *const core.Project, y: f32, x: f64, buf: []u8) []const u8 {
        const a = c.auto orelse return units.text(c.unit(p.tempo_bpm), y, x, buf);
        const rest = autos.restAt(v, p, c.lane, c.a);
        return prm.format(v, p, a, rest + (y - rest) * @as(f32, @floatCast(c.depth)), buf);
    }
    /// The curve value that reads `s`.
    pub fn parse(c: *const Cur, v: *const View, p: *const core.Project, s: []const u8, x: f64) ?f32 {
        const a = c.auto orelse return units.parse(c.unit(p.tempo_bpm), s, x);
        const n = prm.parse(v, p, a, s) orelse return null;
        const rest = autos.restAt(v, p, c.lane, c.a);
        return std.math.clamp(rest + (n - rest) / @max(1e-6, @as(f32, @floatCast(c.depth))), 0, 1);
    }
    pub fn unit(c: *const Cur, bpm: f64) units.Ctx {
        return .{ .kind = c.shape.target, .depth = c.depth, .p = c.p, .loop = c.w, .bpm = bpm };
    }
};

pub fn blockCur(v: *const View, lv: *const LaneView, b_in: *const Block) Cur {
    var b = b_in.*;
    for (v.requests.items) |r| if (r == .edit) switch (r.edit.cmd) {
        .set_block_shape => |a| if (a.block == b.id) {
            b.shape = a.shape;
            if (a.own) |x| b.own = x;
        },
        else => {},
    };
    if (v.rows.prev) |q| if (q.block == b.id) {
        b.shape = q.shape;
    };
    const w: f64 = @floatFromInt(@max(1, b.loop));
    const ls = shaper.pendingShape(v, lv.id, lv.shape);
    const ph = b.shape.phase + ls.phase;
    return .{
        .lane = lv.id,
        .block = b.id,
        .org = @as(f64, @floatFromInt(lv.origin + b.start - b.offset)) - ph * w,
        .w = w,
        .a = @floatFromInt(@max(lv.lo, lv.origin + b.start)),
        .b = @floatFromInt(@min(lv.hi, lv.origin + b.end())),
        .on = lv.on and b.on,
        .shape = b.shape,
        .depth = @as(f64, b.shape.depth) * ls.depth,
        .p = if (b.own) b.shape.p else ls.p,
        .own = b.own,
        .auto = lv.auto,
    };
}

fn loopCur(v: *const View, p: *const core.Project, lv: *const LaneView) Cur {
    var s = shaper.pendingShape(v, lv.id, lv.shape);
    if (v.rows.prev) |q| if (q.block == none and q.lane == lv.id) {
        s = q.shape;
    };
    const w = @max(1, shaper.cycleTicks(&s, p));
    return .{ .lane = lv.id, .block = none, .org = @as(f64, @floatFromInt(lv.origin)) - s.phase * w, .w = w, .a = @floatFromInt(lv.lo), .b = @floatFromInt(lv.hi), .on = lv.on, .shape = s, .depth = s.depth, .p = s.p };
}

pub fn curOf(v: *const View, p: *const core.Project, lane: Id, block: Id) ?Cur {
    const lv = laneView(p, lane) orelse return null;
    if (block == none) return if (lv.auto != null or core.blocks.hasAny(&p.tracks.items[lv.track], lane)) null else loopCur(v, p, &lv);
    const b = core.blocks.get(p, block) orelse return null;
    if (b.lane != lane) return null;
    return blockCur(v, &lv, b);
}

/// The curve of the row at song tick `t` (a clip row: of the clip there).
fn curAt(v: *const View, p: *const core.Project, tr: *const core.Track, r: Row, t: f64) ?Cur {
    const ti: Tick = @intFromFloat(@floor(t));
    var it = Members{ .tr = tr, .row = r };
    while (it.next(p)) |lv| {
        if (ti < lv.lo or ti >= lv.hi) continue;
        if (lv.auto == null and !core.blocks.hasAny(tr, lv.id)) return loopCur(v, p, &lv);
        const b = core.blocks.at(tr, lv.id, ti - lv.origin) orelse return null;
        return blockCur(v, &lv, b);
    }
    return null;
}

const Members = struct {
    tr: *const core.Track,
    row: Row,
    i: usize = 0,
    fn next(m: *Members, p: *const core.Project) ?LaneView {
        if (m.row.src != .clip) {
            if (m.i > 0) return null;
            m.i = 1;
            return laneView(p, m.row.lane);
        }
        while (m.i < m.tr.lanes.items.len) {
            const l = &m.tr.lanes.items[m.i];
            m.i += 1;
            if (l.clip == none or l.shape.target != m.row.kind or nthOf(m.tr, l) != m.row.nth) continue;
            return laneView(p, l.id) orelse continue;
        }
        return null;
    }
};

/// Track index and row of a lane.
fn rowOf(v: *const View, p: *const core.Project, lane: Id, buf: *[max_rows]Row) ?struct { track: usize, k: usize, rows: []Row } {
    const lv = laneView(p, lane) orelse return null;
    const tr = &p.tracks.items[lv.track];
    const rs = rowsOf(v, tr, buf);
    for (rs, 0..) |r, k| if (hasLane(tr, r, lane)) return .{ .track = lv.track, .k = k, .rows = rs };
    return null;
}

// ------------------------------------------------------------------ geometry

fn rowRect(v: *const View, L: Layout, tr: *const core.Track, i: usize, rs: []const Row, k: usize) Rect {
    const row = v.trackRow(L, i);
    var y = row.y + row.h;
    for (rs[0..k]) |r| y += if (isOpen(v, tr, r)) openHeight(v) else ribbon_h;
    return .{ .x = L.arr.x, .y = y, .w = L.arr.w, .h = if (isOpen(v, tr, rs[k])) openHeight(v) else ribbon_h };
}

fn curveArea(L: Layout, rr: Rect, open: bool) Rect {
    if (!open) return .{ .x = L.lanes.x, .y = rr.y + 2, .w = L.lanes.w, .h = rr.h - 5 };
    return .{ .x = L.lanes.x, .y = rr.y + strip_h + 6, .w = L.lanes.w, .h = open_h - strip_h - 12 };
}

/// A row that opens, or grows by a tray, scrolls just enough to show all of it with its curve bar;
/// one that fits does not move, and later scrolling is left alone.
pub fn reveal(v: *View, L: Layout, p: *const core.Project) void {
    const s = &v.rows;
    if (v.drag != .none) return; // nothing moves under the pointer
    const h = openHeight(v);
    if (s.open == s.seen.lane and (s.open == none or h <= s.seen.h)) {
        s.seen.h = h;
        return;
    }
    s.seen = .{ .lane = s.open, .h = h };
    if (s.open == none or s.all_hidden) return;
    const lv = laneView(p, s.open) orelse return;
    if (live.dockOff(v, lv.track) != null) return; // Returns and Main do not scroll
    const r = openRect(v, L, p) orelse return;
    const top = L.lanes.y;
    const bottom = L.arr.y + L.arr.h - live.reserve(v, L);
    if (r.y < top or r.h > bottom - top) v.scroll_y += r.y - top else if (r.y + r.h > bottom) v.scroll_y += r.y + r.h - bottom;
}

/// The open row on screen.
pub fn openRect(v: *const View, L: Layout, p: *const core.Project) ?Rect {
    var buf: [max_rows]Row = undefined;
    const at = rowOf(v, p, v.rows.open, &buf) orelse return null;
    return rowRect(v, L, &p.tracks.items[at.track], at.track, at.rows, at.k);
}

fn overArea(L: Layout, row: Rect) Rect {
    const top: f32 = if (row.h > 44) 16 else 3; // clip titles stay readable
    return .{ .x = L.lanes.x, .y = row.y + top, .w = L.lanes.w, .h = @max(6, row.h - top - 4) };
}

fn tickAt(v: *const View, L: Layout, x: f32) f64 {
    return @as(f64, x - L.lanes.x + v.scroll_x) / v.ppq * tpq_f;
}
fn xAt(v: *const View, L: Layout, t: f64) f32 {
    return @floatCast(std.math.clamp(@as(f64, L.lanes.x) + t / tpq_f * v.ppq - v.scroll_x, -1e6, 1e6));
}

const Head = struct { plus: Rect, on: Rect, name: Rect, rate: Rect, fold: Rect, value: Rect, pos: Rect, add: Rect, split: Rect, copy: Rect, loop: Rect, whole: Rect, amount: Rect, over: Rect, heard: Rect, scale_x: f32 };

fn head(L: Layout, rr: Rect) Head {
    const x = L.headers.x + 10;
    const w = L.headers.w - 18;
    const y = rr.y;
    const c = (w - 8) / 3;
    const h2 = (w - 4) / 2;
    return .{
        .on = .{ .x = x, .y = y + 2.5, .w = 11, .h = 11 },
        .name = .{ .x = x + 15, .y = y + 1, .w = w - 15 - 18, .h = ribbon_h - 2 },
        .rate = .{ .x = x + w - 74, .y = y + 1, .w = 56, .h = ribbon_h - 2 },
        .plus = .{ .x = x + w - 31, .y = y + 2, .w = 14, .h = 12 },
        .fold = .{ .x = x + w - 14, .y = y + 2, .w = 14, .h = 12 },
        .value = .{ .x = x, .y = y + 21, .w = @min(w - 44, 112), .h = 18 },
        .pos = .{ .x = x + @min(w - 44, 112) + 4, .y = y + 21, .w = w - @min(w - 44, 112) - 4, .h = 18 },
        .add = .{ .x = x, .y = y + 44, .w = c, .h = 15 },
        .split = .{ .x = x + c + 4, .y = y + 44, .w = c, .h = 15 },
        .copy = .{ .x = x + 2 * (c + 4), .y = y + 44, .w = c, .h = 15 },
        .loop = .{ .x = x, .y = y + 63, .w = h2, .h = 15 },
        .whole = .{ .x = x + h2 + 4, .y = y + 63, .w = h2, .h = 15 },
        .amount = .{ .x = x, .y = y + 82, .w = h2, .h = 15 },
        .over = .{ .x = x + h2 + 4, .y = y + 82, .w = h2, .h = 15 },
        .heard = .{ .x = x, .y = y + 101, .w = w, .h = 15 },
        .scale_x = x,
    };
}

// ------------------------------------------------------------------ drawing

const Style = struct { ink: tk.Rgba, fill: u8, width: f32, glow: f32 = 0 };

/// The curve of `c` over [x0, x1] ∩ `clip`; nothing but an even band when its passes are too
/// narrow to read.
fn plotCur(v: *const View, e: *draw.Emitter, L: Layout, c: *const Cur, area: Rect, x0: f32, x1: f32, clip: Rect, st: Style, step: f32) void {
    const a = @max(@max(x0, area.x), clip.x);
    const b = @min(@min(x1, area.x + area.w), clip.x + clip.w);
    if (b - a < 1) return;
    const pass_px = c.w / tpq_f * v.ppq;
    if (pass_px < 5) {
        var lo: f32 = 1;
        var hi: f32 = 0;
        for (c.shape.points[0..c.shape.n]) |pt| {
            lo = @min(lo, pt.y);
            hi = @max(hi, pt.y);
        }
        e.rect(.{ .x = a, .y = area.y + (1 - hi) * area.h, .w = b - a, .h = @max(1.5, (hi - lo) * area.h) }, tk.withAlpha(st.ink, 90), 0, clip);
        return;
    }
    const n: usize = @intFromFloat(std.math.clamp(@ceil((b - a) / step) + 1, 2, 4096));
    const h = prim.plotBegin(e, n) orelse return;
    const t0 = tickAt(v, L, a);
    const dt = (tickAt(v, L, b) - t0) / @as(f64, @floatFromInt(n - 1));
    for (h.s, 0..) |*y, i| {
        const u: f32 = @floatCast(c.posAt(t0 + dt * @as(f64, @floatFromInt(i))));
        y.* = 1 - std.math.clamp(shaper.eval(v, &c.shape, u), 0, 1);
    }
    const r = Rect{ .x = a, .y = area.y, .w = b - a, .h = area.h };
    if (st.fill > 0) prim.plotDraw(e, r, h, st.ink, .{ .mode = .fill, .fill = @as(f32, @floatFromInt(st.fill)) / 255, .no_line = true }, clip);
    prim.plotDraw(e, r, h, st.ink, .{ .mode = .line, .width = st.width, .glow = st.glow }, clip);
}

fn rowBg(t: *const tk.Tokens, kc: tk.Rgba) tk.Rgba {
    const base = if (t.arrangement_lane != 0) t.arrangement_lane else t.surface_inset;
    return tk.mix(base | 0xff000000, kc, 0.07);
}

/// Text cut to `w` points.
pub fn fit(e: *draw.Emitter, face: draw.Face, s: []const u8, x: f32, base: f32, c: tk.Rgba, w: f32, clip: Rect) void {
    vw.textFit(e, face, s, x, base, c, w, clip);
}

fn rowColor(t: *const tk.Tokens, p: *const core.Project, r: Row) tk.Rgba {
    return if (r.auto) |a| autos.color(t, p, a) else shaper.moduleColor(t, r.kind);
}

pub fn rowName(v: *const View, p: *const core.Project, tr: *const core.Track, r: Row, buf: []u8) []const u8 {
    const nm = P.moduleName(r.kind);
    if (r.auto) |a| return autos.name(v, p, a, buf);
    return (switch (r.src) {
        .auto => unreachable,
        .clip => std.fmt.bufPrint(buf, "{s} (clips)", .{nm}),
        .track => std.fmt.bufPrint(buf, "{s}", .{nm}),
        .device, .module => blk: {
            // in the rack, not on the timeline; more than one shaper on the track: say which
            var n: usize = 0;
            var at: usize = 0;
            const host = if (r.src == .device) r.lane else tr.lanes.items[(p.findLane(r.lane) orelse return nm).lane].host;
            for (tr.devices.items) |*d| if (d.kind == .shaper) {
                n += 1;
                if (d.id == host) at = n;
            };
            break :blk if (n > 1) std.fmt.bufPrint(buf, "{s} · Shaper {d}", .{ nm, at }) else std.fmt.bufPrint(buf, "{s} · Shaper", .{nm});
        },
    }) catch nm;
}

/// A row's short state for the ribbon header: "3 blocks", else the looping curve's rate.
fn rowInfo(v: *const View, p: *const core.Project, tr: *const core.Track, r: Row, buf: []u8) []const u8 {
    var n: usize = 0;
    var it = Members{ .tr = tr, .row = r };
    var first: ?LaneView = null;
    while (it.next(p)) |lv| {
        if (first == null) first = lv;
        for (tr.blocks.items) |*b| n += @intFromBool(b.lane == lv.id);
    }
    if (n > 0) return std.fmt.bufPrint(buf, "{d} block{s}", .{ n, if (n == 1) "" else "s" }) catch "";
    const lv = first orelse return "";
    if (lv.auto) |a| return prm.format(v, p, a, autos.restAt(v, p, lv.id, @floatFromInt(v.status.playhead)), buf);
    return shaper.rate_label[@intFromEnum(shaper.pendingShape(v, lv.id, lv.shape).rate)];
}

pub fn emitTrack(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize) void {
    if (extraHeight(v, i) <= 0) return;
    var buf: [max_rows]Row = undefined;
    const rs = rowsOf(v, tr, &buf);
    if (rs.len == 0) return;
    if (!shown(v, tr)) return emitStack(v, e, L, p, tr, i, rs);
    for (rs, 0..) |r, k| {
        const rr = rowRect(v, L, tr, i, rs, k);
        if (rr.y > L.lanes.y + L.lanes.h or rr.y + rr.h < L.lanes.y) continue;
        emitRow(v, e, L, p, tr, r, rr, k == 0);
    }
}

fn emitStack(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize, rs: []const Row) void {
    const t = &v.tok;
    const row = v.trackRow(L, i);
    const y = row.y + row.h;
    const hr = Rect{ .x = L.headers.x, .y = y, .w = L.headers.w - 1, .h = stack_h - 1 / v.scale };
    e.rect(hr, t.surface_raised, 0, L.headers);
    e.rect(.{ .x = L.lanes.x, .y = y, .w = L.lanes.w, .h = stack_h }, rowBg(t, t.surface_inset), 0, L.lanes);
    const lh = (stack_h - 3) / @as(f32, @floatFromInt(rs.len));
    for (rs, 0..) |r, k| {
        const kc = rowColor(t, p, r);
        const ly = y + 1 + lh * @as(f32, @floatFromInt(k));
        var it = Members{ .tr = tr, .row = r };
        while (it.next(p)) |lv| {
            if (lv.auto == null and !core.blocks.hasAny(tr, lv.id)) {
                const a = xAt(v, L, @floatFromInt(lv.lo));
                e.rect(.{ .x = a, .y = ly, .w = xAt(v, L, @floatFromInt(lv.hi)) - a, .h = @max(1, lh - 0.7) }, tk.withAlpha(kc, 90), 0, L.lanes);
            } else for (tr.blocks.items) |*b| if (b.lane == lv.id) {
                const a = xAt(v, L, @floatFromInt(lv.origin + b.start));
                e.rect(.{ .x = a, .y = ly, .w = @max(1, xAt(v, L, @floatFromInt(lv.origin + b.end())) - a), .h = @max(1, lh - 0.7) }, if (b.on) kc else t.text_dim, 0, L.lanes);
            };
        }
    }
    var nb: [32]u8 = undefined;
    fit(e, .micro, std.fmt.bufPrint(&nb, "> {d} tool{s}", .{ rs.len, if (rs.len == 1) "" else "s" }) catch "", hr.x + 12, y + 9.5, t.text_secondary, hr.w - 20, hr.intersect(L.headers));
    v.node(.{ .row = .{ .part = .fold, .lane = tr.id } }, .{ .x = L.arr.x, .y = y, .w = L.arr.w, .h = stack_h }, L.arr.intersect(.{ .x = L.arr.x, .y = L.lanes.y, .w = L.arr.w, .h = L.lanes.h }));
    e.rect(.{ .x = L.arr.x, .y = y + stack_h - 1 / v.scale, .w = L.arr.w, .h = 1 / v.scale }, t.line_divider, 0, .{ .x = L.arr.x, .y = L.lanes.y, .w = L.arr.w, .h = L.lanes.h });
}

fn emitRow(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, r: Row, rr: Rect, first: bool) void {
    const t = &v.tok;
    const open = isOpen(v, tr, r);
    const kc = rowColor(t, p, r);
    const lv0 = laneView(p, r.lane) orelse return;
    const lane_id = if (open) v.rows.open else r.lane;
    const lv = laneView(p, lane_id) orelse lv0;
    const bg = rowBg(t, kc);
    const full = Rect{ .x = L.arr.x, .y = L.lanes.y, .w = L.arr.w, .h = L.lanes.h };

    // ---- header
    const H = head(L, rr);
    const hr = Rect{ .x = L.headers.x, .y = rr.y, .w = L.headers.w - 1, .h = rr.h - 1 / v.scale };
    // a tint of the tool, not the hover colour: flat looks draw their buttons in that
    const hbg = if (open) tk.mix(t.surface_raised, kc, 0.1) else t.surface_raised;
    const hc = hr.intersect(L.headers);
    e.rect(hr, hbg, 0, L.headers);
    e.rect(.{ .x = hr.x, .y = rr.y, .w = 4, .h = hr.h }, if (lv.on) kc else t.text_dim, 0, L.headers);
    v.node(.{ .row = .{ .part = .name, .lane = lane_id } }, .{ .x = hr.x, .y = rr.y, .w = hr.w, .h = @min(hr.h, ribbon_h) }, L.headers);
    e.rect(H.on, t.surface_inset, 5.5, hc);
    e.rect(H.on.inset(2.5), if (lv.on) kc else t.text_dim, 3, hc);
    v.node(.{ .row = .{ .part = .on, .lane = lane_id } }, H.on, L.headers);
    var nb: [64]u8 = undefined;
    var ib: [32]u8 = undefined;
    const info = rowInfo(v, p, tr, r, &ib);
    const iw = if (H.name.w > 96) e.measure(.micro, info) else 0;
    const right = if (first) H.plus.x - 4 else if (open) H.fold.x - 4 else H.fold.x + H.fold.w;
    fit(e, .xs_medium, rowName(v, p, tr, r, &nb), H.name.x, rr.y + 12, if (!lv.on) t.text_dim else skin.legibleAt(t, kc, hbg, 4.5), right - H.name.x - iw - 6, hc);
    if (iw > 0) e.text(.micro, info, right - iw, rr.y + 11.5, t.text_secondary, hc);
    if (first) {
        v.button(e, H.plus, "+", false, t.accent, hc);
        v.node(.{ .row = .{ .part = .plus, .lane = tr.id } }, H.plus, L.headers);
    }
    if (first and !open) {
        v.button(e, H.fold, "v", false, t.accent, hc);
        v.node(.{ .row = .{ .part = .fold, .lane = tr.id } }, H.fold, L.headers);
    }

    // ---- body
    e.rect(.{ .x = L.lanes.x, .y = rr.y, .w = L.lanes.w, .h = rr.h }, bg, 0, L.lanes);
    const area = curveArea(L, rr, open);
    var cr = rr; // the curve's part of the row
    if (open) {
        cr.h = open_h;
        v.rows.prev = cbar.preview(v, p);
        emitGrid(v, e, L, p, cr, area, if (r.auto == null) r.kind else null);
        const strip = Rect{ .x = L.lanes.x, .y = rr.y, .w = L.lanes.w, .h = strip_h + 3 };
        e.rect(strip, tk.mix(bg, t.surface_inset, 0.4), 0, L.lanes);
    }
    var it = Members{ .tr = tr, .row = r };
    while (it.next(p)) |m| emitMember(v, e, L, p, tr, &m, cr, area, kc, bg, if (open) .open else .ribbon);
    emitBox(v, e, L, false);
    e.rect(.{ .x = L.arr.x, .y = rr.y + rr.h - 1 / v.scale, .w = L.arr.w, .h = 1 / v.scale }, t.line_divider, 0, full);
    if (!open) return;
    v.rows.prev = null;
    emitNew(v, e, L, &lv, cr, kc);
    cbar.emit(v, e, L, p, rr, kc);
    emitHead(v, e, L, p, tr, r, &lv, H, hc, kc);
}

fn emitGrid(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, rr: Rect, area: Rect, tool: ?P.ShapeTarget) void {
    const t = &v.tok;
    const g = vw.arrsel.gridTicks(v, p.beats_per_bar);
    const bar: Tick = tpq * @as(Tick, @max(1, p.beats_per_bar));
    var k = @divFloor(v.xToTick(L, L.lanes.x), g);
    while (true) : (k += 1) {
        const x = v.tickToX(L, k * g);
        if (x > L.lanes.x + L.lanes.w) break;
        e.rect(.{ .x = x, .y = rr.y, .w = 1 / v.scale, .h = rr.h }, if (@mod(k * g, bar) == 0) t.line_grid_bar else t.line_grid, 0, L.lanes);
    }
    // where the tool leaves the sound alone (a parameter: its breakpoints, `emitMember`)
    const y = area.y + (1 - P.restY(tool orelse return)) * area.h;
    e.rect(.{ .x = L.lanes.x, .y = y - 0.5, .w = L.lanes.w, .h = 1 }, tk.withAlpha(t.text_dim, 120), 0, L.lanes);
}

const How = enum { ribbon, open, over };

fn emitMember(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, lv: *const LaneView, rr: Rect, area: Rect, kc: tk.Rgba, bg: tk.Rgba, how: How) void {
    const x0 = xAt(v, L, @floatFromInt(lv.lo));
    const x1 = xAt(v, L, @floatFromInt(lv.hi));
    if (x1 < L.lanes.x or x0 > L.lanes.x + L.lanes.w) return;
    const span = (Rect{ .x = x0, .y = L.lanes.y, .w = x1 - x0, .h = L.lanes.h }).intersect(L.lanes);
    const over = how == .over;
    const ribbon_part: Part = .name;
    if (how == .ribbon) v.node(.{ .row = .{ .part = ribbon_part, .lane = lv.id } }, .{ .x = span.x, .y = rr.y, .w = span.w, .h = rr.h }, L.lanes);
    if (how == .open) {
        v.node(.{ .row = .{ .part = .strip, .lane = lv.id } }, .{ .x = span.x, .y = rr.y, .w = span.w, .h = strip_h + 3 }, L.lanes);
        v.node(.{ .row = .{ .part = .body, .lane = lv.id } }, .{ .x = span.x, .y = rr.y + strip_h + 3, .w = span.w, .h = rr.h - strip_h - 3 }, L.lanes);
        if (lv.lo != 0 or lv.hi != far) for ([_]f32{ x0, x1 }) |x| e.rect(.{ .x = x - 0.5, .y = rr.y, .w = 1, .h = rr.h }, tk.withAlpha(kc, 90), 0, L.lanes); // the clip's edges
    }
    if (lv.auto != null) {
        autos.emitRest(v, e, L, p, tr, lv.id, area, tk.withAlpha(if (lv.on) skin.legibleAt(&v.tok, kc, bg, 3) else v.tok.text_dim, if (how == .ribbon) 150 else 190));
        if (over) v.node(.{ .row = .{ .part = .body, .lane = lv.id, .over = true } }, .{ .x = span.x, .y = area.y, .w = span.w, .h = area.h }, L.lanes);
        if (how == .open and !core.blocks.hasAny(tr, lv.id) and v.drag != .row) fit(e, .micro, "Drag here to place a block. Outside blocks the value stays as it is.", @max(x0, L.lanes.x) + 6, rr.y + 11, v.tok.text_secondary, span.w - 12, span);
    } else if (!core.blocks.hasAny(tr, lv.id)) {
        const c = loopCur(v, p, lv);
        if (over) v.node(.{ .row = .{ .part = .body, .lane = lv.id, .over = true } }, .{ .x = span.x, .y = area.y, .w = span.w, .h = area.h }, L.lanes);
        emitCur(v, e, L, &c, area, x0, x1, kc, bg, how, span);
        if (how == .open and v.rows.draft == null and v.drag != .row) fit(e, .micro, "Repeats through the whole song. Drag here to place a block.", @max(x0, L.lanes.x) + 6, rr.y + 11, v.tok.text_secondary, span.w - 12, span);
        return;
    }
    for (tr.blocks.items) |*b0| if (b0.lane == lv.id) {
        var b = b0.*;
        if (v.rows.draft) |d| if (d.id == b.id and !v.rows.draft_copy) {
            b = d;
        };
        emitBlock(v, e, L, p, lv, &b, rr, area, kc, bg, how, span);
    };
    if (v.rows.draft) |d| if (v.rows.draft_copy and d.lane == lv.id) emitBlock(v, e, L, p, lv, &d, rr, area, kc, bg, how, span);
}

fn emitBlock(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, lv: *const LaneView, b: *const Block, rr: Rect, area: Rect, kc: tk.Rgba, bg: tk.Rgba, how: How, span: Rect) void {
    const t = &v.tok;
    const c = blockCur(v, lv, b);
    const x0 = xAt(v, L, c.a);
    const x1 = xAt(v, L, c.b);
    if (x1 < L.lanes.x or x0 > L.lanes.x + L.lanes.w or c.b <= c.a) return;
    const sel = v.rows.sel == b.id;
    const col = if (c.on) kc else t.text_dim;
    const w = @max(1, x1 - x0 - 0.5);
    const box = Rect{ .x = x0, .y = if (how == .ribbon) rr.y + 1 else if (how == .open) rr.y + 1 else area.y, .w = w, .h = if (how == .ribbon) rr.h - 3 else if (how == .open) rr.h - 3 else area.h };
    const hit: Hit = .{ .part = .block, .lane = lv.id, .block = b.id };
    if (how == .ribbon) {
        e.rect(box, tk.withAlpha(col, 60), t.radius_sm, span);
        emitCur(v, e, L, &c, area, x0, x1, kc, tk.mix(bg, col, 0.24), how, span);
        for ([_]f32{ x0, x1 - 1.5 }) |x| e.rect(.{ .x = x, .y = box.y, .w = 1, .h = box.h }, col, 0, span);
        v.node(.{ .row = hit }, box, span);
        return;
    }
    e.rect(.{ .x = x0, .y = area.y - 2, .w = w, .h = area.h + 4 }, tk.withAlpha(col, if (how == .over) 22 else 30), 0, span);
    if (how == .open) {
        const strip = Rect{ .x = x0, .y = rr.y + 1, .w = w, .h = strip_h };
        e.rect(strip, col, t.radius_sm, span);
        if (w > 26) {
            var lb: [32]u8 = undefined;
            var sb: [48]u8 = undefined;
            const passes = @as(f64, @floatFromInt(b.length)) / @as(f64, @floatFromInt(@max(1, b.loop)));
            const len = units.length(b.loop, p.beats_per_bar, &lb);
            const s = if (!b.on) "Off" else if (@abs(passes - 1) < 0.005) len else std.fmt.bufPrint(&sb, "{s} x {d:.3}", .{ len, passes }) catch len;
            fit(e, .micro, trimZeros(&sb, s), @max(x0, L.lanes.x) + 7, strip.y + 9.5, skin.onColor(col), @min(x1, L.lanes.x + L.lanes.w) - @max(x0, L.lanes.x) - 14, span.intersect(strip));
        }
        // the start of every further pass
        const pass_px = c.w / tpq_f * v.ppq;
        if (pass_px >= 8) {
            var k = @floor((@max(c.a, tickAt(v, L, L.lanes.x)) - c.org) / c.w) + 1;
            while (c.org + k * c.w < c.b - 1) : (k += 1) {
                const x = xAt(v, L, c.org + k * c.w);
                if (x > L.lanes.x + L.lanes.w) break;
                e.rect(.{ .x = x - 0.5, .y = area.y - 2, .w = 1, .h = area.h + 4 }, tk.withAlpha(col, 80), 0, span);
            }
        }
        v.node(.{ .row = hit }, strip, span);
    }
    var bh = hit;
    bh.part = .block_body;
    bh.over = how == .over;
    v.node(.{ .row = bh }, .{ .x = x0, .y = area.y - 3, .w = w, .h = area.h + 6 }, span);
    if (sel) {
        const f = Rect{ .x = x0, .y = box.y, .w = w, .h = box.h };
        for ([_]Rect{ .{ .x = f.x, .y = f.y, .w = f.w, .h = 1.5 }, .{ .x = f.x, .y = f.y + f.h - 1.5, .w = f.w, .h = 1.5 }, .{ .x = f.x, .y = f.y, .w = 1.5, .h = f.h }, .{ .x = f.x + f.w - 1.5, .y = f.y, .w = 1.5, .h = f.h } }) |q| e.rect(q, t.focus_ring, 0, span);
    }
    // edges: under the points, over the body
    const ew = std.math.clamp(w / 4, 2, 6);
    for ([_]Part{ .trim_l, .trim_r }, [_]Part{ .stretch_l, .stretch_r }, [_]f32{ x0, x1 - ew }) |trim, stretch, x| {
        bh.part = trim;
        v.node(.{ .row = bh }, .{ .x = x, .y = area.y - 3, .w = ew, .h = area.h + 6 }, span);
        if (how == .open) {
            bh.part = stretch;
            v.node(.{ .row = bh }, .{ .x = x, .y = rr.y + 1, .w = ew, .h = strip_h }, span);
        }
    }
    emitCur(v, e, L, &c, area, x0, x1, kc, bg, how, span);
}

/// "1/4 x 4.000" → "1/4 x 4" (in place).
fn trimZeros(buf: []u8, s: []const u8) []const u8 {
    if (std.mem.indexOf(u8, s, " x ") == null or s.ptr != buf.ptr) return s;
    var n = s.len;
    while (n > 0 and s[n - 1] == '0') n -= 1;
    if (n > 0 and s[n - 1] == '.') n -= 1;
    return s[0..n];
}

fn emitCur(v: *View, e: *draw.Emitter, L: Layout, c: *const Cur, area: Rect, x0: f32, x1: f32, kc: tk.Rgba, bg: tk.Rgba, how: How, clip: Rect) void {
    const t = &v.tok;
    const ink = if (c.on) skin.legibleAt(t, kc, bg, 3) else t.text_dim;
    const glow = if (t.look.skinned() and how != .ribbon and c.on) t.look.glowOf(3) else 0;
    if (how == .over) plotCur(v, e, L, c, area, x0, x1, clip, .{ .ink = tk.withAlpha(t.bg_app, 190), .fill = 0, .width = 5 }, 1); // reads over any waveform
    plotCur(v, e, L, c, area, x0, x1, clip, .{ .ink = ink, .fill = switch (how) {
        .ribbon => 60,
        .open => 48,
        .over => 26,
    }, .width = if (how == .ribbon) 1.2 else 1.8, .glow = glow }, if (how == .ribbon) 2 else 1);
    if (how == .ribbon) return;
    // points in every pass wide enough to grab
    const pass_px = c.w / tpq_f * v.ppq;
    const cur_sel = v.rows.focus and v.rows.open == c.lane and v.rows.sel == c.block;
    if (pass_px < 24) return;
    const m: curves.Mask = if (cur_sel and v.rows.prev == null) cbar.mask(v) else 0;
    const cl = clip.intersect(L.lanes);
    var k = @floor((@max(c.a, tickAt(v, L, clip.x)) - c.org) / c.w);
    var guard: usize = 0;
    while (guard < 128) : ({
        guard += 1;
        k += 1;
    }) {
        const base = c.org + k * c.w;
        if (base >= c.b or xAt(v, L, base) > clip.x + clip.w) break;
        if (cur_sel and v.rows.prev == null) emitSel(v, e, L, c, area, base, m, how == .over, cl);
        for (c.shape.points[0..c.shape.n], 0..) |pt, i| {
            const pos = base + pt.x * c.w;
            if (pos < c.a - 1 or pos > c.b + 1) continue;
            const x = xAt(v, L, pos);
            const y = area.y + (1 - pt.y) * area.h;
            const hr = Rect{ .x = x - 4, .y = y - 4, .w = 8, .h = 8 };
            const sel = curves.has(m, i);
            if (t.look.skinned()) skin.handle(e, t, x, y, 8, ink, sel, false, clip.intersect(L.lanes)) else {
                if (sel) e.rect(hr.inset(-2.5), t.focus_ring, 7, clip);
                e.rect(hr, bg, 4, clip);
                e.rect(hr.inset(1), ink, 3, clip);
            }
            if (v.rows.prev == null) v.node(.{ .row = .{ .part = .point, .idx = @intCast(i), .over = how == .over, .lane = c.lane, .block = c.block } }, hr.inset(-2), clip);
        }
    }
}

/// What is selected in one pass: the span, the box to scale it with, a spline's tangents.
fn emitSel(v: *View, e: *draw.Emitter, L: Layout, c: *const Cur, area: Rect, base: f64, m: curves.Mask, over: bool, clip: Rect) void {
    const t = &v.tok;
    const X = struct {
        fn at(vv: *const View, l: Layout, cc: *const Cur, b: f64, u: f32) f32 {
            return xAt(vv, l, b + u * cc.w);
        }
    };
    if (v.rows.span) |q| {
        const x0 = X.at(v, L, c, base, q[0]);
        const x1 = X.at(v, L, c, base, q[1]);
        e.rect(.{ .x = x0, .y = area.y - 3, .w = x1 - x0, .h = area.h + 6 }, tk.withAlpha(t.focus_ring, 34), 0, clip);
        for ([_]f32{ x0, x1 }) |x| e.rect(.{ .x = x - 0.5, .y = area.y - 3, .w = 1, .h = area.h + 6 }, tk.withAlpha(t.focus_ring, 150), 0, clip);
    }
    if (@popCount(m) >= 2) {
        const b = curves.bounds(&c.shape, m);
        const r = Rect{ .x = X.at(v, L, c, base, b.x0) - 8, .y = area.y + (1 - b.y1) * area.h - 8, .w = X.at(v, L, c, base, b.x1) - X.at(v, L, c, base, b.x0) + 16, .h = (b.y1 - b.y0) * area.h + 16 };
        const line = tk.withAlpha(t.focus_ring, 170);
        for ([_]Rect{ .{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, .{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, .{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, .{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h } }) |q| e.rect(q, line, 0, clip);
        const mx = r.x + r.w / 2;
        const my = r.y + r.h / 2;
        // time only inside the cycle's fixed ends, value only when the points differ
        const time = b.x1 - b.x0 > 1e-4;
        const val = b.y1 - b.y0 > 1e-4;
        for ([_]Part{ .scale_l, .scale_r, .scale_t, .scale_b }, [_][2]f32{ .{ r.x, my }, .{ r.x + r.w, my }, .{ mx, r.y }, .{ mx, r.y + r.h } }, [_]bool{ time, time, val, val }) |part, q, on| if (on) {
            const y = std.math.clamp(q[1], area.y - 3, area.y + area.h + 3);
            const s = Rect{ .x = q[0] - 3, .y = y - 3, .w = 6, .h = 6 };
            e.rect(s, t.focus_ring, 1, clip);
            v.node(.{ .row = .{ .part = part, .over = over, .lane = c.lane, .block = c.block } }, s.inset(-3), clip);
        };
    } else if (@popCount(m) == 1) {
        const i: usize = @ctz(m);
        const pts = c.shape.points[0..c.shape.n];
        const w_px: f32 = @floatCast(c.w / tpq_f * v.ppq);
        const cx = X.at(v, L, c, base, pts[i].x);
        const cy = area.y + (1 - pts[i].y) * area.h;
        const slope: f32 = @floatCast(curves.slopeAt(pts, i));
        const len = @sqrt(w_px * w_px + slope * slope * area.h * area.h);
        const d = [2]f32{ w_px / len * 28, -slope * area.h / len * 28 };
        for ([_]Part{ .tan_l, .tan_r }, [_]f32{ -1, 1 }, [_]bool{ i > 0 and pts[i].seg == .smooth, i + 1 < pts.len and pts[i + 1].seg == .smooth }) |part, side, on| if (on) {
            const x = cx + side * d[0];
            const y = cy + side * d[1];
            for (0..8) |k| {
                const f = (@as(f32, @floatFromInt(k)) + 1) / 8;
                e.rect(.{ .x = cx + (x - cx) * f - 0.75, .y = cy + (y - cy) * f - 0.75, .w = 1.5, .h = 1.5 }, t.focus_ring, 0.75, clip);
            }
            e.rect(.{ .x = x - 3.5, .y = y - 3.5, .w = 7, .h = 7 }, t.focus_ring, 3.5, clip);
            v.node(.{ .row = .{ .part = part, .idx = @intCast(i), .over = over, .lane = c.lane, .block = c.block } }, .{ .x = x - 6, .y = y - 6, .w = 12, .h = 12 }, clip);
        };
    }
}

/// The selection box being drawn.
fn emitBox(v: *View, e: *draw.Emitter, L: Layout, over: bool) void {
    if (v.drag != .row or v.drag.row != .box) return;
    const d = v.drag.row.box;
    if (!d.moved or d.over != over) return;
    const x = @min(d.x0, v.pointer[0]);
    const y = @min(d.y0, v.pointer[1]);
    e.rect(.{ .x = x, .y = y, .w = @abs(v.pointer[0] - d.x0), .h = @abs(v.pointer[1] - d.y0) }, tk.withAlpha(v.tok.focus_ring, 50), 0, L.lanes);
}

/// The block being drawn over empty space.
fn emitNew(v: *View, e: *draw.Emitter, L: Layout, lv: *const LaneView, rr: Rect, kc: tk.Rgba) void {
    if (v.drag != .row or v.drag.row != .new or !v.drag.row.new.moved) return;
    const s = newSpan(v, L, lv, v.pointer[0], v.held) orelse return;
    const a = xAt(v, L, @floatFromInt(lv.origin + s[0]));
    const b = xAt(v, L, @floatFromInt(lv.origin + s[1]));
    e.rect(.{ .x = a, .y = rr.y + 1, .w = @max(1, b - a), .h = rr.h - 3 }, tk.withAlpha(kc, 90), v.tok.radius_sm, L.lanes);
}

fn emitHead(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, r: Row, lv: *const LaneView, H: Head, hc: Rect, kc: tk.Rgba) void {
    const t = &v.tok;
    const has = core.blocks.hasAny(tr, lv.id);
    const sel = if (v.rows.sel != none) core.blocks.get(p, v.rows.sel) else null;
    const N = struct {
        fn node(vv: *View, part: Part, lane: Id, rect: Rect, clip: Rect) void {
            vv.node(.{ .row = .{ .part = part, .lane = lane } }, rect, clip);
        }
        fn btn(vv: *View, ee: *draw.Emitter, part: Part, lane: Id, rect: Rect, label: []const u8, on: bool, enabled: bool, c: tk.Rgba, clip: Rect) void {
            if (enabled) {
                vv.button(ee, rect, label, on, c, clip);
                node(vv, part, lane, rect, clip);
            } else {
                const lw = ee.measure(.micro, label);
                ee.text(.micro, label, rect.x + (rect.w - lw) / 2, rect.y + rect.h / 2 + 3.5, vv.tok.text_dim, rect.intersect(clip));
            }
        }
    };
    N.btn(v, e, .fold, tr.id, H.fold, "x", false, true, t.accent, hc);
    // the live value: the dragged or selected point, the curve under the pointer, the playhead
    const ro = readout(v, L, p, tr, r);
    e.rect(H.value, t.surface_inset, t.radius_sm, hc);
    var vb: [32]u8 = undefined;
    const txt = if (v.rows.typing) std.fmt.bufPrint(&vb, "{s}\u{2502}", .{v.rows.buf[0..v.rows.len]}) catch "" else ro.text(v, p, &vb);
    fit(e, .sm, txt, H.value.x + 6, H.value.y + 13, if (ro.cur == null) t.text_dim else skin.legibleAt(t, kc, t.surface_inset, 4.5), H.value.w - 8, H.value.intersect(hc));
    if (v.rows.typing) e.rect(.{ .x = H.value.x, .y = H.value.y + H.value.h - 1.5, .w = H.value.w, .h = 1.5 }, t.focus_ring, 0, hc);
    if (ro.cur != null) N.node(v, .value, lv.id, H.value, hc);
    var pb: [32]u8 = undefined;
    const bbs = core.time.toBbs(@intFromFloat(@max(0, ro.tick)), p.beats_per_bar);
    fit(e, .micro, std.fmt.bufPrint(&pb, "{d}.{d}.{d}", .{ bbs.bar, bbs.beat, bbs.six }) catch "", H.pos.x, H.pos.y + 12, t.text_secondary, H.pos.w, hc);

    N.btn(v, e, .add, lv.id, H.add, "+ Block", false, true, kc, hc);
    N.btn(v, e, .split, lv.id, H.split, "Split", false, sel != null, kc, hc);
    N.btn(v, e, .copy, lv.id, H.copy, "Copy", false, sel != null, kc, hc);
    var lb: [32]u8 = undefined;
    var l2: [48]u8 = undefined;
    const loop_txt = if (sel) |b| units.length(b.loop, p.beats_per_bar, &lb) else if (!has and lv.auto == null) shaper.rate_label[@intFromEnum(shaper.pendingShape(v, lv.id, lv.shape).rate)] else "-";
    N.btn(v, e, .loop, lv.id, H.loop, std.fmt.bufPrint(&l2, "Loop {s}", .{loop_txt}) catch "", false, sel != null or (!has and lv.auto == null), kc, hc);
    if (lv.auto != null) N.btn(v, e, .whole, lv.id, H.whole, "Remove row", false, !has, kc, hc) else N.btn(v, e, .whole, lv.id, H.whole, "Whole song", !has, true, kc, hc);
    const cur = curOf(v, p, lv.id, if (sel) |b| b.id else none);
    const amount = if (cur) |c| c.shape.depth else shaper.pendingShape(v, lv.id, lv.shape).depth;
    e.rect(H.amount, t.surface_inset, t.radius_sm, hc);
    e.rect(.{ .x = H.amount.x, .y = H.amount.y, .w = H.amount.w * amount, .h = H.amount.h }, tk.mix(t.surface_inset, kc, 0.35), t.radius_sm, hc);
    var ab: [24]u8 = undefined;
    fit(e, .micro, std.fmt.bufPrint(&ab, "Amount {d:.0} %", .{amount * 100}) catch "", H.amount.x + 5, H.amount.y + 10.5, skin.legibleAt(t, t.text_primary, tk.mix(t.surface_inset, kc, 0.35), 4.5), H.amount.w - 6, hc);
    N.node(v, .amount, lv.id, H.amount, hc);
    N.btn(v, e, .over, lv.id, H.over, "Over audio", v.rows.over, true, kc, hc);
    N.btn(v, e, .heard, lv.id, H.heard, "Waveform after tools", v.rows.heard, true, kc, hc);
    // what the top and the bottom of the curve mean
    {
        const c = cur orelse ro.cur orelse if (lv.auto == null) loopCur(v, p, lv) else blockCur(v, lv, &.{ .id = none, .lane = lv.id, .start = 0, .length = tpq, .loop = tpq });
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [80]u8 = undefined;
        const hi = c.text(v, p, 1, 1, &b1);
        const lo = c.text(v, p, 0, 1, &b2);
        fit(e, .micro, std.fmt.bufPrint(&b3, "Top {s}, bottom {s}", .{ hi, lo }) catch "", H.scale_x, H.heard.y + 27, t.text_secondary, L.headers.w - 20, hc);
    }
}

const Readout = struct {
    cur: ?Cur = null,
    tick: f64 = 0,
    y: f32 = 0,
    x: f64 = 0,
    /// A parameter's lane: outside its blocks it still has a value.
    lane: Id = none,
    fn text(r: *const Readout, v: *const View, p: *const core.Project, buf: []u8) []const u8 {
        const c = r.cur orelse {
            const a = autos.addrOf(p, r.lane) orelse return "At rest";
            return prm.format(v, p, a, autos.restAt(v, p, r.lane, r.tick), buf);
        };
        return c.text(v, p, r.y, r.x, buf);
    }
};

/// The first repeat, from `from` on, that shows a point: the last point belongs to the end of its
/// repeat, not to the start of the block.
fn cycleOf(c: *const Cur, x: f64, from: f64) f64 {
    const u = (from - c.org) / c.w;
    return @max(@ceil(u - x - 1e-6), @floor(u + 1e-6));
}

fn readout(v: *const View, L: Layout, p: *const core.Project, tr: *const core.Track, r: Row) Readout {
    // a point being dragged or selected
    if (v.rows.pt) |i| if (curOf(v, p, v.rows.open, v.rows.sel)) |c| if (i < c.shape.n) {
        const pt = c.shape.points[i];
        var k = cycleOf(&c, pt.x, c.a);
        if (c.block == none) k = @floor((@as(f64, @floatFromInt(v.status.playhead)) - c.org) / c.w);
        return .{ .cur = c, .tick = c.org + (k + pt.x) * c.w, .y = pt.y, .x = pt.x };
    };
    // the curve under the pointer, else at the playhead
    var tick: f64 = @floatFromInt(v.status.playhead);
    if (v.hover == .row) switch (v.hover.row.part) {
        .body, .block_body, .point, .trim_l, .trim_r => if (hasLane(tr, r, v.hover.row.lane)) {
            tick = tickAt(v, L, v.pointer[0]);
        },
        else => {},
    };
    const c = curAt(v, p, tr, r, tick) orelse return .{ .tick = tick, .lane = r.lane };
    const x = c.posAt(tick);
    return .{ .cur = c, .tick = tick, .y = shaper.eval(v, &c.shape, @floatCast(x)), .x = x };
}

/// The open row's curve over its track's audio (after the clips).
pub fn emitOver(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, row: Rect) void {
    if (!v.rows.over or v.rows.open == none) return;
    var buf: [max_rows]Row = undefined;
    for (rowsOf(v, tr, &buf)) |r| if (isOpen(v, tr, r)) {
        const t = &v.tok;
        const kc = rowColor(t, p, r);
        const area = overArea(L, row);
        var it = Members{ .tr = tr, .row = r };
        v.rows.prev = cbar.preview(v, p);
        while (it.next(p)) |lv| emitMember(v, e, L, p, tr, &lv, row, area, kc, tk.mix(t.waveform_body, t.surface_inset, 0.5) | 0xff000000, .over);
        v.rows.prev = null;
        emitBox(v, e, L, true);
    };
}

// ------------------------------------------------------------------ input

fn select(v: *View, lane: Id, block: Id) void {
    if (v.rows.sel != block or v.rows.open != lane) clearPts(v);
    v.rows.typing = false;
    v.rows.naming = false;
    v.rows.pick = null;
    v.rows.open = lane;
    v.rows.sel = block;
    v.rows.focus = true;
}

/// The lane about to be added opens its row.
pub fn openNew(v: *View, p: *const core.Project) void {
    var top: Id = 0;
    for (p.tracks.items) |*t| for (t.lanes.items) |*l| {
        top = @max(top, l.id);
    };
    v.rows.want_lane = top;
}

/// Open a lane's row.
pub fn openLane(v: *View, p: *const core.Project, lane: Id) void {
    const lv = laneView(p, lane) orelse return;
    v.rows.all_hidden = false;
    _ = v.rows.hidden.remove(p.tracks.items[lv.track].id);
    select(v, lane, none);
}

pub fn setCurve(v: *View, block: Id, lane: Id, s: Shape, key: u64) void {
    if (!s.valid()) return;
    if (block != none) v.edit(.{ .set_block_shape = .{ .block = block, .shape = s } }, key) else v.edit(.{ .set_shape = .{ .target = lane, .shape = s } }, key);
}

/// Shift = a tenth of the travel and no grid; ⌘ = no grid.
fn fine(mods: T.Mods) f64 {
    return if (mods.shift) 0.1 else 1;
}
fn snapSong(v: *const View, t: Tick, mods: T.Mods) Tick {
    return if (mods.shift) t else v.snap(t, mods);
}

/// The grid for points: never coarser than a quarter of the curve.
fn snapPos(v: *const View, c: *const Cur, x: f64, near: f64, mods: T.Mods) f64 {
    if (mods.cmd or mods.shift or vw.arrsel.snapOff(v)) return x;
    const p = v.project orelse return x;
    var g: f64 = @floatFromInt(vw.arrsel.gridTicks(v, p.beats_per_bar));
    while (g > c.w / 4 and g > 1) g /= 2;
    const base = c.org + @floor((near - c.org) / c.w) * c.w;
    return (@round((base + x * c.w) / g) * g - base) / c.w;
}

pub fn insertPoint(s: *Shape, u: f32, y: f32) ?u8 {
    if (s.n >= P.max_shape_points) return null;
    var at: usize = s.n - 1; // the last point stays last
    for (s.points[1..s.n], 1..) |pt, i| if (pt.x > u) {
        at = i;
        break;
    };
    var i: usize = s.n;
    while (i > at) : (i -= 1) s.points[i] = s.points[i - 1];
    s.points[at] = .{ .x = std.math.clamp(u, s.points[at - 1].x, s.points[at + 1].x), .y = y, .bend = 0, .seg = s.points[at].seg };
    s.src = .drawn;
    s.n += 1;
    return @intCast(at);
}

fn deletePoint(v: *View, c: *const Cur, i: u8) void {
    var s = c.shape;
    const n = s.n;
    curves.remove(&s, if (curves.has(v.rows.mask, i)) v.rows.mask else curves.bit(i));
    if (s.n == n) return; // the ends stay
    s.src = .drawn;
    clearPts(v);
    setCurve(v, c.block, c.lane, s, 0);
}

fn areaOf(v: *const View, L: Layout, p: *const core.Project, lane: Id, over: bool) ?Rect {
    var buf: [max_rows]Row = undefined;
    const at = rowOf(v, p, lane, &buf) orelse return null;
    if (over) return overArea(L, v.trackRow(L, at.track));
    return curveArea(L, rowRect(v, L, &p.tracks.items[at.track], at.track, at.rows, at.k), true);
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    if (target != .row) {
        v.rows.focus = false;
        v.rows.typing = false;
        v.rows.naming = false;
        v.rows.pick = null;
        return false;
    }
    const h = target.row;
    const s = &v.rows;
    if (h.part != .value) s.typing = false;
    if (h.part != .tool or h.idx != cbar.id_rename) s.naming = false;
    if (h.part == .fold) {
        if (s.open != none) if (p.trackIndex(h.lane)) |ti| if (trackHas(&p.tracks.items[ti], s.open)) { // the open row's x
            s.open = none;
            return true;
        };
        if (!s.hidden.remove(h.lane)) {
            const folded = if (p.trackIndex(h.lane)) |ti| !shown(v, &p.tracks.items[ti]) else false;
            if (folded) live.toggleFold(v, p, h.lane) else s.hidden.put(v.gpa, h.lane, {}) catch {};
        }
        return true;
    }
    if (h.part == .grip or h.part == .grip_menu) {
        if (!v.right_down) grips.pointerDown(v, p, h.part, x, y);
        return true;
    }
    if (h.part == .plus) {
        autos.openPicker(v, h.lane, x, y + 10);
        return true;
    }
    const lv = laneView(p, h.lane) orelse return true;
    v.sel_track = p.tracks.items[lv.track].id;
    v.sel_clip = null;
    s.focus = true;
    if (v.right_down) {
        if (h.block != none) select(v, h.lane, h.block);
        return true;
    }
    const tr = &p.tracks.items[lv.track];
    switch (h.part) {
        .fold, .plus, .grip, .grip_menu => unreachable,
        .bar => {},
        .tool => cbar.pointerDown(v, L, p, h, x, mods, clicks),
        .tan_l, .tan_r => {
            const c = curOf(v, p, h.lane, h.block) orelse return true;
            const area = areaOf(v, L, p, h.lane, h.over) orelse return true;
            if (h.idx >= c.shape.n) return true;
            if (clicks >= 2) { // back to automatic
                var q = c.shape;
                q.src = .drawn;
                q.points[h.idx].tan = curves.auto_tan;
                setCurve(v, h.block, h.lane, q, 0);
                return true;
            }
            const pt = c.shape.points[h.idx];
            const k = @round((tickAt(v, L, x) - c.org) / c.w - pt.x);
            v.drag = .{ .row = .{ .tan = .{ .lane = h.lane, .block = h.block, .idx = h.idx, .side = if (h.part == .tan_l) -1 else 1, .cx = xAt(v, L, c.org + (k + pt.x) * c.w), .cy = area.y + (1 - pt.y) * area.h, .w_px = @floatCast(c.w / tpq_f * v.ppq), .h = area.h, .shape0 = c.shape } } };
        },
        .scale_l, .scale_r, .scale_t, .scale_b => {
            const c = curOf(v, p, h.lane, h.block) orelse return true;
            const area = areaOf(v, L, p, h.lane, h.over) orelse return true;
            const m = cbar.mask(v);
            const b = curves.bounds(&c.shape, m);
            s.span = null;
            v.drag = .{ .row = .{ .scale = .{ .lane = h.lane, .block = h.block, .edge = h.part, .mask = m, .w = c.w, .h = area.h, .shape0 = c.shape, .box = b, .x = if (h.part == .scale_l) b.x0 else b.x1, .y = if (h.part == .scale_b) b.y0 else b.y1, .lx = x, .ly = y } } };
        },
        .name => {
            var buf: [max_rows]Row = undefined;
            const was = if (rowOf(v, p, h.lane, &buf)) |at| isOpen(v, tr, at.rows[at.k]) else false;
            if (was) s.open = none else select(v, h.lane, none);
        },
        .on => {
            const on = if (p.findDevice(h.lane)) |l| p.tracks.items[l.track].devices.items[l.device].shape_on else lv.on;
            setOn(v, p, h.lane, !on);
        },
        .value => {
            if (s.pt == null) { // type at the pointer's curve: take its nearest point
                var buf: [max_rows]Row = undefined;
                const at = rowOf(v, p, h.lane, &buf) orelse return true;
                const ro = readout(v, L, p, tr, at.rows[at.k]);
                const c = ro.cur orelse return true;
                var best: u8 = 0;
                for (c.shape.points[0..c.shape.n], 0..) |pt, i| if (@abs(pt.x - ro.x) < @abs(c.shape.points[best].x - ro.x)) {
                    best = @intCast(i);
                };
                select(v, c.lane, c.block);
                s.pt = best;
            }
            if (clicks >= 2) { // back to rest
                s.typing = false;
                setPointY(v, p, if (lv.auto != null) autos.restAt(v, p, lv.id, readout(v, L, p, tr, .{ .lane = lv.id, .kind = .volume, .src = .auto }).tick) else P.restY(lv.shape.target));
            } else beginTyping(v);
        },
        .amount => {
            const c = curOf(v, p, h.lane, s.sel);
            const block = if (c) |cc| cc.block else none;
            const d0 = if (c) |cc| cc.shape.depth else lv.shape.depth;
            const key = v.dragKey(191, h.lane);
            if (clicks >= 2) return setAmount(v, p, h.lane, block, 1, 0);
            v.drag = .{ .row = .{ .amount = .{ .lane = h.lane, .block = block, .raw = d0, .lx = x, .w = @max(60, head(L, .{}).amount.w), .key = key } } };
        },
        .loop => stepLoop(v, p, h.lane, mods.shift),
        .add => addAtPlayhead(v, p, h.lane),
        .split => splitSel(v, p),
        .copy => copySel(v, p),
        .whole => if (lv.auto != null) autos.unpin(v, p, h.lane) else if (core.blocks.hasAny(tr, h.lane)) {
            v.edit(.{ .loop_blocks = .{ .lane = h.lane } }, 0);
            select(v, h.lane, none);
        },
        .over => s.over = !s.over,
        .heard => s.heard = !s.heard,
        .strip, .body => {
            const c = curOf(v, p, h.lane, none);
            if (h.part == .body and c != null) return curveDown(v, L, p, h, &c.?, x, y, mods); // the endless curve
            select(v, h.lane, none);
            const t: Tick = @intFromFloat(@floor(tickAt(v, L, x)));
            if (clicks >= 2) {
                newBlock(v, p, &lv, v.snap(t, .{}) - lv.origin, tpq * @as(Tick, @max(1, p.beats_per_bar)));
            } else v.drag = .{ .row = .{ .new = .{ .lane = h.lane, .t0 = t, .x0 = x } } };
        },
        .block => {
            const was = s.open == h.lane or isOpenLane(v, p, h.lane);
            select(v, h.lane, h.block);
            if (!was) return true; // a ribbon: the click opens it
            startBlock(v, p, h.block, .move, x);
        },
        .stretch_l, .stretch_r, .trim_l, .trim_r => {
            select(v, h.lane, h.block);
            startBlock(v, p, h.block, switch (h.part) {
                .stretch_l => .stretch_l,
                .stretch_r => .stretch_r,
                .trim_l => .trim_l,
                else => .trim_r,
            }, x);
        },
        .block_body => {
            const c = curOf(v, p, h.lane, h.block) orelse return true;
            return curveDown(v, L, p, h, &c, x, y, mods);
        },
        .point => {
            const c = curOf(v, p, h.lane, h.block) orelse return true;
            select(v, h.lane, h.block);
            if (h.idx >= c.shape.n) return true;
            const m0 = cbar.mask(v);
            // ⇧-click takes a point in or out of the selection (on release: ⇧-drag moves finely)
            const toggle: ?curves.Mask = if (mods.shift and !mods.alt and clicks < 2) m0 else null;
            s.pt = h.idx;
            if (!curves.has(m0, h.idx)) {
                s.mask = curves.bit(h.idx);
                s.span = null;
            } else s.mask = m0;
            if (clicks >= 2) {
                s.mask = curves.bit(h.idx);
                deletePoint(v, &c, h.idx);
                return true;
            }
            const area = areaOf(v, L, p, h.lane, h.over) orelse return true;
            const pt = c.shape.points[h.idx];
            if (@popCount(s.mask) > 1 and !mods.alt) {
                v.drag = .{ .row = .{ .group = .{ .lane = h.lane, .block = h.block, .idx = h.idx, .mask = s.mask, .w = c.w, .h = area.h, .shape0 = c.shape, .x = pt.x, .y = pt.y, .lx = x, .ly = y, .toggle = toggle } } };
                return true;
            }
            v.drag = .{ .row = .{ .point = .{ .lane = h.lane, .block = h.block, .idx = h.idx, .w = c.w, .h = area.h, .shape0 = c.shape, .bend = mods.alt, .x = pt.x, .y = if (mods.alt) pt.bend else pt.y, .lx = x, .ly = y, .toggle = toggle } } };
        },
    }
    return true;
}

fn isOpenLane(v: *const View, p: *const core.Project, lane: Id) bool {
    var buf: [max_rows]Row = undefined;
    const at = rowOf(v, p, lane, &buf) orelse return false;
    return isOpen(v, &p.tracks.items[at.track], at.rows[at.k]);
}

/// A press on the curve's area: ⌥ bends the segment there, else a new point that follows.
fn curveDown(v: *View, L: Layout, p: *const core.Project, h: Hit, c: *const Cur, x: f32, y: f32, mods: T.Mods) bool {
    select(v, h.lane, h.block);
    if (mods.shift) { // a box over the curve selects
        v.drag = .{ .row = .{ .box = .{ .lane = h.lane, .block = h.block, .over = h.over, .x0 = x, .y0 = y } } };
        return true;
    }
    clearPts(v);
    const area = areaOf(v, L, p, h.lane, h.over) orelse return true;
    const t = tickAt(v, L, x);
    const u = c.posAt(t);
    var sh = c.shape;
    if (mods.alt) {
        const i: u8 = for (sh.points[1..sh.n], 1..) |pt, k| {
            if (pt.x >= u) break @intCast(k);
        } else sh.n - 1;
        v.rows.pt = i;
        v.drag = .{ .row = .{ .point = .{ .lane = h.lane, .block = h.block, .idx = i, .w = c.w, .h = area.h, .shape0 = sh, .bend = true, .x = sh.points[i].x, .y = sh.points[i].bend, .lx = x, .ly = y } } };
        return true;
    }
    const val = std.math.clamp(1 - (y - area.y) / area.h, 0, 1);
    const at = insertPoint(&sh, @floatCast(std.math.clamp(snapPos(v, c, u, t, mods), 0, 1)), val) orelse return true;
    v.rows.pt = at;
    setCurve(v, h.block, h.lane, sh, v.dragKey(190, h.lane ^ h.block));
    v.drag = .{ .row = .{ .point = .{ .lane = h.lane, .block = h.block, .idx = at, .w = c.w, .h = area.h, .shape0 = sh, .bend = false, .x = u, .y = val, .lx = x, .ly = y } } };
    return true;
}

fn setOn(v: *View, p: *const core.Project, lane: Id, on: bool) void {
    if (p.findAutoLane(lane) != null) v.edit(.{ .set_auto_lane_on = .{ .lane = lane, .on = on } }, 0) else v.edit(.{ .set_lane_on = .{ .lane = lane, .on = on } }, 0);
}

fn startBlock(v: *View, p: *const core.Project, block: Id, mode: Mode, x: f32) void {
    const b = core.blocks.get(p, block) orelse return;
    v.drag = .{ .row = .{ .block = .{ .b0 = b.*, .mode = mode, .lx = x, .x0 = x } } };
}

fn scaleTick(t: Tick, k: f64) Tick {
    return @intFromFloat(@round(@as(f64, @floatFromInt(t)) * k));
}

/// The dragged block where it would land.
fn dragged(v: *const View, lv: *const LaneView, d: anytype, mods: T.Mods) Block {
    var b = d.b0;
    const raw: Tick = @intFromFloat(@round(d.raw));
    const o = lv.origin;
    const min_start: Tick = if (lv.hi == far) 0 else -far;
    switch (d.mode) {
        .move => b.start = @max(min_start, snapSong(v, o + b.start + raw, mods) - o),
        .trim_r, .stretch_r => b.length = @max(core.blocks.min_len, snapSong(v, o + b.end() + raw, mods) - o - b.start),
        .trim_l, .stretch_l => {
            // a trim cannot reach before the curve's own start: it wraps to the pass before
            const e = b.end();
            b.start = std.math.clamp(snapSong(v, o + b.start + raw, mods) - o, min_start, e - core.blocks.min_len);
            b.length = e - b.start;
        },
    }
    if (d.mode == .trim_l) {
        b.offset += b.start - d.b0.start;
        while (b.offset < 0) b.offset += b.loop;
    }
    if (d.mode == .stretch_l or d.mode == .stretch_r) {
        const k = @as(f64, @floatFromInt(b.length)) / @as(f64, @floatFromInt(d.b0.length));
        b.loop = @max(core.blocks.min_len, scaleTick(d.b0.loop, k));
        b.offset = scaleTick(d.b0.offset, k);
    }
    return b;
}

fn newSpan(v: *const View, L: Layout, lv: *const LaneView, x: f32, mods: T.Mods) ?[2]Tick {
    const d = v.drag.row.new;
    const p = v.project orelse return null;
    const t1: Tick = @intFromFloat(@floor(tickAt(v, L, x)));
    var a = @min(d.t0, t1);
    var b = @max(d.t0, t1);
    if (!mods.cmd and !mods.shift and !vw.arrsel.snapOff(v)) { // whole grid cells
        const g = vw.arrsel.gridTicks(v, p.beats_per_bar);
        a = @divFloor(a, g) * g;
        b = @divFloor(b + g - 1, g) * g;
    }
    a = @max(a, lv.lo);
    b = @min(b, lv.hi);
    if (b - a < core.blocks.min_len) return null;
    return .{ a - lv.origin, b - lv.origin };
}

fn newBlock(v: *View, p: *const core.Project, lv: *const LaneView, start: Tick, length: Tick) void {
    const s = @max(start, lv.lo - lv.origin);
    const len = @min(length, lv.hi - lv.origin - s);
    if (len < core.blocks.min_len) return;
    v.rows.want = topBlock(p);
    if (lv.auto != null) return autos.newBlock(v, p, lv.id, s, len, null, 0);
    v.edit(.{ .add_block = .{ .lane = lv.id, .start = s, .length = len } }, 0);
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag.row) {
        .grip => |*d| grips.drag(v, d, y, mods),
        .point => |*d| {
            const c = curOf(v, p, d.lane, d.block) orelse return;
            const k = fine(mods);
            var s = d.shape0;
            const i = d.idx;
            if (d.bend) {
                if (i == 0) return;
                // up = the curve bulges up, whether the segment rises or falls
                const up = @as(f64, d.ly - y) / 60 * k;
                d.y += if (s.points[i].y >= s.points[i - 1].y) -up else up;
                d.ly = y;
                s.points[i].bend = @floatCast(std.math.clamp(d.y, -1, 1));
                if (s.points[i].seg != .s_curve) s.points[i].seg = .curve;
                s.src = .drawn;
                return setCurve(v, d.block, d.lane, s, v.dragKey(190, d.lane ^ d.block));
            }
            if (x == d.lx and y == d.ly) return;
            d.toggle = null;
            d.x += @as(f64, x - d.lx) / v.ppq * tpq_f / d.w * k;
            d.y -= @as(f64, y - d.ly) / d.h * k;
            d.lx = x;
            d.ly = y;
            if (i != 0 and i != s.n - 1) s.points[i].x = @floatCast(std.math.clamp(snapPos(v, &c, d.x, tickAt(v, L, x), mods), s.points[i - 1].x, s.points[i + 1].x));
            s.points[i].y = @floatCast(std.math.clamp(d.y, 0, 1));
            s.src = .drawn;
            setCurve(v, d.block, d.lane, s, v.dragKey(190, d.lane ^ d.block));
        },
        .block => |*d| {
            d.raw += @as(f64, x - d.lx) / v.ppq * tpq_f * fine(mods);
            d.lx = x;
            if (@abs(x - d.x0) >= 3) d.moved = true;
            if (!d.moved) return;
            const lv = laneView(p, d.b0.lane) orelse return;
            v.rows.draft = dragged(v, &lv, d.*, mods);
            v.rows.draft_copy = mods.alt and d.mode == .move;
        },
        .new => |*d| if (@abs(x - d.x0) >= 3) {
            d.moved = true;
        },
        .amount => |*d| {
            d.raw += @as(f64, x - d.lx) / d.w * fine(mods);
            d.lx = x;
            _ = setAmount(v, p, d.lane, d.block, @floatCast(std.math.clamp(d.raw, 0, 1)), d.key);
        },
        // ---- D198
        .param => |*d| {
            d.raw = std.math.clamp(d.raw + (x - d.lx) / d.w * @as(f32, @floatCast(fine(mods))), -0.2, 1.2);
            d.lx = x;
            cbar.setFrac(v, p, d.id, d.raw, d.key);
        },
        .group => |*d| {
            const c = curOf(v, p, d.lane, d.block) orelse return;
            if (x == d.lx and y == d.ly) return;
            d.x += @as(f64, x - d.lx) / v.ppq * tpq_f / d.w * fine(mods);
            d.y -= @as(f64, y - d.ly) / d.h * fine(mods);
            d.lx = x;
            d.ly = y;
            d.moved = true;
            v.rows.span = null;
            const p0 = d.shape0.points[d.idx];
            var s = d.shape0;
            s.src = .drawn;
            curves.move(&s, d.mask, @as(f32, @floatCast(snapPos(v, &c, d.x, tickAt(v, L, x), mods))) - p0.x, @as(f32, @floatCast(d.y)) - p0.y);
            setCurve(v, d.block, d.lane, s, v.dragKey(190, d.lane ^ d.block));
        },
        .scale => |*d| {
            const c = curOf(v, p, d.lane, d.block) orelse return;
            d.x += @as(f64, x - d.lx) / v.ppq * tpq_f / d.w * fine(mods);
            d.y -= @as(f64, y - d.ly) / d.h * fine(mods);
            d.lx = x;
            d.ly = y;
            const b = d.box;
            const u: f32 = @floatCast(std.math.clamp(snapPos(v, &c, d.x, tickAt(v, L, x), mods), 0, 1));
            const h: f32 = @floatCast(std.math.clamp(d.y, 0, 1));
            var s = d.shape0;
            s.src = .drawn;
            switch (d.edge) {
                .scale_l => curves.scale(&s, d.mask, b.x1, 0, (b.x1 - u) / (b.x1 - b.x0), 1),
                .scale_r => curves.scale(&s, d.mask, b.x0, 0, (u - b.x0) / (b.x1 - b.x0), 1),
                .scale_t => curves.scale(&s, d.mask, 0, b.y0, 1, (h - b.y0) / (b.y1 - b.y0)),
                else => curves.scale(&s, d.mask, 0, b.y1, 1, (b.y1 - h) / (b.y1 - b.y0)),
            }
            setCurve(v, d.block, d.lane, s, v.dragKey(190, d.lane ^ d.block));
        },
        .tan => |*d| {
            const dx = @max(1, (x - d.cx) * d.side);
            var s = d.shape0;
            s.src = .drawn;
            s.points[d.idx].tan = curves.tanOf(@as(f64, -(y - d.cy) * d.side / d.h) / (dx / d.w_px));
            setCurve(v, d.block, d.lane, s, v.dragKey(190, d.lane ^ d.block));
        },
        .box => |*d| {
            if (@abs(x - d.x0) >= 3 or @abs(y - d.y0) >= 3) d.moved = true;
            if (!d.moved) return;
            const c = curOf(v, p, d.lane, d.block) orelse return;
            const area = areaOf(v, L, p, d.lane, d.over) orelse return;
            // within the pass where the box began
            const t0 = tickAt(v, L, d.x0);
            const k = @floor((t0 - c.org) / c.w);
            const ua = (t0 - c.org) / c.w - k;
            const ub = std.math.clamp((tickAt(v, L, x) - c.org) / c.w - k, 0, 1);
            const y1 = 1 - (@min(d.y0, y) - area.y) / area.h;
            const y0 = 1 - (@max(d.y0, y) - area.y) / area.h;
            var m: curves.Mask = 0;
            for (c.shape.points[0..c.shape.n], 0..) |pt, i| if (pt.x >= @min(ua, ub) and pt.x <= @max(ua, ub) and pt.y >= y0 and pt.y <= y1) {
                m |= curves.bit(i);
            };
            v.rows.mask = m;
            v.rows.pt = if (@popCount(m) == 1) @intCast(@ctz(m)) else null;
            const near = c.org + k * c.w;
            const sa: f32 = @floatCast(std.math.clamp(snapPos(v, &c, @min(ua, ub), near, .{ .cmd = mods.cmd }), 0, 1));
            const sb: f32 = @floatCast(std.math.clamp(snapPos(v, &c, @max(ua, ub), near, .{ .cmd = mods.cmd }), 0, 1));
            v.rows.span = if (sb - sa > 1e-3) .{ sa, sb } else null;
        },
    }
}

/// A still drag keeps its preview (`sync` drops it every frame).
pub fn holdDraft(v: *View, p: *const core.Project) void {
    if (v.drag != .row or v.drag.row != .block or !v.drag.row.block.moved) return;
    const d = v.drag.row.block;
    const lv = laneView(p, d.b0.lane) orelse return;
    v.rows.draft = dragged(v, &lv, d, v.held);
    v.rows.draft_copy = v.held.alt and d.mode == .move;
}

pub fn pointerUp(v: *View, L: Layout, p: *const core.Project, x: f32, mods: T.Mods) void {
    switch (v.drag.row) {
        .block => |d| {
            if (!d.moved) return;
            const lv = laneView(p, d.b0.lane) orelse return;
            const b = dragged(v, &lv, d, mods);
            if (d.mode == .move and mods.alt) {
                v.rows.want = topBlock(p);
                v.edit(.{ .duplicate_block = .{ .block = b.id, .start = b.start } }, 0);
            } else if (!std.meta.eql(b, d.b0)) v.edit(.{ .set_block = .{ .block = b.id, .start = b.start, .length = b.length, .loop = b.loop, .offset = b.offset } }, 0);
        },
        .new => |d| {
            if (!d.moved) return;
            const lv = laneView(p, d.lane) orelse return;
            const s = newSpan(v, L, &lv, x, mods) orelse return;
            newBlock(v, p, &lv, s[0], s[1] - s[0]);
        },
        .point => |d| if (d.toggle) |m0| toggleTo(v, m0, d.idx),
        .group => |d| if (!d.moved) if (d.toggle) |m0| toggleTo(v, m0, d.idx) else { // a plain click takes one point out of the group
            v.rows.mask = curves.bit(d.idx);
            v.rows.span = null;
        },
        .box => |d| if (!d.moved) clearPts(v),
        .grip => grips.release(v),
        else => {},
    }
}

fn toggleTo(v: *View, m0: curves.Mask, i: u8) void {
    const m = m0 ^ curves.bit(i);
    v.rows.mask = m;
    v.rows.pt = if (curves.has(m, i)) i else null;
    v.rows.span = null;
}

fn setAmount(v: *View, p: *const core.Project, lane: Id, block: Id, d: f32, key: u64) bool {
    if (block != none) {
        var c = curOf(v, p, lane, block) orelse return true;
        c.shape.depth = d;
        setCurve(v, block, lane, c.shape, key);
    } else {
        const lv = laneView(p, lane) orelse return true;
        if (lv.auto != null) return true;
        var s = shaper.pendingShape(v, lane, lv.shape);
        s.depth = d;
        setCurve(v, none, lane, s, key);
    }
    return true;
}

const loop_q = [_]f64{ 0.125, 1.0 / 6.0, 0.25, 1.0 / 3.0, 0.375, 0.5, 0.75, 1, 2 };

pub fn stepLoop(v: *View, p: *const core.Project, lane: Id, back: bool) void {
    const b = core.blocks.get(p, v.rows.sel) orelse {
        const lv = laneView(p, lane) orelse return;
        if (lv.auto != null or core.blocks.hasAny(&p.tracks.items[lv.track], lane)) return;
        var s = shaper.pendingShape(v, lane, lv.shape);
        const n: u8 = shaper.rate_label.len;
        const cur: u8 = @intFromEnum(s.rate);
        s.rate = @enumFromInt(if (back) (cur + n - 1) % n else (cur + 1) % n);
        return setCurve(v, none, lane, s, 0);
    };
    const bar: f64 = @floatFromInt(@max(1, p.beats_per_bar));
    const bars = [_]f64{ bar, 2 * bar, 4 * bar };
    var all: [loop_q.len + 3]Tick = undefined;
    for (loop_q ++ bars, 0..) |q, i| all[i] = @intFromFloat(@round(q * tpq_f));
    // the next length up (down), wrapping
    var pick: ?Tick = null;
    for (all) |t| if (if (back) t < b.loop - 1 else t > b.loop + 1) {
        if (pick == null or (if (back) t > pick.? else t < pick.?)) pick = t;
    };
    v.edit(.{ .set_block = .{ .block = b.id, .start = b.start, .length = b.length, .loop = pick orelse if (back) all[all.len - 1] else all[0], .offset = b.offset } }, 0);
}

fn addAtPlayhead(v: *View, p: *const core.Project, lane: Id) void {
    const lv = laneView(p, lane) orelse return;
    const bar = tpq * @as(Tick, @max(1, p.beats_per_bar));
    const L = v.layout();
    // at the playhead when it is on screen and inside the tool's reach, else the first bar in view
    var at = v.status.playhead;
    if (at < v.xToTick(L, L.lanes.x) or at >= v.xToTick(L, L.lanes.x + L.lanes.w)) at = v.xToTick(L, L.lanes.x) + bar - 1;
    at = std.math.clamp(@divFloor(at, bar) * bar, lv.lo, @max(lv.lo, lv.hi - core.blocks.min_len));
    newBlock(v, p, &lv, at - lv.origin, bar);
}

fn splitSel(v: *View, p: *const core.Project) void {
    const b = core.blocks.get(p, v.rows.sel) orelse return;
    const lv = laneView(p, b.lane) orelse return;
    const ph = v.status.playhead - lv.origin;
    var at = b.start + @divTrunc(b.length, 2);
    if (ph - b.start >= core.blocks.min_len and b.end() - ph >= core.blocks.min_len) at = ph;
    if (at - b.start < core.blocks.min_len or b.end() - at < core.blocks.min_len) return;
    v.rows.want = topBlock(p);
    v.edit(.{ .split_block = .{ .block = b.id, .tick = at } }, 0);
}

fn copySel(v: *View, p: *const core.Project) void {
    const b = core.blocks.get(p, v.rows.sel) orelse return;
    v.rows.want = topBlock(p);
    v.edit(.{ .duplicate_block = .{ .block = b.id, .start = b.end() } }, 0);
}

// ------------------------------------------------------------------ keys and typing

fn beginTyping(v: *View) void {
    if (v.rows.pt == null) return;
    v.rows.typing = true;
    v.rows.len = 0;
}

pub fn typing(v: *const View) bool {
    return v.rows.typing or v.rows.naming;
}

pub fn typeKey(v: *View, p: *const core.Project, k: T.Key) void {
    const s = &v.rows;
    if (s.naming) switch (k) {
        .escape => s.naming = false,
        .enter, .tab => return cbar.finishName(v),
        .backspace, .delete => s.len -|= 1,
        else => {},
    };
    if (!s.typing) return;
    switch (k) {
        .escape => s.typing = false,
        .enter, .tab => {
            s.typing = false;
            const i = s.pt orelse return;
            const c = curOf(v, p, s.open, s.sel) orelse return;
            if (i >= c.shape.n) return;
            if (c.parse(v, p, s.buf[0..s.len], c.shape.points[i].x)) |y| setPointY(v, p, y);
        },
        .backspace, .delete => s.len -|= 1,
        else => {},
    }
}

pub fn typeText(v: *View, txt: []const u8) void {
    const s = &v.rows;
    for (txt) |ch| {
        if (ch < ' ' or ch > '~' or s.len >= s.buf.len) continue;
        s.buf[s.len] = if (ch == ',' and s.typing) '.' else ch;
        s.len += 1;
    }
}

fn setPointY(v: *View, p: *const core.Project, y: f32) void {
    const i = v.rows.pt orelse return;
    var c = curOf(v, p, v.rows.open, v.rows.sel) orelse return;
    if (i >= c.shape.n) return;
    c.shape.points[i].y = std.math.clamp(y, 0, 1);
    c.shape.src = .drawn;
    setCurve(v, c.block, c.lane, c.shape, 0);
}

pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    const s = &v.rows;
    if (key == .o and mods.alt and !mods.cmd and !mods.shift and !mods.ctrl) {
        s.heard = !s.heard;
        vw.av.say(v, "Clips show the {s}", .{if (s.heard) "sound after the tools" else "original audio"});
        return true;
    }
    if (key == .p and mods.alt and !mods.cmd and !mods.shift and !mods.ctrl) {
        const id = v.sel_track orelse if (p.trackIndex(p.tracks.items[0].id) != null) p.tracks.items[0].id else return false;
        autos.openPickerFor(v, p, id);
        return true;
    }
    if (key == .o and !mods.cmd and !mods.alt and !mods.ctrl) {
        if (mods.shift) {
            s.all_hidden = !s.all_hidden;
            vw.av.say(v, "Tool rows {s} (Shift+O)", .{if (s.all_hidden) "hidden" else "shown"});
        } else if (s.open != none) {
            s.over = !s.over;
        } else return false;
        return true;
    }
    if (!s.focus and mods.alt and !mods.cmd and !mods.ctrl and (key == .up or key == .down) and grips.nudge(v, p, key == .up, mods.shift)) return true;
    if (!s.focus or s.open == none or s.all_hidden) return false;
    const plain = !mods.cmd and !mods.alt and !mods.ctrl;
    if (plain and cbar.keyDown(v, p, key, mods)) return true;
    const many = cbar.mask(v);
    const b = core.blocks.get(p, s.sel);
    const cur = curOf(v, p, s.open, s.sel);
    if (mods.cmd and !mods.alt and !mods.ctrl and !mods.shift) switch (key) {
        .d => if (b != null) {
            copySel(v, p);
            return true;
        },
        .e => if (b != null) {
            splitSel(v, p);
            return true;
        },
        .a => if (cur) |c| {
            s.mask = curves.all(&c.shape);
            s.pt = null;
            s.span = null;
            return true;
        },
        .c => if (s.span != null or @popCount(many) >= 2 or (b == null and cur != null)) {
            return cbar.copy(v, p);
        } else if (b) |x| {
            s.curve = null;
            s.clip = x.*;
            return true;
        },
        .v => if (s.curve != null) {
            cbar.paste(v, p);
            return true;
        } else if (s.clip) |x| {
            const lv = laneView(p, s.open) orelse return true;
            const at = if (b) |q| q.end() else @max(0, v.snap(v.status.playhead, .{}) - lv.origin);
            s.want = topBlock(p);
            v.edit(.{ .add_block = .{ .lane = s.open, .start = at, .length = x.length, .loop = x.loop, .offset = x.offset, .shape = x.shape } }, 0);
            return true;
        },
        else => return false,
    };
    if (mods.alt and !mods.cmd and !mods.ctrl and @popCount(many) >= 2) { // ⌥ arrows scale
        var c = cur orelse return false;
        const box = curves.bounds(&c.shape, many);
        const f: f32 = if (mods.shift) 1.02 else 1.1;
        const k: f32 = if (key == .left or key == .down) 1 / f else f;
        switch (key) {
            .left, .right => curves.scale(&c.shape, many, box.x0, 0, k, 1),
            .up, .down => curves.scale(&c.shape, many, 0, (box.y0 + box.y1) / 2, 1, k),
            else => return false,
        }
        s.span = null;
        c.shape.src = .drawn;
        setCurve(v, c.block, c.lane, c.shape, 0);
        return true;
    }
    if (!plain) return false;
    if (many != 0 or s.span != null) switch (key) { // the bar's tools on what is selected
        .digit1, .digit2, .digit3, .digit4, .digit5, .digit6 => {
            cbar.activate(v, p, cbar.id_seg + @as(u8, switch (key) {
                .digit1 => 0,
                .digit2 => 1,
                .digit3 => 2,
                .digit4 => 3,
                .digit5 => 4,
                else => 5,
            }), mods);
            return true;
        },
        .f, .r, .s => {
            cbar.activate(v, p, if (key == .f) cbar.id_flip else if (key == .r) cbar.id_reverse else cbar.id_simplify, mods);
            return true;
        },
        .left, .right, .up, .down => if (@popCount(many) >= 2) {
            var c = cur orelse return true;
            var step = @as(f64, @floatFromInt(vw.arrsel.gridTicks(v, p.beats_per_bar))) * fine(mods);
            while (step > c.w / 4) step /= 2;
            const dx: f32 = @floatCast(step / c.w);
            const dy: f32 = if (mods.shift) 0.005 else 0.05;
            curves.move(&c.shape, many, if (key == .left) -dx else if (key == .right) dx else 0, if (key == .down) -dy else if (key == .up) dy else 0);
            s.span = null;
            c.shape.src = .drawn;
            setCurve(v, c.block, c.lane, c.shape, 0);
            return true;
        },
        else => {},
    };
    switch (key) {
        .escape => if (s.pt != null or many != 0 or s.span != null) {
            clearPts(v);
        } else if (s.sel != none) {
            s.sel = none;
        } else {
            s.open = none;
        },
        .enter => if (s.pt != null) beginTyping(v) else if (b == null) addAtPlayhead(v, p, s.open) else {
            s.pt = 0;
        },
        .delete, .backspace => if (s.pt) |i| {
            if (cur) |c| deletePoint(v, &c, i);
        } else if (many != 0) {
            if (cur) |c| deletePoint(v, &c, @intCast(@ctz(many)));
        } else if (b) |x| {
            v.edit(.{ .remove_block = .{ .block = x.id } }, 0);
        },
        .digit0 => if (b) |x| {
            v.edit(.{ .set_block_on = .{ .block = x.id, .on = !x.on } }, 0);
        } else {
            const lv = laneView(p, s.open) orelse return true;
            setOn(v, p, s.open, !lv.on);
        },
        .bracket_left, .bracket_right => if (b != null) stepLoop(v, p, s.open, key == .bracket_left),
        .tab => if (cur) |c| {
            const n: i32 = c.shape.n;
            const at: i32 = if (s.pt) |i| i else if (mods.shift) 0 else -1;
            s.pt = @intCast(@mod(at + @as(i32, if (mods.shift) -1 else 1), n));
            s.mask = curves.bit(s.pt.?);
            s.span = null;
        } else return false,
        .up, .down => if (s.pt) |i| {
            var c = cur orelse return true;
            const d: f32 = if (mods.shift) 0.005 else 0.05;
            c.shape.points[i].y = std.math.clamp(c.shape.points[i].y + (if (key == .up) d else -d), 0, 1);
            c.shape.src = .drawn;
            setCurve(v, c.block, c.lane, c.shape, 0);
        } else { // the row above / below
            var buf: [max_rows]Row = undefined;
            const at = rowOf(v, p, s.open, &buf) orelse return true;
            if (key == .up and at.k > 0) select(v, at.rows[at.k - 1].lane, none) else if (key == .down and at.k + 1 < at.rows.len) select(v, at.rows[at.k + 1].lane, none);
        },
        .left, .right => {
            const dir: f64 = if (key == .left) -1 else 1;
            const g: f64 = @as(f64, @floatFromInt(vw.arrsel.gridTicks(v, p.beats_per_bar))) * fine(mods);
            if (s.pt) |i| {
                var c = cur orelse return true;
                if (i == 0 or i + 1 >= c.shape.n) return true;
                var step = g;
                while (step > c.w / 4) step /= 2;
                c.shape.points[i].x = @floatCast(std.math.clamp(c.shape.points[i].x + dir * step / c.w, c.shape.points[i - 1].x, c.shape.points[i + 1].x));
                c.shape.src = .drawn;
                setCurve(v, c.block, c.lane, c.shape, 0);
            } else if (b) |x| {
                const lv = laneView(p, x.lane) orelse return true;
                const at = x.start + @as(Tick, @intFromFloat(@round(dir * g)));
                v.edit(.{ .set_block = .{ .block = x.id, .start = if (lv.hi == far) @max(0, at) else at, .length = x.length, .loop = x.loop, .offset = x.offset } }, 0);
            } else return false;
        },
        else => return false,
    }
    return true;
}

pub fn kind(h: Hit) @import("states_ui.zig").Kind {
    return switch (h.part) {
        .grip => .grab,
        .name, .on, .fold, .plus, .grip_menu, .loop, .add, .split, .copy, .whole, .over, .heard => .button,
        .tool => if (cbar.isSlider(h.idx) or h.idx >= cbar.id_param) .value else .button,
        .value, .amount => .value,
        .block, .point, .tan_l, .tan_r, .scale_t, .scale_b => .grab,
        .scale_l, .scale_r, .stretch_l, .stretch_r, .trim_l, .trim_r => .resize_ew,
        .strip, .body, .block_body, .bar => .none,
    };
}

pub fn dragCursor(v: *const View) T.Cursor {
    return switch (v.drag.row) {
        .point, .group, .tan => .closed_hand,
        .grip => .resize_ns,
        .scale => |d| if (d.edge == .scale_l or d.edge == .scale_r) .resize_ew else .resize_ns,
        .box => .arrow,
        .amount, .param => .pointing_hand,
        .new => .arrow,
        .block => |d| if (d.mode != .move) .resize_ew else if (v.rows.draft != null and v.rows.draft_copy) .copy else .closed_hand,
    };
}

// ------------------------------------------------------------------ tree

pub fn treeId(v: *const View, h: Hit, buf: []u8) []const u8 {
    const p = v.project orelse return "";
    const F = std.fmt.bufPrint;
    if (h.part == .grip) return F(buf, "arrangement.track.{d}.handle", .{h.lane}) catch "";
    if (h.part == .grip_menu) return F(buf, "arrangement.track.{d}.handle.tool", .{h.lane}) catch "";
    if (h.part == .plus) return F(buf, "arrangement.track.{d}.rows.add", .{h.lane}) catch "";
    if (h.part == .fold) return F(buf, "arrangement.track.{d}.rows", .{h.lane}) catch "";
    const lv = laneView(p, h.lane) orelse return "";
    const t = p.tracks.items[lv.track].id;
    const o = if (h.over) ".over" else "";
    return (switch (h.part) {
        .name, .strip, .body => F(buf, "arrangement.track.{d}.row.{d}", .{ t, h.lane }),
        .block, .block_body => F(buf, "arrangement.track.{d}.row.{d}.block.{d}", .{ t, h.lane, h.block }),
        .stretch_l, .stretch_r, .trim_l, .trim_r => F(buf, "arrangement.track.{d}.row.{d}.block.{d}.{s}", .{ t, h.lane, h.block, @tagName(h.part) }),
        .point => if (h.block != none) F(buf, "arrangement.track.{d}.row.{d}.block.{d}{s}.point.{d}", .{ t, h.lane, h.block, o, h.idx }) else F(buf, "arrangement.track.{d}.row.{d}{s}.point.{d}", .{ t, h.lane, o, h.idx }),
        .tool => F(buf, "arrangement.track.{d}.row.{d}.tool.{d}", .{ t, h.lane, h.idx }),
        else => F(buf, "arrangement.track.{d}.row.{d}.{s}", .{ t, h.lane, @tagName(h.part) }),
    }) catch "";
}

/// Everything drawn, from the frame's own hit nodes, plus each row's and block's data.
pub fn writeTrackTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project, tr: *const core.Track, i: usize, tid: []const u8) !void {
    if (v.rows.all_hidden) return;
    try grips.writeTree(v, w, first, filter, p, tr, tid);
    var buf: [max_rows]Row = undefined;
    const rs = rowsOf(v, tr, &buf);
    if (rs.len == 0) return;
    const lc = live.laneClip(v, L, i);
    const hcl = live.headerClip(v, L, i);
    const is_shown = shown(v, tr);
    var idb: [200]u8 = undefined;
    var pb: [200]u8 = undefined;
    var vb: [2400]u8 = undefined;
    var xb: [96]u8 = undefined;
    const F = std.fmt.bufPrint;
    const put = View.put;
    {
        const n = v.findNode(.{ .row = .{ .part = .fold, .lane = tr.id } });
        const r = if (n) |x| x.rect else Rect{};
        try put(w, first, filter, .{ .id = try F(&idb, "{s}.rows", .{tid}), .parent = tid, .role = "toggle", .name = "Tool rows", .rect = r, .visible = n != null and r.intersect(n.?.clip).h > 4, .extra = if (is_shown) ",\"checked\":true" else ",\"checked\":false", .value = try F(&vb, "{{\"tools\":{d}}}", .{rs.len}), .actions = "[\"click\"]" });
    }
    if (!is_shown) return;
    if (v.findNode(.{ .row = .{ .part = .plus, .lane = tr.id } })) |n| try put(w, first, filter, .{ .id = try F(&idb, "{s}.rows.add", .{tid}), .parent = tid, .role = "button", .name = "Add a row for a parameter (\u{2325}P)", .rect = n.rect, .visible = live.fullVis(n.rect, hcl), .actions = "[\"click\"]" });
    for (rs, 0..) |r, k| {
        const rr = rowRect(v, L, tr, i, rs, k);
        const open = isOpen(v, tr, r);
        const area = curveArea(L, rr, open);
        const H = head(L, rr);
        var nb: [64]u8 = undefined;
        const nm = rowName(v, p, tr, r, &nb);
        var it = Members{ .tr = tr, .row = r };
        while (it.next(p)) |lv| {
            const main = if (open) lv.id == v.rows.open else lv.id == r.lane;
            const rid = try F(&pb, "{s}.row.{d}", .{ tid, lv.id });
            const x0 = xAt(v, L, @floatFromInt(lv.lo));
            const body = (Rect{ .x = x0, .y = area.y, .w = xAt(v, L, @floatFromInt(lv.hi)) - x0, .h = area.h }).intersect(L.lanes);
            const loop = lv.auto == null and !core.blocks.hasAny(tr, lv.id);
            var vw2: std.Io.Writer = .fixed(&vb);
            try vw2.print("{{\"tool\":\"{s}\",\"from\":\"{s}\",\"open\":{},\"loops\":{},\"depth\":{d:.3}", .{ if (r.auto == null) @tagName(r.kind) else "parameter", @tagName(r.src), open, loop, lv.shape.depth });
            if (loop) try writePoints(&vw2, &lv.shape);
            if (open and main) {
                const ro = readout(v, L, p, tr, r);
                var tb: [32]u8 = undefined;
                try vw2.print(",\"readout\":\"{s}\",\"at\":{d:.0}", .{ ro.text(v, p, &tb), ro.tick });
            }
            try vw2.writeAll("}");
            try put(w, first, filter, .{ .id = rid, .parent = tid, .role = "tool_row", .name = nm, .rect = body, .visible = View.vis(body, lc), .extra = try F(&xb, ",\"checked\":{},\"expanded\":{}", .{ lv.on, open }), .value = vw2.buffered(), .actions = "[\"click\",\"drag\",\"double_click\"]" });
            if (main) {
                try put(w, first, filter, .{ .id = try F(&idb, "{s}.name", .{rid}), .parent = rid, .role = "button", .name = nm, .rect = H.name, .visible = live.fullVis(H.name, hcl), .actions = "[\"click\"]" });
                try put(w, first, filter, .{ .id = try F(&idb, "{s}.on", .{rid}), .parent = rid, .role = "toggle", .name = "Tool on", .rect = H.on, .visible = live.fullVis(H.on, hcl), .extra = if (lv.on) ",\"checked\":true" else ",\"checked\":false", .actions = "[\"click\"]" });
                if (open) {
                    const parts = [_]struct { Part, []const u8, Rect, []const u8 }{
                        .{ .value, "Value (click to type)", H.value, "textfield" },  .{ .add, "Add a block", H.add, "button" },               .{ .split, "Split the block", H.split, "button" },
                        .{ .copy, "Copy the block after itself", H.copy, "button" }, .{ .loop, "Loop length", H.loop, "button" },             .{ .whole, if (lv.auto == null) "Repeat through the whole song" else "Remove this row (its blocks first)", H.whole, "button" },
                        .{ .amount, "Amount", H.amount, "slider" },                  .{ .over, "Show over the audio (O)", H.over, "toggle" }, .{ .heard, "Draw the audio as it sounds after the tools (\u{2325}O)", H.heard, "toggle" },
                    };
                    for (parts) |q| {
                        const n = v.findNode(.{ .row = .{ .part = q[0], .lane = lv.id } });
                        try put(w, first, filter, .{ .id = try F(&idb, "{s}.{s}", .{ rid, @tagName(q[0]) }), .parent = rid, .role = q[3], .name = q[1], .rect = q[2], .visible = n != null and live.fullVis(q[2], hcl), .extra = if (q[0] == .over or q[0] == .heard) (if (if (q[0] == .over) v.rows.over else v.rows.heard) ",\"checked\":true" else ",\"checked\":false") else "", .actions = "[\"click\"]" });
                    }
                }
            }
            if (open and main) {
                try cbar.writeTree(v, w, first, filter, L, p, rr, rid, lc);
                for ([_]Part{ .tan_l, .tan_r, .scale_l, .scale_r, .scale_t, .scale_b }, [_][]const u8{ "Slope before the point", "Slope after the point", "Start of the selected points", "End of the selected points", "Top of the selected points", "Bottom of the selected points" }) |part, nm2| for (v.nodes.items) |*n| {
                    if (n.target != .row or n.target.row.part != part or n.target.row.over) continue;
                    try put(w, first, filter, .{ .id = try F(&idb, "{s}.{s}", .{ rid, @tagName(part) }), .parent = rid, .role = "handle", .name = nm2, .rect = n.rect, .visible = View.vis(n.rect, lc), .actions = "[\"drag\"]" });
                    break;
                };
            }
            if (loop) {
                if (open) {
                    const c = loopCur(v, p, &lv);
                    try writeHandles(v, w, first, filter, L, &c, rid, area, lc);
                }
                continue;
            }
            for (tr.blocks.items) |*b| if (b.lane == lv.id) {
                const c = blockCur(v, &lv, b);
                const bx = xAt(v, L, c.a);
                const br = Rect{ .x = bx, .y = if (open) rr.y + 1 else rr.y + 1, .w = xAt(v, L, c.b) - bx, .h = if (open) strip_h else rr.h - 3 };
                var bid: [200]u8 = undefined;
                const b_id = try F(&bid, "{s}.block.{d}", .{ rid, b.id });
                var bw: std.Io.Writer = .fixed(&vb);
                try bw.print("{{\"start\":{d},\"length\":{d},\"loop\":{d},\"offset\":{d},\"depth\":{d:.3}", .{ lv.origin + b.start, b.length, b.loop, b.offset, b.shape.depth });
                try writePoints(&bw, &b.shape);
                try bw.writeAll("}");
                try put(w, first, filter, .{ .id = b_id, .parent = rid, .role = "tool_block", .name = nm, .rect = br, .visible = View.vis(br, lc), .extra = try F(&xb, ",\"checked\":{},\"selected\":{}", .{ b.on, v.rows.sel == b.id }), .value = bw.buffered(), .actions = "[\"click\",\"drag\",\"alt_drag\"]" });
                if (open) try writeHandles(v, w, first, filter, L, &c, b_id, area, lc);
            };
        }
    }
}

pub fn writePoints(w: *std.Io.Writer, s: *const Shape) !void {
    try w.writeAll(",\"points\":[");
    for (s.points[0..s.n], 0..) |pt, i| try w.print("{s}[{d:.3},{d:.3},{d:.2}]", .{ if (i == 0) "" else ",", pt.x, pt.y, pt.bend });
    try w.writeAll("],\"segs\":\"");
    for (s.points[0..s.n]) |pt| try w.writeByte(@tagName(pt.seg)[if (pt.seg == .step) 1 else 0]);
    try w.print("\",\"source\":\"{s}\"", .{@tagName(curves.sourceOf(s))});
}

/// The points of the first pass in view.
fn writeHandles(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, c: *const Cur, parent: []const u8, area: Rect, lc: Rect) !void {
    var idb: [240]u8 = undefined;
    var b1: [96]u8 = undefined;
    const from = @max(c.a, tickAt(v, L, L.lanes.x));
    for (c.shape.points[0..c.shape.n], 0..) |pt, i| {
        const k = cycleOf(c, pt.x, from);
        const x = xAt(v, L, c.org + (k + pt.x) * c.w);
        const r = Rect{ .x = x - 4, .y = area.y + (1 - pt.y) * area.h - 4, .w = 8, .h = 8 };
        try View.put(w, first, filter, .{ .id = try std.fmt.bufPrint(&idb, "{s}.point.{d}", .{ parent, i }), .parent = parent, .role = "handle", .name = "Point", .rect = r, .visible = c.w / tpq_f * v.ppq >= 24 and View.vis(r, lc), .value = try std.fmt.bufPrint(&b1, "{{\"x\":{d:.3},\"y\":{d:.3},\"bend\":{d:.2}}}", .{ pt.x, pt.y, pt.bend }), .actions = "[\"drag\",\"double_click\"]" });
    }
}
