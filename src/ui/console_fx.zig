//! Console look (D76) for the generic FX editors (compressor, limiter, multiband, saturator,
//! delay, Tune): an instrument display in the space the parameter columns leave free — transfer
//! curve in LED cells with a dotted curve, gain-reduction history hanging from the top in cells,
//! a 7-segment GR readout and LED columns; the saturator's drive curve; the delay's echo taps;
//! Tune's note and cents. Display only: no ids, no hit nodes (the parameters stay the
//! interactive rows), so layout, the MCP tree and interaction are unchanged.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");

const Rect = draw.Rect;
const F = core.fx;

/// Per-device GR history (UI state, newest last), filled while the editor is drawn.
pub const History = struct {
    pub const len = 96;
    pub const slots = 16;
    dev: [slots]core.Id = @splat(0),
    gr: [slots][len][3]f32 = undefined,
    n: [slots]usize = @splat(0),
    age: [slots]u32 = @splat(0),
    clock: u32 = 0,

    pub fn push(h: *History, dev: core.Id, g: [3]f32) []const [3]f32 {
        h.clock +%= 1;
        var slot: usize = 0;
        var oldest: u32 = std.math.maxInt(u32);
        for (h.dev, 0..) |d, i| {
            if (d == dev) {
                slot = i;
                break;
            }
            if (h.age[i] < oldest) {
                oldest = h.age[i];
                slot = i;
            }
        } else {
            h.dev[slot] = dev;
            h.n[slot] = 0;
        }
        h.age[slot] = h.clock;
        const buf = &h.gr[slot];
        if (h.n[slot] == len) {
            std.mem.copyForwards([3]f32, buf[0 .. len - 1], buf[1..len]);
            buf[len - 1] = g;
        } else {
            buf[h.n[slot]] = g;
            h.n[slot] += 1;
        }
        return buf[0..h.n[slot]];
    }
};

pub const Ctx = struct {
    t: *const tk.Tokens,
    kind: core.project.DeviceKind,
    fx: [32]f32,
    n_fx: usize,
    gr: [3]f32,
    hist: [History.len][3]f32,
    n_hist: usize,
    color: tk.Rgba,
    bypass: bool,
    note_buf: [8]u8 = undefined,
    note_len: usize = 0,
    cents: f32 = 0,
    fn note(c: *const Ctx) []const u8 {
        return c.note_buf[0..c.note_len];
    }
};

fn param(c: *const Ctx, name: []const u8) f32 {
    const kind = core.project.fxKind(c.kind) orelse return 0;
    for (F.specs(kind), 0..) |s, i| if (i < c.n_fx and std.ascii.eqlIgnoreCase(s.name, name)) return c.fx[i];
    return 0;
}

fn label(e: *draw.Emitter, t: *const tk.Tokens, x: f32, y: f32, s: []const u8, clip: Rect) void {
    var b: [48]u8 = undefined;
    e.text(.micro, skin.caps(t, &b, s), x, y, t.text_dim, clip);
}

/// Custom draw for the display leaf the FX body adds beside its parameter columns.
pub fn draw_(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Ctx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    const l = &t.look;
    if (r.w < 120 or r.h < 60) return;
    const cl = r.intersect(clip);
    const col = if (c.bypass) tk.withAlpha(c.color, 110) else c.color;
    const ro_w: f32 = if (r.w > 360) 150 else 0; // readout column at the right when there is room
    const g = Rect{ .x = r.x, .y = r.y + 4, .w = r.w - ro_w - (if (ro_w > 0) @as(f32, 10) else 0), .h = r.h - 8 };
    switch (c.kind) {
        .compressor, .limiter => {
            const sq = @min(g.h, g.w * 0.4);
            transfer(e, t, .{ .x = g.x, .y = g.y, .w = sq, .h = sq }, c, col, cl);
            grHistory(e, t, .{ .x = g.x + sq + 8, .y = g.y, .w = g.w - sq - 8, .h = sq }, c, col, 0, cl);
        },
        .multiband => {
            const bw = (g.w - 16) / 3;
            for (0..3) |b| grHistory(e, t, .{ .x = g.x + @as(f32, @floatFromInt(b)) * (bw + 8), .y = g.y, .w = bw, .h = g.h }, c, col, b, cl);
        },
        .saturator => transfer(e, t, .{ .x = g.x, .y = g.y, .w = @min(g.h, g.w), .h = @min(g.h, g.w) }, c, col, cl),
        .delay => taps(e, t, g, c, col, cl),
        .tune => pitchGrid(e, t, g, c, col, cl),
        else => {},
    }
    if (ro_w == 0 and c.kind != .tune) return;
    const rx = if (ro_w > 0) r.x + r.w - ro_w else r.x;
    var buf: [32]u8 = undefined;
    switch (c.kind) {
        .compressor, .limiter, .multiband => {
            label(e, t, rx, r.y + 12, "Gain reduction", cl);
            const grv = if (@abs(c.gr[0]) < 0.05) 0 else -@abs(c.gr[0]);
            const s = std.fmt.bufPrint(&buf, "{d:.1}", .{grv}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
            // IN-style LED columns: one per band
            const nb: usize = if (c.kind == .multiband) 3 else 1;
            const top = r.y + 26 + l.type.readout;
            const h = @max(20, r.y + r.h - top - 14);
            for (0..nb) |b| {
                const x = rx + @as(f32, @floatFromInt(b)) * 16;
                skin.grLed(e, t, .{ .x = x, .y = top, .w = 10, .h = h }, c.gr[b], 24, col, cl);
                label(e, t, x, top + h + 10, if (nb == 1) "GR" else ([_][]const u8{ "L", "M", "H" })[b], cl);
            }
        },
        .saturator => {
            label(e, t, rx, r.y + 12, "Drive", cl);
            const s = std.fmt.bufPrint(&buf, "{d:.1}", .{param(c, "Drive")}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
        },
        .delay => {
            label(e, t, rx, r.y + 12, "Feedback", cl);
            const s = std.fmt.bufPrint(&buf, "{d:.0}", .{param(c, "Feedback") * 100}) catch "";
            const w = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
            e.text(.micro, "%", rx + w + 4, r.y + 18 + l.type.readout, t.text_dim, cl);
        },
        .tune => {
            const x = if (ro_w > 0) rx else r.x + 8;
            label(e, t, x, r.y + 12, "Note", cl);
            e.text(.xl, if (c.note_len > 0) c.note() else "--", x, r.y + 18 + l.type.readout * 0.8, col, cl);
            label(e, t, x + 60, r.y + 12, "Cents", cl);
            const s = std.fmt.bufPrint(&buf, "{d:.0}", .{c.cents}) catch "";
            _ = skin.readout(e, t, x + 60, r.y + 18, l.type.readout, if (c.note_len > 0) s else "--", col, cl);
        },
        else => {},
    }
}

/// Static transfer curve: cells under the curve, the curve dotted on top. x: input −60..0 dB.
fn transfer(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = skin.well(t, col);
    skin.wellRect(e, t, r, W, clip);
    // unity diagonal
    const dg = r.inset(3);
    e.segment(dg.x, dg.y + dg.h, dg.x + dg.w, dg.y, 1, W.grid, clip);
    var ys: [64]f32 = undefined;
    for (&ys, 0..) |*y, i| {
        const in = -60 + 60 * @as(f32, @floatFromInt(i)) / 63;
        const out: f32 = switch (c.kind) {
            .compressor => blk: {
                const th = param(c, "Threshold");
                const ra = @max(0.25, param(c, "Ratio"));
                const kn = param(c, "Knee");
                const d = in - th;
                break :blk if (2 * d < -kn) in else if (2 * d > kn) th + d / ra else in + (1 / ra - 1) * (d + kn / 2) * (d + kn / 2) / (2 * @max(kn, 1e-3));
            },
            .limiter => @min(in + param(c, "Input"), param(c, "Ceiling")),
            .saturator => blk: {
                const drive = std.math.pow(f32, 10, param(c, "Drive") / 20);
                const x = std.math.pow(f32, 10, in / 20);
                const sat = std.math.tanh(x * drive) / @max(std.math.tanh(drive), 1e-3);
                break :blk 20 * std.math.log10(@max(sat, 1e-4));
            },
            else => in,
        };
        y.* = std.math.clamp(-out / 60, 0, 1);
    }
    const inner = r.inset(3);
    const l = &t.look;
    skin.data(e, t, inner, &ys, if (W.field) tk.withAlpha(W.data, 200) else (if (l.viz.gr == .line) tk.withAlpha(W.data, 60) else W.data), if (l.viz.gr == .line) .terrain else l.viz.gr, .{ inner.w / 24, inner.h / 24 }, clip);
    if (W.field) {
        prim.plot(e, inner, &ys, W.curve, .{ .width = @max(3, l.viz.curve_width) }, clip);
    } else skin.curve(e, t, inner, &ys, W.curve, l.viz.curve, clip);
}

/// GR history: cells hanging from the top (newest at the right), band `b`.
fn grHistory(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, b: usize, clip: Rect) void {
    const W = skin.well(t, col);
    skin.wellRect(e, t, r, W, clip);
    if (c.n_hist < 2) return;
    var ys: [History.len]f32 = undefined;
    const n = c.n_hist;
    for (0..n) |i| ys[i] = std.math.clamp(@abs(c.hist[i][b]) / 24, 0, 1);
    const inner = r.inset(3);
    const cols: f32 = @floatFromInt(@min(n, 48));
    // Field: GR as a white mass hanging from the top (R14 §4.2); the others in the data colour
    const gc = if (W.field) W.curve else W.data;
    skin.dataTop(e, t, inner, ys[n - @as(usize, @intFromFloat(cols)) .. n], gc, t.look.viz.gr, .{ inner.w / cols, @max(3, inner.h / 24) }, clip);
}

/// Echo taps: decaying dots at multiples of the delay time across two bars' worth.
fn taps(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col_in: tk.Rgba, clip: Rect) void {
    const W = skin.well(t, col_in);
    const col = W.data;
    const cells = t.look.viz.gr == .cells;
    skin.wellRect(e, t, r, W, clip);
    const fb = std.math.clamp(param(c, "Feedback"), 0, 1.1);
    const inner = r.inset(4);
    const n: usize = 16;
    var lvl: f32 = 1;
    for (0..n) |k| {
        const x = inner.x + inner.w * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n - 1));
        const h = inner.h * std.math.clamp(lvl, 0, 1);
        const bw = @max(4, inner.w / @as(f32, @floatFromInt(n)) * 0.45);
        const br = Rect{ .x = @min(x, inner.x + inner.w - bw), .y = inner.y, .w = bw, .h = inner.h };
        const tc = if (k == 0) W.curve else col;
        if (cells) {
            prim.ledBar(e, br, h / inner.h, tc, .{ .cell = 4, .gap = 1.5, .off = tk.withAlpha(col, 20) }, clip, null);
        } else if (t.look.viz.gr == .line) {
            // a 1 px stem with a cap
            e.rect(.{ .x = br.x + br.w / 2 - 0.5, .y = br.y + br.h - h, .w = 1, .h = h }, tc, 0, clip);
            e.rect(.{ .x = br.x, .y = br.y + br.h - h, .w = br.w, .h = 1 }, tc, 0, clip);
        } else e.rect(.{ .x = br.x, .y = br.y + br.h - h, .w = br.w, .h = h }, tc, if (W.field) @min(br.w / 2, 6) else 0, clip);
        lvl *= fb;
    }
}

/// Tune: a semitone grid around the recent pitch (R14 Console Tune): target-note cells lit in
/// Tune's neon, detected pitch as faint dots, corrected pitch as glowing dots (history columns,
/// newest at the right; unvoiced columns stay dark).
fn pitchGrid(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col_in: tk.Rgba, clip: Rect) void {
    const l = &t.look;
    const W = skin.well(t, col_in);
    const col = W.data;
    skin.wellRect(e, t, r, W, clip);
    const n = c.n_hist;
    var centre: f32 = 69;
    var i = n;
    while (i > 0) {
        i -= 1;
        if (c.hist[i][0] > 0) {
            centre = @round(midi(c.hist[i][0]));
            break;
        }
    }
    const rows: f32 = 13;
    const inner = r.inset(4);
    const rh = inner.h / rows;
    const top_note = centre + 6;
    for (0..13) |k| {
        const note = top_note - @as(f32, @floatFromInt(k));
        const pc: i32 = @mod(@as(i32, @intFromFloat(note)), 12);
        const black = pc == 1 or pc == 3 or pc == 6 or pc == 8 or pc == 10;
        e.rect(.{ .x = inner.x, .y = inner.y + @as(f32, @floatFromInt(k)) * rh + 0.5, .w = inner.w, .h = rh - 1 }, if (black) tk.withAlpha(col, 8) else tk.withAlpha(col, 18), 0, clip);
        const names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
        if (rh >= 9) e.text(.micro, names[@intCast(pc)], inner.x + 2, inner.y + @as(f32, @floatFromInt(k)) * rh + rh / 2 + 3, W.label, clip);
    }
    if (n == 0) return;
    const cw = inner.w / @as(f32, @floatFromInt(History.len));
    const x0 = inner.x + inner.w - @as(f32, @floatFromInt(n)) * cw;
    const yOf = struct {
        fn f(ir: Rect, rhh: f32, top: f32, m: f32) f32 {
            return ir.y + (top - m + 0.5) * rhh;
        }
    }.f;
    for (0..n) |j| {
        const h = c.hist[j];
        if (h[0] <= 0) continue;
        const x = x0 + @as(f32, @floatFromInt(j)) * cw;
        const target = h[2];
        if (target >= top_note - 12.5 and target <= top_note + 0.5) {
            const ty = yOf(inner, rh, top_note, target) - rh / 2;
            e.rect(.{ .x = x + 0.5, .y = ty + 1, .w = @max(1, cw - 1), .h = rh - 2 }, if (c.bypass) tk.withAlpha(col, 80) else col, 0, clip);
        }
        const dy = yOf(inner, rh, top_note, midi(h[0]));
        if (dy > inner.y and dy < inner.y + inner.h) e.rect(.{ .x = x + cw / 2 - 1, .y = dy - 1, .w = 2, .h = 2 }, W.ghost, 1, clip);
        if (h[1] > 0) {
            const cy = yOf(inner, rh, top_note, midi(h[1]));
            if (cy > inner.y and cy < inner.y + inner.h) prim.shape(e, .{ .x = x + cw / 2 - 1.5, .y = cy - 1.5, .w = 3, .h = 3 }, if (W.field) W.curve else l.neon(.shaper), .{ .corner = @splat(.round), .size = @splat(1.5), .glow = l.glowOf(3) }, clip);
        }
    }
}

fn midi(hz: f32) f32 {
    return 69 + 12 * @log2(@max(hz, 1) / 440);
}

test "History keeps the newest samples per device" {
    var h: History = .{};
    for (0..History.len + 10) |i| _ = h.push(7, .{ @floatFromInt(i), 0, 0 });
    const s = h.push(7, .{ 999, 0, 0 });
    try std.testing.expectEqual(@as(usize, History.len), s.len);
    try std.testing.expectEqual(@as(f32, 999), s[s.len - 1][0]);
    const o = h.push(8, .{ 1, 2, 3 });
    try std.testing.expectEqual(@as(usize, 1), o.len);
}
