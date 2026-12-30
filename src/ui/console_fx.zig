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
        .autofilter => filterCurve(e, t, g, c, col, cl),
        .lofi => lofiCurve(e, t, g, c, col, cl),
        .modfx => modWave(e, t, g, c, col, cl),
        .deesser => deesserCurve(e, t, g, c, col, cl),
        .gate_trans => gateTransient(e, t, g, c, col, cl),
        .utility => utilityField(e, t, g, c, col, cl),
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
        .autofilter => {
            label(e, t, rx, r.y + 12, "Cutoff", cl);
            const hz = param(c, "Cutoff");
            const s = if (hz >= 1000) std.fmt.bufPrint(&buf, "{d:.1}k", .{hz / 1000}) catch "" else std.fmt.bufPrint(&buf, "{d:.0}", .{hz}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
        },
        .lofi => {
            label(e, t, rx, r.y + 12, "Bit Depth", cl);
            const s = std.fmt.bufPrint(&buf, "{d:.1}", .{param(c, "Bits")}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
        },
        .modfx => {
            label(e, t, rx, r.y + 12, "Rate Hz", cl);
            const s = std.fmt.bufPrint(&buf, "{d:.2}", .{param(c, "Rate")}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
        },
        .deesser, .gate_trans => {
            label(e, t, rx, r.y + 12, "Gain reduction", cl);
            const grv = if (@abs(c.gr[0]) < 0.05) 0 else -@abs(c.gr[0]);
            const s = std.fmt.bufPrint(&buf, "{d:.1}", .{grv}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
        },
        .utility => {
            label(e, t, rx, r.y + 12, "Width %", cl);
            const s = std.fmt.bufPrint(&buf, "{d:.0}", .{param(c, "Width") * 100}) catch "";
            _ = skin.readout(e, t, rx, r.y + 18, l.type.readout, s, col, cl);
        },
        else => {},
    }
}

/// Theme-aware well: uses `skin.well` in framed skins and a crisp token-native inset well
/// (light or dark, contrast ≥ 4.5:1) in Studio looks.
fn wellFor(t: *const tk.Tokens, col: tk.Rgba) skin.Well {
    if (skin.framed(t)) return skin.well(t, col);
    const bg = t.surface_inset;
    const data = skin.legibleAt(t, col, bg, 3.0);
    const curve = skin.legibleAt(t, t.text_primary, bg, 4.5);
    const lab = skin.legibleAt(t, t.text_secondary, bg, 4.5);
    return .{
        .bg = bg,
        .data = data,
        .curve = curve,
        .handle = data,
        .grid = if (t.look.light) tk.withAlpha(t.text_primary, 28) else tk.withAlpha(t.text_primary, 24),
        .label = lab,
        .ghost = tk.withAlpha(t.text_secondary, 70),
        .field = false,
    };
}

fn drawWell(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, W: skin.Well, clip: Rect) void {
    if (skin.framed(t)) {
        skin.wellRect(e, t, r, W, clip);
    } else {
        e.rect(r, W.bg, t.radius_sm, clip);
        if (r.w > 2 and r.h > 2) {
            const b = t.line_grid;
            e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, b, 0, clip);
            e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, b, 0, clip);
            e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, b, 0, clip);
            e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, b, 0, clip);
        }
    }
}

/// Exact mirror of `dsp.sat.shape` so the Saturator transfer display plots the selected curve.
pub fn satShape(curve: u8, x: f64) f64 {
    return switch (curve) {
        1 => std.math.clamp(x, -1.0, 1.0),
        2 => std.math.tanh(x + 0.3 * x * x / (1.0 + @abs(x))),
        3 => @sin(0.5 * std.math.pi * x),
        else => std.math.tanh(x),
    };
}

/// Static transfer curve: cells/fill under the curve, crisp curve on top.
/// For Compressor & Limiter: input −60..0 dB → output −60..0 dB.
/// For Saturator: bipolar amplitude −1..+1 → waveshaped output −1..+1 (Soft / Hard / Tube / Fold).
fn transfer(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    // unity diagonal
    const dg = r.inset(3);
    e.segment(dg.x, dg.y + dg.h, dg.x + dg.w, dg.y, 1, W.grid, clip);
    var ys: [64]f32 = undefined;
    if (c.kind == .saturator) {
        e.rect(.{ .x = dg.x, .y = dg.y + dg.h * 0.5, .w = dg.w, .h = 1 }, W.grid, 0, clip);
        e.rect(.{ .x = dg.x + dg.w * 0.5, .y = dg.y, .w = 1, .h = dg.h }, W.grid, 0, clip);
        const drive: f64 = std.math.pow(f64, 10.0, @as(f64, param(c, "Drive")) / 20.0);
        const curve: u8 = @intFromFloat(std.math.clamp(@round(param(c, "Curve")), 0, 3));
        const bias: f64 = std.math.clamp(@as(f64, param(c, "Bias")), -0.5, 0.5);
        for (&ys, 0..) |*y, i| {
            const x_in: f64 = -1.0 + 2.0 * @as(f64, @floatFromInt(i)) / 63.0;
            const shaped = satShape(curve, x_in * drive + bias);
            y.* = std.math.clamp(@as(f32, @floatCast(0.5 - 0.46 * shaped)), 0.0, 1.0);
        }
        const names = [_][]const u8{ "SOFT", "HARD", "TUBE", "FOLD" };
        e.text(.micro, names[curve], dg.x + 2, dg.y + 9, W.label, clip);
    } else {
        for (&ys, 0..) |*y, i| {
            const in = -60 + 60 * @as(f32, @floatFromInt(i)) / 63;
            const out: f32 = switch (c.kind) {
                .compressor => blk: {
                    const th = param(c, "Threshold");
                    const ra = @max(0.25, param(c, "Ratio"));
                    const kn = param(c, "Knee");
                    const slope: f32 = if (ra >= 100) 0 else 1 / ra;
                    const d = in - th;
                    break :blk if (2 * d < -kn) in else if (2 * d > kn) th + d * slope else in + (slope - 1) * (d + kn / 2) * (d + kn / 2) / (2 * @max(kn, 1e-3));
                },
                .limiter => @min(in + param(c, "Input"), param(c, "Ceiling")),
                else => in,
            };
            y.* = std.math.clamp(-out / 60, 0, 1);
        }
    }
    const inner = r.inset(3);
    const l = &t.look;
    if (c.kind == .saturator) {
        prim.plot(e, inner, &ys, W.data, .{ .width = if (W.field) @max(3, l.viz.curve_width) else 2.0 }, clip);
    } else {
        skin.data(e, t, inner, &ys, if (W.field) tk.withAlpha(W.data, 200) else (if (l.viz.gr == .line) tk.withAlpha(W.data, 60) else W.data), if (l.viz.gr == .line) .terrain else l.viz.gr, .{ inner.w / 24, inner.h / 24 }, clip);
        if (W.field) {
            prim.plot(e, inner, &ys, W.curve, .{ .width = @max(3, l.viz.curve_width) }, clip);
        } else skin.curve(e, t, inner, &ys, W.curve, l.viz.curve, clip);
    }
}

/// GR history: cells or filled trace hanging from the top (newest at the right), band `b`.
fn grHistory(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, b: usize, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const inner = r.inset(3);
    for ([_]f32{ 0.25, 0.5, 0.75 }) |frac| {
        e.rect(.{ .x = inner.x, .y = inner.y + inner.h * frac, .w = inner.w, .h = 1 }, W.grid, 0, clip);
    }
    if (c.n_hist < 2) return;
    var ys: [History.len]f32 = undefined;
    const n = c.n_hist;
    for (0..n) |i| ys[i] = std.math.clamp(@abs(c.hist[i][b]) / 24, 0, 1);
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

// ------------------------------------------------------------------ Wave 3 bespoke FX visualizers

fn logFreqX(hz: f32, r: Rect) f32 {
    const u = std.math.clamp(@log2(@max(hz, 20.0) / 20.0) / @log2(@as(f32, 1000.0)), 0.0, 1.0);
    return r.x + u * r.w;
}

/// Auto-Filter: log-frequency SVF/Ladder magnitude curve with resonance peak and LFO/Env range bar.
fn filterCurve(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const in = r.inset(4);
    for ([_]f32{ 100, 1000, 10000 }) |hz| {
        const gx = logFreqX(hz, in);
        e.rect(.{ .x = gx, .y = in.y, .w = 1, .h = in.h }, W.grid, 0, clip);
    }
    const zero_y = in.y + in.h * 0.42;
    e.rect(.{ .x = in.x, .y = zero_y, .w = in.w, .h = 1 }, W.grid, 0, clip);

    const topo: u8 = @intFromFloat(std.math.clamp(@round(param(c, "Topology")), 0, 2));
    const ftype: u8 = @intFromFloat(std.math.clamp(@round(param(c, "Type")), 0, 4));
    const fc = std.math.clamp(param(c, "Cutoff"), 20.0, 20000.0);
    const res = std.math.clamp(param(c, "Resonance"), 0.0, 1.0);
    const lfo_amt = std.math.clamp(param(c, "LFO Amount"), 0.0, 1.0);
    const env_amt = std.math.clamp(param(c, "Env Amount"), -1.0, 1.0);
    const q = 0.707 + res * 8.0;
    const slope: f32 = if (topo == 0) 1.0 else 2.0;

    var ys: [64]f32 = undefined;
    for (&ys, 0..) |*y, i| {
        const u = @as(f32, @floatFromInt(i)) / 63.0;
        const hz = 20.0 * std.math.pow(f32, 1000.0, u);
        const w = hz / fc;
        const w2 = w * w;
        const denom = @sqrt((1.0 - w2) * (1.0 - w2) + (w / q) * (w / q));
        const mag1: f32 = switch (ftype) {
            1 => w2 / @max(denom, 1e-4), // HP
            2 => (w / q) / @max(denom, 1e-4), // BP
            3 => @abs(1.0 - w2) / @max(denom, 1e-4), // Notch
            4 => (0.5 + 0.5 * w2) / @max(denom, 1e-4), // Morph
            else => 1.0 / @max(denom, 1e-4), // LP
        };
        const db = std.math.clamp(20.0 * @log10(@max(mag1, 1e-4)) * slope, -36.0, 18.0);
        y.* = std.math.clamp((18.0 - db) / 54.0, 0.0, 1.0);
    }
    prim.plot(e, in, &ys, W.data, .{ .width = 2.0 }, clip);
    // Cutoff marker + LFO/Env modulation span
    const cx = logFreqX(fc, in);
    const span_oct = @max(lfo_amt * 2.5, @abs(env_amt) * 2.5);
    if (span_oct > 0.05) {
        const lo_x = logFreqX(fc / std.math.pow(f32, 2.0, span_oct), in);
        const hi_x = logFreqX(fc * std.math.pow(f32, 2.0, span_oct), in);
        e.rect(.{ .x = lo_x, .y = zero_y - 3, .w = @max(2, hi_x - lo_x), .h = 6 }, tk.withAlpha(W.data, 70), 2, clip);
    }
    e.rect(.{ .x = cx - 0.5, .y = in.y, .w = 1, .h = in.h }, tk.withAlpha(W.curve, 160), 0, clip);
    prim.shape(e, .{ .x = cx - 3.5, .y = zero_y - 3.5, .w = 7, .h = 7 }, W.curve, .{ .corner = @splat(.round), .size = @splat(3.5) }, clip);
    const tnames = [_][]const u8{ "SVF 12", "SVF 24", "LADDER 24" };
    e.text(.micro, tnames[topo], in.x + 2, in.y + 9, W.label, clip);
}

/// Lo-Fi: bit-depth quantization staircase + saturation drive transfer curve + downsample pill.
fn lofiCurve(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const in = r.inset(4);
    e.rect(.{ .x = in.x, .y = in.y + in.h * 0.5, .w = in.w, .h = 1 }, W.grid, 0, clip);
    e.rect(.{ .x = in.x + in.w * 0.5, .y = in.y, .w = 1, .h = in.h }, W.grid, 0, clip);

    const bits = std.math.clamp(param(c, "Bits"), 1.0, 24.0);
    const ds = std.math.clamp(param(c, "Downsample"), 1.0, 64.0);
    const drive = std.math.pow(f32, 10.0, std.math.clamp(param(c, "Drive"), 0.0, 24.0) / 20.0);
    const levels = std.math.pow(f32, 2.0, @min(bits, 10.0)) * 0.5;
    const step_hold: usize = @max(1, @as(usize, @intFromFloat(@round(@min(ds, 16.0)))));

    var ys: [64]f32 = undefined;
    var held: f32 = 0;
    for (&ys, 0..) |*y, i| {
        if (i % step_hold == 0) {
            const x = -1.0 + 2.0 * @as(f32, @floatFromInt(i)) / 63.0;
            const driven: f32 = @floatCast(std.math.tanh(@as(f64, x * drive)));
            held = if (bits >= 16.0) driven else @round(driven * levels) / levels;
        }
        y.* = std.math.clamp(0.5 - 0.44 * held, 0.0, 1.0);
    }
    prim.plot(e, in, &ys, W.data, .{ .width = 2.0 }, clip);
    var lb: [32]u8 = undefined;
    e.text(.micro, std.fmt.bufPrint(&lb, "{d:.0}b · {d:.0}x", .{ bits, ds }) catch "LO-FI", in.x + 2, in.y + 9, W.label, clip);
}

/// Modulation (Chorus/Flanger/Phaser): dual L/R stereo-phase LFO traces + feedback glow.
fn modWave(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const in = r.inset(4);
    e.rect(.{ .x = in.x, .y = in.y + in.h * 0.5, .w = in.w, .h = 1 }, W.grid, 0, clip);

    const mode: u8 = @intFromFloat(std.math.clamp(@round(param(c, "Mode")), 0, 2));
    const depth = std.math.clamp(param(c, "Depth"), 0.0, 1.0);
    const phase_rad = std.math.clamp(param(c, "Stereo Phase"), 0.0, 180.0) * std.math.pi / 180.0;
    const rate = std.math.clamp(param(c, "Rate"), 0.05, 10.0);
    const cycles = 1.0 + @min(rate * 0.4, 3.0);

    var yl: [64]f32 = undefined;
    var yr: [64]f32 = undefined;
    for (0..64) |i| {
        const u = @as(f32, @floatFromInt(i)) / 63.0;
        const a = u * cycles * 2.0 * std.math.pi;
        const amp = 0.08 + depth * 0.38;
        yl[i] = std.math.clamp(0.5 - amp * @sin(a), 0.0, 1.0);
        yr[i] = std.math.clamp(0.5 - amp * @sin(a + phase_rad), 0.0, 1.0);
    }
    prim.plot(e, in, &yr, tk.withAlpha(W.curve, 140), .{ .width = 1.5 }, clip);
    prim.plot(e, in, &yl, W.data, .{ .width = 2.0 }, clip);
    const mnames = [_][]const u8{ "CHORUS", "FLANGER", "PHASER" };
    e.text(.micro, mnames[mode], in.x + 2, in.y + 9, W.label, clip);
}

/// De-Esser: sibilance target bell band + threshold & live gain-reduction dip.
fn deesserCurve(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const in = r.inset(4);
    const zero_y = in.y + in.h * 0.25;
    e.rect(.{ .x = in.x, .y = zero_y, .w = in.w, .h = 1 }, W.grid, 0, clip);

    const freq = std.math.clamp(param(c, "Frequency"), 2000.0, 16000.0);
    const q = std.math.clamp(param(c, "Q"), 0.5, 4.0);
    const range = std.math.clamp(param(c, "Range"), -24.0, 0.0);
    const live_gr = std.math.clamp(@abs(c.gr[0]), 0.0, 24.0);

    var ys_max: [64]f32 = undefined;
    var ys_live: [64]f32 = undefined;
    for (0..64) |i| {
        const u = @as(f32, @floatFromInt(i)) / 63.0;
        const hz = 20.0 * std.math.pow(f32, 1000.0, u);
        const oct = @log2(hz / freq);
        const bell = @exp(-oct * oct * q * q * 3.0);
        const max_dip = @abs(range) * bell;
        const cur_dip = live_gr * bell;
        ys_max[i] = std.math.clamp(0.25 + (max_dip / 24.0) * 0.65, 0.0, 1.0);
        ys_live[i] = std.math.clamp(0.25 + (cur_dip / 24.0) * 0.65, 0.0, 1.0);
    }
    prim.plot(e, in, &ys_max, tk.withAlpha(W.curve, 110), .{ .width = 1.2 }, clip);
    prim.plot(e, in, &ys_live, W.data, .{ .width = 2.2 }, clip);
    const fx = logFreqX(freq, in);
    e.rect(.{ .x = fx - 0.5, .y = in.y, .w = 1, .h = in.h }, tk.withAlpha(W.data, 150), 0, clip);
    var lb: [32]u8 = undefined;
    e.text(.micro, std.fmt.bufPrint(&lb, "SIB {d:.1}kHz", .{freq / 1000.0}) catch "DE-ESS", in.x + 2, in.y + 9, W.label, clip);
}

/// Gate / Transient: Gate threshold & floor curve + Transient Attack/Sustain differential shape.
fn gateTransient(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const in = r.inset(4);
    const atk = std.math.clamp(param(c, "Transient Atk"), -1.0, 1.0);
    const sus = std.math.clamp(param(c, "Transient Sus"), -1.0, 1.0);
    const th = std.math.clamp(param(c, "Threshold"), -80.0, 0.0);
    const mode: u8 = @intFromFloat(std.math.clamp(@round(param(c, "Mode")), 0, 2));

    // Plot a reference percussive envelope vs shaped Attack/Sustain envelope
    var y_ref: [64]f32 = undefined;
    var y_out: [64]f32 = undefined;
    for (0..64) |i| {
        const u = @as(f32, @floatFromInt(i)) / 63.0;
        const hit = @exp(-u * 14.0) * @min(1.0, u * 18.0);
        const tail = @exp(-u * 3.0) * (1.0 - @exp(-u * 8.0)) * 0.55;
        const base = std.math.clamp(hit + tail, 0.0, 1.0);
        const shaped = std.math.clamp(hit * (1.0 + atk * 0.65) + tail * (1.0 + sus * 0.65), 0.0, 1.15);
        y_ref[i] = std.math.clamp(0.92 - base * 0.72, 0.05, 0.95);
        y_out[i] = std.math.clamp(0.92 - shaped * 0.72, 0.05, 0.95);
    }
    if (mode != 1) {
        const ty = in.y + in.h * std.math.clamp(-th / 80.0, 0.05, 0.95);
        e.rect(.{ .x = in.x, .y = ty, .w = in.w, .h = 1 }, tk.withAlpha(t.state_warn, 170), 0, clip);
    }
    prim.plot(e, in, &y_ref, W.ghost, .{ .width = 1.2 }, clip);
    prim.plot(e, in, &y_out, W.data, .{ .width = 2.2 }, clip);
    const mnames = [_][]const u8{ "GATE", "TRANSIENT", "GATE + TRANS" };
    e.text(.micro, mnames[mode], in.x + 2, in.y + 9, W.label, clip);
}

/// Utility: stereo width arc + pan vector + Bass Mono crossover + L/R phase badges.
fn utilityField(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, c: *const Ctx, col: tk.Rgba, clip: Rect) void {
    const W = wellFor(t, col);
    drawWell(e, t, r, W, clip);
    const in = r.inset(4);
    const cx = in.x + in.w * 0.5;
    const cy = in.y + in.h * 0.78;
    const rad = @max(10.0, @min(in.w * 0.42, in.h * 0.64));
    prim.arc(e, cx, cy, rad, 1.5 * std.math.pi, 2.5 * std.math.pi, W.grid, .{ .thickness = 1 }, clip);
    e.rect(.{ .x = cx - rad, .y = cy, .w = rad * 2, .h = 1 }, W.grid, 0, clip);

    const mono = param(c, "Mono") >= 0.5;
    const width = if (mono) 0.0 else std.math.clamp(param(c, "Width"), 0.0, 4.0);
    const pan = std.math.clamp(param(c, "Pan"), -1.0, 1.0);
    const centre = pan * std.math.pi * 0.42;
    const spread = std.math.clamp(width * 0.25, 0.02, 0.48) * std.math.pi;
    prim.arc(e, cx, cy, rad * 0.92, 2.0 * std.math.pi + centre - spread, 2.0 * std.math.pi + centre + spread, tk.withAlpha(W.data, 100), .{ .thickness = rad * 0.45 }, clip);
    prim.arc(e, cx, cy, rad * 0.95, 2.0 * std.math.pi + centre - spread, 2.0 * std.math.pi + centre + spread, W.data, .{ .thickness = 2.5 }, clip);

    const ph_l = param(c, "Phase L") >= 0.5;
    const ph_r = param(c, "Phase R") >= 0.5;
    const bm = param(c, "Bass Mono") >= 0.5;
    e.text(.micro, if (ph_l) "ØL" else "L", in.x + 2, in.y + 9, if (ph_l) t.state_warn else W.label, clip);
    e.text(.micro, if (ph_r) "ØR" else "R", in.x + in.w - 14, in.y + 9, if (ph_r) t.state_warn else W.label, clip);
    if (bm) {
        var lb: [24]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&lb, "BM {d:.0}Hz", .{param(c, "Bass Freq")}) catch "BM", in.x + 2, in.y + in.h - 2, W.data, clip);
    }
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

test "console_fx: satShape distinguishes Soft, Hard, Tube, Fold and reverb_ui light theme contrast >= 4.5" {
    // Soft vs Hard vs Tube vs Fold at x = 2.0
    const soft = satShape(0, 2.0);
    const hard = satShape(1, 2.0);
    const tube_p = satShape(2, 0.8);
    const tube_n = satShape(2, -0.8);
    const fold = satShape(3, 2.0);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), hard, 1e-9);
    try std.testing.expect(soft < 0.99);
    try std.testing.expect(@abs(tube_p + tube_n) > 0.02); // asymmetric tube curve
    try std.testing.expect(@abs(fold) < 0.01); // sin(pi) = 0 wavefolder fold-back

    // Verify reverb_ui.paletteOf meets >= 4.5:1 WCAG contrast on light themes (Win 3.11 / Warm Paper)
    const theme = @import("theme.zig");
    const rv_ui = @import("reverb_ui.zig");
    var light_tok = tk.defaults();
    light_tok.look.light = true;
    light_tok.surface_panel = tk.parseHex("#e8e4dc");
    light_tok.surface_inset = tk.parseHex("#f4f1ea");
    light_tok.surface_raised = tk.parseHex("#dad5cb");
    light_tok.text_primary = tk.parseHex("#181818");
    light_tok.text_secondary = tk.parseHex("#484848");
    const pal = rv_ui.paletteOf(&light_tok);
    try std.testing.expect(theme.contrast(pal.label, pal.panel) >= 4.5);
    try std.testing.expect(theme.contrast(pal.value, pal.panel) >= 4.5);
    try std.testing.expect(theme.contrast(pal.time, pal.panel) >= 4.5);
    try std.testing.expect(theme.contrast(pal.decay, pal.display) >= 4.5);
    try std.testing.expect(theme.contrast(pal.post, pal.display) >= 4.5);
    try std.testing.expect(theme.contrast(pal.freeze, pal.panel) >= 4.5);
}
