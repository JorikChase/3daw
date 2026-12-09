//! `zig build r22-glass -- <cases file>`: renders 3DAW's Liquid Glass (Kind.glass, ui.wgsl) over
//! exact backdrops for the R22 comparison against Apple's glass (docs/research/R22-liquid-glass.md).
//! Opens one small window (400×240 pt; the frame is read back offscreen), then per line of the
//! cases file:
//!     <backdrop.rgba> <out.rgba> <profile> <cx> <cy> <w> <h> <radius> [morph]   (points)
//! backdrop/out are raw RGBA8 frames of the window's pixel size (2× on Retina). With `--bench N`
//! as the first argument it times a typical screen instead (N frames, GPU ms per frame).
const std = @import("std");
const ui = @import("ui");
const draw = ui.draw;

const W: f32 = 400;
const H: f32 = 240;

pub fn glassInstance(profile: u32, cx: f32, cy: f32, w: f32, h: f32, radius: f32, morph: f32, s: f32, shadow: bool) draw.Instance {
    const margin: f32 = 16; // shadow room
    return .{
        .rect = .{ (cx - w / 2 - margin) * s, (cy - h / 2 - margin) * s, (w + 2 * margin) * s, (h + 2 * margin) * s },
        .uv = .{ w / 2 * s, h / 2 * s, s, morph },
        .clip = .{ 0, 0, 1e9, 1e9 },
        .color = 0,
        .kind = @intFromEnum(draw.Kind.glass),
        .radius = radius * s,
        .extra = @floatFromInt(profile | (@as(u32, @intFromBool(shadow)) << 4)),
    };
}

var io_global: std.Io = undefined;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    io_global = io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const first = args.next() orelse return error.Usage;
    const is_bench = std.mem.eql(u8, first, "--bench");
    var bn: u32 = 200;
    var ww: f32 = W;
    var wh: f32 = H;
    if (is_bench) {
        bn = try std.fmt.parseInt(u32, args.next() orelse "200", 10);
        if (args.next()) |t| ww = try std.fmt.parseFloat(f32, t);
        if (args.next()) |t| wh = try std.fmt.parseFloat(f32, t);
    }
    const win = try ui.Window.create(gpa, "design/tokens.json", .{ .width = ww, .height = wh, .title = "R22 glass" });
    defer win.deinit();
    const geo = win.geometry();
    const s = geo.scale;
    win.gpu.setGlassScale(s);
    const fw = geo.drawable[0];
    const fh = geo.drawable[1];

    if (is_bench) {
        try bench(gpa, win, s, bn, ww, wh);
        return;
    }
    const cases = try std.Io.Dir.cwd().readFileAlloc(io, first, gpa, .limited(1 << 20));
    defer gpa.free(cases);
    var lines = std.mem.tokenizeScalar(u8, cases, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " \t");
        const bg_path = f.next() orelse continue;
        if (bg_path[0] == '#') continue;
        const out_path = f.next() orelse return error.Usage;
        var v: [7]f32 = .{ 0, 0, 0, 0, 0, 0, 1 };
        for (&v, 0..) |*x, i| x.* = if (f.next()) |t| try std.fmt.parseFloat(f32, t) else if (i == 6) 1 else return error.Usage;
        const bg = try std.Io.Dir.cwd().readFileAlloc(io, bg_path, gpa, .limited(64 << 20));
        defer gpa.free(bg);
        if (bg.len != fw * fh * 4) {
            std.debug.print("r22: {s} is {d} bytes, the frame is {d}x{d}\n", .{ bg_path, bg.len, fw, fh });
            return error.SizeMismatch;
        }
        win.gpu.setFixedBackdrop(bg, fw, fh);
        const prof: u32 = @intFromFloat(v[0]);
        const list = [_]draw.Instance{glassInstance(prof, v[1], v[2], v[3], v[4], v[5], v[6], s, true)};
        const img = try win.renderList(gpa, &list, &.{}, .{ 0, 0, 0, 1 });
        defer gpa.free(img.rgba);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = img.rgba });
        count += 1;
    }
    win.gpu.setFixedBackdrop(null, 0, 0);
    std.debug.print("r22: rendered {d} case(s) at {d}x{d}\n", .{ count, fw, fh });
}

/// A typical screen with glass: 300 UI rects + text-sized glyph quads behind, then a toggle, a
/// slider bubble, a panel-sized glass and a button row. GPU ms per frame (offscreen, R4 method).
fn bench(gpa: std.mem.Allocator, win: *ui.Window, s: f32, n: u32, ww: f32, wh: f32) !void {
    var list: std.ArrayList(draw.Instance) = .empty;
    defer list.deinit(gpa);
    var k: u32 = 0;
    const cols: u32 = @intFromFloat(@max(20, ww - 20));
    const rows: u32 = @intFromFloat(@max(20, wh - 20));
    while (k < 3000) : (k += 1) {
        const x: f32 = @floatFromInt((k * 37) % cols);
        const y: f32 = @floatFromInt((k * 53) % rows);
        try list.append(gpa, .{ .rect = .{ x * s, y * s, 18 * s, 10 * s }, .uv = .{ 0, 0, 0, 0 }, .clip = .{ 0, 0, 1e9, 1e9 }, .color = 0xff000000 | (k *% 0x9e3779b9 & 0xffffff), .kind = 0, .radius = 3 * s });
    }
    const base = list.items.len;
    try list.append(gpa, glassInstance(0, 200, 120, 240, 120, 60, 1, s, false)); // panel
    try list.append(gpa, glassInstance(4, 60, 30, 46, 24, 12, 1, s, true)); // toggle knob
    try list.append(gpa, glassInstance(3, 140, 200, 30, 25, 12.5, 1, s, true)); // slider bubble
    for (0..4) |i| try list.append(gpa, glassInstance(1, 70 + @as(f32, @floatFromInt(i)) * 70, 215, 60, 28, 14, 1, s, true));
    const with = win.benchList(list.items, &.{}, n);
    // the live path (backdrop drawn from the instances before the first glass), as a picture
    const img = try win.renderList(gpa, list.items, &.{}, .{ 0.12, 0.12, 0.14, 1 });
    defer gpa.free(img.rgba);
    const png = try ui.png.encodeRgba(gpa, img.w, img.h, img.rgba);
    defer gpa.free(png);
    try std.Io.Dir.cwd().writeFile(io_global, .{ .sub_path = "zig-out/r22_bench.png", .data = png });
    const without = win.benchList(list.items[0..base], &.{}, n);
    std.debug.print("r22 bench {d}x{d} px: {d} instances, {d} glass; GPU {d:.3} ms/frame with glass, {d:.3} without (glass cost {d:.0} µs)\n", .{ @as(u32, @intFromFloat(ww * s)), @as(u32, @intFromFloat(wh * s)), list.items.len, list.items.len - base, with, without, (with - without) * 1000 });
}
