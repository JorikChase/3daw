//! Warp markers on arrangement clips (docs/live-gaps.md), clean-room from Live's manual
//! ("Warp Markers"): a warped audio clip shows its markers as handles on top of its waveform.
//!
//!   * Double-click in a warped clip's waveform: a marker there (pinning the source frame under
//!     the pointer to that musical position; nothing moves yet).
//!   * Drag a handle: the source frame it pins moves in time, so the audio on either side
//!     stretches or squeezes between the neighbouring markers (snaps to the grid; ⌘ = free).
//!   * Double-click a handle, or select it and press Delete: the marker goes (a clip keeps at
//!     least two).
//!
//! Every change is the model's `add_warp_marker` / `move_warp_marker` / `remove_warp_marker`; a
//! drag is one undo step. The engine stretches between markers with the clip's warp mode.
const std = @import("std");
const core = @import("core");
const vw = @import("view.zig");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const P = core.project;

/// Handle size: a tab at the top of the clip body plus a thin line below it.
pub const handle_w: f32 = 9;
pub const handle_h: f32 = 9;

/// The sorted markers of the content `key` (first 256) into `out`.
fn markersOf(p: *const core.Project, key: Id, out: []P.WarpMarker) []P.WarpMarker {
    var n: usize = 0;
    for (p.tracks.items) |t| for (t.warp_markers.items) |m| {
        if (m.clip != key or n == out.len) continue;
        var i = n;
        while (i > 0 and out[i - 1].tick > m.tick) : (i -= 1) out[i] = out[i - 1];
        out[i] = m;
        n += 1;
    };
    return out[0..n];
}

/// Draw the clip's markers (`w`: its sorted markers and left-edge content tick) with handles,
/// and register each handle as a `.warp_marker` hit target.
pub fn emit(v: *View, e: *draw.Emitter, L: Layout, c: *const core.Clip, ms: []const P.WarpMarker, tau0: f64, r: Rect, body: Rect) void {
    const t = &v.tok;
    const lc = L.lanes;
    for (ms) |m| {
        const tl = @as(f64, @floatFromInt(c.start)) + @as(f64, @floatFromInt(m.tick)) - tau0;
        const x = v.tickToX(L, @intFromFloat(@round(tl)));
        if (x < r.x - 0.5 or x > r.x + r.w + 0.5) continue;
        const sel = v.warp_sel != null and v.warp_sel.? == m.id;
        const hot = sel or v.hover == .warp_marker and v.hover.warp_marker == m.id;
        const col = if (sel) t.accent else t.text_primary;
        e.rect(.{ .x = x - 0.5, .y = body.y, .w = 1, .h = body.h }, tk.withAlpha(col, if (hot) 230 else 140), 0, lc);
        const hr = Rect{ .x = x - handle_w / 2, .y = body.y, .w = handle_w, .h = @min(handle_h, body.h) };
        e.rect(if (hot) hr else .{ .x = x - 2.5, .y = body.y, .w = 5, .h = @min(4, body.h) }, col, 1, lc);
        if (body.h >= 6) v.node(.{ .warp_marker = m.id }, hr, lc);
    }
}

/// Pointer down on a marker handle, or a double-click in a warped clip's waveform. True if
/// handled.
pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    _ = mods;
    switch (target) {
        .warp_marker => |mid| {
            const loc = P.findWarpMarker(p, mid) orelse return true;
            const m = p.tracks.items[loc.track].warp_markers.items[loc.index];
            if (clicks >= 2) {
                remove(v, p, mid);
                return true;
            }
            v.warp_sel = mid;
            // the clip under the pointer gives the marker's timeline offset
            const cid = v.clipUnder(x, y) orelse return true;
            const cl = p.findClip(cid) orelse return true;
            const c = &p.tracks.items[cl.track].clips.items[cl.clip];
            var buf: [256]P.WarpMarker = undefined;
            const ms = markersOf(p, m.clip, &buf);
            if (ms.len < 2) return true;
            const tau0 = P.warpTickAt(ms, @floatFromInt(c.offset));
            // neighbours: the marker stays strictly between them
            var lo: Tick = std.math.minInt(Tick) / 4;
            var hi: Tick = std.math.maxInt(Tick) / 4;
            for (ms) |o| {
                if (o.id == mid) continue;
                if (o.tick < m.tick) lo = @max(lo, o.tick + 1) else hi = @min(hi, o.tick - 1);
            }
            v.drag = .{ .warp_marker = .{ .marker = mid, .x0 = x, .tick0 = m.tick, .frame = m.frame, .lo = lo, .hi = hi, .base = c.start - @as(Tick, @intFromFloat(@round(tau0))), .last = m.tick } };
            return true;
        },
        .clip => |cid| {
            if (clicks < 2) return false;
            const cl = p.findClip(cid) orelse return false;
            const c = &p.tracks.items[cl.track].clips.items[cl.clip];
            if (!c.warp.on) return false;
            // the waveform only (the title strip keeps its own double-click)
            const r = v.trackRow(L, cl.track);
            if (y < r.y + 14) return false;
            var buf: [256]P.WarpMarker = undefined;
            const ms = markersOf(p, P.contentKey(c.link, c.id), &buf);
            if (ms.len < 2) return false;
            const tau0 = P.warpTickAt(ms, @floatFromInt(c.offset));
            const tl = v.xToTick(L, x);
            const tick: Tick = @intFromFloat(@round(@as(f64, @floatFromInt(tl - c.start)) + tau0));
            const frame: i64 = @intFromFloat(@round(P.warpFrameAt(ms, @floatFromInt(tick))));
            v.edit(.{ .add_warp_marker = .{ .clip = cid, .frame = frame, .tick = tick } }, 0);
            v.sel_clip = cid;
            return true;
        },
        else => {
            v.warp_sel = null;
            return false;
        },
    }
}

pub fn pointerDrag(v: *View, x: f32, mods: T.Mods) void {
    const d = &v.drag.warp_marker;
    // snap the marker's timeline position, then back to content time
    const pos = v.snap(d.base + d.tick0 + v.dxToTicks(x - d.x0), mods);
    const tick = std.math.clamp(pos - d.base, d.lo, d.hi);
    if (tick == d.last) return;
    d.last = tick;
    v.edit(.{ .move_warp_marker = .{ .marker = d.marker, .frame = d.frame, .tick = tick } }, v.dragKey(0x57, d.marker));
}

/// Delete / Backspace with a marker selected. True if handled.
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    _ = mods;
    const mid = v.warp_sel orelse return false;
    switch (key) {
        .delete, .backspace => {
            remove(v, p, mid);
            return true;
        },
        .escape => {
            v.warp_sel = null;
            return true;
        },
        else => return false,
    }
}

fn remove(v: *View, p: *const core.Project, mid: Id) void {
    v.warp_sel = null;
    const loc = P.findWarpMarker(p, mid) orelse return;
    const key = p.tracks.items[loc.track].warp_markers.items[loc.index].clip;
    var n: usize = 0;
    for (p.tracks.items) |t| for (t.warp_markers.items) |m| {
        n += @intFromBool(m.clip == key);
    };
    if (n <= 2) return; // a warped clip keeps two markers (Live: the first and last stay)
    v.edit(.{ .remove_warp_marker = .{ .marker = mid } }, 0);
}
