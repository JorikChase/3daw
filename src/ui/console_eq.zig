//! Console look (D76, R14 look C) for the EQ v2 display: the D61 Pro-Q-class interaction stays
//! (same display rect, same handles, same readouts); the drawing becomes an instrument well —
//! the post spectrum as an LED cell matrix in the EQ neon with clip cells in red, the pre
//! spectrum as ghost cells, band curves as thin neon lines (the hovered/selected band filled in
//! cells), the summed curve as a glowing dotted line, a dim piano strip.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");
const eq = @import("eq_ui.zig");

const Rect = draw.Rect;
const P = core.project;

pub fn display(t: *const tk.Tokens, e: *draw.Emitter, g: Rect, dev: *const core.Device, s: *const eq.State, hot_band: ?usize, scale: f32) void {
    const l = &t.look;
    const neon = l.neon(.eq);
    const W = skin.well(t, neon);
    const cfg = &dev.eq_cfg;
    const range = eq.displayRange(cfg);
    skin.wellRect(e, t, g, W, g);
    // grid: decades brighter, labels in dim caps
    const grid_f = [_]f64{ 20, 30, 40, 50, 60, 70, 80, 90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 20000 };
    for (grid_f) |f| {
        const major = f == 100 or f == 1000 or f == 10000;
        e.rect(.{ .x = eq.xOf(g, f), .y = g.y, .w = 1 / scale, .h = g.h }, if (major) W.grid else tk.withAlpha(W.grid, 110), 0, g);
    }
    const piano_h: f32 = 9;
    const lab_f = [_]f64{ 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000 };
    const lab_t = [_][]const u8{ "20", "50", "100", "200", "500", "1K", "2K", "5K", "10K", "20K" };
    for (lab_f, lab_t) |f, lb| e.text(.micro, lb, eq.xOf(g, f) + 2, g.y + g.h - piano_h - 3, W.label, g);
    const step: f32 = switch (cfg.display_db) {
        3 => 1,
        6 => 2,
        12 => 3,
        else => 6,
    };
    var buf: [24]u8 = undefined;
    var db: f32 = -range;
    while (db <= range + 0.01) : (db += step) {
        const y = eq.yOf(g, db, range);
        e.rect(.{ .x = g.x, .y = y, .w = g.w, .h = 1 / scale }, if (db == 0) tk.withAlpha(W.data, 70) else tk.withAlpha(W.grid, 110), 0, g);
        if (db > -range and db < range) {
            const txt = std.fmt.bufPrint(&buf, "{s}{d:.0}", .{ if (db > 0) "+" else "", db }) catch "";
            e.text(.micro, txt, g.x + g.w - 4 - e.measure(.micro, txt), y + 3, if (W.field) W.label else tk.withAlpha(neon, 200), g);
        }
    }
    // analyzer as LED cells (≈ 96 columns, R14), red cells near the top
    const well = Rect{ .x = g.x + 1, .y = g.y + 1, .w = g.w - 2, .h = g.h - piano_h - 2 };
    if (s.have_frame) spectrum(t, e, well, s, cfg, W);
    // band curves
    const n = s.n;
    if (n < 2) return;
    var ys: [eq.max_pts]f32 = undefined;
    for (dev.eq, 0..) |b, bi| {
        if (!b.on) continue;
        const sel = s.sel != null and s.sel.? == bi;
        const hot = sel or (hot_band != null and hot_band.? == bi);
        for (0..n) |i| ys[i] = norm(g, eq.yOf(g, @floatCast(std.math.clamp(s.band[bi][i], -range * 2, range * 2)), range));
        const bc = if (b.bypass) W.label else (if (W.field) W.data else neon);
        if (hot) {
            // the band's area as faint fill between 0 dB and its curve
            prim.plot(e, g, ys[0..n], tk.withAlpha(bc, 60), .{ .width = 1.2 }, g);
        } else prim.plot(e, g, ys[0..n], tk.withAlpha(bc, 70), .{ .width = 1 }, g);
    }
    // summed curve: white dots with glow
    for (0..n) |i| ys[i] = norm(g, eq.yOf(g, @floatCast(std.math.clamp(s.total[i], -range * 2, range * 2)), range));
    if (W.field) {
        // Field: the EQ sum as a fat white line over the ink terrain
        prim.plot(e, g, ys[0..n], if (dev.bypass) W.label else W.curve, .{ .width = @max(3, l.viz.curve_width) }, g);
    } else skin.curve(e, t, g, ys[0..n], if (dev.bypass) t.text_dim else W.curve, l.viz.curve, g);
    // piano strip
    const py = g.y + g.h - piano_h;
    var m: i32 = 21;
    while (m <= 108) : (m += 1) {
        const fa = 440 * std.math.pow(f64, 2, (@as(f64, @floatFromInt(m)) - 69.5) / 12);
        const fb = 440 * std.math.pow(f64, 2, (@as(f64, @floatFromInt(m)) - 68.5) / 12);
        const xa = eq.xOf(g, fa);
        const xb = eq.xOf(g, fb);
        const k = @mod(m, 12);
        const black = k == 1 or k == 3 or k == 6 or k == 8 or k == 10;
        e.rect(.{ .x = xa + 0.25, .y = py + 1, .w = @max(0.5, xb - xa - 0.5), .h = if (black) piano_h * 0.6 else piano_h - 1 }, if (black) W.bg else tk.withAlpha(W.data, 34), 0, g);
    }
}

fn norm(g: Rect, y: f32) f32 {
    return (y - g.y) / g.h;
}

fn spectrum(t: *const tk.Tokens, e: *draw.Emitter, g: Rect, s: *const eq.State, cfg: *const P.EqConfig, W: skin.Well) void {
    const l = &t.look;
    const fr = &s.frame;
    const cols: usize = fr.cols;
    if (cols < 2) return;
    const top: f32 = 6;
    const bot: f32 = top - @as(f32, @floatFromInt(cfg.ana_range_db));
    const rows: f32 = 30;
    const ncols: f32 = 96;
    const cell = [2]f32{ g.w / ncols, g.h / rows };
    const style = l.viz.spectrum;
    const h = prim.plotBegin(e, cols) orelse return;
    if (cfg.ana_pre and fr.has_pre) {
        const hp = prim.plotBegin(e, cols) orelse return;
        for (hp.s, 0..) |*y, c| y.* = std.math.clamp((top - fr.pre[c]) / (top - bot), 0, 1);
        switch (style) {
            .cells => prim.plotDraw(e, g, hp, W.ghost, .{ .mode = .cells, .cell = cell, .fill = 0 }, g),
            .terrain => prim.plotDraw(e, g, hp, tk.withAlpha(W.data, 60), .{ .mode = .fill, .fill = 1, .no_line = true }, g),
            else => prim.plotDraw(e, g, hp, W.ghost, .{ .width = 1 }, g),
        }
    }
    if (cfg.ana_post and fr.has_post) {
        for (h.s, 0..) |*y, c| y.* = std.math.clamp((top - fr.post[c]) / (top - bot), 0, 1);
        switch (style) {
            .cells => {
                prim.plotDraw(e, g, h, W.data, .{ .mode = .cells, .cell = cell, .fill = 0.06 }, g);
                // clip cells: the top two rows lit red where the spectrum reaches them
                const red = Rect{ .x = g.x, .y = g.y, .w = g.w, .h = cell[1] * 2 };
                const hr = prim.plotBegin(e, cols) orelse return;
                for (hr.s, h.s) |*y, v| y.* = std.math.clamp(v * g.h / red.h, 0, 1);
                prim.plotDraw(e, red, hr, t.state_record, .{ .mode = .cells, .cell = cell, .fill = 0 }, g);
            },
            .terrain => prim.plotDraw(e, g, h, W.data, .{ .mode = .fill, .fill = 1, .no_line = true }, g),
            .dots => prim.plotDraw(e, g, h, W.data, .{ .mode = .dots, .cell = .{ cell[0], 0 }, .width = 1.6 }, g),
            .line => prim.plotDraw(e, g, h, W.data, .{ .mode = .fill, .fill = 0.10, .width = 1 }, g),
        }
        // peak hold as dim dots
        const pk = prim.plotBegin(e, cols) orelse return;
        for (pk.s, 0..) |*y, c| y.* = std.math.clamp((top - fr.peak[c]) / (top - bot), 0, 1);
        prim.plotDraw(e, g, pk, tk.withAlpha(W.data, 120), .{ .mode = .dots, .cell = .{ cell[0], 0 }, .width = 1.6 }, g);
    }
    if (fr.has_other) {
        const ho = prim.plotBegin(e, cols) orelse return;
        for (ho.s, 0..) |*y, c| y.* = std.math.clamp((top - fr.other[c]) / (top - bot), 0, 1);
        prim.plotDraw(e, g, ho, if (W.field) W.curve else t.look.neon(.compressor), .{ .width = 1 }, g);
    }
}

pub fn node(t: *const tk.Tokens, e: *draw.Emitter, r: Rect, color: tk.Rgba, sel: bool, hot: bool, off: bool, index: usize, clip: Rect) void {
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const d: f32 = if (hot or sel) eq.node_d + 1 else eq.node_d - 1;
    const W = skin.well(t, color);
    skin.handle(e, t, cx, cy, d, if (off) t.text_dim else W.handle, sel, hot, clip);
    var b: [4]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d}", .{index + 1}) catch "";
    const ink = if (sel) skin.onColor(t.focus_ring) else if (W.field) skin.onColor(W.handle) else t.text_primary;
    e.text(.micro, s, cx - e.measure(.micro, s) / 2, cy + 3.2, ink, clip);
}
