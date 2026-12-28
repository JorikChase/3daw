//! D195 the Synth Station's playing view: the sounds as an open list, eight large macros that say what
//! they move, an XY pad over two of them, the handful of controls that shape any sound, and a keyboard
//! large enough to play. Nothing to patch here; the other designs are one click away.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw_ = @import("draw.zig");
const vw = @import("view.zig");
const U = @import("station_ui.zig");

const Rect = draw_.Rect;
const S = core.station;
const s_ = S.s;
const Ctx = U.Ctx;

pub fn draw(c: *const Ctx, r0: Rect) void {
    var r = r0;
    const g: f32 = 5;
    const wide = r.w >= 700 and r.h >= 380;
    if (wide) {
        const w = std.math.clamp(r.w * 0.2, 190, 280);
        sounds(c, .{ .x = r.x, .y = r.y, .w = w, .h = r.h });
        r.x += w + g;
        r.w -= w + g;
        const kh = std.math.clamp(r.h * 0.2, 80, 170);
        U.keyboard(c, .{ .x = r.x, .y = r.y + r.h - kh, .w = r.w, .h = kh });
        r.h -= kh + g;
    } else if (r.h > 170) {
        U.keyboard(c, .{ .x = r.x, .y = r.y + r.h - 40, .w = r.w, .h = 40 });
        r.h -= 40 + g;
    }
    // the pad, square, and what is heard; the macros and the tone controls beside them
    const pw = @min(r.h, r.w * (if (wide) @as(f32, 0.38) else 0.3));
    const ph: f32 = if (wide) @min(r.h, pw + 24) else r.h;
    pad(c, .{ .x = r.x, .y = r.y, .w = pw, .h = ph });
    if (r.h - ph > 60) heard(c, .{ .x = r.x, .y = r.y + ph + g, .w = pw, .h = r.h - ph - g });
    const x = r.x + pw + g;
    const w = r.w - pw - g;
    if (!wide) return macros(c, .{ .x = x, .y = r.y, .w = w, .h = r.h });
    const th = std.math.clamp(r.h * 0.32, 92, 190);
    macros(c, .{ .x = x, .y = r.y, .w = w, .h = r.h - th - g });
    tone(c, .{ .x = x, .y = r.y + r.h - th, .w = w, .h = th });
}

fn card(c: *const Ctx, r: Rect, name: []const u8) Rect {
    c.box(r, c.t.surface_panel, 5, .panel);
    U.hud.edge(c.e, c.t, r, c.clip);
    U.hud.rule(c.e, c.t, r, r.y + 20.5, null, c.acc, c.clip);
    U.hud.focus(c.v, c.e, c.t, c.host, 200 + @as(u32, name[0]) + @as(u32, @intCast(name.len)) * 256, r, c.clip);
    c.e.text(.xs_medium, name, r.x + 9, r.y + 15, c.ink, c.clip.intersect(r));
    return .{ .x = r.x + 9, .y = r.y + 23, .w = r.w - 18, .h = r.h - 31 };
}

/// The sounds, always open: press = load and hear.
fn sounds(c: *const Ctx, r: Rect) void {
    const s = c.st();
    var q = card(c, r, "Sounds");
    const cats = std.meta.tags(S.presets.Cat);
    const cw = q.w / 2;
    for (cats, 0..) |k, i| {
        const b: Rect = .{ .x = q.x + cw * @as(f32, @floatFromInt(i % 2)), .y = q.y + 21 * @as(f32, @floatFromInt(i / 2)), .w = cw - (if (i % 2 == 0) @as(f32, 3) else 0), .h = 18 };
        c.chip(b, k.label(), s.cat == i, .preset_cat, i);
    }
    const used = 21 * @as(f32, @floatFromInt((cats.len + 1) / 2)) + 6;
    q.y += used;
    q.h -= used + 14;
    const now = U.presetNow(c.p);
    var n: usize = 0;
    for (&S.presets.all) |*pr| n += @intFromBool(@intFromEnum(pr.cat) == s.cat);
    const rh = std.math.clamp(q.h / @as(f32, @floatFromInt(@max(1, n))), 16, 30);
    var y = q.y;
    for (&S.presets.all, 0..) |*pr, i| {
        if (@intFromEnum(pr.cat) != s.cat) continue;
        if (y + rh > q.y + q.h + 1) break;
        const b: Rect = .{ .x = q.x, .y = y, .w = q.w, .h = rh - 2 };
        if (now != i) c.box(b, c.t.surface_raised, 3, .chip);
        U.listRow(c, b, pr.name, now == i, .preset_row, i);
        y += rh;
    }
    c.label("Press to load, hold to hear", q.x, r.y + r.h - 8, q.w, c.dim);
}

/// What macro `m` moves: "Filter 1 Cutoff, Reverb Mix"; empty = nothing yet.
fn moves(c: *const Ctx, m: usize, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var n: usize = 0;
    for (0..S.n_routes) |k| if (S.routeOf(c.p, k)) |r| {
        if (r.src_i != S.src_macro1 + m) continue;
        if (n > 0) w.writeAll(", ") catch break;
        w.writeAll(U.short(c.p, r.dst)) catch break;
        n += 1;
    };
    return w.buffered();
}

fn macros(c0: *const Ctx, r: Rect) void {
    var big = c0.*;
    big.knob_max = 84;
    const c = &big;
    const q = card(c, r, "Macros");
    const cols: usize = if (q.w / q.h > 3.4) 8 else 4;
    const rows = S.n_macros / cols;
    const cw = q.w / @as(f32, @floatFromInt(cols));
    const ch = q.h / @as(f32, @floatFromInt(rows));
    for (0..S.n_macros) |k| {
        const cell: Rect = .{ .x = q.x + cw * @as(f32, @floatFromInt(k % cols)), .y = q.y + ch * @as(f32, @floatFromInt(k / cols)), .w = cw - 4, .h = ch - 4 };
        const cap = ch > 84;
        const kh = @min(@min(107, cell.w + 11), cell.h - @as(f32, if (cap) 16 else 0));
        const y = cell.y + @max(0, (cell.h - kh - 16) / 2);
        U.knob(c, .{ .x = cell.x, .y = y, .w = cell.w, .h = kh }, S.macro0 + k, U.short(c.p, S.macro0 + k));
        if (!cap) continue;
        var b: [128]u8 = undefined;
        const m = moves(c, k, &b);
        const on = c.st().src == S.src_macro1 + k;
        const lab = if (m.len > 0) m else "not cabled";
        // the caption is the macro's plug too: onto a control = cable
        const cr: Rect = .{ .x = cell.x, .y = y + kh, .w = cell.w, .h = 15 };
        if (on) c.box(cr, c.t.surface_hover, 3, .chip);
        c.centered(lab, cr.inset(2), cr.y + 11, if (m.len > 0) c.mod else c.dim);
        c.hit(.src, S.src_macro1 + k, cr);
    }
}

/// Controls that shape any sound, by name.
fn tone(c0: *const Ctx, r: Rect) void {
    var big = c0.*;
    big.knob_max = 60;
    const c = &big;
    const sc = c.st().scene;
    const q = card(c, r, "Tone");
    const A = S.at(sc, 0);
    var l: U.List = .{};
    if (c.p[A + s_.type1] != 0) l.addAll(A, &.{ s_.cutoff1, s_.res1, s_.env1 }) else if (c.p[A + s_.type2] != 0) l.addAll(A, &.{ s_.cutoff2, s_.res2, s_.env2 });
    l.addAll(A, &.{ s_.amp, s_.amp + 2, s_.amp + 4, s_.amp + 5, s_.portamento, s_.width });
    // the mix of each effect at the end of the way out
    for (S.fx_order[12..]) |slot| {
        if (c.p[S.fxType(slot)] == 0) continue;
        for (0..12) |k| {
            const d = S.dynOf(c.p, S.fxParam(slot, k)).?;
            if (d.kind == .f and std.mem.eql(u8, d.name, "Mix")) l.add(S.fxParam(slot, k));
        }
    }
    const n: f32 = @floatFromInt(l.n);
    const cols = @min(n, @floor(q.w / 58));
    const rows = @ceil(n / cols);
    const cw = @min(150, q.w / cols);
    const ch = q.h / rows;
    for (l.s(), 0..) |i, k| {
        const col: f32 = @floatFromInt(k % @as(usize, @intFromFloat(cols)));
        const row: f32 = @floatFromInt(k / @as(usize, @intFromFloat(cols)));
        // the mixes of two effects would read the same: the effect's name says which
        const nm = if (i < 219 and i >= 11) blk: {
            const ty = S.fxType((i - 11) / 13);
            break :blk S.rows[ty].choices[@intFromFloat(c.p[ty])];
        } else U.short(c.p, i);
        U.knob(c, .{ .x = q.x + cw * col, .y = q.y + ch * row + @max(0, (ch - 96) / 2), .w = cw, .h = @min(ch, 96) }, i, nm);
    }
}

fn pad(c: *const Ctx, r: Rect) void {
    const s = c.st();
    var q = card(c, r, "Pad");
    // the axes: a press takes the next macro
    var b: [48]u8 = undefined;
    const aw = @min(74, (r.w - 50) / 2);
    for (0..2) |k| {
        const name = std.fmt.bufPrint(&b, "{s}: Macro {d}", .{ if (k == 0) "X" else "Y", s.arr.xy[k] + 1 }) catch "";
        c.chip(.{ .x = r.x + r.w - (aw + 3) * @as(f32, @floatFromInt(2 - k)) - 5, .y = r.y + 3, .w = aw, .h = 16 }, name, false, .pad_axis, k);
    }
    q = .{ .x = r.x + 6, .y = r.y + 23, .w = r.w - 12, .h = r.h - 29 };
    U.well(c, q);
    for (1..4) |k| {
        const u = @as(f32, @floatFromInt(k)) / 4;
        c.e.rect(.{ .x = q.x + q.w * u, .y = q.y, .w = 1, .h = q.h }, c.t.surface_raised, 0, c.clip);
        c.e.rect(.{ .x = q.x, .y = q.y + q.h * u, .w = q.w, .h = 1 }, c.t.surface_raised, 0, c.clip);
    }
    const x = q.x + q.w * c.p[S.macro0 + s.arr.xy[0]];
    const y = q.y + q.h * (1 - c.p[S.macro0 + s.arr.xy[1]]);
    c.e.rect(.{ .x = x - 0.5, .y = q.y, .w = 1, .h = q.h }, tk.withAlpha(c.acc, 140), 0, c.clip.intersect(q));
    c.e.rect(.{ .x = q.x, .y = y - 0.5, .w = q.w, .h = 1 }, tk.withAlpha(c.acc, 140), 0, c.clip.intersect(q));
    if (U.hud.on(c.t)) {
        U.hud.sight(c.e, c.t, q, x, y, .{ c.p[S.macro0 + s.arr.xy[0]], c.p[S.macro0 + s.arr.xy[1]] }, c.clip);
    } else {
        c.e.rect(.{ .x = x - 9, .y = y - 9, .w = 18, .h = 18 }, c.acc, 9, c.clip.intersect(q));
        c.e.rect(.{ .x = x - 4, .y = y - 4, .w = 8, .h = 8 }, c.ink, 4, c.clip.intersect(q));
    }
    if (q.h > 90) for (0..2) |k| {
        const m = moves(c, s.arr.xy[k], &b);
        const lab = if (m.len > 0) m else "not cabled";
        if (k == 0) c.label(lab, q.x + q.w - @min(q.w * 0.6, c.e.measure(.micro, lab)) - 6, q.y + q.h - 6, q.w * 0.6, c.dim) else c.label(lab, q.x + 6, q.y + 12, q.w - 12, c.dim);
    };
    c.hit(.pad, 0, q);
}
pub fn dragPad(v: *vw.View, r: Rect, x: f32, y: f32) void {
    const s = &v.station;
    U.set(v, S.macro0 + s.arr.xy[0], std.math.clamp((x - r.x) / r.w, 0, 1), s.key);
    if (s.arr.xy[1] != s.arr.xy[0]) U.set(v, S.macro0 + s.arr.xy[1], std.math.clamp(1 - (y - r.y) / r.h, 0, 1), s.key);
}

fn heard(c: *const Ctx, r: Rect) void {
    U.output(c, card(c, r, "Output"));
}
