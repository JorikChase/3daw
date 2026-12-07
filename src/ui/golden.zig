//! `zig build golden-ui`: GPU pixel tests for the R14 §6 primitives (prim.zig + ui.wgsl).
//! Opens a small window, renders a board of shapes, plots, arcs, 7-segment and LED cells
//! offscreen, checks pixels at known spots, writes the board to docs/theme/primitives.png and
//! times a busy Console-style scene against the same scene drawn with plain rects.
//! Needs the Dawn SDK (src/ui/fetch-deps.sh) and a GUI session (one window, closed at the end).
const std = @import("std");
const ui = @import("ui");
const draw = ui.draw;
const prim = ui.prim;
const tk = ui.tokens;

const Rect = draw.Rect;
const bg = tk.rgba(8, 12, 20, 255);
const white = tk.rgba(255, 255, 255, 255);
const cyan = tk.rgba(46, 230, 255, 255);
const orange = tk.rgba(255, 140, 30, 255);
const magenta = tk.rgba(255, 60, 220, 255);
const lime = tk.rgba(190, 255, 40, 255);

const W: f32 = 900;
const H: f32 = 600;

var fails: usize = 0;
var checks: usize = 0;

const Img = struct {
    rgba: []const u8,
    w: u32,
    h: u32,
    s: f32,
    fn at(im: Img, x: f32, y: f32) [4]u8 {
        const px: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(im.w - 1)), @max(0, x * im.s)));
        const py: u32 = @intFromFloat(@min(@as(f32, @floatFromInt(im.h - 1)), @max(0, y * im.s)));
        const i = (py * im.w + px) * 4;
        return im.rgba[i..][0..4].*;
    }
};

fn lum(c: [4]u8) f32 {
    return (@as(f32, @floatFromInt(c[0])) + @as(f32, @floatFromInt(c[1])) + @as(f32, @floatFromInt(c[2]))) / 3;
}

fn expect(name: []const u8, ok: bool, c: [4]u8) void {
    checks += 1;
    if (!ok) fails += 1;
    std.debug.print("  {s:<48} {s}  rgb({d},{d},{d})\n", .{ name, if (ok) "ok  " else "FAIL", c[0], c[1], c[2] });
}
fn isBg(im: Img, name: []const u8, x: f32, y: f32) void {
    const c = im.at(x, y);
    expect(name, lum(c) < 30, c);
}
fn isLit(im: Img, name: []const u8, x: f32, y: f32, min_l: f32) void {
    const c = im.at(x, y);
    expect(name, lum(c) >= min_l, c);
}
fn between(im: Img, name: []const u8, x: f32, y: f32, lo: f32, hi: f32) void {
    const c = im.at(x, y);
    const l = lum(c);
    expect(name, l > lo and l < hi, c);
}

fn board(e: *draw.Emitter) void {
    const full = Rect{ .w = W, .h = H };
    e.rect(full, bg, 0, full);
    // row 1: shapes
    prim.shape(e, .{ .x = 20, .y = 20, .w = 100, .h = 100 }, white, .{ .corner = .{ .chamfer, .square, .chamfer, .square }, .size = .{ 30, 0, 20, 0 } }, full);
    prim.shape(e, .{ .x = 140, .y = 20, .w = 100, .h = 100 }, cyan, .{ .corner = @splat(.chamfer), .size = @splat(12), .stroke = 3 }, full);
    prim.shape(e, .{ .x = 260, .y = 20, .w = 100, .h = 100 }, orange, .{ .corner = .{ .square, .round, .square, .round }, .size = .{ 0, 30, 0, 10 } }, full);
    prim.shape(e, .{ .x = 380, .y = 30, .w = 60, .h = 60 }, magenta, .{ .glow = 12 }, full);
    prim.shape(e, .{ .x = 480, .y = 20, .w = 120, .h = 100 }, tk.rgba(40, 60, 90, 255), .{ .material = .scan, .mat = 0.5 }, full);
    prim.tab(e, .{ .x = 620, .y = 20, .w = 90, .h = 16 }, cyan, full);
    prim.brackets(e, .{ .x = 620, .y = 50, .w = 90, .h = 70 }, 12, 2, lime, full);
    prim.screw(e, 760, 40, 10, tk.rgba(60, 70, 90, 255), tk.rgba(10, 12, 16, 255), full);
    // row 2: plots
    const flat = [_]f32{ 0.5, 0.5, 0.5, 0.5 };
    prim.plot(e, .{ .x = 20, .y = 160, .w = 200, .h = 100 }, &flat, white, .{ .width = 2 }, full);
    prim.plot(e, .{ .x = 240, .y = 160, .w = 200, .h = 100 }, &flat, cyan, .{ .mode = .fill, .fill = 0.6, .width = 2, .glow = 6 }, full);
    const quarter = [_]f32{ 0.25, 0.25, 0.25 };
    prim.plot(e, .{ .x = 460, .y = 160, .w = 200, .h = 100 }, &quarter, cyan, .{ .mode = .cells, .cell = .{ 10, 10 }, .fill = 0.12 }, full);
    var saw: [64]f32 = undefined;
    for (&saw, 0..) |*y, i| y.* = 0.1 + 0.8 * @as(f32, @floatFromInt(i % 16)) / 15;
    prim.plot(e, .{ .x = 680, .y = 160, .w = 200, .h = 100 }, &saw, lime, .{ .mode = .dots, .cell = .{ 8, 8 }, .width = 3, .glow = 4 }, full);
    const gr = [_]f32{ 0.3, 0.3 };
    prim.plot(e, .{ .x = 20, .y = 280, .w = 200, .h = 100 }, &gr, orange, .{ .mode = .cells_top, .cell = .{ 10, 10 }, .fill = 0.1 }, full);
    var sine: [200]f32 = undefined;
    for (&sine, 0..) |*y, i| y.* = 0.5 - 0.4 * @sin(@as(f32, @floatFromInt(i)) / 199 * 4 * std.math.pi);
    prim.plot(e, .{ .x = 240, .y = 280, .w = 200, .h = 100 }, &sine, magenta, .{ .width = 2.5, .glow = 6 }, full);
    // row 3: arcs, dials, 7-seg, LED bar
    prim.arc(e, 80, 470, 40, -0.5 * std.math.pi, 0.5 * std.math.pi, cyan, .{ .thickness = 6, .round_caps = true }, full);
    prim.arc(e, 200, 470, 40, prim.dial_a0, prim.dial_a1, tk.withAlpha(white, 60), .{ .thickness = 8, .tick_step = (prim.dial_a1 - prim.dial_a0) / 30, .tick_w = 1.5 }, full);
    prim.arc(e, 200, 470, 40, prim.dial_a0, 0, orange, .{ .thickness = 8, .tick_step = (prim.dial_a1 - prim.dial_a0) / 30, .tick_w = 1.5, .glow = 4 }, full);
    prim.arc(e, 200, 470, 28, prim.dial_a0, 0, orange, .{ .thickness = 3, .glow = 6 }, full);
    _ = prim.seg7(e, 280, 440, 60, "-6.2", orange, .{ .off = tk.withAlpha(orange, 30), .glow = 3 }, full);
    _ = prim.seg7(e, 480, 440, 60, "8", cyan, .{}, full);
    prim.ledBar(e, .{ .x = 600, .y = 410, .w = 12, .h = 120 }, 0.5, lime, .{ .cell = 4, .gap = 2, .off = tk.withAlpha(lime, 30) }, full, null);
}

/// D78 Alien Studio: orbs (aero, alien, flat, strata, two liquids) and the Aero materials.
const sky = tk.rgba(60, 120, 180, 255);
const wave = [_]f32{ 0, 0.6, 0, -0.6, 0, 0.6, 0, -0.6 };
const st = [_]prim.Stratum{ .{ .color = tk.rgba(255, 40, 40, 255), .frac = 0.3 }, .{ .color = tk.rgba(40, 255, 80, 255), .frac = 0.3 }, .{ .color = tk.rgba(60, 120, 255, 255), .frac = 0.3 } };
fn aeroBoard(e: *draw.Emitter) void {
    const full = Rect{ .w = W, .h = H };
    e.rect(full, sky, 0, full);
    prim.orb(e, 100, 110, 70, cyan, .{ .level = 0.5, .wave = &wave, .bubbles = 0.4, .swirl = 0.5, .core = tk.withAlpha(lime, 200) }, full);
    prim.orb(e, 280, 110, 70, lime, .{ .look = .alien, .level = 0.6, .glow = 8 }, full);
    prim.orb(e, 460, 110, 70, cyan, .{ .look = .flat, .level = 0.3 }, full);
    prim.orb(e, 640, 110, 70, white, .{ .level = 0.9, .strata = &st }, full);
    prim.orb(e, 810, 110, 70, cyan, .{ .level = 0.7, .col2 = magenta, .mix = 0.5, .swirl = 0.8 }, full);
    // materials
    prim.shape(e, .{ .x = 30, .y = 260, .w = 180, .h = 120 }, tk.rgba(0, 0, 0, 120), .{ .corner = @splat(.round), .size = @splat(12), .material = .shadow, .glow = 14 }, full);
    prim.shape(e, .{ .x = 30, .y = 250, .w = 180, .h = 120 }, tk.rgba(30, 127, 192, 140), .{ .corner = @splat(.round), .size = @splat(12), .material = .glass, .mat = 1 }, full);
    prim.shape(e, .{ .x = 250, .y = 280, .w = 160, .h = 40 }, tk.rgba(47, 176, 80, 255), .{ .corner = @splat(.round), .size = @splat(20), .material = .gel, .mat = 1 }, full);
    prim.shape(e, .{ .x = 450, .y = 250, .w = 120, .h = 120 }, cyan, .{ .corner = @splat(.round), .size = @splat(60), .material = .bubble, .mat = 1 }, full);
}

/// A busy Console EQ editor: 96×30 cell spectrum, 6 band curves + a glowing sum, 6 dials with
/// 31 ticks, frames, a 7-seg readout; then the same element count as plain rects.
fn busy(e: *draw.Emitter, rects_only: bool) void {
    const full = Rect{ .w = W, .h = H };
    e.rect(full, bg, 0, full);
    var spec: [96]f32 = undefined;
    for (&spec, 0..) |*y, i| y.* = 0.2 + 0.5 * @abs(@sin(@as(f32, @floatFromInt(i)) * 0.21));
    var curve: [512]f32 = undefined;
    for (&curve, 0..) |*y, i| y.* = 0.5 - 0.2 * @sin(@as(f32, @floatFromInt(i)) / 80);
    const g = Rect{ .x = 20, .y = 20, .w = 860, .h = 380 };
    if (rects_only) {
        for (0..96) |i| for (0..30) |j| {
            e.rect(.{ .x = g.x + @as(f32, @floatFromInt(i)) * 8.95, .y = g.y + @as(f32, @floatFromInt(j)) * 12.6, .w = 7, .h = 10 }, cyan, 0, full);
        };
        for (0..7) |_| for (0..511) |i| e.rect(.{ .x = g.x + @as(f32, @floatFromInt(i)) * 1.68, .y = g.y + curve[i] * g.h, .w = 1.7, .h = 2 }, white, 0, full);
    } else {
        prim.plot(e, g, &spec, cyan, .{ .mode = .cells, .cell = .{ g.w / 96, g.h / 30 }, .fill = 0.08 }, full);
        for (0..6) |_| prim.plot(e, g, &curve, tk.withAlpha(cyan, 120), .{ .width = 1.5 }, full);
        prim.plot(e, g, &curve, white, .{ .mode = .dots, .cell = .{ 6, 6 }, .width = 2.5, .glow = 5 }, full);
    }
    for (0..6) |k| {
        const cx = 80 + @as(f32, @floatFromInt(k)) * 120;
        if (rects_only) {
            for (0..35) |i| e.rect(.{ .x = cx + @as(f32, @floatFromInt(i)), .y = 480, .w = 1, .h = 6 }, orange, 0, full);
        } else {
            prim.arc(e, cx, 480, 34, prim.dial_a0, prim.dial_a1, tk.withAlpha(white, 50), .{ .thickness = 7, .tick_step = (prim.dial_a1 - prim.dial_a0) / 30, .tick_w = 1.5 }, full);
            prim.arc(e, cx, 480, 34, prim.dial_a0, 0.3, cyan, .{ .thickness = 7, .tick_step = (prim.dial_a1 - prim.dial_a0) / 30, .tick_w = 1.5, .glow = 4 }, full);
            prim.arc(e, cx, 480, 24, prim.dial_a0, 0.3, cyan, .{ .thickness = 3, .glow = 6 }, full);
            e.rect(.{ .x = cx - 18, .y = 462, .w = 36, .h = 36 }, tk.rgba(14, 20, 30, 255), 18, full);
        }
    }
    prim.shape(e, .{ .x = 4, .y = 4, .w = W - 8, .h = H - 8 }, cyan, .{ .corner = @splat(.chamfer), .size = @splat(14), .stroke = 3, .glow = 6 }, full);
    _ = prim.seg7(e, 760, 540, 40, "3", cyan, .{ .off = tk.withAlpha(cyan, 30) }, full);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var win = try ui.Window.create(gpa, "design/tokens.json", .{ .float_panel = true, .width = W, .height = H, .title = "3DAW golden-ui" });
    defer win.deinit();
    const s = win.view.scale;
    std.debug.print("golden-ui: {d}×{d} pt at {d}x\n", .{ W, H, s });
    var inst: [20000]draw.Instance = undefined;
    const pbuf = try gpa.alloc(f32, 1 << 16);
    defer gpa.free(pbuf);
    var pd: draw.PlotData = .{ .buf = pbuf };
    var e = draw.Emitter{ .out = &inst, .s = s, .plot_data = &pd };
    board(&e);
    const img = try win.renderList(gpa, inst[0..e.n], pd.slice(), .{ 0, 0, 0, 1 });
    defer gpa.free(img.rgba);
    const im = Img{ .rgba = img.rgba, .w = img.w, .h = img.h, .s = s };

    std.debug.print("shapes\n", .{});
    isBg(im, "chamfer: TL corner cut", 23, 23);
    isLit(im, "chamfer: TR corner square", 118, 22, 200);
    isLit(im, "chamfer: body", 70, 70, 200);
    isBg(im, "chamfer: BR corner cut (20)", 117, 117);
    isBg(im, "stroke-only: centre empty", 190, 70);
    isLit(im, "stroke-only: left edge", 141.5, 70, 100);
    isBg(im, "stroke-only: chamfered corner empty", 142, 22);
    isBg(im, "round TR r30: corner empty", 358, 22);
    isLit(im, "round TL square: corner filled", 261, 21, 80);
    isLit(im, "glow: body", 410, 60, 100);
    between(im, "glow: 4 pt outside the shape (partial)", 444, 60, 30, 200);
    isBg(im, "glow: 30 pt outside", 470, 60);
    isLit(im, "tab: left end filled", 622, 28, 100);
    isBg(im, "tab: right end cut at 45°", 709, 21);
    std.debug.print("plots\n", .{});
    isLit(im, "line: on the curve", 120, 210, 200);
    isBg(im, "line: 10 pt above", 120, 200);
    isLit(im, "fill: just under the line", 340, 215, 60);
    isBg(im, "fill: above the line (glow gone)", 340, 175);
    isLit(im, "cells: bottom cell lit", 465, 255, 100);
    between(im, "cells: top cell dim", 465, 165, 0, 60);
    isBg(im, "cells: gap between cells", 469.6, 255);
    isLit(im, "cells_top: hanging cell lit", 25, 285, 80);
    between(im, "cells_top: lower cell dim", 25, 375, 0, 60);
    isLit(im, "dots: dot on the curve at x = 0", 680, 160 + 10, 100);
    isLit(im, "sine with glow: on the curve (x=0, y=.5)", 240.5, 330, 100);
    std.debug.print("arcs, 7-seg, LED\n", .{});
    isLit(im, "arc: top of the ring", 80, 433, 100);
    isBg(im, "arc: bottom (outside a0..a1)", 80, 507);
    isBg(im, "arc: centre", 80, 470);
    isLit(im, "dial: lit tick at 7 o'clock", 200 - 0.707 * 36, 470 + 0.707 * 36, 90);
    between(im, "dial: unlit tick at 3 o'clock (dim)", 200 + 36, 470, 5, 90);
    isLit(im, "seg7 '8': middle segment", 480 + 15.6, 470, 150);
    isLit(im, "seg7 '8': top segment", 480 + 15.6, 443, 150);
    isLit(im, "LED bar: bottom cell lit", 606, 527, 100);
    between(im, "LED bar: top cell dim", 606, 413, 0, 60);

    // D78 Alien Studio board
    {
        pd.reset();
        e.n = 0;
        aeroBoard(&e);
        const ai = try win.renderList(gpa, inst[0..e.n], pd.slice(), .{ 0, 0, 0, 1 });
        defer gpa.free(ai.rgba);
        const a = Img{ .rgba = ai.rgba, .w = ai.w, .h = ai.h, .s = s };
        std.debug.print("alien studio: orbs + aero materials\n", .{});
        const liq = a.at(100, 150);
        expect("orb: under the surface = liquid (cyan)", liq[1] > 150 and liq[2] > 150 and liq[0] < liq[1], liq);
        const air = a.at(100, 70);
        expect("orb: above the surface ≠ liquid", @abs(lum(air) - lum(liq)) > 15 or air[0] > liq[0] + 20, air);
        expect("orb: outside the disc = backdrop", @abs(lum(a.at(100, 185)) - lum(.{ 60, 120, 180, 255 })) < 12, a.at(100, 185));
        const alien_in = a.at(280, 80);
        expect("alien orb: empty part dark", lum(alien_in) < lum(.{ 60, 120, 180, 255 }), alien_in);
        const alien_glow = a.at(280 + 74, 110);
        expect("alien orb: rim glow outside the disc", alien_glow[1] > 120, alien_glow);
        between(a, "flat orb: liquid at the bottom", 460, 165, 100, 255);
        const fl = a.at(460, 80);
        expect("flat orb: empty part flat dark", lum(fl) < 60, fl);
        const s0 = a.at(640, 170);
        expect("strata: bottom layer red", s0[0] > s0[1] and s0[0] > s0[2], s0);
        const s1 = a.at(640, 120);
        expect("strata: middle layer green", s1[1] > s1[0] and s1[1] > s1[2], s1);
        const sh = a.at(120, 380);
        expect("shadow: under the glass, darker than the sky", lum(sh) < lum(.{ 60, 120, 180, 255 }) - 4, sh);
        expect("glass: top brighter than bottom", lum(a.at(120, 262)) > lum(a.at(120, 360)) + 10, a.at(120, 262));
        expect("gel: highlight brighter than the base", lum(a.at(330, 290)) > lum(a.at(330, 315)) + 10, a.at(330, 290));
        expect("bubble: centre clearer than the rim", lum(a.at(510, 310)) < lum(a.at(452, 310)) + 40 and a.at(510, 310)[0] < 200, a.at(510, 310));
        const ap = try ui.png.encodeRgba(gpa, ai.w, ai.h, ai.rgba);
        defer gpa.free(ap);
        std.Io.Dir.cwd().createDirPath(io, "docs/alien-studio") catch {};
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "docs/alien-studio/orb-primitives.png", .data = ap });
        // cost: 40 orbs (a browser of sample orbs) + 30 at 60 pt (a garden)
        pd.reset();
        e.n = 0;
        for (0..40) |k| prim.orb(&e, 30 + @as(f32, @floatFromInt(k % 10)) * 85, 40 + @as(f32, @floatFromInt(k / 10)) * 80, 32, cyan, .{ .level = 0.6, .bubbles = 0.3, .swirl = 0.4, .wave = &wave, .strata = &st, .time = 1.3 }, .{ .w = W, .h = H });
        const ms40 = win.benchList(inst[0..e.n], pd.slice(), 200);
        std.debug.print("  {s:<34} {d:>6} instances  {d:.3} ms/frame\n", .{ "40 sample orbs (32 pt, strata+wave)", e.n, ms40 });
        pd.reset();
        e.n = 0;
        for (0..30) |k| prim.orb(&e, 60 + @as(f32, @floatFromInt(k % 7)) * 120, 60 + @as(f32, @floatFromInt(k / 7)) * 120, 60, lime, .{ .level = 0.6, .bubbles = 0.3, .swirl = 0.6, .time = 2 }, .{ .w = W, .h = H });
        const ms30 = win.benchList(inst[0..e.n], pd.slice(), 200);
        std.debug.print("  {s:<34} {d:>6} instances  {d:.3} ms/frame\n", .{ "30 garden orbs (60 pt)", e.n, ms30 });
    }

    // board PNG for docs/theme
    const png = try ui.png.encodeRgba(gpa, img.w, img.h, img.rgba);
    defer gpa.free(png);
    std.Io.Dir.cwd().createDirPath(io, "docs/theme") catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "docs/theme/primitives.png", .data = png });

    // frame cost
    std.debug.print("frame cost (offscreen, {d}×{d} px, 200 frames)\n", .{ img.w, img.h });
    for ([_]bool{ false, true }) |rects_only| {
        pd.reset();
        e.n = 0;
        busy(&e, rects_only);
        const ms = win.benchList(inst[0..e.n], pd.slice(), 200);
        std.debug.print("  {s:<34} {d:>6} instances  {d:.3} ms/frame\n", .{ if (rects_only) "same scene as plain rects" else "Console EQ scene (primitives)", e.n, ms });
    }
    std.debug.print("{d}/{d} pixel checks passed; board → docs/theme/primitives.png\n", .{ checks - fails, checks });
    if (fails > 0) std.process.exit(1);
}
