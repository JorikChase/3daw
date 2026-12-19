//! Session view (D75): a clip-slot grid per track, scenes, launch / stop / record buttons, a
//! launch-settings inspector. Clean-room (D2/D6): the layout follows a Live-style clip launcher
//! (track columns, scene rows, scene launchers on the right, stop buttons under the grid), drawn
//! with 3DAW's own tokens so every look (Classic, Console, …) styles it.
//!
//! What a click does (launching is a transport request, not an undo step):
//! - slot ▶ (clip):        launch it (its mode / quantisation); release ends gate / repeat
//! - slot ■ (empty):       stop the track's clip (Live's slot stop button)
//! - slot ● (armed track): record into the slot; press again to finish on the next line
//! - slot body:            select (the inspector shows its launch settings); drag = move to
//!                         another slot (⌥ = copy); double-click an empty MIDI slot = new clip,
//!                         a MIDI clip = open it in the piano roll
//! - scene ▶:              launch the scene's row;  track ■ (under the grid): stop the track
//! - header:               global quantisation, capture to the arrangement, back to arrangement
//! Keys (with the session focused): ⏎ launches the selected clip, ⌫ deletes it, ⌘D duplicates
//! the selected clip's scene, ⌘I inserts a scene below it, ⇧⌘M inserts a one-bar MIDI clip in
//! an empty slot of a MIDI track (Live's keys).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const at = @import("area_tree.zig");
const av = @import("areas_view.zig");
const piano = @import("piano_ui.zig");

const View = vw.View;
const Rect = draw.Rect;
const Id = core.Id;
const S = core.project.session;
const none = core.project.none;
const tpq = core.time.ticks_per_quarter;

pub const strip_w: f32 = 93; // R18: measured strip width
pub const scene_w: f32 = 103;
pub const slot_h: f32 = 22;
const head_h: f32 = 22;
const bar_h: f32 = 26;
const insp_h: f32 = 52;
const max_cols = 128;

/// Header and inspector controls (`sess_ctl` targets).
pub const Ctl = enum(u8) { back, quant, capture, add_scene, stop_all, mode, launch_quant, legato, loop, follow, follow_a, follow_b, chance, after };

pub const State = struct {
    /// Selected session clip (inspector) and selected slot (track index << 16 | scene index).
    sel: Id = 0,
    sel_slot: u32 = std.math.maxInt(u32),
    /// Keys go to the session (the last pointer press was in it).
    focus: bool = false,
    /// ⇧⌘M / a browser drop just made the selected slot's clip: select it when it is drawn.
    pending_sel: bool = false,
    /// First scene row shown.
    scroll: f32 = 0,
    // grid geometry of the last frame (drop targets)
    grid: Rect = .{},
    col_x: f32 = 0,
    row_y: f32 = 0,
    sw: f32 = strip_w,
    sh: f32 = slot_h,
    first_row: usize = 0,
    n_rows: usize = 0,
    cols: [max_cols]u16 = undefined,
    n_cols: usize = 0,
};

pub fn pack(track: usize, scene: usize) u32 {
    return @as(u32, @intCast(track)) << 16 | @as(u32, @intCast(scene));
}

pub fn unpack(x: u32) struct { track: usize, scene: usize } {
    return .{ .track = x >> 16, .scene = x & 0xffff };
}

fn clipName(p: *const core.Project, id: Id) []const u8 {
    return switch (core.project.findAnyClip(p, id) orelse return "") {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].name.slice(),
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].name.slice(),
    };
}

fn clipColor(p: *const core.Project, id: Id, track: *const core.Track) u32 {
    const c = switch (core.project.findAnyClip(p, id) orelse return track.color) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].color,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].color,
    };
    return if (c == 0) track.color else c;
}

fn meter(v: *const View, ti: usize) T.Meter {
    return if (ti < v.status.meters.len) v.status.meters[ti] else .{};
}

/// On-beat blink for queued things (tempo-synced: on for the first half of each beat).
fn blinkOn(v: *const View) bool {
    return @mod(@divFloor(v.status.playhead, @divExact(tpq, 2)), 2) == 0 or !v.status.playing;
}

pub fn quantLabel(q: S.Quant) []const u8 {
    return switch (q) {
        .global => "Global",
        .none => "None",
        .bars_8 => "8 Bars",
        .bars_4 => "4 Bars",
        .bars_2 => "2 Bars",
        .bar_1 => "1 Bar",
        .half => "1/2",
        .quarter => "1/4",
        .eighth => "1/8",
        .sixteenth => "1/16",
        .thirtysecond => "1/32",
    };
}

fn nextEnum(comptime E: type, x: E, skip_first: bool) E {
    const fields = @typeInfo(E).@"enum".fields;
    const i: usize = @intFromEnum(x);
    var n = (i + 1) % fields.len;
    if (skip_first and n == 0) n = 1;
    return @enumFromInt(n);
}

// ------------------------------------------------------------------ draw

pub fn draw_(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const eds = @import("editors_ui.zig");
    const t = &v.tok;
    const body = eds.headerPub(v, e, i, r, "Session");
    eds.bodyBgPub(v, e, i, body);
    v.node(.{ .session_slot = i }, body, body);
    const st = &v.sess;
    const zoom = av.tree(v).nodes[i].zoom;
    st.sw = @round(strip_w * zoom);
    st.sh = @round(slot_h * zoom);

    // ---- toolbar: quantisation, capture, back to arrangement
    const bar = Rect{ .x = body.x, .y = body.y, .w = body.w, .h = bar_h };
    var bx = bar.x + 8;
    {
        var qb: [24]u8 = undefined;
        const ql = std.fmt.bufPrint(&qb, "Quant {s}", .{quantLabel(p.launch_quant)}) catch "Quant";
        const w = @round(e.measure(.micro, ql)) + 16;
        const qr = Rect{ .x = bx, .y = bar.y + 5, .w = w, .h = 16 };
        v.button(e, qr, ql, false, t.accent, body);
        v.node(.{ .sess_ctl = @intFromEnum(Ctl.quant) }, qr, body);
        bx += w + 6;
    }
    {
        const cr = Rect{ .x = bx, .y = bar.y + 5, .w = 70, .h = 16 };
        v.button(e, cr, "Capture", v.status.session_capture, t.state_record, body);
        v.node(.{ .sess_ctl = @intFromEnum(Ctl.capture) }, cr, body);
        bx += 76;
    }
    var on_session = false;
    for (v.status.meters) |m| on_session = on_session or m.sess.on;
    {
        const br = Rect{ .x = bx, .y = bar.y + 5, .w = 128, .h = 16 };
        v.button(e, br, "Back to Arrangement", on_session, t.accent, body);
        v.node(.{ .sess_ctl = @intFromEnum(Ctl.back) }, br, body);
    }

    if (st.pending_sel and st.sel_slot != std.math.maxInt(u32)) { // ⇧⌘M: the new clip is selected
        const s = unpack(st.sel_slot);
        if (s.track < p.tracks.items.len and s.scene < p.scenes.items.len) {
            const id = S.slotClipId(p, s.track, p.scenes.items[s.scene].id);
            if (id != none) {
                st.sel = id;
                st.pending_sel = false;
            }
        } else st.pending_sel = false;
    }
    // ---- grid
    const insp = if (st.sel != 0 and S.slotOf(p, st.sel) != null) insp_h else 0;
    const grid = Rect{ .x = body.x, .y = bar.y + bar_h, .w = body.w, .h = @max(0, body.h - bar_h - insp) };
    st.grid = grid;
    const sw = st.sw;
    const sh = st.sh;
    const scene_x = grid.x + grid.w - scene_w - 4;
    const cols_clip = Rect{ .x = grid.x, .y = grid.y, .w = @max(0, scene_x - grid.x - 2), .h = grid.h };
    const top = grid.y + 2;
    st.col_x = grid.x + 4;
    st.row_y = top + head_h + 2;
    const stop_y = grid.y + grid.h - sh - 2;
    const rows_fit: usize = @intFromFloat(@max(0, @floor((stop_y - st.row_y - 2) / sh)));
    const n_scenes = p.scenes.items.len;
    st.first_row = @min(@as(usize, @intFromFloat(@max(0, st.scroll))), if (n_scenes > rows_fit) n_scenes - rows_fit else 0);
    st.scroll = @floatFromInt(st.first_row);
    st.n_rows = @min(rows_fit, n_scenes -| st.first_row);

    st.n_cols = 0;
    var x = st.col_x;
    for (p.tracks.items, 0..) |*tr, ti| {
        if (tr.role != .normal) continue;
        if (st.n_cols == max_cols or x > scene_x) break;
        st.cols[st.n_cols] = @intCast(ti);
        st.n_cols += 1;
        column(v, e, p, tr, ti, x, top, stop_y, cols_clip);
        x += sw + 1;
    }
    if (st.n_cols == 0) e.text(.xs_medium, "No tracks yet: add an audio or MIDI track.", grid.x + 14, st.row_y + 14, t.text_dim, cols_clip);

    // ---- scene column (right): launch buttons, + Scene, Stop All
    if (scene_x > grid.x) {
        const sc = Rect{ .x = scene_x, .y = grid.y, .w = scene_w, .h = grid.h };
        e.rect(.{ .x = scene_x, .y = top, .w = scene_w, .h = head_h }, t.surface_raised, 0, sc);
        e.text(.micro, "Scenes", scene_x + 6, top + 14.5, t.text_secondary, sc);
        for (0..st.n_rows) |k| {
            const si = st.first_row + k;
            const sr = Rect{ .x = scene_x, .y = st.row_y + @as(f32, @floatFromInt(k)) * sh, .w = scene_w, .h = sh - 1 };
            const scn = p.scenes.items[si];
            const base = if (scn.color != 0) tk.mix(tk.fromRgb24(scn.color), t.surface_inset, 0.5) else t.surface_inset;
            e.rect(sr, base, 0, sc);
            e.triangle(.{ .x = sr.x + 6, .y = sr.y + sh / 2 - 4.5, .w = 8, .h = 9 }, t.text_secondary, sc);
            vw.textFit(e, .micro, scn.name.slice(), sr.x + 20, sr.y + sh / 2 + 3.5, t.text_primary, scene_w - 24, sr);
            v.node(.{ .sess_scene = @intCast(si) }, sr, sc);
        }
        const ay = st.row_y + @as(f32, @floatFromInt(st.n_rows)) * sh + 2;
        if (ay + 16 < stop_y) {
            const ar = Rect{ .x = scene_x, .y = ay, .w = scene_w, .h = 16 };
            v.button(e, ar, "+ Scene", false, t.accent, sc);
            v.node(.{ .sess_ctl = @intFromEnum(Ctl.add_scene) }, ar, sc);
        }
        const sar = Rect{ .x = scene_x, .y = stop_y, .w = scene_w, .h = sh - 1 };
        v.button(e, sar, "Stop All", false, t.accent, sc);
        v.node(.{ .sess_ctl = @intFromEnum(Ctl.stop_all) }, sar, sc);
    }

    if (insp > 0) inspector(v, e, p, .{ .x = body.x, .y = body.y + body.h - insp, .w = body.w, .h = insp });
}

fn column(v: *View, e: *draw.Emitter, p: *const core.Project, tr: *const core.Track, ti: usize, x: f32, top: f32, stop_y: f32, clip: Rect) void {
    const t = &v.tok;
    const st = &v.sess;
    const sw = st.sw;
    const sh = st.sh;
    const m = meter(v, ti).sess;
    const col = Rect{ .x = x, .y = top, .w = sw, .h = stop_y + sh - top };
    // track title
    const tc = tk.fromRgb24(tr.color);
    e.rect(.{ .x = x, .y = top, .w = sw, .h = head_h }, tk.mix(tc, t.surface_raised, 0.6), 0, clip);
    e.rect(.{ .x = x, .y = top, .w = sw, .h = 3 }, tc, 0, clip);
    vw.textFit(e, .micro, tr.name.slice(), x + 6, top + 15, t.text_primary, sw - 10, .{ .x = x, .y = top, .w = sw - 4, .h = head_h });
    { // D121: the title drags to reorder
        const tr_r = Rect{ .x = x, .y = top, .w = sw, .h = head_h };
        v.node(.{ .strip_title = tr.id }, tr_r, clip);
        @import("trackorg_ui.zig").addStrip(v, tr.id, tr_r, .session);
    }
    if (m.on) e.rect(.{ .x = x + sw - 9, .y = top + 8, .w = 5, .h = 5 }, t.state_play, 2.5, clip); // follows the session
    const armed = tr.arm;
    const rec_here = v.status.slot_rec_track == tr.id;
    for (0..st.n_rows) |k| {
        const si = st.first_row + k;
        const scene = p.scenes.items[si];
        const y = st.row_y + @as(f32, @floatFromInt(k)) * sh;
        const sr = Rect{ .x = x, .y = y, .w = sw, .h = sh - 1 };
        const cid = S.slotClipId(p, ti, scene.id);
        const selected = st.sel_slot == pack(ti, si);
        const btn = Rect{ .x = x + 3, .y = y + (sh - 1 - 14) / 2, .w = 14, .h = 14 };
        if (cid != none) {
            const cc = tk.fromRgb24(clipColor(p, cid, tr));
            const playing = m.clip == cid;
            const queued = m.queued == cid;
            e.rect(sr, tk.mix(cc, t.surface_inset, if (playing) 0.1 else 0.35), 0, clip);
            if (playing) e.rect(.{ .x = sr.x, .y = sr.y + sr.h - 3, .w = sr.w * std.math.clamp(m.phase, 0, 1), .h = 3 }, t.state_play, 0, clip);
            const tri = if (playing) t.state_play else if (queued and blinkOn(v)) t.state_play else tk.mix(t.text_primary, cc, 0.3);
            e.rect(btn, tk.withAlpha(t.surface_inset, 120), 2, clip);
            e.triangle(.{ .x = btn.x + 4, .y = btn.y + 3, .w = 7, .h = 8 }, tri, clip);
            vw.textFit(e, .micro, clipName(p, cid), x + 21, y + sh / 2 + 3.5, t.text_primary, sw - 24, .{ .x = x, .y = y, .w = sw - 2, .h = sh });
        } else {
            e.rect(sr, t.surface_inset, 0, clip);
            const rec = rec_here and v.status.slot_rec_scene == scene.id;
            if (armed or rec) {
                const c = if (rec and blinkOn(v)) t.state_record else tk.mix(t.state_record, t.surface_inset, 0.45);
                e.rect(.{ .x = btn.x + 3, .y = btn.y + 3, .w = 8, .h = 8 }, c, 4, clip);
            } else e.rect(.{ .x = btn.x + 4, .y = btn.y + 4, .w = 6, .h = 6 }, t.surface_raised, 0, clip);
        }
        @import("collab_ui.zig").emitSlot(v, e, p, ti, scene.id, cid, sr, clip);
        if (selected) e.rect(.{ .x = sr.x, .y = sr.y, .w = sr.w, .h = 1 }, t.accent, 0, clip);
        if (selected) e.rect(.{ .x = sr.x, .y = sr.y + sr.h - 1, .w = sr.w, .h = 1 }, t.accent, 0, clip);
        v.node(.{ .sess_slot = pack(ti, si) }, sr, clip);
        v.node(.{ .sess_launch = pack(ti, si) }, btn, clip);
    }
    // clip stop button
    const sr = Rect{ .x = x, .y = stop_y, .w = sw, .h = sh - 1 };
    e.rect(sr, t.surface_raised, 0, clip);
    const stop_c = if (m.queued_stop and blinkOn(v)) t.accent else if (m.clip != 0) t.text_primary else t.text_dim;
    e.rect(.{ .x = sr.x + sw / 2 - 4, .y = sr.y + sh / 2 - 4.5, .w = 8, .h = 8 }, stop_c, 1, clip);
    v.node(.{ .sess_stop = @intCast(ti) }, sr, clip);
    _ = col;
}

fn inspector(v: *View, e: *draw.Emitter, p: *const core.Project, r: Rect) void {
    const t = &v.tok;
    const l = S.launchOf(p, v.sess.sel) orelse return;
    e.rect(r, t.surface_raised, 0, r);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, t.line_divider, 0, r);
    vw.textFit(e, .xs_medium, clipName(p, v.sess.sel), r.x + 10, r.y + 16, t.text_primary, 160, r);
    e.text(.micro, "Launch", r.x + 10, r.y + 38, t.text_dim, r);
    var x = r.x + 60;
    const y = r.y + 26;
    const item = struct {
        fn f(vv: *View, ee: *draw.Emitter, xx: *f32, yy: f32, rr: Rect, label: []const u8, on: bool, which: Ctl) void {
            const w = @round(ee.measure(.micro, label)) + 14;
            const br = Rect{ .x = xx.*, .y = yy, .w = w, .h = 16 };
            vv.button(ee, br, label, on, vv.tok.accent, rr);
            vv.node(.{ .sess_ctl = @intFromEnum(which) }, br, rr);
            xx.* += w + 4;
        }
    }.f;
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    var b3: [24]u8 = undefined;
    var b4: [24]u8 = undefined;
    var b5: [24]u8 = undefined;
    var b6: [24]u8 = undefined;
    item(v, e, &x, y, r, std.fmt.bufPrint(&b1, "Mode {s}", .{@tagName(l.mode)}) catch "", false, .mode);
    item(v, e, &x, y, r, std.fmt.bufPrint(&b2, "Quant {s}", .{quantLabel(l.quant)}) catch "", false, .launch_quant);
    item(v, e, &x, y, r, "Legato", l.legato, .legato);
    item(v, e, &x, y, r, "Loop", l.loop, .loop);
    x += 8;
    item(v, e, &x, y, r, "Follow", l.follow.on, .follow);
    item(v, e, &x, y, r, std.fmt.bufPrint(&b3, "A {s}", .{@tagName(l.follow.a)}) catch "", false, .follow_a);
    item(v, e, &x, y, r, std.fmt.bufPrint(&b4, "B {s}", .{@tagName(l.follow.b)}) catch "", false, .follow_b);
    item(v, e, &x, y, r, std.fmt.bufPrint(&b5, "A {d}%", .{l.follow.chance_a}) catch "", false, .chance);
    item(v, e, &x, y, r, std.fmt.bufPrint(&b6, "after {d}×", .{l.follow.count}) catch "", false, .after);
}

// ------------------------------------------------------------------ input

fn select(v: *View, p: *const core.Project, ti: usize, si: usize) Id {
    v.sess.sel_slot = pack(ti, si);
    v.sess.focus = true;
    v.sess.pending_sel = false;
    const id = S.slotClipId(p, ti, p.scenes.items[si].id);
    v.sess.sel = id;
    v.sel_track = p.tracks.items[ti].id;
    return id;
}

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    switch (target) {
        .sess_launch => |k| {
            const s = unpack(k);
            if (s.track >= p.tracks.items.len or s.scene >= p.scenes.items.len) return true;
            const tr = &p.tracks.items[s.track];
            const scene = p.scenes.items[s.scene].id;
            const id = select(v, p, s.track, s.scene);
            if (id != none) {
                v.req(.{ .session = .{ .launch = .{ .clip = id } } });
                v.drag = .{ .sess_clip = .{ .clip = id, .x0 = x, .y0 = y, .held = true } };
            } else if (tr.arm or v.status.slot_rec_track == tr.id) {
                v.req(.{ .session = .{ .slot_record = .{ .track = tr.id, .scene = scene } } });
            } else v.req(.{ .session = .{ .stop_track = tr.id } });
            return true;
        },
        .sess_slot => |k| {
            const s = unpack(k);
            if (s.track >= p.tracks.items.len or s.scene >= p.scenes.items.len) return true;
            const tr = &p.tracks.items[s.track];
            const id = select(v, p, s.track, s.scene);
            if (clicks >= 2) {
                if (id == none and tr.kind == .midi) {
                    v.edit(.{ .add_session_clip = .{ .track = tr.id, .scene = p.scenes.items[s.scene].id, .length = tpq * @as(core.Tick, p.beats_per_bar) } }, 0); // one bar
                    v.sess.pending_sel = true; // selected once it exists, as in Live (⏎ launches it)
                } else if (id != none and tr.kind == .midi) piano.open(v, p, id);
                return true;
            }
            if (id != none) v.drag = .{ .sess_clip = .{ .clip = id, .x0 = x, .y0 = y, .held = false, .copy = mods.alt } };
            return true;
        },
        .sess_stop => |ti| {
            if (ti < p.tracks.items.len) v.req(.{ .session = .{ .stop_track = p.tracks.items[ti].id } });
            v.sess.focus = true;
            return true;
        },
        .sess_scene => |si| {
            if (si < p.scenes.items.len) v.req(.{ .session = .{ .scene = p.scenes.items[si].id } });
            v.sess.focus = true;
            return true;
        },
        .sess_ctl => |c| {
            ctl(v, p, @enumFromInt(c), mods);
            v.sess.focus = true;
            return true;
        },
        .session_slot => {
            v.sess.focus = true;
            return false;
        },
        else => {
            v.sess.focus = false;
            return false;
        },
    }
}

fn ctl(v: *View, p: *const core.Project, c: Ctl, mods: T.Mods) void {
    switch (c) {
        .back => v.req(.{ .session = .back_to_arrangement }),
        .quant => v.edit(.{ .set_launch_quant = .{ .quant = if (mods.shift) prevQuant(p.launch_quant) else nextEnum(S.Quant, p.launch_quant, true) } }, 0),
        .capture => v.req(.{ .session = .{ .capture = !v.status.session_capture } }),
        .add_scene => v.edit(.{ .add_scene = .{} }, 0),
        .stop_all => v.req(.{ .session = .stop_all }),
        else => {
            var l = S.launchOf(p, v.sess.sel) orelse return;
            switch (c) {
                .mode => l.mode = nextEnum(S.LaunchMode, l.mode, false),
                .launch_quant => l.quant = nextEnum(S.Quant, l.quant, false),
                .legato => l.legato = !l.legato,
                .loop => l.loop = !l.loop,
                .follow => l.follow.on = !l.follow.on,
                .follow_a => l.follow.a = nextEnum(S.FollowAct, l.follow.a, false),
                .follow_b => l.follow.b = nextEnum(S.FollowAct, l.follow.b, false),
                .chance => l.follow.chance_a = if (l.follow.chance_a <= 25) 100 else l.follow.chance_a - 25,
                .after => l.follow.count = if (l.follow.count >= 8) 1 else l.follow.count * 2,
                else => {},
            }
            v.edit(.{ .set_clip_launch = .{ .clip = v.sess.sel, .launch = l } }, 0);
        },
    }
}

fn prevQuant(q: S.Quant) S.Quant {
    const i: u8 = @intFromEnum(q);
    return if (i <= 1) .thirtysecond else @enumFromInt(i - 1);
}

pub fn pointerDrag(v: *View, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .sess_clip => |*d| {
            d.copy = mods.alt; // ⌥ switches move ⇄ copy during the drag (Live); the cursor shows it
            if (!d.held and @abs(x - d.x0) + @abs(y - d.y0) > 4) d.dragging = true;
        },
        else => {},
    }
}

/// The slot under (x, y) in the last frame's grid.
fn slotAt(v: *const View, x: f32, y: f32) ?struct { col: usize, row: usize } {
    const st = &v.sess;
    if (y < st.row_y or x < st.col_x) return null;
    const col: usize = @intFromFloat(@floor((x - st.col_x) / (st.sw + 1)));
    const row: usize = @intFromFloat(@floor((y - st.row_y) / st.sh));
    if (col >= st.n_cols or row >= st.n_rows) return null;
    return .{ .col = col, .row = st.first_row + row };
}

pub fn pointerUp(v: *View, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .sess_clip => |d| {
            if (d.held) {
                v.req(.{ .session = .{ .launch = .{ .clip = d.clip, .release = true } } });
                return;
            }
            if (!d.dragging) return;
            const s = slotAt(v, x, y) orelse return;
            const ti = v.sess.cols[s.col];
            const is_midi = (core.project.findAnyClip(p, d.clip) orelse return) == .midi;
            if (is_midi != (p.tracks.items[ti].kind == .midi)) return; // kinds stay on their tracks
            const occupant = S.slotClipId(p, ti, p.scenes.items[s.row].id);
            if (occupant != none) return; // the slot is taken (the clip itself: nothing to do)
            v.edit(.{ .set_clip_slot = .{ .clip = d.clip, .track = p.tracks.items[ti].id, .scene = p.scenes.items[s.row].id, .copy = mods.alt } }, 0); // Live: ⌥ held at the release copies (press / let go mid-drag to switch)
            v.sess.sel_slot = pack(ti, s.row);
        },
        else => {},
    }
}

/// Live: ←/→/↑/↓ move the slot selection across tracks and scenes (from none: the first slot).
fn stepSlot(v: *View, p: *const core.Project, key: T.Key) void {
    const st = &v.sess;
    if (st.n_cols == 0 or p.scenes.items.len == 0) return;
    var col: usize = 0;
    var row: usize = 0;
    if (st.sel_slot != std.math.maxInt(u32)) {
        const s = unpack(st.sel_slot);
        row = @min(s.scene, p.scenes.items.len - 1);
        col = for (st.cols[0..st.n_cols], 0..) |ti, k| {
            if (ti == s.track) break k;
        } else 0;
        switch (key) {
            .left => col -|= 1,
            .right => col = @min(col + 1, st.n_cols - 1),
            .up => row -|= 1,
            .down => row = @min(row + 1, p.scenes.items.len - 1),
            else => {},
        }
    }
    _ = select(v, p, st.cols[col], row);
}

pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    // the keys come here when a click in the grid or the panel focus (Tab, ⌥1) put them here
    // (click-through test 2026-12-18: after Tab they went nowhere)
    if (!visible(v) or !(v.sess.focus or @import("arrsel_ui.zig").keyPanel(v) == .session)) return false;
    const sel = v.sess.sel;
    switch (key) {
        .left, .right, .up, .down => if (!mods.cmd and !mods.alt and !mods.shift) {
            stepSlot(v, p, key);
            return true;
        },
        .enter => if (sel != none and S.slotOf(p, sel) != null) {
            v.req(.{ .session = .{ .launch = .{ .clip = sel } } });
            return true;
        },
        .backspace, .delete => if (sel != none) {
            switch (core.project.findAnyClip(p, sel) orelse return false) {
                .audio => v.edit(.{ .remove_clip = .{ .clip = sel } }, 0),
                .midi => v.edit(.{ .remove_midi_clip = .{ .clip = sel } }, 0),
            }
            v.sess.sel = 0;
            return true;
        },
        // Live: ⌘I inserts a scene below the selected one (no selection: at the end)
        .i => if (mods.cmd and !mods.shift and !mods.alt) {
            const s = unpack(v.sess.sel_slot);
            const at_row: ?u32 = if (v.sess.sel_slot != std.math.maxInt(u32) and s.scene < p.scenes.items.len) @intCast(s.scene + 1) else null;
            v.edit(.{ .add_scene = .{ .index = at_row } }, 0);
            if (at_row) |r| if (s.track < p.tracks.items.len) {
                v.sess.sel_slot = pack(s.track, r); // the new scene's slot, as Live selects it
                v.sess.sel = 0;
            };
            return true;
        },
        // Live: ⇧⌘M inserts an empty one-bar MIDI clip in the selected slot of a MIDI track
        .m => if (mods.cmd and mods.shift and !mods.alt) {
            if (v.sess.sel_slot == std.math.maxInt(u32)) return true;
            const s = unpack(v.sess.sel_slot);
            if (s.track >= p.tracks.items.len or s.scene >= p.scenes.items.len) return true;
            const tr = &p.tracks.items[s.track];
            const scene = p.scenes.items[s.scene].id;
            if (tr.kind != .midi) {
                @import("areas_view.zig").say(v, "Insert MIDI Clip: select a slot on a MIDI track", .{});
                return true;
            }
            if (S.slotClipId(p, s.track, scene) != none) return true; // taken: Live does nothing
            v.edit(.{ .add_session_clip = .{ .track = tr.id, .scene = scene, .length = tpq * @as(core.Tick, p.beats_per_bar) } }, 0); // one bar
            v.sess.pending_sel = true; // select it once it exists (next frame)
            return true;
        },
        .d => if (mods.cmd) {
            const s = unpack(v.sess.sel_slot);
            if (s.scene < p.scenes.items.len) v.edit(.{ .duplicate_scene = .{ .scene = p.scenes.items[s.scene].id } }, 0);
            return true;
        },
        else => {},
    }
    return false;
}

/// Some area shows the session editor.
pub fn visible(v: *const View) bool {
    return v.findNode(.{ .sess_ctl = @intFromEnum(Ctl.quant) }) != null;
}

pub fn scrolled(v: *View, dy: f32) void {
    v.sess.scroll = @max(0, v.sess.scroll + dy / v.sess.sh);
}

// ------------------------------------------------------------------ MCP tree

pub fn treeId(v: *const View, t: vw.Target, buf: []u8) []const u8 {
    const p = v.project orelse return "";
    const F = std.fmt.bufPrint;
    return switch (t) {
        .sess_slot, .sess_launch => |k| blk: {
            const s = unpack(k);
            if (s.track >= p.tracks.items.len or s.scene >= p.scenes.items.len) break :blk "";
            break :blk F(buf, "session.track.{d}.slot.{d}{s}", .{ p.tracks.items[s.track].id, p.scenes.items[s.scene].id, if (t == .sess_launch) ".launch" else "" }) catch "";
        },
        .sess_stop => |ti| if (ti < p.tracks.items.len) F(buf, "session.track.{d}.stop", .{p.tracks.items[ti].id}) catch "" else "",
        .sess_scene => |si| if (si < p.scenes.items.len) F(buf, "session.scene.{d}.launch", .{p.scenes.items[si].id}) catch "" else "",
        .sess_ctl => |c| F(buf, "session.ctl.{s}", .{@tagName(@as(Ctl, @enumFromInt(c)))}) catch "",
        else => "",
    };
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, area_id: []const u8, r: Rect) !void {
    const put = View.put;
    const F = std.fmt.bufPrint;
    const p = v.project orelse return;
    var idb: [96]u8 = undefined;
    var vb: [192]u8 = undefined;
    var nb: [64]u8 = undefined;
    try put(w, first, filter, .{ .id = "session", .parent = area_id, .role = "grid", .name = "Session view", .rect = r, .visible = true, .value = try F(&vb, "{{\"scenes\":{d},\"quant\":\"{s}\",\"capture\":{},\"first_row\":{d}}}", .{ p.scenes.items.len, @tagName(p.launch_quant), v.status.session_capture, v.sess.first_row }) });
    inline for (@typeInfo(Ctl).@"enum".fields) |f| {
        if (v.findNode(.{ .sess_ctl = f.value })) |n| {
            try put(w, first, filter, .{ .id = "session.ctl." ++ f.name, .parent = "session", .role = "button", .name = f.name, .rect = n.rect, .visible = true, .actions = "[\"click\"]" });
        }
    }
    for (p.scenes.items, 0..) |sc, si| {
        const n = v.findNode(.{ .sess_scene = @intCast(si) }) orelse continue;
        try put(w, first, filter, .{ .id = try F(&idb, "session.scene.{d}.launch", .{sc.id}), .parent = "session", .role = "button", .name = sc.name.slice(), .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"scene\":{d},\"index\":{d}}}", .{ sc.id, si }), .actions = "[\"click\"]" });
    }
    for (v.sess.cols[0..v.sess.n_cols]) |ti| {
        const tr = &p.tracks.items[ti];
        const m = meter(v, ti).sess;
        for (v.tm.strips[0..v.tm.n_strips]) |st| if (st.id == tr.id and st.src == .session) { // D121
            try put(w, first, filter, .{ .id = try F(&idb, "session.track.{d}.title", .{tr.id}), .parent = "session", .role = "button", .name = tr.name.slice(), .rect = st.r, .visible = true, .actions = "[\"click\",\"drag\"]" });
        };
        if (v.findNode(.{ .sess_stop = ti })) |n| {
            try put(w, first, filter, .{ .id = try F(&idb, "session.track.{d}.stop", .{tr.id}), .parent = "session", .role = "button", .name = try F(&nb, "Stop {s}", .{tr.name.slice()}), .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"playing\":{d},\"queued_stop\":{},\"on_session\":{}}}", .{ m.clip, m.queued_stop, m.on }), .actions = "[\"click\"]" });
        }
        for (p.scenes.items, 0..) |sc, si| {
            const n = v.findNode(.{ .sess_slot = pack(ti, si) }) orelse continue;
            const cid = S.slotClipId(p, ti, sc.id);
            const sid = try F(&idb, "session.track.{d}.slot.{d}", .{ tr.id, sc.id });
            var pb: [96]u8 = undefined;
            const parent = try F(&pb, "{s}", .{sid});
            try put(w, first, filter, .{ .id = sid, .parent = "session", .role = "gridcell", .name = if (cid != none) clipName(p, cid) else "empty", .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"clip\":{d},\"playing\":{},\"queued\":{},\"selected\":{}}}", .{ cid, cid != none and m.clip == cid, cid != none and m.queued == cid, v.sess.sel_slot == pack(ti, si) }), .actions = "[\"click\",\"double_click\",\"drag\"]" });
            if (v.findNode(.{ .sess_launch = pack(ti, si) })) |ln| {
                const label: []const u8 = if (cid != none) "Launch" else if (tr.arm) "Record" else "Stop";
                try put(w, first, filter, .{ .id = try F(&idb, "session.track.{d}.slot.{d}.launch", .{ tr.id, sc.id }), .parent = parent, .role = "button", .name = label, .rect = ln.rect, .visible = true, .actions = "[\"click\"]" });
            }
        }
    }
}
