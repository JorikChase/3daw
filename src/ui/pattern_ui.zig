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
const patlib = @import("patlib_ui.zig");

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
    if (pads) {
        // D93: a drum rack lists its pads first-pad-first (kick on top, like a channel rack)
        for (0..128) |kk| if (used[kk] and g.n_rows < max_rows) {
            g.rows[g.n_rows] = @intCast(kk);
            g.n_rows += 1;
        };
        return g;
    }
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

/// D93 step-sequencer chips: pattern actions (the row ones act on the selected row), pages and
/// row scrolling when cells would drop below 24 pt, and the pattern library (D94 hook).
pub const StepAct = enum(u8) { rot_l, rot_r, row_l, row_r, fill2, fill4, fill8, clear_row, variation, patterns, page_prev, page_next, rows_up, rows_down };

fn actLabel(a: StepAct, compact: bool) []const u8 {
    return switch (a) {
        .rot_l => if (compact) "«" else "« Rotate",
        .rot_r => if (compact) "»" else "Rotate »",
        .row_l => if (compact) "<" else "< Row",
        .row_r => if (compact) ">" else "Row >",
        .fill2 => "1/2",
        .fill4 => "1/4",
        .fill8 => "1/8",
        .clear_row => if (compact) "Clr" else "Clear",
        .variation => if (compact) "Var" else "Variation",
        .patterns => if (compact) "Lib" else "Patterns",
        .page_prev => "Prev",
        .page_next => "Next",
        .rows_up => "Up",
        .rows_down => "Down",
    };
}

/// Minimum hit size of a cell, chip and row label (D93: at least 24 pt at any window size).
pub const min_hit: f32 = 24;

pub const StepLayout = struct {
    bar: Rect,
    grid: Rect,
    label_w: f32,
    sw: f32,
    rh: f32,
    /// Steps shown per page, the page's first step, rows shown, first row.
    per_page: usize,
    s0: usize,
    rows: usize,
    r0: usize,
    compact: bool,
    lib: ?Rect,
};

pub fn stepLayout(v: *const View, body: Rect, g: *const Grid, z: f32) StepLayout {
    const compact = body.w < 560;
    const bar_h: f32 = min_hit + 4;
    const label_w: f32 = @round(@max(min_hit * 2, (if (compact) @as(f32, 52) else 72) * z));
    // D94: the open list yields width so a bar of steps (up to 16) still fits beside it
    const lib_w: f32 = if (v.pr.pat_lib) @min(libWidth(body.w), @max(180, body.w - label_w - 12 - @as(f32, @floatFromInt(@min(g.steps, 16))) * min_hit)) else 0;
    const gw = body.w - label_w - 12 - lib_w;
    const gh = body.h - bar_h - 6;
    const sw = @max(min_hit, @min(@round(30 * z), @floor(gw / @as(f32, @floatFromInt(g.steps)))));
    var per: usize = @intFromFloat(@max(1, @floor(gw / sw)));
    per = @min(g.steps, per);
    if (per < g.steps and per >= 4) per -= per % 4; // pages by whole beats
    const rh = @max(min_hit, @min(@round(30 * z), @floor(gh / @as(f32, @floatFromInt(@max(g.n_rows, 1))))));
    const rows: usize = @min(g.n_rows, @as(usize, @intFromFloat(@max(1, @floor(gh / rh)))));
    const pages = (g.steps + per - 1) / per;
    const page = @min(v.pr.step_page, @as(u8, @intCast(pages - 1)));
    const r0 = @min(@as(usize, v.pr.step_row0), g.n_rows - rows);
    return .{
        .bar = .{ .x = body.x, .y = body.y, .w = body.w, .h = bar_h },
        .grid = .{ .x = body.x + label_w + 6, .y = body.y + bar_h + 2, .w = @floor(gw), .h = gh },
        .label_w = label_w,
        .sw = sw,
        .rh = rh,
        .per_page = per,
        .s0 = @as(usize, page) * per,
        .rows = rows,
        .r0 = r0,
        .compact = compact,
        .lib = if (lib_w > 0) .{ .x = body.x + body.w - lib_w, .y = body.y + bar_h + 2, .w = lib_w - 4, .h = gh } else null,
    };
}

fn chipRect(x: *f32, y: f32, w: f32) Rect {
    const r = Rect{ .x = x.*, .y = y + 2, .w = w, .h = min_hit };
    x.* += w + 3;
    return r;
}

pub fn drawStepSeq(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    const id = currentClip(v, p);
    var tb: [96]u8 = undefined;
    const title: []const u8 = if (id) |c| blk: {
        const cl = piano.clipOf(p, c) orelse break :blk "";
        break :blk std.fmt.bufPrint(&tb, "{s} · {s}{s}", .{ cl.clip.name.slice(), cl.tr.name.slice(), if (cl.clip.link != M.none) " · linked" else "" }) catch "";
    } else "select a MIDI clip";
    const body = eds.headerPub(v, e, i, r, title);
    eds.bodyBgPub(v, e, i, body);
    // D93: glass looks (Alien Studio) show what is behind a floating area; the cells and chips
    // need a calm, near-opaque ground to stay legible
    if (t.look.aeroOn()) e.rect(body, tk.withAlpha(tk.mix(t.surface_panel, 0xff000000, 0.35), 235), t.radius_sm, body);
    const c = id orelse return drawNoClip(v, e, p, body);
    const g = grid(p, c) orelse return;
    const z = av.tree(v).nodes[i].zoom;
    const SL = stepLayout(v, body, &g, z);
    const cl = piano.clipOf(p, c).?;
    const tcol = tk.fromRgb24(if (cl.clip.color != 0) cl.clip.color else cl.tr.color);
    const nb_ = @import("note_btn.zig");
    // chips: pattern actions, then pages / row scrolling when needed
    {
        var x = SL.bar.x + 4;
        const pages = (g.steps + SL.per_page - 1) / SL.per_page;
        for (std.enums.values(StepAct)) |a| {
            switch (a) {
                .page_prev, .page_next => if (pages <= 1) continue,
                .rows_up, .rows_down => if (SL.rows >= g.n_rows) continue,
                else => {},
            }
            const lab = actLabel(a, SL.compact);
            const w = @max(min_hit, e.measure(.micro, lab) + 12);
            if (x + w > SL.bar.x + SL.bar.w - 2) break;
            const cr = chipRect(&x, SL.bar.y, w);
            const on = (a == .patterns and v.pr.pat_lib);
            const hov = v.hover == .step_act and v.hover.step_act == @intFromEnum(a);
            const row_act = switch (a) {
                .row_l, .row_r, .fill2, .fill4, .fill8, .clear_row => true,
                else => false,
            };
            const dim = row_act and v.pr.step_row == null;
            e.rect(cr, if (on) t.accent else if (hov) t.surface_hover else t.surface_raised, @min(6, cr.h / 3), body);
            e.text(.micro, lab, cr.x + (cr.w - e.measure(.micro, lab)) / 2, cr.y + cr.h / 2 + 3.5, if (dim) t.text_dim else if (on) vw.inkOn(t, t.accent) else t.text_primary, cr);
            v.node(.{ .step_act = @intFromEnum(a) }, cr, body);
        }
        if (pages > 1) {
            var pb: [16]u8 = undefined;
            const s = std.fmt.bufPrint(&pb, "{d}/{d}", .{ SL.s0 / SL.per_page + 1, pages }) catch "";
            if (x + 30 < SL.bar.x + SL.bar.w) e.text(.micro, s, x + 4, SL.bar.y + SL.bar.h / 2 + 3.5, t.text_secondary, body);
        }
    }
    const rel = v.status.playhead - cl.clip.start;
    const play_step: ?usize = if (v.status.playing and rel >= 0 and rel < cl.clip.length) @intCast(@divTrunc(rel, step_ticks)) else null;
    for (g.rows[SL.r0..][0..SL.rows], SL.r0..) |key, row| {
        const y = SL.grid.y + @as(f32, @floatFromInt(row - SL.r0)) * SL.rh;
        var nb: [8]u8 = undefined;
        const lr = Rect{ .x = body.x + 6, .y = y + 1, .w = SL.label_w - 4, .h = SL.rh - 2 };
        const rsel = v.pr.step_row != null and v.pr.step_row.? == key;
        e.rect(lr, if (rsel) tk.mix(t.surface_raised, t.accent, 0.35) else t.surface_raised, @min(6, lr.h / 3), body);
        const pn = padName(cl.tr, key);
        e.text(.micro, pn orelse piano.keyName(key, &nb), lr.x + 6, y + SL.rh / 2 + 3.5, if (rsel) t.text_primary else t.text_secondary, lr);
        v.node(.{ .step_row = @intCast(row) }, lr, body);
        for (SL.s0..@min(g.steps, SL.s0 + SL.per_page)) |s| {
            const x = SL.grid.x + @as(f32, @floatFromInt(s - SL.s0)) * SL.sw;
            const cr = Rect{ .x = x + 1.5, .y = y + 1.5, .w = SL.sw - 3, .h = SL.rh - 3 };
            const nid = noteAt(p, c, key, s);
            const vel: f32 = if (nid) |n| (if (M.findNote(p, n)) |l| p.tracks.items[l.track].notes.items[l.index].velocity else 0.8) else 0.8;
            const cid = cellId(row, s);
            const beat_shade = (s / 4) % 2 == 1;
            nb_.draw_(e, cr, .{
                .color = if (beat_shade and nid == null) tk.mix(nb_.colorOf(v.pr.color_mode, key, vel, tcol), 0xff000000, 0.25) else nb_.colorOf(v.pr.color_mode, key, vel, tcol),
                .velocity = vel,
                .on = nid != null,
                .hover = v.hover == .step_cell and v.hover.step_cell == cid,
                .pressed = v.pressed == .step_cell and v.pressed.step_cell == cid,
                .lit = if (play_step) |ps| (if (ps == s and nid != null) @as(f32, 1) else 0) else 0,
                .focus = t.focus_ring,
                .fill = false,
            }, body);
            v.node(.{ .step_cell = cid }, cr, body);
        }
    }
    // playhead step marker
    if (play_step) |ps| if (ps >= SL.s0 and ps < SL.s0 + SL.per_page) {
        e.rect(.{ .x = SL.grid.x + @as(f32, @floatFromInt(ps - SL.s0)) * SL.sw, .y = SL.grid.y - 3, .w = SL.sw, .h = 2 }, t.accent, 0, body);
    };
    // D94: the genre pattern library list (closed by default; the Patterns chip opens it)
    if (SL.lib) |lr| patlib.draw_(v, e, p, lr, body);
}

/// No MIDI clip yet: the Patterns chip and, when open, the list (a double-click or a drop on
/// a MIDI track makes the clip).
fn drawNoClip(v: *View, e: *draw.Emitter, p: *const core.Project, body: Rect) void {
    const t = &v.tok;
    const lab = actLabel(.patterns, body.w < 560);
    const cr = Rect{ .x = body.x + 4, .y = body.y + 2, .w = @max(min_hit, e.measure(.micro, lab) + 12), .h = min_hit };
    const on = v.pr.pat_lib;
    const hov = v.hover == .step_act and v.hover.step_act == @intFromEnum(StepAct.patterns);
    e.rect(cr, if (on) t.accent else if (hov) t.surface_hover else t.surface_raised, @min(6, cr.h / 3), body);
    e.text(.micro, lab, cr.x + (cr.w - e.measure(.micro, lab)) / 2, cr.y + cr.h / 2 + 3.5, if (on) vw.inkOn(t, t.accent) else t.text_primary, cr);
    v.node(.{ .step_act = @intFromEnum(StepAct.patterns) }, cr, body);
    e.text(.micro, "Select a MIDI clip, or double-click a pattern for a new one", body.x + 8, body.y + min_hit + 22, t.text_dim, body);
    if (v.pr.pat_lib) {
        const lw = libWidth(body.w);
        patlib.draw_(v, e, p, .{ .x = body.x + body.w - lw, .y = body.y + min_hit + 6, .w = lw - 4, .h = body.h - min_hit - 8 }, body);
    }
}

/// Width of the open pattern list beside the step grid.
pub fn libWidth(w: f32) f32 {
    return @max(@min(260, w * 0.4), @min(w, 180));
}

/// D94: open / close the pattern library list (closing stops its audition).
pub fn togglePatterns(v: *View) void {
    v.pr.pat_lib = !v.pr.pat_lib;
    if (!v.pr.pat_lib) patlib.closed(v);
}

/// Run a step action on the current clip (one command each).
pub fn stepAction(v: *View, p: *const core.Project, a: StepAct) void {
    if (a == .patterns) return togglePatterns(v);
    const c = currentClip(v, p) orelse return;
    const g = grid(p, c) orelse return;
    switch (a) {
        .patterns => togglePatterns(v),
        .page_prev => v.pr.step_page -|= 1,
        .page_next => v.pr.step_page +|= 1,
        .rows_up => v.pr.step_row0 -|= 1,
        .rows_down => v.pr.step_row0 = @min(v.pr.step_row0 +| 1, @as(u8, @intCast(g.n_rows -| 1))),
        .rot_l, .rot_r => v.edit(.{ .pattern_edit = .{ .clip = c, .op = .rotate, .step = step_ticks, .steps = if (a == .rot_l) -1 else 1 } }, 0),
        .variation => {
            v.drag_serial +%= 1;
            v.edit(.{ .pattern_edit = .{ .clip = c, .op = .variation, .step = step_ticks, .amount = 0.35, .seed = (@as(u64, v.drag_serial) << 16) ^ c } }, 0);
        },
        .row_l, .row_r, .fill2, .fill4, .fill8, .clear_row => {
            const key = v.pr.step_row orelse return;
            v.edit(.{ .pattern_edit = switch (a) {
                .row_l => .{ .clip = c, .op = .shift_row, .step = step_ticks, .key = key, .steps = -1 },
                .row_r => .{ .clip = c, .op = .shift_row, .step = step_ticks, .key = key, .steps = 1 },
                .fill2 => .{ .clip = c, .op = .fill_row, .step = step_ticks, .key = key, .every = 2 },
                .fill4 => .{ .clip = c, .op = .fill_row, .step = step_ticks, .key = key, .every = 4 },
                .fill8 => .{ .clip = c, .op = .fill_row, .step = step_ticks, .key = key, .every = 8 },
                else => .{ .clip = c, .op = .clear_row, .step = step_ticks, .key = key },
            } }, 0);
        },
    }
}

/// Set one cell on or off (no-op if it already is).
fn setCell(v: *View, p: *const core.Project, c: Id, key: u8, s: usize, on: bool) void {
    if ((noteAt(p, c, key, s) != null) == on) return;
    toggle(v, p, c, key, s);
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
            const on = noteAt(p, c, g.rows[row], s) == null;
            toggle(v, p, c, g.rows[row], s);
            v.pr.step_row = g.rows[row];
            // D93: keep dragging to paint the same state along the row (and across rows)
            v.drag = .{ .step_paint = .{ .on = on, .last = cid } };
            // sound preview of the hit (pad / key on the clip's track)
            if (on) if (piano.clipOf(p, c)) |cl| {
                v.req(.{ .audition = .{ .track = cl.tr.id, .key = g.rows[row], .velocity = 0.8, .on = true } });
                v.req(.{ .audition = .{ .track = cl.tr.id, .key = g.rows[row], .on = false } });
            };
        },
        .step_act => |a| stepAction(v, p, @enumFromInt(a)),
        .step_row => |row| {
            const c = currentClip(v, p) orelse return;
            const g = grid(p, c) orelse return;
            if (row < g.n_rows) v.pr.step_row = g.rows[row];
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

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32) void {
    switch (v.drag) {
        .step_paint => |*d| switch (v.hitTest(x, y)) {
            .step_cell => |cid| if (cid != d.last) {
                d.last = cid;
                const c = currentClip(v, p) orelse return;
                const g = grid(p, c) orelse return;
                const row: usize = cid >> 8;
                const s: usize = cid & 0xff;
                if (row < g.n_rows and s < g.steps) setCell(v, p, c, g.rows[row], s, d.on);
            },
            else => {},
        },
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
            try patlib.writeTree(v, w, first, filter);
            for (std.enums.values(StepAct)) |sa| {
                const n = v.findNode(.{ .step_act = @intFromEnum(sa) }) orelse continue;
                if (g == null) try put(w, first, filter, .{ .id = try F(&idb, "step_seq.act.{s}", .{@tagName(sa)}), .parent = "step_seq", .role = "button", .name = actLabel(sa, false), .rect = n.rect, .visible = true, .actions = "[\"click\"]" });
            }
            const gg = g orelse return;
            for (std.enums.values(StepAct)) |sa| {
                const n = v.findNode(.{ .step_act = @intFromEnum(sa) }) orelse continue;
                try put(w, first, filter, .{ .id = try F(&idb, "step_seq.act.{s}", .{@tagName(sa)}), .parent = "step_seq", .role = "button", .name = actLabel(sa, false), .rect = n.rect, .visible = true, .actions = "[\"click\"]" });
            }
            for (gg.rows[0..gg.n_rows], 0..) |row_key, row| if (v.findNode(.{ .step_row = @intCast(row) })) |n| {
                var rb: [8]u8 = undefined;
                try put(w, first, filter, .{ .id = try F(&idb, "step_seq.row.{d}", .{row_key}), .parent = "step_seq", .role = "button", .name = (if (piano.clipOf(p, gg.clip)) |ccl| padName(ccl.tr, row_key) else null) orelse piano.keyName(row_key, &rb), .rect = n.rect, .visible = true, .extra = if (v.pr.step_row != null and v.pr.step_row.? == row_key) ",\"selected\":true" else "", .actions = "[\"click\"]" });
            };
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
