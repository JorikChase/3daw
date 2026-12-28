//! Edit + Mix workspace (D60/D70, R20, A54), clean-room (D2/D6): Pro Tools' editing grammar
//! on 3DAW's model, drawn our own way.
//!   edit modes   per track (A54: ripple/shuffle is per track): Grid = snap (today's
//!                behaviour), Slip = free (Cmd snaps, PT's swap), Shuffle = deleting a clip
//!                closes the gap, trimming its end moves the later clips, a moved clip butts
//!                against its neighbour. View state per user (never in the project).
//!   clip gain    the A54 envelope as a line on each audio clip: drag it = static clip gain,
//!                Cmd-click adds a breakpoint, drag a point, double-click removes it.
//!   edit_tools   a bar: edit-mode chips (selected track, else the default), clip-gain toggle,
//!                window configurations 1–5 (click = recall, Shift-click = store).
//!   time_ruler   a Min:Sec ruler aligned with the arrangement lanes.
//!   clip_list    every clip (audio + MIDI): click selects + reveals, double-click zooms to it,
//!                drag onto a lane duplicates it there (linked).
//!   window configurations: numbered snapshots of the workspace's area tree + sizes (PT's
//!                Window Configurations), per workspace tab, for the session.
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
const zoom = @import("zoom_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;
const tpq = core.time.ticks_per_quarter;

pub const EditMode = enum { grid, slip, shuffle };

pub fn modeOf(v: *const View, track: Id) EditMode {
    return v.edit_modes.get(track) orelse v.edit_default;
}

/// Set the mode of `track` (null: the selected track, else every track's default).
pub fn setMode(v: *View, track: ?Id, m: EditMode) void {
    if (track orelse v.sel_track) |tr| {
        v.edit_modes.put(v.gpa, tr, m) catch {};
    } else {
        v.edit_default = m;
        v.edit_modes.clearRetainingCapacity();
    }
}

/// Snap `t` for an edit on `track`: Grid snaps (Cmd = free), Slip is free (Cmd = snap).
pub fn snapOn(v: *const View, track: Id, t: Tick, mods: T.Mods) Tick {
    if (modeOf(v, track) == .slip) {
        var m = mods;
        m.cmd = !mods.cmd;
        return v.snap(t, m);
    }
    return v.snap(t, mods);
}

fn trackOfClip(p: *const core.Project, clip: Id) ?Id {
    if (p.findClip(clip)) |l| return p.tracks.items[l.track].id;
    if (M.findMidiClip(p, clip)) |l| return p.tracks.items[l.track].id;
    return null;
}

pub fn snapClip(v: *const View, clip: Id, t: Tick, mods: T.Mods) Tick {
    const p = v.project orelse return v.snap(t, mods);
    const tr = trackOfClip(p, clip) orelse return v.snap(t, mods);
    return snapOn(v, tr, t, mods);
}

// ------------------------------------------------------------------ Shuffle (ripple per track)

/// Shuffle: `clip` (start, len) was removed from `track`: later clips move left by `len`.
pub fn rippleDelete(v: *View, p: *const core.Project, track: Id, start: Tick, len: Tick) void {
    if (modeOf(v, track) != .shuffle) return;
    const ti = p.trackIndex(track) orelse return;
    const tr = &p.tracks.items[ti];
    for (tr.clips.items) |c| if (c.start > start) v.edit(.{ .move_clip = .{ .clip = c.id, .track = track, .start = c.start - len } }, 0);
    for (tr.midi_clips.items) |c| if (c.start > start) v.edit(.{ .move_midi_clip = .{ .clip = c.id, .track = track, .start = c.start - len } }, 0);
}

/// Shuffle: a clip ending at `old_end` now ends at `new_end`: later clips follow.
pub fn rippleTrim(v: *View, p: *const core.Project, clip: Id, old_end: Tick, new_end: Tick) void {
    const track = trackOfClip(p, clip) orelse return;
    if (modeOf(v, track) != .shuffle or old_end == new_end) return;
    const tr = &p.tracks.items[p.trackIndex(track).?];
    const d = new_end - old_end;
    for (tr.clips.items) |c| if (c.id != clip and c.start >= old_end) v.edit(.{ .move_clip = .{ .clip = c.id, .track = track, .start = @max(0, c.start + d) } }, 0);
}

/// Shuffle: a clip moved to (`track`, `start`) butts against the nearest neighbour edge there.
pub fn butt(v: *View, p: *const core.Project, clip: Id, track: Id, start: Tick, key: u64) void {
    const l = p.findClip(clip) orelse return;
    const ti = p.trackIndex(track) orelse return;
    const tr = &p.tracks.items[ti];
    if (modeOf(v, tr.id) != .shuffle) return;
    var c = p.tracks.items[l.track].clips.items[l.clip];
    c.start = start;
    var best: ?Tick = null;
    var bd: Tick = std.math.maxInt(Tick);
    for (tr.clips.items) |o| {
        if (o.id == c.id) continue;
        for ([_]Tick{ o.start + o.length, o.start - c.length }) |cand| {
            if (cand < 0) continue;
            const d = @as(Tick, @intCast(@abs(cand - c.start)));
            if (d < bd) {
                bd = d;
                best = cand;
            }
        }
    }
    if (best) |b| if (b != c.start) v.edit(.{ .move_clip = .{ .clip = clip, .track = tr.id, .start = b } }, key); // the drag's step
}

// ------------------------------------------------------------------ clip gain line (A54)

pub const db_lo: f32 = -36;
pub const db_hi: f32 = 12;
const title_h: f32 = 16;

pub fn gainLineOn(v: *const View) bool {
    if (v.clip_gain_line) |on| return on;
    for (av.cur(v).base.sections) |s| if (std.mem.eql(u8, s.editor, "arrangement") and std.mem.eql(u8, s.id, "clip_gain_line")) return s.visible;
    return false;
}

fn bodyOf(r: Rect) Rect {
    return .{ .x = r.x, .y = r.y + title_h, .w = r.w, .h = @max(0, r.h - title_h - 2) };
}

pub fn dbY(b: Rect, db: f32) f32 {
    const u = std.math.clamp((db - db_lo) / (db_hi - db_lo), 0, 1);
    return b.y + b.h - u * b.h;
}
fn yDb(b: Rect, y: f32) f32 {
    return db_lo + (1 - std.math.clamp((y - b.y) / @max(1, b.h), 0, 1)) * (db_hi - db_lo);
}

fn sr(p: *const core.Project, c: *const M.Clip) f64 {
    return if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
}

/// Window x of media frame `frame` of clip `c` (envelope points are media frames).
fn frameX(v: *const View, L: Layout, p: *const core.Project, c: *const M.Clip, frame: i64) f32 {
    const rel = core.time.sampleToTick(@floatFromInt(frame - @as(i64, @intCast(c.offset))), p.tempo_bpm, sr(p, c));
    return v.tickToX(L, c.start + rel);
}
fn xFrame(v: *const View, L: Layout, p: *const core.Project, c: *const M.Clip, x: f32) i64 {
    const t = v.xToTick(L, x) - c.start;
    return @as(i64, @intCast(c.offset)) + @as(i64, @intFromFloat(@round(core.time.tickToSample(t, p.tempo_bpm, sr(p, c)))));
}

fn pointsOf(p: *const core.Project, tr: *const M.Track, c: *const M.Clip, out: []M.GainPoint) []M.GainPoint {
    const key = M.contentKey(c.link, c.id);
    const hi = M.homeTrack(p, key) orelse (p.trackIndex(tr.id) orelse return out[0..0]);
    var n: usize = 0;
    for (p.tracks.items[hi].gain_points.items) |g| if (g.clip == key and n < out.len) {
        out[n] = g;
        n += 1;
    };
    std.mem.sort(M.GainPoint, out[0..n], {}, struct {
        fn lt(_: void, a: M.GainPoint, b: M.GainPoint) bool {
            return a.frame < b.frame;
        }
    }.lt);
    return out[0..n];
}

/// After the arrangement: a gain line on every visible audio clip tall enough for it.
pub fn emitGainLines(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    if (!gainLineOn(v) or L.arr.w <= 0) return;
    const t = &v.tok;
    const col = tk.withAlpha(t.text_primary, 200);
    for (p.tracks.items, 0..) |*tr, i| {
        for (tr.clips.items) |*c| {
            const r = v.clipRect(L, i, c);
            if (r.h < 36 or r.x > L.lanes.x + L.lanes.w or r.x + r.w < L.lanes.x or r.y > L.arr.y + L.arr.h or r.y + r.h < L.arr.y) continue;
            const b = bodyOf(r);
            const clip = b.intersect(@import("live_hdr_ui.zig").laneClip(v, L, i)); // not over the docked Main
            var buf: [64]M.GainPoint = undefined;
            const pts = pointsOf(p, tr, c, &buf);
            if (pts.len == 0) {
                const y = dbY(b, c.gain_db);
                e.rect(.{ .x = b.x, .y = y - 0.5, .w = b.w, .h = 1.5 }, col, 0, clip);
                // a 12 pt grab zone round the 1.5 pt line (it was 8: under the 12 pt floor; polish-2)
                v.node(.{ .clip_gain = c.id }, .{ .x = b.x, .y = y - 6, .w = b.w, .h = 12 }, clip);
                continue;
            }
            var px = b.x;
            var py = dbY(b, c.gain_db + pts[0].db);
            for (pts) |g| {
                const gx = frameX(v, L, p, c, g.frame);
                const gy = dbY(b, c.gain_db + g.db);
                e.segment(px, py, gx, gy, 1.5, col, clip);
                px = gx;
                py = gy;
            }
            e.segment(px, py, b.x + b.w, py, 1.5, col, clip);
            for (pts) |g| {
                const gx = frameX(v, L, p, c, g.frame);
                const gy = dbY(b, c.gain_db + g.db);
                const hr = Rect{ .x = gx - 6, .y = gy - 6, .w = 12, .h = 12 }; // 12 pt target, 6 pt square drawn
                e.rect(hr.inset(3), t.accent, 0, clip);
                v.node(.{ .gain_point = g.id }, hr, clip);
            }
        }
    }
}

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    switch (target) {
        .clip_gain => |id| {
            const l = p.findClip(id) orelse return true;
            const tr = &p.tracks.items[l.track];
            const c = &tr.clips.items[l.clip];
            v.sel_clip = id;
            if (mods.cmd) { // a breakpoint at the pointer, at the current gain
                v.edit(.{ .add_gain_point = .{ .clip = id, .frame = xFrame(v, L, p, c, x), .db = 0 } }, 0);
                return true;
            }
            if (clicks >= 2) {
                v.edit(.{ .set_clip_gain = .{ .clip = id, .db = 0 } }, 0);
                return true;
            }
            const r = bodyOf(v.clipRect(L, l.track, c));
            v.drag = .{ .clip_gain = .{ .clip = id, .y0 = y, .db0 = c.gain_db, .h = r.h } };
        },
        .gain_point => |id| {
            if (clicks >= 2) {
                v.edit(.{ .remove_gain_point = .{ .point = id } }, 0);
                return true;
            }
            v.drag = .{ .gain_point = .{ .point = id } };
        },
        .edit_mode_chip => |m| setMode(v, null, @enumFromInt(m)),
        .gain_line_toggle => v.clip_gain_line = !gainLineOn(v),
        .win_config => |n| if (mods.shift) storeConfig(v, n) else recallConfig(v, n) catch |e| av.say(v, "Window configuration {d}: {s}", .{ n, @errorName(e) }),
        .clip_list_row => |k| {
            var buf: [512]ClipRef = undefined;
            const list = clips(p, &buf);
            if (k >= list.len) return true;
            const cr = list[k];
            v.sel_track = cr.track;
            if (cr.midi) {
                v.pr.sel_clip = cr.id;
                v.sel_clip = null;
            } else v.sel_clip = cr.id;
            _ = v.revealTrack(p, cr.track);
            if (cr.midi) v.pr.sel_clip = cr.id else v.sel_clip = cr.id;
            if (clicks >= 2) zoom.fit(v, L, cr.start, cr.start + cr.length);
            v.drag = .{ .clip_list_drag = .{ .clip = cr.id, .x0 = x, .y0 = y, .dragging = false } };
        },
        else => return false,
    }
    return true;
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag) {
        .clip_gain => |d| {
            const k: f32 = if (mods.shift) 0.1 else 1;
            const db = std.math.clamp(d.db0 + (d.y0 - y) / @max(1, d.h) * (db_hi - db_lo) * k, -60, 24);
            v.edit(.{ .set_clip_gain = .{ .clip = d.clip, .db = @round(db * 10) / 10 } }, v.dragKey(40, d.clip));
        },
        .gain_point => |d| {
            const l = M.findGainPoint(p, d.point) orelse return;
            const g = p.tracks.items[l.track].gain_points.items[l.index];
            // the clip that shows it: the first instance of its content
            const cl = clipOfKey(p, g.clip) orelse return;
            const tr = &p.tracks.items[cl.ti];
            const c = &tr.clips.items[cl.ci];
            const b = bodyOf(v.clipRect(L, cl.ti, c));
            const db = std.math.clamp(yDb(b, y) - c.gain_db, M.gain_point_min_db, M.gain_point_max_db);
            const fr = std.math.clamp(xFrame(v, L, p, c, x), @as(i64, @intCast(c.offset)), std.math.maxInt(i64));
            v.edit(.{ .move_gain_point = .{ .point = d.point, .frame = fr, .db = @round(db * 10) / 10 } }, v.dragKey(41, d.point));
        },
        .clip_list_drag => |*d| if (@abs(x - d.x0) + @abs(y - d.y0) > 4) {
            d.dragging = true;
        },
        else => {},
    }
}

pub fn pointerUp(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    switch (v.drag) {
        .clip_list_drag => |d| {
            if (!d.dragging or !L.lanes.contains(x, y)) return;
            const ti = v.trackAtY(L, p, y) orelse return;
            v.edit(.{ .duplicate_clip = .{ .clip = d.clip, .start = @max(0, snapOn(v, p.tracks.items[ti].id, v.xToTick(L, x), .{})), .track = p.tracks.items[ti].id, .linked = true } }, 0);
        },
        else => {},
    }
}

fn clipOfKey(p: *const core.Project, key: Id) ?struct { ti: usize, ci: usize } {
    for (p.tracks.items, 0..) |*tr, ti| for (tr.clips.items, 0..) |c, ci| if (M.contentKey(c.link, c.id) == key) return .{ .ti = ti, .ci = ci };
    return null;
}

// ------------------------------------------------------------------ window configurations

pub const max_configs = 9;
pub const Config = struct { tree: at.Tree, sizes: av.Sizes };

pub fn storeConfig(v: *View, n: u8) void {
    if (n == 0 or n > max_configs) return;
    const w = av.cur(v);
    av.saveSizes(v, w);
    const c = w.configs[n - 1] orelse blk: {
        const nc = v.gpa.create(Config) catch return;
        w.configs[n - 1] = nc;
        break :blk nc;
    };
    c.* = .{ .tree = w.tree, .sizes = w.sizes };
    av.say(v, "Window configuration {d} stored", .{n});
    w.tree.touch();
}

pub fn recallConfig(v: *View, n: u8) !void {
    if (n == 0 or n > max_configs) return error.BadNumber;
    const w = av.cur(v);
    const c = w.configs[n - 1] orelse return error.Empty;
    w.tree = c.tree;
    w.tree.touch();
    w.sizes = c.sizes;
    av.restoreSizes(v, w);
    v.ws.detail = at.nil;
    v.ws.arr = at.nil;
    v.ws.bar = at.nil;
    av.sync(v);
}

// ------------------------------------------------------------------ bars: edit tools, min:sec ruler

const mode_labels = [_][]const u8{ "Grid", "Slip", "Shuffle" };

pub fn drawEditTools(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    e.rect(r, t.area_header, 0, r);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, t.line_divider, 0, r);
    v.node(.{ .area_body = i }, r, r);
    const y = r.y + @round((r.h - 18) / 2);
    var x = r.x + 10;
    const sel_name = if (v.sel_track) |id| if (p.trackIndex(id)) |ti| p.tracks.items[ti].name.slice() else "" else "";
    e.text(.micro, if (sel_name.len > 0) "Edit mode" else "Edit mode (all)", x, y + 12.5, t.text_dim, r);
    x += 84;
    const cur = if (v.sel_track) |id| modeOf(v, id) else v.edit_default;
    for (mode_labels, 0..) |lab, k| {
        const br = Rect{ .x = x, .y = y, .w = 58, .h = 18 };
        v.button(e, br, lab, @intFromEnum(cur) == k, t.accent, r);
        v.node(.{ .edit_mode_chip = @intCast(k) }, br, r);
        x += 62;
    }
    // the selected track's name gets the 110 pt slot before the grid label; a long one ran into
    // "Grid 1/4" (polish pass)
    if (sel_name.len > 0) vw.textFit(e, .micro, sel_name, x + 2, y + 12.5, t.text_secondary, 100, r);
    x += 110;
    var gb: [32]u8 = undefined;
    const gt = zoom.gridTicks(v.ppq, @max(1, p.beats_per_bar));
    const div = @divTrunc(tpq * 4, @max(1, gt));
    const gs = if (gt >= tpq * 4) std.fmt.bufPrint(&gb, "Grid {d} bar", .{@divTrunc(gt, tpq * 4)}) catch "" else std.fmt.bufPrint(&gb, "Grid 1/{d}", .{div}) catch "";
    e.text(.micro, gs, x, y + 12.5, t.text_secondary, r);
    x += 76;
    const gl = Rect{ .x = x, .y = y, .w = 70, .h = 18 };
    v.button(e, gl, "Clip gain", gainLineOn(v), t.accent, r);
    v.node(.gain_line_toggle, gl, r);
    x += 84;
    e.text(.micro, "Window", x, y + 12.5, t.text_dim, r);
    x += 44;
    const w = av.cur(v);
    for (1..6) |n| {
        const br = Rect{ .x = x, .y = y, .w = 20, .h = 18 };
        var nb: [4]u8 = undefined;
        v.button(e, br, std.fmt.bufPrint(&nb, "{d}", .{n}) catch "", w.configs[n - 1] != null, t.modulation, r);
        v.node(.{ .win_config = @intCast(n) }, br, r);
        x += 23;
    }
}

/// Min:Sec under/over the arrangement, sharing its time axis.
pub fn drawTimeRuler(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    e.rect(r, t.surface_panel, 0, r);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, t.line_divider, 0, r);
    v.node(.{ .area_body = i }, r, r);
    const lx = if (L.lanes.x >= r.x + 48) r.x + 8 else L.lanes.x + L.lanes.w + 8;
    e.text(.micro, "Min:Sec", lx, r.y + r.h / 2 + 3, t.text_dim, r);
    if (L.lanes.w <= 0) return;
    const lanes = Rect{ .x = @max(r.x, L.lanes.x), .y = r.y, .w = @max(0, @min(r.x + r.w, L.lanes.x + L.lanes.w) - @max(r.x, L.lanes.x)), .h = r.h };
    const spq = 60.0 / p.tempo_bpm; // seconds per quarter
    const pps: f64 = v.ppq / spq; // points per second
    const steps = [_]f64{ 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300 };
    var every: f64 = 300;
    for (steps) |s| if (s * pps >= 60) {
        every = s;
        break;
    };
    const s0 = @as(f64, @floatFromInt(v.xToTick(L, lanes.x))) / @as(f64, @floatFromInt(tpq)) * spq;
    var k: f64 = @floor(@max(0, s0) / every);
    while (true) : (k += 1) {
        const sec = k * every;
        const tick: Tick = @intFromFloat(sec / spq * @as(f64, @floatFromInt(tpq)));
        const x = v.tickToX(L, tick);
        if (x > lanes.x + lanes.w) break;
        if (x < lanes.x) continue;
        e.rect(.{ .x = x, .y = r.y + r.h - 6, .w = 1, .h = 5 }, t.line_grid_bar, 0, lanes);
        var b: [16]u8 = undefined;
        const mm: u64 = @intFromFloat(@floor(sec / 60));
        const ss = sec - @as(f64, @floatFromInt(mm)) * 60;
        const s = if (every < 1) std.fmt.bufPrint(&b, "{d}:{d:0>4.1}", .{ mm, ss }) catch "" else std.fmt.bufPrint(&b, "{d}:{d:0>2}", .{ mm, @as(u64, @intFromFloat(@round(ss))) }) catch "";
        e.text(.micro, s, x + 3, r.y + r.h / 2 + 2, t.text_secondary, lanes);
    }
}

// ------------------------------------------------------------------ clip list

pub const ClipRef = struct { id: Id, track: Id, start: Tick, length: Tick, midi: bool };

pub fn clips(p: *const core.Project, out: []ClipRef) []ClipRef {
    var n: usize = 0;
    for (p.tracks.items) |*tr| {
        for (tr.clips.items) |c| if (n < out.len) {
            out[n] = .{ .id = c.id, .track = tr.id, .start = c.start, .length = c.length, .midi = false };
            n += 1;
        };
        for (tr.midi_clips.items) |c| if (n < out.len) {
            out[n] = .{ .id = c.id, .track = tr.id, .start = c.start, .length = c.length, .midi = true };
            n += 1;
        };
    }
    std.mem.sort(ClipRef, out[0..n], {}, struct {
        fn lt(_: void, a: ClipRef, b: ClipRef) bool {
            return a.start < b.start or (a.start == b.start and a.id < b.id);
        }
    }.lt);
    return out[0..n];
}

fn clipName(p: *const core.Project, c: ClipRef) []const u8 {
    if (c.midi) return if (M.findMidiClip(p, c.id)) |l| p.tracks.items[l.track].midi_clips.items[l.index].name.slice() else "";
    return if (p.findClip(c.id)) |l| p.tracks.items[l.track].clips.items[l.clip].name.slice() else "";
}

pub fn drawClipList(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    const t = &v.tok;
    const body = eds.headerPub(v, e, i, r, "drag onto a lane");
    eds.bodyBgPub(v, e, i, body);
    var buf: [512]ClipRef = undefined;
    const list = clips(p, &buf);
    const rh = @round(19 * av.tree(v).nodes[i].zoom);
    for (list, 0..) |c, k| {
        const y = body.y + 4 + @as(f32, @floatFromInt(k)) * rh;
        if (y + rh > body.y + body.h) break;
        const rr = Rect{ .x = body.x + 4, .y = y, .w = body.w - 8, .h = rh - 1 };
        const ti = p.trackIndex(c.track) orelse continue;
        const tr = &p.tracks.items[ti];
        const sel = (!c.midi and v.sel_clip != null and v.sel_clip.? == c.id) or (c.midi and v.pr.sel_clip != null and v.pr.sel_clip.? == c.id);
        if (sel) e.rect(rr, t.surface_hover, t.radius_sm, body);
        e.rect(.{ .x = rr.x + 4, .y = rr.y + 5, .w = 6, .h = rr.h - 10 }, tk.fromRgb24(tr.color), 1, rr);
        e.text(.micro, if (c.midi) "M" else "A", rr.x + 14, rr.y + rh / 2 + 3, t.text_dim, rr);
        const nm = clipName(p, c);
        e.text(.xs_medium, if (nm.len > 0) nm else "Clip", rr.x + 26, rr.y + rh / 2 + 3.5, t.text_primary, rr);
        var lb: [32]u8 = undefined;
        const bars = @as(f64, @floatFromInt(c.length)) / @as(f64, @floatFromInt(tpq * @max(1, p.beats_per_bar)));
        const ls = std.fmt.bufPrint(&lb, "{s} · {d:.2} bar", .{ tr.name.slice(), bars }) catch "";
        e.text(.micro, ls, rr.x + rr.w - e.measure(.micro, ls) - 6, rr.y + rh / 2 + 3, t.text_dim, rr);
        v.node(.{ .clip_list_row = @intCast(k) }, rr, body);
    }
}

// ------------------------------------------------------------------ MCP tree

/// `body`: the area below its header (bounds for the editor's own node; polish-2).
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, ed: at.Editor, area_id: []const u8, body: Rect) !void {
    const put = View.put;
    const F = std.fmt.bufPrint;
    const p = v.project orelse return;
    var idb: [96]u8 = undefined;
    var vb: [192]u8 = undefined;
    var xb: [64]u8 = undefined;
    switch (ed) {
        .edit_tools => {
            const cur = if (v.sel_track) |id| modeOf(v, id) else v.edit_default;
            for (mode_labels, 0..) |lab, k| {
                const n = v.findNode(.{ .edit_mode_chip = @intCast(k) }) orelse continue;
                try put(w, first, filter, .{ .id = try F(&idb, "edit_tools.mode.{s}", .{@tagName(@as(EditMode, @enumFromInt(k)))}), .parent = area_id, .role = "radio", .name = lab, .rect = n.rect, .visible = true, .extra = try F(&xb, ",\"checked\":{}", .{@intFromEnum(cur) == k}), .actions = "[\"click\"]" });
            }
            if (v.findNode(.gain_line_toggle)) |n| try put(w, first, filter, .{ .id = "edit_tools.clip_gain", .parent = area_id, .role = "toggle", .name = "Clip gain line", .rect = n.rect, .visible = true, .extra = try F(&xb, ",\"checked\":{}", .{gainLineOn(v)}), .actions = "[\"click\"]" });
            for (1..6) |n| if (v.findNode(.{ .win_config = @intCast(n) })) |nd| {
                try put(w, first, filter, .{ .id = try F(&idb, "edit_tools.window.{d}", .{n}), .parent = area_id, .role = "button", .name = "Window configuration (click recall, shift-click store)", .rect = nd.rect, .visible = true, .extra = try F(&xb, ",\"stored\":{}", .{av.cur(v).configs[n - 1] != null}), .actions = "[\"click\"]" });
            };
        },
        .clip_list => {
            var buf: [512]ClipRef = undefined;
            for (clips(p, &buf), 0..) |c, k| {
                const n = v.findNode(.{ .clip_list_row = @intCast(k) }) orelse continue;
                try put(w, first, filter, .{ .id = try F(&idb, "clip_list.item.{d}", .{c.id}), .parent = area_id, .role = "option", .name = clipName(p, c), .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"clip\":{d},\"track\":{d},\"start\":{d},\"length\":{d},\"midi\":{}}}", .{ c.id, c.track, c.start, c.length, c.midi }), .actions = "[\"click\",\"double_click\",\"drag\"]" });
            }
        },
        .time_ruler => try put(w, first, filter, .{ .id = "time_ruler", .parent = area_id, .role = "ruler", .name = "Min:Sec", .rect = body, .visible = body.w > 0 and body.h > 0 }),
        else => {},
    }
}

/// Gain-line nodes of the arrangement (`arrangement.clip.<id>.gain`, `….gain_point.<id>`).
pub fn writeGainTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    if (!gainLineOn(v)) return;
    const put = View.put;
    const F = std.fmt.bufPrint;
    const p = v.project orelse return;
    var idb: [96]u8 = undefined;
    var vb: [96]u8 = undefined;
    for (v.nodes.items) |n| switch (n.target) {
        .clip_gain => |id| if (p.findClip(id)) |l| {
            const c = p.tracks.items[l.track].clips.items[l.clip];
            try put(w, first, filter, .{ .id = try F(&idb, "arrangement.clip.{d}.gain", .{id}), .parent = "arrangement", .role = "slider", .name = "Clip gain", .rect = n.rect, .visible = true, .value = try F(&vb, "{{\"current\":{d:.1},\"unit\":\"dB\"}}", .{c.gain_db}), .actions = "[\"drag\",\"double_click\",\"cmd_click\"]" });
        },
        .gain_point => |id| try put(w, first, filter, .{ .id = try F(&idb, "arrangement.gain_point.{d}", .{id}), .parent = "arrangement", .role = "handle", .name = "Clip gain point", .rect = n.rect, .visible = true, .actions = "[\"drag\",\"double_click\"]" }),
        else => {},
    };
}
