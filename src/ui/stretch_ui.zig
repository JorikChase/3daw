//! D118 clip stretch, clean-room from Live 12's manual (§42.16 "Stretch Warped Clip": Shift-drag
//! on a clip; §6.7 clips snap to the editing grid; §6.10 Cmd bypasses the grid): hold Shift and
//! drag near a clip's left or right edge, and the clip (or every selected clip, when it is one
//! of them) stretches or shrinks in time. Audio is warped (Warp switches on if it was off), so
//! the material plays slower or faster instead of being trimmed; MIDI notes scale with the clip.
//! The opposite edge of the clips' joint span stays put. The pointer shows the stretch cursor
//! while Shift is held over an edge; the new extent is outlined during the drag with its ratio,
//! and the release is one `arrange .stretch` request = one undo step.
const std = @import("std");
const core = @import("core");
const vw = @import("view.zig");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const arrsel = @import("arrsel_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Id = core.Id;
const Tick = core.Tick;
const A = core.arrange;
const tpq = core.time.ticks_per_quarter;

pub const max_clips = 64;

pub const State = struct {
    ids: [max_clips]Id = undefined,
    n: usize = 0,
    /// The clips' joint span before the drag and the edge being dragged.
    from: A.Range = .{ .start = 0, .end = 0 },
    right: bool = true,
    x0: f32 = 0,
    /// The dragged edge now (snapped).
    edge: Tick = 0,
};

/// How close to an edge (points) a Shift-press counts as "at the edge", beyond the edge handle.
const near: f32 = 10;

fn spanOf(p: *const core.Project, id: Id) ?struct { start: Tick, end: Tick, track: usize } {
    return switch (core.project.findAnyClip(p, id) orelse return null) {
        .audio => |l| .{ .start = p.tracks.items[l.track].clips.items[l.clip].start, .end = p.tracks.items[l.track].clips.items[l.clip].start + p.tracks.items[l.track].clips.items[l.clip].length, .track = l.track },
        .midi => |l| .{ .start = p.tracks.items[l.track].midi_clips.items[l.index].start, .end = p.tracks.items[l.track].midi_clips.items[l.index].start + p.tracks.items[l.track].midi_clips.items[l.index].length, .track = l.track },
    };
}

/// The clip and edge a Shift-press at (x, y) on `target` would stretch, or null.
pub fn edgeAt(v: *const View, L: Layout, p: *const core.Project, target: vw.Target, x: f32) ?struct { clip: Id, right: bool } {
    switch (target) {
        .clip_l, .midi_clip_l => |id| return .{ .clip = id, .right = false },
        .clip_r, .midi_clip_r => |id| return .{ .clip = id, .right = true },
        .clip, .midi_clip => |id| {
            const s = spanOf(p, id) orelse return null;
            const x0 = v.tickToX(L, s.start);
            const x1 = v.tickToX(L, s.end);
            if (x1 - x0 < near * 3) return null;
            if (x - x0 <= near) return .{ .clip = id, .right = false };
            if (x1 - x <= near) return .{ .clip = id, .right = true };
            return null;
        },
        else => return null,
    }
}

/// Shift-press near a clip edge: start a stretch. True if consumed.
pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, mods: T.Mods) bool {
    if (!mods.shift or mods.alt) return false; // ⇧⌘ = stretch off the grid
    const hit = edgeAt(v, L, p, target, x) orelse return false;
    const st = &v.stretch;
    st.n = 0;
    // the selected clips when this is one of them, else this clip alone
    var sel: std.ArrayList(Id) = .empty;
    defer sel.deinit(v.gpa);
    arrsel.selectedClips(v, p, &sel, v.gpa) catch {};
    if (std.mem.indexOfScalar(Id, sel.items, hit.clip) != null and sel.items.len > 1) {
        for (sel.items) |id| if (st.n < max_clips) {
            st.ids[st.n] = id;
            st.n += 1;
        };
    } else {
        st.ids[0] = hit.clip;
        st.n = 1;
        arrsel.selectClip(v, p, hit.clip);
    }
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = std.math.minInt(Tick);
    for (st.ids[0..st.n]) |id| if (spanOf(p, id)) |s| {
        lo = @min(lo, s.start);
        hi = @max(hi, s.end);
    };
    if (hi <= lo) return false;
    st.from = .{ .start = lo, .end = hi };
    st.right = hit.right;
    st.x0 = x;
    st.edge = if (hit.right) hi else lo;
    v.drag = .{ .stretch = .{} };
    return true;
}

fn minLen(st: *const State) Tick {
    return @divTrunc(tpq, 16) * @as(Tick, @intCast(@max(1, st.n)));
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, mods: T.Mods) void {
    _ = p;
    const st = &v.stretch;
    const raw = (if (st.right) st.from.end else st.from.start) + v.dxToTicks(x - st.x0);
    // snaps to the grid (Live §6.7); ⌘ drags freely (§6.10) — View.snap handles both
    const e = v.snap(raw, mods);
    st.edge = if (st.right) @max(st.from.start + minLen(st), e) else std.math.clamp(e, 0, st.from.end - minLen(st));
}

/// The span the clips will have.
pub fn span(st: *const State) A.Range {
    return if (st.right) .{ .start = st.from.start, .end = st.edge } else .{ .start = st.edge, .end = st.from.end };
}

pub fn pointerUp(v: *View) void {
    const st = &v.stretch;
    const to = span(st);
    if (st.n == 0 or (to.start == st.from.start and to.end == st.from.end)) return;
    const ids = v.batch.allocator().dupe(Id, st.ids[0..st.n]) catch return;
    v.req(.{ .arrange = .{ .op = .stretch, .clips = ids, .range = st.from, .at = to.start, .span = to.len() } });
    if (v.arr.on) {
        const r = arrsel.range(v);
        if (r.start == st.from.start and r.end == st.from.end) {
            const fc = v.arr.from_clip;
            v.arr.t0 = to.start;
            v.arr.t1 = to.end;
            v.arr.from_clip = fc;
        }
    }
    const pct = @as(f64, @floatFromInt(to.len())) / @as(f64, @floatFromInt(st.from.len())) * 100;
    @import("areas_view.zig").say(v, "Stretched {d} clip(s) to {d:.0}%", .{ st.n, pct });
}

/// During the drag: each clip's new extent outlined, the ratio by the dragged edge.
pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    if (v.drag != .stretch) return;
    const st = &v.stretch;
    const t = &v.tok;
    const to = span(st);
    const fl = @as(f64, @floatFromInt(st.from.len()));
    for (st.ids[0..st.n]) |id| {
        const s = spanOf(p, id) orelse continue;
        const f0 = @as(f64, @floatFromInt(s.start - st.from.start)) / fl;
        const f1 = @as(f64, @floatFromInt(s.end - st.from.start)) / fl;
        const tl = @as(f64, @floatFromInt(to.len()));
        const a0 = to.start + @as(Tick, @intFromFloat(@round(f0 * tl)));
        const a1 = to.start + @as(Tick, @intFromFloat(@round(f1 * tl)));
        const row = v.trackRow(L, s.track);
        const x0 = v.tickToX(L, a0);
        const r = draw.Rect{ .x = x0, .y = row.y + 1, .w = v.tickToX(L, a1) - x0, .h = row.h - 2 };
        e.rect(r, tk.withAlpha(t.accent, 40), 2, L.lanes);
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1.5 }, t.accent, 0, L.lanes);
        e.rect(.{ .x = r.x, .y = r.y + r.h - 1.5, .w = r.w, .h = 1.5 }, t.accent, 0, L.lanes);
        e.rect(.{ .x = r.x, .y = r.y, .w = 1.5, .h = r.h }, t.accent, 0, L.lanes);
        e.rect(.{ .x = r.x + r.w - 1.5, .y = r.y, .w = 1.5, .h = r.h }, t.accent, 0, L.lanes);
    }
    var buf: [24]u8 = undefined;
    const pct = @as(f64, @floatFromInt(to.len())) / fl * 100;
    const label = std.fmt.bufPrint(&buf, "{d:.0}%", .{pct}) catch "";
    const ex = v.tickToX(L, st.edge);
    const ey = v.pointer[1] - 16;
    const w = e.measure(.sm, label) + 8;
    const box = draw.Rect{ .x = if (st.right) ex + 4 else ex - w - 4, .y = ey, .w = w, .h = 15 };
    e.rect(box, t.accent, 3, L.lanes);
    e.text(.sm, label, box.x + 4, box.y + 11, vw.inkOn(t, t.accent), box);
}

/// Hover: Shift held over a clip edge shows the stretch cursor.
pub fn hoverCursor(v: *const View) bool {
    if (!v.held.shift or v.held.alt) return false;
    const p = v.project orelse return false;
    return edgeAt(v, v.layout(), p, v.hover, v.pointer[0]) != null;
}
