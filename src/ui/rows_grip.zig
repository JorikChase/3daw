//! D192 step 5: the handle on the audio. A time selection over an audio clip shows a small pill:
//! drag it up or down and a block of exactly that range is written in the matching tool's row.
//! Volume by default; its arrow offers pitch, time and every tool or parameter the track has a
//! row for.
//!
//! One drag is one undo step, also when it has to add the tool first: a new lane and a new block
//! only exist a frame after they are asked for, so the drag only says what it wants and `step`
//! (once per frame) writes the next thing that is missing, all under one coalesce key.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const ae = @import("autoedit_ui.zig");
const rows = @import("rows_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const P = core.project;
const Shape = P.Shape;
const none = P.none;

pub const Tool = union(enum) { kind: P.ShapeTarget, lane: Id };

/// A drag as it is written (it can outlive the mouse button by a few frames).
pub const Job = struct {
    track: Id,
    start: Tick,
    length: Tick,
    tool: Tool,
    key: u64,
    lane: Id = none,
    /// Lanes and blocks up to these ids existed before.
    lane_top: Id = 0,
    block_top: Id = 0,
    block: Id = none,
    asked_lane: bool = false,
    asked_block: bool = false,
    /// The block's curve before the drag (null: a new block).
    old: ?Shape = null,
    /// Travel, in full ranges (up is more).
    move: f64 = 0,
    moved: bool = false,
    fine: bool = false,
    written: ?Shape = null,
    held: bool = true,
    /// Frames without the thing asked for (the edit was refused).
    wait: u8 = 0,
};

pub const State = struct {
    tool: Tool = .{ .kind = .volume },
    job: ?Job = null,
};

const pill_h: f32 = 18;
/// Points of travel for the whole range.
const travel: f64 = 130;

pub const Span = struct { track: Id, index: usize, start: Tick, end: Tick };

/// The selected range when it is on audio.
pub fn span(v: *const View, p: *const core.Project) ?Span {
    if (!v.arr.on or v.arr.from_clip or v.rows.all_hidden) return null;
    const r = vw.arrsel.range(v);
    if (r.end - r.start < core.blocks.min_len) return null;
    const i = p.trackIndex(v.arr.tr_anchor) orelse return null;
    const tr = &p.tracks.items[i];
    for (tr.clips.items) |*c| if (c.start < r.end and c.start + c.length > r.start) return .{ .track = tr.id, .index = i, .start = r.start, .end = r.end };
    return null;
}

/// The lane a kind of tool writes to: one on the track that only acts in its blocks. A tool that
/// repeats through the whole song is left alone.
fn laneOf(tr: *const core.Track, k: P.ShapeTarget) Id {
    for (tr.lanes.items) |*l| if (l.clip == none and l.shape.target == k and free(tr, l.id, &l.shape)) return l.id;
    for (tr.devices.items) |*d| if (d.kind == .shaper and d.shape.target == k and free(tr, d.id, &d.shape)) return d.id;
    return none;
}

fn free(tr: *const core.Track, lane: Id, s: *const Shape) bool {
    if (core.blocks.hasAny(tr, lane)) return true;
    if (s.input != none) return false;
    for (s.points[0..s.n]) |pt| if (pt.y != P.restY(s.target)) return false;
    return true;
}

/// The tool of the pill on this track: a lane of another track falls back to volume.
fn toolOn(v: *const View, p: *const core.Project, track: Id) Tool {
    const t = v.rows.grip.tool;
    if (t == .lane) {
        const lv = rows.laneView(p, t.lane) orelse return .{ .kind = .volume };
        if (p.tracks.items[lv.track].id != track) return if (lv.auto == null) .{ .kind = lv.shape.target } else .{ .kind = .volume };
    }
    return t;
}

fn blockAt(p: *const core.Project, lane: Id, start: Tick, length: Tick) ?*const core.Block {
    const lv = rows.laneView(p, lane) orelse return null;
    for (p.tracks.items[lv.track].blocks.items) |*b| if (b.lane == lane and b.start == start and b.length == length) return b;
    return null;
}

pub fn begin(v: *View, p: *const core.Project, s: Span) void {
    if (v.rows.grip.job != null) return;
    const tool = toolOn(v, p, s.track);
    var j: Job = .{ .track = s.track, .start = s.start, .length = s.end - s.start, .tool = tool, .key = v.dragKey(195, s.track) };
    j.lane = switch (tool) {
        .kind => |k| laneOf(&p.tracks.items[s.index], k),
        .lane => |l| l,
    };
    for (p.tracks.items) |*t| {
        for (t.lanes.items) |*l| j.lane_top = @max(j.lane_top, l.id);
        for (t.blocks.items) |*b| j.block_top = @max(j.block_top, b.id);
    }
    if (j.lane != none) if (blockAt(p, j.lane, j.start, j.length)) |b| {
        j.block = b.id;
        j.old = b.shape;
        // time curves are made from the travel: go on from where this one is
        if (isTime(p, &j)) j.move = if (b.shape.n >= 4) for (repeats, 0..) |r, i| {
            if (r * 2 == b.shape.n) break @as(f64, @floatFromInt(i)) / (repeats.len - 1);
        } else 0 else @as(f64, b.shape.points[b.shape.n - 1].y) - 1;
    };
    v.rows.grip.job = j;
}

fn isTime(p: *const core.Project, j: *const Job) bool {
    return switch (j.tool) {
        .kind => |k| k == .time,
        .lane => |l| if (rows.laneView(p, l)) |lv| lv.auto == null and lv.shape.target == .time else false,
    };
}

pub const repeats = [_]u8{ 1, 2, 3, 4, 6, 8, 12, 16 };

/// Time: up repeats the start of the range more often, down plays it slower, to a stop.
pub fn timeShape(move: f64) struct { shape: Shape, n: u8, speed: f32 } {
    var s = Shape.forTarget(.time);
    s.src = .drawn;
    if (move >= 0) {
        const n = repeats[@intFromFloat(@round(std.math.clamp(move, 0, 1) * (repeats.len - 1)))];
        const f: f32 = @floatFromInt(n);
        s.n = n * 2;
        for (0..n) |i| {
            const a: f32 = @floatFromInt(i);
            s.points[i * 2] = .{ .x = a / f, .y = 0 };
            s.points[i * 2 + 1] = .{ .x = if (i + 1 == n) 1 else (a + 1) / f, .y = 1 / f };
        }
        return .{ .shape = s, .n = n, .speed = 1 };
    }
    const k: f32 = @floatCast(1 + std.math.clamp(move, -1, 0));
    s.n = 2;
    s.points[0] = .{ .x = 0, .y = 0 };
    s.points[1] = .{ .x = 1, .y = k };
    return .{ .shape = s, .n = 1, .speed = k };
}

/// The curve the drag asks for now.
fn wanted(v: *const View, p: *const core.Project, j: *const Job) Shape {
    if (isTime(p, j)) return timeShape(j.move).shape;
    const lv = if (j.lane != none) rows.laneView(p, j.lane) else null;
    const auto = if (lv) |x| x.auto else null;
    const kind: P.ShapeTarget = if (lv) |x| x.shape.target else j.tool.kind;
    var s = j.old orelse blk: {
        const y = if (auto != null) rows.autos.restAt(v, p, j.lane, @floatFromInt(j.start)) else P.restY(kind);
        var q: Shape = if (auto == null) Shape.forTarget(kind) else .{};
        q.n = 2;
        q.points[0] = .{ .x = 0, .y = y };
        q.points[1] = .{ .x = 1, .y = y };
        break :blk q;
    };
    s.src = .drawn;
    var d: f32 = @floatCast(j.move);
    if (kind == .pitch and auto == null and !j.fine) { // whole semitones
        const range = 2 * @max(1, if (lv) |x| x.shape.p[0] else s.p[0]);
        d = @round(d * range) / range;
    }
    for (s.points[0..s.n]) |*pt| pt.y = std.math.clamp(pt.y + d, 0, 1);
    return s;
}

/// Once per frame: write the next missing thing.
pub fn step(v: *View, p: *const core.Project) void {
    const g = &v.rows.grip;
    const j = &(g.job orelse return);
    if (j.held and !(v.drag == .row and v.drag.row == .grip)) j.held = false; // the drag was taken away
    if (!j.moved) {
        if (!j.held) g.job = null;
        return;
    }
    if (p.trackIndex(j.track) == null or j.wait > 30) {
        g.job = null;
        return;
    }
    if (j.lane == none) {
        if (!j.asked_lane) {
            j.asked_lane = true;
            v.edit(.{ .add_shaper_lane = .{ .track = j.track, .target = j.tool.kind } }, j.key);
            return;
        }
        for (p.tracks.items[p.trackIndex(j.track).?].lanes.items) |*l| if (l.id > j.lane_top and l.shape.target == j.tool.kind) {
            j.lane = l.id;
        };
        if (j.lane == none) {
            j.wait += 1;
            return;
        }
        j.wait = 0;
    }
    const lv = rows.laneView(p, j.lane) orelse {
        g.job = null;
        return;
    };
    const s = wanted(v, p, j);
    if (j.block == none) {
        if (!j.asked_block) {
            j.asked_block = true;
            j.written = s;
            if (lv.auto != null) return rows.autos.newBlock(v, p, j.lane, j.start, j.length, s, j.key);
            v.edit(.{ .add_block = .{ .lane = j.lane, .start = j.start, .length = j.length, .loop = j.length, .shape = s } }, j.key);
            return;
        }
        if (blockAt(p, j.lane, j.start, j.length)) |b| if (b.id > j.block_top) {
            j.block = b.id;
        };
        if (j.block == none) {
            j.wait += 1;
            return;
        }
        j.wait = 0;
    }
    if (j.written == null or !std.meta.eql(j.written.?, s)) {
        j.written = s;
        rows.setCurve(v, j.block, j.lane, s, j.key);
    }
    if (!j.held) g.job = null;
}

// ------------------------------------------------------------------ the pill

fn toolName(v: *const View, p: *const core.Project, t: Tool, buf: []u8) []const u8 {
    return switch (t) {
        .kind => |k| P.moduleName(k),
        .lane => |l| blk: {
            const lv = rows.laneView(p, l) orelse break :blk "";
            break :blk if (lv.auto) |a| rows.autos.name(v, p, a, buf) else P.moduleName(lv.shape.target);
        },
    };
}

fn toolColor(t: *const tk.Tokens, p: *const core.Project, tool: Tool) tk.Rgba {
    return switch (tool) {
        .kind => |k| @import("shaper_ui.zig").moduleColor(t, k),
        .lane => |l| blk: {
            const lv = rows.laneView(p, l) orelse break :blk t.accent;
            break :blk if (lv.auto) |a| rows.autos.color(t, p, a) else @import("shaper_ui.zig").moduleColor(t, lv.shape.target);
        },
    };
}

/// What the drag (or the block already there) does: "-6.0 dB", "+3 st", "Repeat 4 x".
pub fn valueText(v: *const View, p: *const core.Project, s: Span, buf: []u8) []const u8 {
    const F = std.fmt.bufPrint;
    const tool = toolOn(v, p, s.track);
    if (v.rows.grip.job) |*j| if (j.moved) {
        if (isTime(p, j)) {
            const q = timeShape(j.move);
            if (q.n > 1) return F(buf, "Repeat {d} x", .{q.n}) catch "";
            return if (q.speed < 0.005) "Stopped" else F(buf, "Speed {d:.0} %", .{q.speed * 100}) catch "";
        }
        const sh = wanted(v, p, j);
        return textOf(v, p, j.lane, j.tool, &sh, s, buf);
    };
    const lane = switch (tool) {
        .kind => |k| laneOf(&p.tracks.items[s.index], k),
        .lane => |l| l,
    };
    if (lane != none) if (blockAt(p, lane, s.start, s.end - s.start)) |b| {
        const lv = rows.laneView(p, lane).?;
        if (lv.auto != null or lv.shape.target != .time) return textOf(v, p, lane, tool, &b.shape, s, buf);
        const n = b.shape.n / 2;
        const last = b.shape.points[b.shape.n - 1].y;
        if (b.shape.n >= 4) return F(buf, "Repeat {d} x", .{n}) catch "";
        return if (last < 0.005) "Stopped" else F(buf, "Speed {d:.0} %", .{last * 100}) catch "";
    };
    return "Drag up or down";
}

fn textOf(v: *const View, p: *const core.Project, lane: Id, tool: Tool, sh: *const Shape, s: Span, buf: []u8) []const u8 {
    const lv: rows.LaneView = (if (lane != none) rows.laneView(p, lane) else null) orelse .{ .id = none, .track = s.index, .on = true, .shape = Shape.forTarget(tool.kind) };
    const b: core.Block = .{ .id = none, .lane = lane, .start = s.start, .length = s.end - s.start, .loop = s.end - s.start, .shape = sh.* };
    const c = rows.blockCur(v, &lv, &b);
    var top: f32 = 0;
    var low: f32 = 1;
    for (sh.points[0..sh.n]) |pt| {
        top = @max(top, pt.y);
        low = @min(low, pt.y);
    }
    if (top - low < 1e-4) return c.text(v, p, top, 0, buf);
    var b1: [48]u8 = undefined;
    var b2: [48]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} … {s}", .{ c.text(v, p, low, 0, &b1), c.text(v, p, top, 0, &b2) }) catch "";
}

const Parts = struct { pill: Rect, body: Rect, menu: Rect };

fn parts(v: *const View, L: Layout, s: Span, w: f32) ?Parts {
    const row = v.trackRow(L, s.index);
    const x0 = @max(v.tickToX(L, s.start), L.lanes.x);
    const x1 = @min(v.tickToX(L, s.end), L.lanes.x + L.lanes.w);
    if (x1 - x0 < 2 or row.y > L.lanes.y + L.lanes.h or row.y + row.h < L.lanes.y + 8) return null;
    // beside the range, never in it: a drag or a right-click inside a selection already has a meaning
    const right = L.lanes.x + L.lanes.w;
    const x = @round(if (x1 + 5 + w <= right) x1 + 5 else if (x0 - 5 - w >= L.lanes.x) x0 - 5 - w else right - w - 3);
    // low in the track: the waveform's middle and the clip's title stay free
    const y = @round(if (row.h >= 52) row.y + row.h - pill_h - 5 else row.y + (row.h - pill_h) / 2);
    const r = Rect{ .x = x, .y = y, .w = w, .h = pill_h };
    return .{ .pill = r, .body = .{ .x = r.x, .y = r.y, .w = r.w - 18, .h = r.h }, .menu = .{ .x = r.x + r.w - 18, .y = r.y, .w = 18, .h = r.h } };
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const s = span(v, p) orelse return;
    const t = &v.tok;
    const tool = toolOn(v, p, s.track);
    var nb: [96]u8 = undefined;
    var vb: [112]u8 = undefined;
    const name = toolName(v, p, tool, &nb);
    const val = valueText(v, p, s, &vb);
    const nw = @min(e.measure(.xs_medium, name), 150);
    const w = 14 + nw + 8 + @max(e.measure(.xs_medium, val), 84) + 8 + 18;
    const q = parts(v, L, s, @ceil(w)) orelse return;
    const kc = toolColor(t, p, tool);
    const live = v.rows.grip.job != null;
    const bg = tk.mix(t.surface_raised, kc, if (live) 0.3 else 0.12) | 0xff000000;
    e.rect(.{ .x = q.pill.x, .y = q.pill.y + 2, .w = q.pill.w, .h = q.pill.h }, tk.rgba(0, 0, 0, 90), pill_h / 2, L.lanes);
    e.rect(q.pill, skin.legibleAt(t, kc, bg, 3), pill_h / 2, L.lanes);
    e.rect(q.pill.inset(1), bg, pill_h / 2 - 1, L.lanes);
    const base = q.pill.y + 12.5;
    rows.fit(e, .xs_medium, name, q.pill.x + 12, base, skin.legibleAt(t, kc, bg, 4.5), nw + 1, L.lanes);
    rows.fit(e, .xs_medium, val, q.pill.x + 12 + nw + 8, base, skin.legibleAt(t, t.text_primary, bg, 4.5), q.menu.x - q.pill.x - 12 - nw - 8, L.lanes);
    e.rect(.{ .x = q.menu.x, .y = q.menu.y + 3, .w = 1, .h = pill_h - 6 }, tk.withAlpha(t.text_dim, 120), 0, L.lanes);
    e.text(.micro, "v", q.menu.x + 6, base - 0.5, skin.legibleAt(t, t.text_secondary, bg, 4.5), L.lanes);
    v.node(.{ .row = .{ .part = .grip, .lane = s.track } }, q.body, L.lanes);
    v.node(.{ .row = .{ .part = .grip_menu, .lane = s.track } }, q.menu, L.lanes);
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, p: *const core.Project, tr: *const core.Track, tid: []const u8) !void {
    const n = v.findNode(.{ .row = .{ .part = .grip, .lane = tr.id } }) orelse return;
    const s = span(v, p) orelse return;
    var ib: [120]u8 = undefined;
    var nb: [96]u8 = undefined;
    var vb: [112]u8 = undefined;
    var xb: [260]u8 = undefined;
    const F = std.fmt.bufPrint;
    try View.put(w, first, filter, .{ .id = try F(&ib, "{s}.handle", .{tid}), .parent = tid, .role = "slider", .name = "Change the selected audio (\u{2325}\u{2191} \u{2325}\u{2193})", .rect = n.rect, .visible = true, .value = try F(&xb, "{{\"tool\":\"{s}\",\"text\":\"{s}\"}}", .{ toolName(v, p, toolOn(v, p, s.track), &nb), valueText(v, p, s, &vb) }), .actions = "[\"drag\"]" });
    const m = v.findNode(.{ .row = .{ .part = .grip_menu, .lane = tr.id } }) orelse return;
    try View.put(w, first, filter, .{ .id = try F(&ib, "{s}.handle.tool", .{tid}), .parent = tid, .role = "button", .name = "What the handle changes", .rect = m.rect, .visible = true, .actions = "[\"click\"]" });
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, p: *const core.Project, part: rows.Part, x: f32, y: f32) void {
    const s = span(v, p) orelse return;
    if (part == .grip_menu) {
        ae.openFor(v, .grip, s.track, x - 60, y + 10);
        return;
    }
    begin(v, p, s);
    v.drag = .{ .row = .{ .grip = .{ .y0 = y, .ly = y } } };
}

pub fn drag(v: *View, d: anytype, y: f32, mods: T.Mods) void {
    const j = &(v.rows.grip.job orelse return);
    if (@abs(y - d.y0) >= 3) j.moved = true;
    j.move = std.math.clamp(j.move - @as(f64, y - d.ly) / travel * @as(f64, if (mods.shift) 0.1 else 1), -1, 1);
    if (mods.shift or mods.cmd) j.fine = true;
    d.ly = y;
}

pub fn release(v: *View) void {
    if (v.rows.grip.job) |*j| j.held = false;
}

/// ⌥↑ ⌥↓: a twenty-fourth of the range (pitch: a semitone, time: the next step).
pub fn nudge(v: *View, p: *const core.Project, up: bool, fine: bool) bool {
    const s = span(v, p) orelse return false;
    if (v.rows.grip.job != null) return true;
    v.drag_serial +%= 1; // each press its own undo step
    begin(v, p, s);
    const j = &v.rows.grip.job.?;
    j.moved = true;
    j.held = false;
    var k: f64 = 1.0 / 24.0;
    if (isTime(p, j)) k = 1.0 / @as(f64, repeats.len - 1);
    if (fine) {
        k /= 10;
        j.fine = true;
    }
    j.move = std.math.clamp(j.move + if (up) k else -k, -1, 1);
    return true;
}

// ------------------------------------------------------------------ choosing the tool

const kinds_first = [_]P.ShapeTarget{ .volume, .pitch, .time, .pan, .filter_cutoff };

/// Items: `addr.owner` none = a kind (`param`), else a lane.
pub fn picks(v: *const View, p: *const core.Project, track: Id, out: []ae.Pick) []ae.Pick {
    var n: usize = 0;
    const i = p.trackIndex(track) orelse return out[0..0];
    const tr = &p.tracks.items[i];
    ae.put(out, &n, .{ .owner = none, .param = 0 }, "The handle changes", true);
    for (kinds_first) |k| ae.put(out, &n, .{ .owner = none, .param = @intFromEnum(k) }, P.moduleName(k), false);
    var buf: [rows.max_rows]rows.Row = undefined;
    var head = false;
    for (rows.rowsOf(v, tr, &buf)) |r| {
        if (r.src == .clip) continue;
        const lv = rows.laneView(p, r.lane) orelse continue;
        if (lv.auto == null and !free(tr, r.lane, &lv.shape)) continue; // repeats through the song
        const listed = lv.auto == null and for (kinds_first) |k| {
            if (laneOf(tr, k) == r.lane) break true;
        } else false;
        if (listed) continue; // the tool above writes to it
        if (!head) ae.put(out, &n, .{ .owner = none, .param = 0 }, "Rows of this track", true);
        head = true;
        var nb: [96]u8 = undefined;
        ae.put(out, &n, .{ .owner = r.lane, .param = 0 }, rows.rowName(v, p, tr, r, &nb), false);
    }
    return out[0..n];
}

pub fn choose(v: *View, a: P.ParamAddr) void {
    v.rows.grip.tool = if (a.owner == none) .{ .kind = @enumFromInt(a.param) } else .{ .lane = a.owner };
}
