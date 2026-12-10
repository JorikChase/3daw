//! `zig build r22-glass -- <cases file>`: renders 3DAW's Liquid Glass (Kind.glass, ui.wgsl) over
//! exact backdrops for the R22 comparison against Apple's glass (docs/research/R22-liquid-glass.md).
//! Opens one small window (400×240 pt; the frame is read back offscreen), then per line of the
//! cases file:
//!     <backdrop.rgba> <out.rgba> <profile> <cx> <cy> <w> <h> <radius> [morph]   (points)
//! backdrop/out are raw RGBA8 frames of the window's pixel size (2× on Retina). With `--bench N`
//! as the first argument it times a typical screen instead (N frames, GPU ms per frame).
//! D109 switches:
//!     --switches <out dir>      one sheet per look (Aero / 3die, dark and light): the switch at
//!                               rest off/on, held (glass), sliding, at macOS size and at the
//!                               clip bar's 40×16 pt, drawn by glass_switch.zig as in the app
//!     --toggle <cases file>     lines `<out.rgba> <on 0|1> <dark 0|1> <bg grey 0…255> <accent hex>`:
//!                               the switch alone at the macOS capture's place, for ΔE/SSIM
//!     --slider <out dir>        R22 §9 slider proposals (sheet per look), not wired into the app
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
    if (std.mem.eql(u8, first, "--switches")) return switchSheets(gpa, io, args.next() orelse return error.Usage, false);
    if (std.mem.eql(u8, first, "--slider")) return switchSheets(gpa, io, args.next() orelse return error.Usage, true);
    if (std.mem.eql(u8, first, "--slider-bench")) return sliderBench(gpa, io, args.next() orelse "3die", try std.fmt.parseInt(u32, args.next() orelse "300", 10));
    if (std.mem.eql(u8, first, "--toggle")) return toggleCases(gpa, io, args.next() orelse return error.Usage);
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

// ------------------------------------------------------------------ D109 switches

const gsw = ui.glass_switch;
const glass = ui.glass;
const tk = ui.tokens;

fn hexRgb(h: []const u8) !u32 {
    const v = try std.fmt.parseInt(u32, h, 16);
    return tk.rgba(@intCast(v >> 16), @intCast((v >> 8) & 255), @intCast(v & 255), 255);
}

/// The switch alone over a flat backdrop, at the place of the macOS capture (centre 200, 120 pt).
fn toggleCases(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const win = try ui.Window.create(gpa, "design/tokens.json", .{ .width = W, .height = H, .title = "R22 toggle" });
    defer win.deinit();
    const s = win.geometry().scale;
    win.gpu.setGlassScale(s);
    const cases = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(cases);
    var lines = std.mem.tokenizeScalar(u8, cases, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var f = std.mem.tokenizeAny(u8, line, " \t");
        const out = f.next() orelse return error.Usage;
        const on = (f.next() orelse return error.Usage)[0] == '1';
        const dk = (f.next() orelse return error.Usage)[0] == '1';
        const grey = try std.fmt.parseInt(u8, f.next() orelse return error.Usage, 10);
        const accent = try hexRgb(f.next() orelse return error.Usage);
        var tg: glass.Toggle = .{};
        tg.follow(on, false, 0, false);
        var list: [5]draw.Instance = undefined;
        list[0] = .{ .rect = .{ 0, 0, W * s, H * s }, .uv = @splat(0), .clip = .{ 0, 0, 1e9, 1e9 }, .color = tk.rgba(grey, grey, grey, 255), .kind = 0, .radius = 0 };
        const parts = tg.instances(200 - glass.Toggle.w / 2, 120 - glass.Toggle.h / 2, .{ .accent = accent, .dark = dk }, s);
        for (parts.slice(), 1..) |in, i| list[i] = in;
        const img = try win.renderList(gpa, list[0 .. 1 + parts.n], &.{}, .{ 0, 0, 0, 1 });
        defer gpa.free(img.rgba);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = img.rgba });
        count += 1;
    }
    std.debug.print("r22: rendered {d} toggle case(s)\n", .{count});
}

const looks = [_][]const u8{ "alien-studio", "alien-studio-daylight", "3die", "3die-paper" };

/// One sheet per look: the switch (or, with `slider`, the slider proposals) drawn with the look's
/// own tokens over its panel, with a strip of text and colour behind so the glass has something
/// to refract.
fn switchSheets(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, slider: bool) !void {
    const sw: f32 = 520;
    const sh: f32 = if (slider) 300 else 190;
    for (looks) |id| {
        const win = try ui.Window.create(gpa, "design/tokens.json", .{ .width = sw, .height = sh, .title = "R22 switches", .look = id });
        defer win.deinit();
        const s = win.geometry().scale;
        win.gpu.setGlassScale(s);
        const t = &win.view.tok;
        const buf = try gpa.alloc(draw.Instance, 4096);
        defer gpa.free(buf);
        var e: draw.Emitter = .{ .out = buf, .s = s, .glyphs = win.view.glyphs };
        const full: draw.Rect = .{ .w = sw, .h = sh };
        e.rect(full, t.surface_panel, 0, full);
        // something behind the glass: a coloured band and a line of text
        e.rect(.{ .x = 0, .y = 18, .w = sw, .h = 10 }, t.accent, 0, full);
        e.text(.sm, id, 12, 14, t.text_secondary, full);
        if (slider) try sliderSheet(&e, t, sw) else switchSheet(&e, t, sw);
        const img = try win.renderList(gpa, buf[0..e.n], &.{}, .{ 0, 0, 0, 1 });
        defer gpa.free(img.rgba);
        const png = try ui.png.encodeRgba(gpa, img.w, img.h, img.rgba);
        defer gpa.free(png);
        var pb: [512]u8 = undefined;
        const out = try std.fmt.bufPrint(&pb, "{s}/{s}_{s}.png", .{ dir, if (slider) "slider" else "switch", id });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = png });
        std.debug.print("r22: {s}\n", .{out});
    }
}

fn switchSheet(e: *draw.Emitter, t: *const tk.Tokens, sw: f32) void {
    const full: draw.Rect = .{ .w = sw, .h = 400 };
    const names = [_][]const u8{ "off", "on", "held", "sliding" };
    for (names, 0..) |nm, k| {
        var tg: glass.Toggle = .{};
        tg.follow(k == 1 or k == 3, k >= 2, 0, false);
        if (k == 3) tg.pos.x = 0.55;
        const x = 24 + @as(f32, @floatFromInt(k)) * 124;
        // macOS size, overlapping the band so the held knob refracts it
        var st = gsw.style(t, 1);
        st.clip = e.px(full);
        const parts = tg.instances(x, 12, st, e.s);
        for (parts.slice()) |in| e.push(in);
        e.text(.xs_medium, nm, x, 62, t.text_dim, full);
        // the clip bar (22 pt, raised) with the 40×16 Warp switch, as in the app
        const bar: draw.Rect = .{ .x = x - 10, .y = 80, .w = 112, .h = 22 };
        e.rect(bar, t.surface_raised, t.radius_sm, full);
        e.text(.xs_medium, "Clip", bar.x + 8, bar.y + 15, t.text_secondary, bar);
        const ctx: gsw.Ctx = .{ .t = t, .tg = tg, .label = "WARP" };
        gsw.drawSwitch(&ctx, e, .{ .x = bar.x + 64, .y = bar.y + 3, .w = 40, .h = 16 }, bar);
        // a 2× version of the small one, to read its glass
        const ctx2: gsw.Ctx = .{ .t = t, .tg = tg, .label = "WARP" };
        gsw.drawSwitch(&ctx2, e, .{ .x = x, .y = 116, .w = 80, .h = 32 }, full);
    }
    e.text(.xs_medium, "top: macOS size 64x28 over the accent band; middle: the clip bar (40x16, as in the app); bottom: the same at 2x", 12, 180, t.text_dim, full);
}

/// R22 §9 / D109: slider proposals for Jorik to choose from (drawn here only, not in the app).
///   A  macOS bubble: 4-pt track, white knob that becomes a ×1.25 glass bubble while held.
///   B  glass fader: the 14-pt track itself is a clear glass capsule over the scale and the fill;
///      a slim white cap marks the value and turns to a glass lens while held.
///   C  readout bubble: a small solid knob; while held a glass bubble rises above it carrying
///      the value, refracting the track and scale it floats over.
fn sliderSheet(e: *draw.Emitter, t: *const tk.Tokens, sw: f32) !void {
    const full: draw.Rect = .{ .w = sw, .h = 400 };
    const st = gsw.style(t, 1);
    const fill = st.accent;
    const off = if (st.dark) tk.rgba(255, 255, 255, 40) else tk.rgba(0, 0, 0, 40);
    const tw: f32 = 200;
    const u: f32 = 0.62;
    const rows = [_][]const u8{ "A  macOS bubble", "B  glass fader", "C  readout bubble" };
    for (rows, 0..) |name, ri| {
        const y = 66 + @as(f32, @floatFromInt(ri)) * 78;
        e.text(.xs_medium, name, 24, y - 24, t.text_secondary, full);
        for (0..2) |col| {
            const held = col == 1;
            const x = 24 + @as(f32, @floatFromInt(col)) * 256;
            const kx = x + tw * u;
            if (ri == 0) e.text(.micro, if (held) "held" else "at rest", x + tw + 8, y + 3, t.text_dim, full);
            // a dB scale behind every track, so the glass has detail to bend
            for (0..11) |k| {
                const tx = x + tw * @as(f32, @floatFromInt(k)) / 10;
                e.rect(.{ .x = tx - 0.5, .y = y + 9, .w = 1, .h = if (k % 5 == 0) 7 else 4 }, t.text_dim, 0, full);
            }
            switch (ri) {
                0 => {
                    e.rect(.{ .x = x, .y = y - 2, .w = tw, .h = 4 }, off, 2, full);
                    e.rect(.{ .x = x, .y = y - 2, .w = kx - x, .h = 4 }, fill, 2, full);
                    const g: f32 = if (held) 1.25 else 1;
                    const kw = 24 * g;
                    const kh = 20 * g;
                    e.push(glass.shapeInstance(.{ .x = kx - kw / 2, .y = y - kh / 2, .w = kw, .h = kh, .radius = kh / 2, .profile = .bubble, .morph = if (held) 1 else 0, .shadow = true, .tint = st.tint, .knob_grey = if (st.dark and !held) 34 else 0, .clip = e.px(full) }, e.s));
                },
                1 => {
                    e.rect(.{ .x = x + 3, .y = y - 4, .w = kx - x - 3, .h = 8 }, fill, 4, full);
                    for (0..21) |k| {
                        const tx = x + 4 + (tw - 8) * @as(f32, @floatFromInt(k)) / 20;
                        e.rect(.{ .x = tx - 0.5, .y = y - 2, .w = 1, .h = 4 }, tk.withAlpha(t.text_primary, 90), 0, full);
                    }
                    e.push(glass.shapeInstance(.{ .x = x, .y = y - 7, .w = tw, .h = 14, .radius = 7, .profile = .bubble, .morph = 1, .tint = st.tint, .clip = e.px(full) }, e.s));
                    const cw: f32 = if (held) 22 else 6;
                    const ch: f32 = if (held) 26 else 20;
                    e.push(glass.shapeInstance(.{ .x = kx - cw / 2, .y = y - ch / 2, .w = cw, .h = ch, .radius = cw / 2, .profile = .bubble, .morph = if (held) 1 else 0, .shadow = true, .tint = st.tint, .knob_grey = if (st.dark and !held) 34 else 0, .clip = e.px(full) }, e.s));
                },
                else => {
                    e.rect(.{ .x = x, .y = y - 2, .w = tw, .h = 4 }, off, 2, full);
                    e.rect(.{ .x = x, .y = y - 2, .w = kx - x, .h = 4 }, fill, 2, full);
                    e.rect(.{ .x = kx - 6, .y = y - 6, .w = 12, .h = 12 }, if (st.dark) tk.rgba(235, 235, 235, 255) else tk.rgba(255, 255, 255, 255), 6, full);
                    if (held) {
                        e.push(glass.shapeInstance(.{ .x = kx - 26, .y = y - 46, .w = 52, .h = 30, .radius = 15, .profile = .bubble, .morph = 1, .shadow = true, .tint = st.tint, .clip = e.px(full) }, e.s));
                        const txt = "-6.2 dB";
                        e.text(.xs_medium, txt, kx - e.measure(.xs_medium, txt) / 2, y - 27, t.text_primary, full);
                    }
                },
            }
        }
    }
    e.text(.micro, "proposals only (D109): not wired into the app", 24, 290, t.text_dim, full);
}

// ------------------------------------------------------------------ D123 slider GPU cost

/// D123: GPU ms per frame (offscreen, 1440 × 900 pt) of a screen with 48 sliders over a busy
/// panel in look `id`: flat bars (the look's own `skin.bar`), bubbles at rest, one bubble held,
/// and the held bubble plus two D109 switches at rest. Writes the held frame as a PNG.
fn sliderBench(gpa: std.mem.Allocator, io: std.Io, id: []const u8, n: u32) !void {
    const ww: f32 = 1440;
    const wh: f32 = 900;
    const win = try ui.Window.create(gpa, "design/tokens.json", .{ .width = ww, .height = wh, .title = "R22 slider bench", .look = id });
    defer win.deinit();
    const s = win.geometry().scale;
    win.gpu.setGlassScale(s);
    const t = &win.view.tok;
    const gsl = ui.glass_slider;
    const buf = try gpa.alloc(draw.Instance, 20000);
    defer gpa.free(buf);
    const full: draw.Rect = .{ .w = ww, .h = wh };
    const Case = enum { bars, rest, held, held_switches };
    var ms: [4]f64 = undefined;
    for (std.enums.values(Case), 0..) |case, ci| {
        var e: draw.Emitter = .{ .out = buf, .s = s, .glyphs = win.view.glyphs };
        e.rect(full, t.surface_panel, 0, full);
        // a busy panel: 2000 small rects (clips, buttons, text-sized quads)
        for (0..2000) |k| {
            const x: f32 = @floatFromInt((k * 37) % 1400);
            const y: f32 = @floatFromInt((k * 53) % 860);
            e.rect(.{ .x = x, .y = y, .w = 18, .h = 10 }, 0xff000000 | (@as(u32, @intCast(k)) *% 0x9e3779b9 & 0xffffff), 3, full);
        }
        const held_r: draw.Rect = .{ .x = 40, .y = 60, .w = 160, .h = 16 };
        if (case == .held or case == .held_switches) e.glass_knob = .{ .rect = held_r, .grow = 1, .glass = 1 };
        for (0..48) |k| {
            const col: f32 = @floatFromInt(k % 4);
            const row: f32 = @floatFromInt(k / 4);
            const r: draw.Rect = .{ .x = 40 + col * 340, .y = 60 + row * 64, .w = 160, .h = 16 };
            const u = @as(f32, @floatFromInt(k % 10)) / 9;
            if (case == .bars) ui.skin.bar(&e, t, r, u, t.accent, full) else gsl.slider(&e, t, r, u, .{ .label = "-6.0 dB" }, full);
        }
        if (case == .held_switches) for (0..2) |k| {
            var tg: ui.glass.Toggle = .{};
            tg.follow(k == 0, false, 0, false);
            const parts = tg.instances(1000 + @as(f32, @floatFromInt(k)) * 60, 20, ui.glass_switch.style(t, 16.0 / 28.0), s);
            for (parts.slice()) |in| e.push(in);
        };
        ms[ci] = win.benchList(buf[0..e.n], &.{}, n);
        if (case == .held_switches) {
            const img = try win.renderList(gpa, buf[0..e.n], &.{}, .{ 0, 0, 0, 1 });
            defer gpa.free(img.rgba);
            const png = try ui.png.encodeRgba(gpa, img.w, img.h, img.rgba);
            defer gpa.free(png);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "zig-out/r22_slider_bench.png", .data = png });
        }
    }
    std.debug.print("r22 slider bench {s} {d}x{d} px, 48 sliders, {d} frames: bars {d:.3} ms, bubbles at rest {d:.3}, one held {d:.3}, held + 2 switches {d:.3}\n", .{ id, @as(u32, @intFromFloat(ww * s)), @as(u32, @intFromFloat(wh * s)), n, ms[0], ms[1], ms[2], ms[3] });
}
