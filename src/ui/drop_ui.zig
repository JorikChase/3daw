//! D188: a sample dragged from the browser shows where it lands before it is let go.
//!
//! While a browser sample (Places file, local sample, online sound) is dragged:
//! - over an arrangement lane: its clip outline (name, length, waveform) sits under the pointer
//!   at the snapped position it would land on;
//! - below the last track: a ghost "new lane" appears with the clip on it; letting go there makes
//!   the track with the clip; anywhere else (or Esc) no track is made;
//! - over a Session slot: the slot shows the clip; to the right of the last track a ghost column
//!   (a new track) does the same as the ghost lane.
//! The length and the waveform come from the app (`Request.drag_peek` → `setPeek`) when the drag
//! starts; until they arrive (or for an online sound not yet downloaded) the outline is one bar
//! long with the name only.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const sui = @import("session_ui.zig");
const lh = @import("live_hdr_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const tpq = core.time.ticks_per_quarter;
const none = core.project.none;

pub const max_peaks = 96;

/// What the app found out about the dragged file.
pub const Peek = struct {
    key: u64 = 0,
    /// Answered (with or without data).
    ready: bool = false,
    frames: u64 = 0,
    rate: f64 = 0,
    n: u8 = 0,
    /// Per-column peak, 0..255 (of full scale).
    peaks: [max_peaks]u8 = @splat(0),
};

pub const State = struct {
    peek: Peek = .{},
    /// Browser item the peek was asked for (maxInt: none).
    asked: u32 = std.math.maxInt(u32),
};

pub const Where = union(enum) {
    none,
    /// An arrangement lane of track `track` (index `ti`), clip at `at`.
    lane: struct { ti: usize, at: Tick, row: Rect },
    /// The ghost lane under the last track: a new track, clip at `at`.
    new_lane: struct { at: Tick, row: Rect },
    /// Session slot (track index, scene index).
    slot: struct { ti: usize, si: usize, r: Rect },
    /// The ghost column right of the last track: a new track, clip in scene `si`.
    new_col: struct { si: usize, r: Rect, col: Rect },
};

/// The browser item being dragged (past the drag threshold), if it is a sample.
pub fn dragged(v: *const View) ?u32 {
    const d = switch (v.drag) {
        .browser_item => |d| d,
        else => return null,
    };
    if (!d.dragging) return null;
    const b = &v.ws.browser;
    if (d.idx >= b.items.items.len) return null;
    if (!isSample(b.items.items[d.idx].section)) return null;
    return d.idx;
}

fn isSample(s: T.PaletteSection) bool {
    return s == .sample or s == .sound;
}

fn isMidiFile(title: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(title, ".mid") or std.ascii.endsWithIgnoreCase(title, ".midi");
}

/// The drag passed its threshold: ask the app for the file's length and waveform once.
pub fn begin(v: *View, idx: u32) void {
    const b = &v.ws.browser;
    if (idx >= b.items.items.len or v.drop.asked == idx) return;
    const it = b.items.items[idx];
    if (!isSample(it.section)) return;
    v.drop.asked = idx;
    v.drop.peek = .{ .key = it.key };
    v.req(.{ .drag_peek = .{ .section = it.section, .key = it.key } });
}

/// The app's answer to `drag_peek` (frames = 0: length unknown). `peaks` are 0..1.
pub fn setPeek(v: *View, key: u64, frames: u64, rate: f64, peaks: []const f32) void {
    if (v.drop.peek.key != key) return;
    var pk: Peek = .{ .key = key, .ready = true, .frames = frames, .rate = rate };
    pk.n = @intCast(@min(peaks.len, max_peaks));
    for (peaks[0..pk.n], 0..) |x, k| pk.peaks[k] = @intFromFloat(std.math.clamp(x, 0, 1) * 255);
    v.drop.peek = pk;
}

/// Length of the dragged clip: the file's, else one bar.
pub fn lengthTicks(v: *const View, p: *const core.Project) Tick {
    const pk = &v.drop.peek;
    if (pk.ready and pk.frames > 0 and pk.rate > 0) return @max(1, core.time.sampleToTick(@floatFromInt(pk.frames), p.tempo_bpm, pk.rate));
    return tpq * @as(Tick, @max(1, p.beats_per_bar));
}

/// Bottom of the last track drawn in the scrolling lanes (screen y) and where the free space
/// under it ends (the docked Returns + Main, or the arrangement's bottom).
fn freeBand(v: *const View, L: Layout, p: *const core.Project) struct { top: f32, bottom: f32 } {
    var last: ?usize = null;
    for (p.tracks.items, 0..) |_, i| if (lh.dockOff(v, i) == null) {
        last = i;
    };
    const top = if (last) |i| L.arr.y + v.rowTop(L, i + 1) - v.scroll_y else L.arr.y - v.scroll_y;
    const bottom = if (v.lh.docking) lh.dockTop(v, L) else L.arr.y + L.arr.h;
    return .{ .top = @max(L.arr.y, top), .bottom = bottom };
}

/// Where a sample let go at (x, y) would land.
pub fn whereAt(v: *const View, L: Layout, p: *const core.Project, title: []const u8, x: f32, y: f32) Where {
    // Session grid
    if (sui.visible(v) and v.sess.grid.contains(x, y)) return sessionAt(v, p, title, x, y);
    // arrangement lanes
    if (L.arr.w <= 0 or !L.arr.contains(x, y) or x < L.lanes.x or x >= L.lanes.x + L.lanes.w) return .none;
    const at = @max(0, v.snap(v.xToTick(L, x), .{}));
    if (v.trackAtY(L, p, y)) |ti| {
        const tr = &p.tracks.items[ti];
        if (tr.role != .normal) return .none; // Main and returns hold no clips
        const row = v.trackRow(L, ti);
        return .{ .lane = .{ .ti = ti, .at = at, .row = .{ .x = L.lanes.x, .y = row.y, .w = L.lanes.w, .h = row.h } } };
    }
    const band = freeBand(v, L, p);
    if (y < band.top or y >= band.bottom) return .none;
    const h = @min(L.track_h, band.bottom - band.top);
    if (h < 8) return .none;
    return .{ .new_lane = .{ .at = at, .row = .{ .x = L.lanes.x, .y = band.top, .w = L.lanes.w, .h = h } } };
}

fn sessionAt(v: *const View, p: *const core.Project, title: []const u8, x: f32, y: f32) Where {
    const st = &v.sess;
    if (y < st.row_y or st.sh <= 0) return .none;
    const row: usize = @intFromFloat(@floor((y - st.row_y) / st.sh));
    if (row >= st.n_rows) return .none;
    const si = st.first_row + row;
    if (si >= p.scenes.items.len) return .none;
    const ry = st.row_y + @as(f32, @floatFromInt(row)) * st.sh;
    if (x < st.col_x) return .none;
    const col: usize = @intFromFloat(@floor((x - st.col_x) / (st.sw + 1)));
    const midi = isMidiFile(title);
    if (col < st.n_cols) {
        const ti = st.cols[col];
        if (ti >= p.tracks.items.len) return .none;
        const tr = &p.tracks.items[ti];
        if (midi or tr.kind != .audio) return .none; // an audio file goes on an audio track
        const cx = st.col_x + @as(f32, @floatFromInt(col)) * (st.sw + 1);
        return .{ .slot = .{ .ti = ti, .si = si, .r = .{ .x = cx, .y = ry, .w = st.sw, .h = st.sh - 1 } } };
    }
    if (midi) return .none;
    // right of the last column, left of the scene launchers: a new track
    const cx = st.col_x + @as(f32, @floatFromInt(st.n_cols)) * (st.sw + 1);
    const scene_x = st.grid.x + st.grid.w - sui.scene_w - 4;
    if (cx + st.sw > scene_x - 2) return .none; // no room for a column
    if (x < cx or x >= scene_x - 2) return .none;
    const top = st.grid.y + 2;
    return .{ .new_col = .{ .si = si, .r = .{ .x = cx, .y = ry, .w = st.sw, .h = st.sh - 1 }, .col = .{ .x = cx, .y = top, .w = st.sw, .h = st.row_y + @as(f32, @floatFromInt(st.n_rows)) * st.sh - top } } };
}

/// Where the dragged item would land now (the pointer), for drawing and the UI tree.
pub fn current(v: *const View, L: Layout, p: *const core.Project) Where {
    const idx = dragged(v) orelse return .none;
    const it = v.ws.browser.items.items[idx];
    return whereAt(v, L, p, it.title, v.pointer[0], v.pointer[1]);
}

/// Release of a browser drag (editors_ui.pointerUp). Samples go where the preview showed;
/// other items keep the plain drop (a device onto the track under the pointer).
pub fn release(v: *View, L: Layout, p: *const core.Project, idx: u32, x: f32, y: f32) void {
    const b = &v.ws.browser;
    if (idx >= b.items.items.len) return;
    const it = b.items.items[idx];
    v.drop.asked = std.math.maxInt(u32);
    if (!isSample(it.section)) {
        if (!L.arr.contains(x, y) or x < L.lanes.x or x >= L.lanes.x + L.lanes.w) return; // not on the headers (either side, D117)
        const ti = v.trackAtY(L, p, y);
        v.req(.{ .palette_drop = .{ .section = it.section, .key = it.key, .track = if (ti) |k| p.tracks.items[k].id else null, .at = @max(0, v.snap(v.xToTick(L, x), .{})) } });
        return;
    }
    switch (whereAt(v, L, p, it.title, x, y)) {
        .none => {},
        .lane => |w| v.req(.{ .palette_drop = .{ .section = it.section, .key = it.key, .track = p.tracks.items[w.ti].id, .at = w.at } }),
        .new_lane => |w| v.req(.{ .palette_drop = .{ .section = it.section, .key = it.key, .track = null, .at = w.at } }),
        .slot => |w| {
            v.req(.{ .slot_drop = .{ .section = it.section, .key = it.key, .track = p.tracks.items[w.ti].id, .scene = p.scenes.items[w.si].id } });
            v.sess.sel_slot = sui.pack(w.ti, w.si);
            v.sess.pending_sel = true;
            v.sess.focus = true;
        },
        .new_col => |w| v.req(.{ .slot_drop = .{ .section = it.section, .key = it.key, .track = null, .scene = p.scenes.items[w.si].id } }),
    }
}

// ------------------------------------------------------------------ drawing

pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const idx = dragged(v) orelse return;
    const it = v.ws.browser.items.items[idx];
    const t = &v.tok;
    const col = t.accent;
    switch (current(v, L, p)) {
        .none => {},
        .lane => |w| clipAt(v, e, L, p, w.row, w.at, it.title, col, L.lanes),
        .new_lane => |w| {
            const band = Rect{ .x = L.arr.x, .y = w.row.y, .w = L.arr.w, .h = w.row.h };
            e.rect(band, tk.withAlpha(t.surface_hover, 150), 0, L.arr);
            outline(e, band, tk.withAlpha(col, 200), L.arr);
            const hx = if (L.hdr_right) L.headers.x else L.arr.x;
            // under the + Track / + MIDI / + Return row that sits at the top of this space
            const ly = if (w.row.h >= vw.Layout.add_row_h + 18) w.row.y + w.row.h - 8 else w.row.y + w.row.h - 4;
            e.text(.xs_medium, "+ New track", hx + 10, ly, t.text_primary, L.arr);
            clipAt(v, e, L, p, w.row, w.at, it.title, col, L.lanes);
        },
        .slot => |w| slotClip(v, e, w.r, it.title, col),
        .new_col => |w| {
            const clip = v.sess.grid;
            e.rect(w.col, tk.withAlpha(t.surface_hover, 150), 0, clip);
            outline(e, w.col, tk.withAlpha(col, 200), clip);
            vw.textFit(e, .micro, "+ New track", w.col.x + 6, w.col.y + 15, t.text_primary, w.col.w - 10, clip);
            slotClip(v, e, w.r, it.title, col);
        },
    }
}

fn outline(e: *draw.Emitter, r: Rect, c: tk.Rgba, clip: Rect) void {
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, c, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, c, 0, clip);
}

fn clipAt(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, row: Rect, at: Tick, name: []const u8, col: tk.Rgba, clip: Rect) void {
    const t = &v.tok;
    const x0 = v.tickToX(L, at);
    const x1 = v.tickToX(L, at + lengthTicks(v, p));
    const r = Rect{ .x = x0, .y = row.y + 1, .w = @max(4, x1 - x0), .h = @max(4, row.h - 2) };
    e.rect(r, tk.withAlpha(col, 110), 2, clip);
    const title_h: f32 = @min(14, r.h / 2);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = title_h }, tk.withAlpha(col, 210), 2, clip);
    const cl = r.intersect(clip);
    vw.textFit(e, .micro, std.fs.path.stem(name), r.x + 4, r.y + title_h - 3.5, vw.inkOn(t, col), r.w - 8, cl);
    wave(v, e, .{ .x = r.x + 1, .y = r.y + title_h, .w = r.w - 2, .h = r.h - title_h - 1 }, tk.withAlpha(t.text_primary, 200), cl);
    outline(e, r, t.text_primary, clip);
}

fn slotClip(v: *View, e: *draw.Emitter, r: Rect, name: []const u8, col: tk.Rgba) void {
    const t = &v.tok;
    const clip = v.sess.grid;
    e.rect(r, tk.withAlpha(col, 170), 0, clip);
    wave(v, e, .{ .x = r.x + 20, .y = r.y + 2, .w = r.w - 22, .h = r.h - 4 }, tk.withAlpha(t.text_primary, 90), r);
    e.triangle(.{ .x = r.x + 7, .y = r.y + r.h / 2 - 4, .w = 7, .h = 8 }, t.text_primary, clip);
    vw.textFit(e, .micro, std.fs.path.stem(name), r.x + 21, r.y + r.h / 2 + 3.5, t.text_primary, r.w - 24, r);
    outline(e, r, t.text_primary, clip);
}

/// The waveform: one bar per peak column, mirrored around the middle.
fn wave(v: *const View, e: *draw.Emitter, r: Rect, c: tk.Rgba, clip: Rect) void {
    const pk = &v.drop.peek;
    if (!pk.ready or pk.n == 0 or r.w < 4 or r.h < 4) return;
    const n: usize = pk.n;
    const bw = r.w / @as(f32, @floatFromInt(n));
    const mid = r.y + r.h / 2;
    for (pk.peaks[0..n], 0..) |q, k| {
        const a = @as(f32, @floatFromInt(q)) / 255 * (r.h / 2);
        if (a < 0.5) continue;
        e.rect(.{ .x = r.x + @as(f32, @floatFromInt(k)) * bw, .y = mid - a, .w = @max(1, bw - 0.5), .h = 2 * a }, c, 0, clip);
    }
}

// ------------------------------------------------------------------ MCP tree

/// `drop.preview` while a sample is dragged: where it would land (kind, track, scene, tick,
/// length) and whether its waveform is shown.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    const p = v.project orelse return;
    const idx = dragged(v) orelse return;
    const L = v.layout();
    const it = v.ws.browser.items.items[idx];
    const where = current(v, L, p);
    var vb: [256]u8 = undefined;
    const F = std.fmt.bufPrint;
    const len = lengthTicks(v, p);
    const wavy = v.drop.peek.ready and v.drop.peek.n > 0;
    const val: []const u8, const r: Rect = switch (where) {
        .none => .{ try F(&vb, "{{\"kind\":\"none\"}}", .{}), .{} },
        .lane => |x| .{ try F(&vb, "{{\"kind\":\"lane\",\"track\":{d},\"at\":{d},\"length\":{d},\"waveform\":{}}}", .{ p.tracks.items[x.ti].id, x.at, len, wavy }), x.row },
        .new_lane => |x| .{ try F(&vb, "{{\"kind\":\"new_lane\",\"track\":0,\"at\":{d},\"length\":{d},\"waveform\":{}}}", .{ x.at, len, wavy }), x.row },
        .slot => |x| .{ try F(&vb, "{{\"kind\":\"slot\",\"track\":{d},\"scene\":{d},\"length\":{d},\"waveform\":{}}}", .{ p.tracks.items[x.ti].id, p.scenes.items[x.si].id, len, wavy }), x.r },
        .new_col => |x| .{ try F(&vb, "{{\"kind\":\"new_column\",\"track\":0,\"scene\":{d},\"length\":{d},\"waveform\":{}}}", .{ p.scenes.items[x.si].id, len, wavy }), x.r },
    };
    try View.put(w, first, filter, .{ .id = "drop.preview", .parent = "app", .role = "status", .name = it.title, .rect = r, .visible = where != .none, .value = val });
}
