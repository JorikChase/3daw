//! Patterns + Playlist workspace (D60/D70, R19, A53), clean-room (D2/D6): our own drawing of
//! the pattern workflow on 3DAW's model.
//!   step_seq   a step sequencer that works on **any MIDI clip** (A53): rows are keys (the
//!              keys the clip uses plus a drum row set), columns are 16th steps of the clip;
//!              a click toggles a note there. Linked instances (D69) share the edit.
//!   patterns   the pattern list: one row per MIDI content (a linked group = a pattern, D69;
//!              "FL patterns import as linked clips"), with its instance count; click picks
//!              it for the step sequencer and piano roll, drag onto the playlist places a
//!              linked instance (`duplicate_clip`).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const eds = @import("editors_ui.zig");
const piano = @import("piano_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const M = core.project;
const tpq = core.time.ticks_per_quarter;

pub const step_ticks: core.Tick = @divExact(tpq, 4);
pub const max_steps = 64;
pub const max_rows = 16;
/// Rows a new pattern starts with (GM drum keys: kick, snare, closed hat, open hat).
pub const drum_rows = [_]u8{ 46, 42, 38, 36 };

// ------------------------------------------------------------------ the clip being edited

/// The MIDI clip the step sequencer edits: the piano roll's clip, else the selected MIDI clip,
/// else the selected track's first MIDI clip.
pub fn currentClip(v: *const View, p: *const core.Project) ?Id {
    if (v.pr.clip) |c| if (M.findMidiClip(p, c) != null) return c;
    if (v.pr.sel_clip) |c| if (M.findMidiClip(p, c) != null) return c;
    const ti = p.trackIndex(v.sel_track orelse return null) orelse return null;
    const tr = &p.tracks.items[ti];
    if (tr.midi_clips.items.len > 0) return tr.midi_clips.items[0].id;
    return null;
}

pub const Grid = struct {
    clip: Id,
    rows: [max_rows]u8 = undefined,
    n_rows: usize = 0,
    steps: usize = 16,
    offset: core.Tick = 0,
};

/// Keys (rows, high to low) and step count of clip `id`.
pub fn grid(p: *const core.Project, id: Id) ?Grid {
    const cl = piano.clipOf(p, id) orelse return null;
    var g = Grid{ .clip = id, .offset = cl.clip.offset };
    g.steps = std.math.clamp(@as(usize, @intCast(@divTrunc(cl.clip.length + step_ticks - 1, step_ticks))), 1, max_steps);
    var used: [128]bool = @splat(false);
    // a native drum rack on the track: its pads are the rows (pattern-friendly), else GM drums
    var pads = false;
    if (drumRack(cl.tr)) |dev| for (cl.tr.pads.items) |pd| if (pd.device == dev) {
        used[pd.note] = true;
        pads = true;
    };
    if (!pads) for (drum_rows) |k| {
        used[k] = true;
    };
    const no = piano.notesOf(p, cl.tr, cl.clip);
    for (no.nt.notes.items) |n| if (n.clip == no.key) {
        used[n.key] = true;
    };
    var k: usize = 128;
    while (k > 0 and g.n_rows < max_rows) {
        k -= 1;
        if (used[k]) {
            g.rows[g.n_rows] = @intCast(k);
            g.n_rows += 1;
        }
    }
    return g;
}

/// The track's native drum rack instrument, if it has one.
pub fn drumRack(tr: *const core.Track) ?Id {
    for (tr.devices.items) |d| if (d.kind == .drums and d.instrument) return d.id;
    return null;
}

/// The name of the drum pad on `key` (a named pad of the track's drum rack), else null.
pub fn padName(tr: *const core.Track, key: u8) ?[]const u8 {
    const dev = drumRack(tr) orelse return null;
    for (tr.pads.items) |*pd| if (pd.device == dev and pd.note == key and pd.name.len > 0) return pd.name.slice();
    return null;
}

/// The note starting in step `s` on key `key` of clip `id`, if any.
pub fn noteAt(p: *const core.Project, id: Id, key: u8, s: usize) ?Id {
    const cl = piano.clipOf(p, id) orelse return null;
    const no = piano.notesOf(p, cl.tr, cl.clip);
    const t0 = cl.clip.offset + @as(core.Tick, @intCast(s)) * step_ticks;
    for (no.nt.notes.items) |n| if (n.clip == no.key and n.key == key and n.tick >= t0 and n.tick < t0 + step_ticks) return n.id;
    return null;
}

/// Toggle the step: remove the note starting there, else add a 1-step note (velocity 0.8).
pub fn toggle(v: *View, p: *const core.Project, id: Id, key: u8, s: usize) void {
    if (noteAt(p, id, key, s)) |n| {
        v.edit(.{ .remove_note = .{ .note = n } }, 0);
        return;
    }
    const cl = piano.clipOf(p, id) orelse return;
    v.edit(.{ .add_note = .{ .clip = id, .tick = cl.clip.offset + @as(core.Tick, @intCast(s)) * step_ticks, .length = step_ticks, .key = key, .velocity = 0.8 } }, 0);
    if (v.pr.sel_clip == null) v.pr.sel_clip = id;
}

pub fn cellId(row: usize, step: usize) u32 {
    return @intCast(row << 8 | step);
}

// ------------------------------------------------------------------ step sequencer

pub fn drawStepSeq(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    const id = currentClip(v, p);
    var tb: [96]u8 = undefined;
    const title: []const u8 = if (id) |c| blk: {
        const cl = piano.clipOf(p, c) orelse break :blk "";
        break :blk std.fmt.bufPrint(&tb, "{s} · {s}{s}", .{ cl.clip.name.slice(), cl.tr.name.slice(), if (cl.clip.link != M.none) " · linked" else "" }) catch "";
    } else "select a MIDI clip (any clip works, A53)";
    const body = eds.headerPub(v, e, i, r, title);
    eds.bodyBgPub(v, e, i, body);
    const c = id orelse return;
    const g = grid(p, c) orelse return;
    const z = av.tree(v).nodes[i].zoom;
    const label_w: f32 = @round(64 * z);
    const rh: f32 = @round(@max(14, @min(26, (body.h - 12) / @as(f32, @floatFromInt(@max(g.n_rows, 1))))) * z);
    const avail = body.w - label_w - 16;
    const sw: f32 = @max(8, @min(@round(26 * z), @floor(avail / @as(f32, @floatFromInt(g.steps)))));
    const cl = piano.clipOf(p, c).?;
    const tcol = tk.fromRgb24(if (cl.clip.color != 0) cl.clip.color else cl.tr.color);
    for (g.rows[0..g.n_rows], 0..) |key, row| {
        const y = body.y + 6 + @as(f32, @floatFromInt(row)) * rh;
        if (y + rh > body.y + body.h) break;
        var nb: [8]u8 = undefined;
        e.rect(.{ .x = body.x + 6, .y = y + 1, .w = label_w - 8, .h = rh - 2 }, t.surface_raised, t.radius_sm, body);
        const pn = padName(cl.tr, key);
        e.text(.micro, pn orelse piano.keyName(key, &nb), body.x + 12, y + rh / 2 + 3.5, t.text_secondary, .{ .x = body.x, .y = y, .w = label_w - 4, .h = rh });
        for (0..g.steps) |s| {
            const x = body.x + label_w + @as(f32, @floatFromInt(s)) * sw;
            const cr = Rect{ .x = x + 1, .y = y + 1, .w = sw - 2, .h = rh - 2 };
            const on = noteAt(p, c, key, s) != null;
            // groups of four steps alternate (R19 §3.5 step.odd / step.even)
            const base = if ((s / 4) % 2 == 0) t.surface_raised else tk.mix(t.surface_raised, t.surface_panel, 0.5);
            e.rect(cr, if (on) tcol else base, t.radius_sm, body);
            if (on) e.rect(.{ .x = cr.x + 2, .y = cr.y + 2, .w = cr.w - 4, .h = 2 }, tk.withAlpha(tk.rgba(255, 255, 255, 255), 90), 1, cr);
            v.node(.{ .step_cell = cellId(row, s) }, cr, body);
        }
    }
    // playhead step
    const rel = v.status.playhead - cl.clip.start;
    if (v.status.playing and rel >= 0 and rel < cl.clip.length) {
        const s: usize = @intCast(@divTrunc(rel, step_ticks));
        if (s < g.steps) e.rect(.{ .x = body.x + label_w + @as(f32, @floatFromInt(s)) * sw, .y = body.y + 2, .w = sw, .h = 2 }, t.accent, 0, body);
    }
}

// ------------------------------------------------------------------ pattern list

pub const Pattern = struct { key: Id, first: Id, track: Id, count: u32 };

/// Distinct MIDI contents (link groups), in track order.
pub fn patterns(p: *const core.Project, out: []Pattern) []Pattern {
    var n: usize = 0;
    for (p.tracks.items) |*tr| for (tr.midi_clips.items) |*c| {
        const key = M.contentKey(c.link, c.id);
        var found = false;
        for (out[0..n]) |*pt| if (pt.key == key) {
            pt.count += 1;
            found = true;
        };
        if (!found and n < out.len) {
            out[n] = .{ .key = key, .first = c.id, .track = tr.id, .count = 1 };
            n += 1;
        }
    };
    return out[0..n];
}

pub fn drawPatterns(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    const body = eds.headerPub(v, e, i, r, "drag onto the playlist");
    eds.bodyBgPub(v, e, i, body);
    var buf: [256]Pattern = undefined;
    const list = patterns(p, &buf);
    const rh = @round(20 * av.tree(v).nodes[i].zoom);
    const cur = currentClip(v, p);
    const cur_key: Id = if (cur) |c| blk: {
        const cl = piano.clipOf(p, c) orelse break :blk M.none;
        break :blk M.contentKey(cl.clip.link, cl.clip.id);
    } else M.none;
    if (list.len == 0) {
        eds.notePub(v, e, body, "No patterns yet: add a MIDI clip (+ MIDI).");
        return;
    }
    for (list, 0..) |pt, k| {
        const y = body.y + 4 + @as(f32, @floatFromInt(k)) * rh;
        if (y + rh > body.y + body.h) break;
        const rr = Rect{ .x = body.x + 4, .y = y, .w = body.w - 8, .h = rh - 1 };
        const cl = piano.clipOf(p, pt.first) orelse continue;
        if (pt.key == cur_key) e.rect(rr, t.surface_hover, t.radius_sm, body);
        e.rect(.{ .x = rr.x + 4, .y = rr.y + 5, .w = 8, .h = rr.h - 10 }, tk.fromRgb24(if (cl.clip.color != 0) cl.clip.color else cl.tr.color), 2, rr);
        var nb: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "{s}", .{cl.clip.name.slice()}) catch "";
        e.text(.xs_medium, if (name.len > 0) name else "Pattern", rr.x + 18, rr.y + rh / 2 + 3.5, t.text_primary, rr);
        var cb: [32]u8 = undefined;
        const cnt = std.fmt.bufPrint(&cb, "×{d}", .{pt.count}) catch "";
        e.text(.micro, cnt, rr.x + rr.w - e.measure(.micro, cnt) - 6, rr.y + rh / 2 + 3, t.text_dim, rr);
        v.node(.{ .pattern_row = @intCast(k) }, rr, body);
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u8) void {
    switch (target) {
        .step_cell => |cid| {
            const c = currentClip(v, p) orelse return;
            const g = grid(p, c) orelse return;
            const row: usize = cid >> 8;
            const s: usize = cid & 0xff;
            if (row >= g.n_rows or s >= g.steps) return;
            toggle(v, p, c, g.rows[row], s);
        },
        .pattern_row => |k| {
            var buf: [256]Pattern = undefined;
            const list = patterns(p, &buf);
            if (k >= list.len) return;
            const pt = list[k];
            v.pr.sel_clip = pt.first;
            v.sel_track = pt.track;
            if (clicks >= 2) {
                piano.open(v, p, pt.first);
                return;
            }
            v.pr.clip = pt.first;
            v.drag = .{ .pattern_drag = .{ .clip = pt.first, .x0 = x, .y0 = y, .dragging = false } };
        },
        else => {},
    }
}

pub fn pointerDrag(v: *View, x: f32, y: f32) void {
    switch (v.drag) {
        .pattern_drag => |*d| if (@abs(x - d.x0) + @abs(y - d.y0) > 4) {
            d.dragging = true;
        },
        else => {},
    }
}

/// Drop a pattern on the playlist: a linked instance at the drop point (D69).
pub fn pointerUp(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    switch (v.drag) {
        .pattern_drag => |d| {
            if (!d.dragging or !L.lanes.contains(x, y)) return;
            const ti = v.trackAtY(L, p, y) orelse return;
            const tr = &p.tracks.items[ti];
            if (tr.kind != .midi) return;
            v.edit(.{ .duplicate_clip = .{ .clip = d.clip, .start = @max(0, v.snap(v.xToTick(L, x), .{})), .track = tr.id, .linked = true } }, 0);
        },
        else => {},
    }
}

// ------------------------------------------------------------------ MCP tree

/// `body`: the area below its header (the editor's own node gets these bounds; polish-2: it was
/// listed visible with size 0).
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, ed: at.Editor, area_id: []const u8, body: Rect) !void {
    const put = View.put;
    const F = std.fmt.bufPrint;
    const p = v.project orelse return;
    var idb: [96]u8 = undefined;
    var vb: [160]u8 = undefined;
    switch (ed) {
        .step_seq => {
            const c = currentClip(v, p);
            const g = if (c) |cc| grid(p, cc) else null;
            try put(w, first, filter, .{ .id = "step_seq", .parent = area_id, .role = "grid", .name = "Step sequencer", .rect = body, .visible = body.w > 0 and body.h > 0, .value = try F(&vb, "{{\"clip\":{d},\"rows\":{d},\"steps\":{d}}}", .{ c orelse 0, if (g) |gg| gg.n_rows else 0, if (g) |gg| gg.steps else 0 }) });
            const gg = g orelse return;
            for (gg.rows[0..gg.n_rows], 0..) |key, row| for (0..gg.steps) |s| {
                const n = v.findNode(.{ .step_cell = cellId(row, s) }) orelse continue;
                var nb: [8]u8 = undefined;
                var xb: [64]u8 = undefined;
                try put(w, first, filter, .{ .id = try F(&idb, "step_seq.cell.{d}.{d}", .{ key, s }), .parent = "step_seq", .role = "toggle", .name = piano.keyName(key, &nb), .rect = n.rect, .visible = true, .extra = try F(&xb, ",\"checked\":{}", .{noteAt(p, gg.clip, key, s) != null}), .actions = "[\"click\"]" });
            };
        },
        .patterns => {
            var buf: [256]Pattern = undefined;
            for (patterns(p, &buf), 0..) |pt, k| {
                const n = v.findNode(.{ .pattern_row = @intCast(k) }) orelse continue;
                const cl = piano.clipOf(p, pt.first) orelse continue;
                try put(w, first, filter, .{ .id = try F(&idb, "patterns.item.{d}", .{k}), .parent = area_id, .role = "option", .name = cl.clip.name.slice(), .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"clip\":{d},\"instances\":{d},\"track\":{d}}}", .{ pt.first, pt.count, pt.track }), .actions = "[\"click\",\"double_click\",\"drag\"]" });
            }
        },
        else => {},
    }
}
