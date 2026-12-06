//! R12 Clay spike runner.
//!   zig build run -- --all            screenshots + tree + hit-test + timings + 120 Hz bench
//!   zig build run -- --screen palette  interactive (Esc quits), screens: main | palette | zon
const std = @import("std");
const ui = @import("ui");
const clay = @import("clay.zig");
const kit_mod = @import("kit.zig");
const screens = @import("screens.zig");
const zon = @import("zon_panel.zig");
const png = @import("png.zig");
const c = clay.c;
const tk = ui.tokens;

extern fn clock_gettime_nsec_np(clock: c_int) u64;
fn now() u64 {
    return clock_gettime_nsec_np(8);
}
fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}
const cstd = @cImport(@cInclude("stdio.h"));
fn writeFile(path: []const u8, data: []const u8) void {
    var b: [512]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return;
    const f = cstd.fopen(z.ptr, "wb") orelse return;
    defer _ = cstd.fclose(f);
    _ = cstd.fwrite(data.ptr, 1, data.len, f);
}

const Screen = enum { main, palette, zon, synthetic };

const App = struct {
    gpa: std.mem.Allocator,
    win: *ui.Window,
    k: *kit_mod.Kit,
    st: screens.State,
    panel: zon.Panel,
    instances: []ui.draw.Instance,
    n: usize = 0,
    clear: [4]f64,
    pointer: [2]f32 = .{ -1, -1 },
    down: bool = false,
    scroll_dy: f32 = 0,
    layout_ns: u64 = 0,
    convert_ns: u64 = 0,
    elements: usize = 0,
    acquire_ns: u64 = 0,

    fn layout(a: *App, screen: Screen, w: f32, h: f32) void {
        const t0 = now();
        a.k.begin(w, h, a.pointer, a.down);
        switch (screen) {
            .main, .palette => screens.mainScreen(a.k, &a.st),
            .zon => screens.zonScreen(a.k, &a.panel, w),
            .synthetic => a.elements = screens.synthetic(a.k, 250, 20),
        }
        var cmds = a.k.end();
        const t1 = now();
        a.n = a.k.toDrawList(&cmds, a.instances);
        a.layout_ns = t1 - t0;
        a.convert_ns = now() - t1;
    }

    /// One window frame: OS events → Clay pointer/scroll state → layout → draw list → present.
    fn frame(a: *App, screen: Screen) bool {
        a.win.os.pumpEvents();
        for (ui.platform.queue.items) |e| switch (e) {
            .pointer_move => |p| a.pointer = .{ p.x, p.y },
            .pointer_down => |p| {
                a.pointer = .{ p.x, p.y };
                a.down = true;
            },
            .pointer_up => a.down = false,
            .scroll => |s| a.scroll_dy += s.dy,
            .key => |kk| if (kk.key == .escape) return false,
            else => {},
        };
        ui.platform.clearQueue();
        if (ui.platform.should_close) return false;
        const sz = a.win.os.sizePoints();
        const pw: u32 = @intFromFloat(sz.w * sz.scale);
        const ph: u32 = @intFromFloat(sz.h * sz.scale);
        if (pw != a.win.gpu.width or ph != a.win.gpu.height) a.win.gpu.configure(pw, ph);
        a.k.scale = sz.scale;
        // palette scroll: our own offset, clamped with Clay's container data (no momentum, D36)
        if (a.scroll_dy != 0) {
            const sd = c.Clay_GetScrollContainerData(clay.id("palette.list"));
            const max = if (sd.found) @max(0, sd.contentDimensions.height - sd.scrollContainerDimensions.height) else 0;
            a.st.pal_scroll = std.math.clamp(a.st.pal_scroll + a.scroll_dy, 0, max);
            a.scroll_dy = 0;
        }
        a.layout(screen, sz.w, sz.h);
        const ft = a.win.gpu.render(a.instances[0..a.n], a.clear);
        a.acquire_ns = ft.acquire_ns;
        return true;
    }

    fn screenshot(a: *App, path: []const u8) !void {
        const img = try a.win.gpu.readback(a.gpa, a.instances[0..a.n], a.clear, null);
        defer a.gpa.free(img.rgba);
        const bytes = try png.encodeRgba(a.gpa, img.w, img.h, img.rgba);
        defer a.gpa.free(bytes);
        writeFile(path, bytes);
        std.debug.print("screenshot {s} ({d}x{d})\n", .{ path, img.w, img.h });
    }

    fn settle(a: *App, screen: Screen, frames: usize) void {
        for (0..frames) |_| {
            a.win.waitFrame();
            _ = a.frame(screen);
        }
    }
};

fn items(t: *const tk.Tokens) []const screens.Item {
    const S = struct {
        var buf: [16]screens.Item = undefined;
    };
    const list = [_]screens.Item{
        .{ .section = "TRACKS", .title = "001 Kick", .detail = "42 clips" },
        .{ .section = "ACTIONS", .title = "Add track", .detail = "Cmd+T" },
        .{ .section = "ACTIONS", .title = "Add shaper lane", .detail = "Cmd+Shift+L" },
        .{ .section = "ACTIONS", .title = "Toggle loop", .detail = "Cmd+L" },
        .{ .section = "TRACKS", .title = "061 Kick", .detail = "38 clips" },
        .{ .section = "CLIPS", .title = "Kick 12", .detail = "001 Kick, bar 37" },
        .{ .section = "CLIPS", .title = "Kick 3", .detail = "061 Kick, bar 9" },
        .{ .section = "DEVICES", .title = "EQ", .detail = "8-band equalizer" },
        .{ .section = "DEVICES", .title = "Shaper", .detail = "volume / pan / filter / time" },
        .{ .section = "PLUGINS", .title = "Kickstart 2", .detail = "CLAP" },
        .{ .section = "SAMPLES", .title = "kick_909.wav", .detail = "~/Samples/Drums", .dur = "0:01" },
        .{ .section = "SAMPLES", .title = "kick_acoustic.wav", .detail = "~/Samples/Drums", .dur = "0:02" },
        .{ .section = "SAMPLES", .title = "kick_sub.wav", .detail = "~/Samples/808", .dur = "0:03" },
        .{ .section = "SAMPLES", .title = "kick_loop_120.wav", .detail = "~/Samples/Loops", .licence = "CC0", .licence_color = t.state_play, .dur = "0:08" },
    };
    @memcpy(S.buf[0..list.len], &list);
    return S.buf[0..list.len];
}

const Stat = struct { mean: f64, p50: f64, p99: f64, max: f64 };
fn stat(v: []f64) Stat {
    std.mem.sort(f64, v, {}, std.sort.asc(f64));
    var s: f64 = 0;
    for (v) |x| s += x;
    return .{ .mean = s / @as(f64, @floatFromInt(v.len)), .p50 = v[v.len / 2], .p99 = v[@min(v.len - 1, v.len * 99 / 100)], .max = v[v.len - 1] };
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    const C = @cImport(@cInclude("crt_externs.h"));
    const argc: usize = @intCast(C._NSGetArgc().*);
    const argv: [*][*:0]const u8 = @ptrCast(C._NSGetArgv().*);
    var all = false;
    var screen: Screen = .main;
    for (1..argc) |i| {
        const s = std.mem.span(argv[i]);
        if (std.mem.eql(u8, s, "--all")) all = true;
        if (std.mem.eql(u8, s, "--screen") and i + 1 < argc) screen = std.meta.stringToEnum(Screen, std.mem.span(argv[i + 1])) orelse .main;
    }

    const win = try ui.Window.create(gpa, "../../design/tokens.json", .{ .float_panel = true, .width = 1440, .height = 900, .title = "R12 Clay spike", .assets_dir = "../../src/ui/deps" });
    defer win.deinit();
    const tok = win.view.tok;
    const k = try kit_mod.Kit.init(gpa, tok, 1440, 900, 16384);
    defer k.deinit();
    k.glyphs = win.atlas.glyphs();
    const t0z = now();
    var diag: std.zon.parse.Diagnostics = .{};
    const panel = zon.parse(gpa, zon.example, &diag) catch |e| {
        std.debug.print("ZON parse failed: {t}\n", .{e});
        return e;
    };
    const zon_ms = ms(now() - t0z);
    const bg = tok.bg_app;
    var app = App{
        .gpa = gpa,
        .win = win,
        .k = k,
        .st = .{ .bands = screens.defaultBands(&tok), .items = items(&tok) },
        .panel = panel,
        .instances = try gpa.alloc(ui.draw.Instance, 400_000),
        .clear = .{ @as(f64, @floatFromInt(bg & 0xff)) / 255, @as(f64, @floatFromInt((bg >> 8) & 0xff)) / 255, @as(f64, @floatFromInt((bg >> 16) & 0xff)) / 255, 1 },
    };
    app.st.palette_open = screen == .palette;

    if (!all) {
        while (true) {
            win.waitFrame();
            if (!app.frame(screen)) break;
        }
        return;
    }

    // ---- 1. screenshots + MCP tree + hit-testing (main + palette)
    app.st.palette_open = false;
    app.settle(.main, 40);
    try app.screenshot("results/clay-main.png");
    app.st.palette_open = true;
    app.settle(.palette, 6);
    try app.screenshot("results/clay-palette.png");
    {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try k.writeTree(&aw.writer);
        writeFile("results/clay-tree.json", aw.written());
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
        defer parsed.deinit();
        std.debug.print("tree: {d} nodes, valid JSON\n", .{parsed.value.object.get("nodes").?.array.items.len});
        const tb = k.bounds("transport").?;
        std.debug.print("tree bounds: transport ({d:.0},{d:.0},{d:.0},{d:.0}), device_panel bottom {d:.0}\n", .{ tb.x, tb.y, tb.w, tb.h, k.bounds("device_panel").?.y + k.bounds("device_panel").?.h });
    }
    {
        // every leaf element (palette closed, then the visible palette rows): pointer at its
        // centre, re-layout, ask Clay what is under it, map back to the MCP id
        var ok: usize = 0;
        var tested: usize = 0;
        for ([_]bool{ false, true }) |open| {
            app.st.palette_open = open;
            app.pointer = .{ -1, -1 };
            app.layout(.palette, 1440, 900);
            var ids: std.ArrayList([]const u8) = .empty;
            var rects: std.ArrayList(ui.draw.Rect) = .empty;
            const list = k.bounds("palette.list");
            for (k.nodes.items) |n| {
                var is_parent = false;
                for (k.nodes.items) |m| if (std.mem.eql(u8, m.parent, n.id)) {
                    is_parent = true;
                };
                if (is_parent) continue;
                if (open and !std.mem.startsWith(u8, n.id, "palette")) continue;
                const r = k.bounds(n.id) orelse continue;
                if (open and std.mem.startsWith(u8, n.id, "palette.item.")) {
                    const cy = r.y + r.h / 2;
                    if (cy < list.?.y or cy >= list.?.y + list.?.h) continue; // scrolled out of the clip
                }
                try ids.append(gpa, try gpa.dupe(u8, n.id));
                try rects.append(gpa, r);
            }
            for (ids.items, rects.items) |nid, r| {
                tested += 1;
                app.pointer = .{ r.x + r.w / 2, r.y + r.h / 2 };
                app.layout(.palette, 1440, 900);
                if (k.hit()) |h| {
                    if (std.mem.eql(u8, h, nid)) ok += 1 else std.debug.print("  hit {s} -> {s}\n", .{ nid, h });
                } else std.debug.print("  hit {s} -> none\n", .{nid});
            }
        }
        std.debug.print("hit-test: {d}/{d} leaf elements resolve to their own MCP id (main + visible cmd-K rows)\n", .{ ok, tested });
        app.pointer = .{ -1, -1 };
        app.st.palette_open = true;
    }

    // ---- 2. layout timings (1440x900 points), 300 runs each
    const runs = 300;
    const tv = try gpa.alloc(f64, runs);
    const cv = try gpa.alloc(f64, runs);
    const cases = [_]struct { []const u8, Screen, bool }{ .{ "main (transport + EQ panel)", .main, false }, .{ "main + cmd-K overlay", .palette, true }, .{ "ZON panel", .zon, false }, .{ "synthetic 250x20 cells", .synthetic, false } };
    for (cases) |cs| {
        app.st.palette_open = cs[2];
        for (0..runs) |i| {
            app.layout(cs[1], 1440, 900);
            tv[i] = ms(app.layout_ns);
            cv[i] = ms(app.convert_ns);
        }
        const a = stat(tv);
        const b = stat(cv);
        std.debug.print("layout {s}: clay {d:.3} ms mean, {d:.3} p99 | draw-list {d:.3} ms | {d} instances, {d} tree nodes{s}\n", .{ cs[0], a.mean, a.p99, b.mean, app.n, k.nodes.items.len, if (cs[1] == .synthetic) k.fmt(", {d} elements", .{app.elements}) else "" });
    }
    std.debug.print("ZON parse: {d:.3} ms\n", .{zon_ms});

    // ---- 3. ZON panel with live resize (window resized while running)
    const sizes = [_][2]f64{ .{ 900, 520 }, .{ 640, 320 }, .{ 480, 620 } };
    for (sizes, 0..) |sz, i| {
        win.setContentSize(sz[0], sz[1]);
        app.settle(.zon, 8);
        var pb: [64]u8 = undefined;
        try app.screenshot(try std.fmt.bufPrint(&pb, "results/clay-zon-{d}.png", .{i}));
        std.debug.print("  zon {d:.0}x{d:.0}: layout {d:.3} ms\n", .{ sz[0], sz[1], ms(app.layout_ns) });
    }
    win.setContentSize(1440, 900);

    // ---- 4. 120 Hz frame bench: main + overlay open, pointer moving over the palette
    app.st.palette_open = true;
    app.settle(.palette, 30);
    const secs = 6;
    const frames = secs * 120;
    const iv = try gpa.alloc(f64, frames);
    const cpu = try gpa.alloc(f64, frames);
    var prev: u64 = 0;
    var nf: usize = 0;
    while (nf < frames) {
        win.waitFrameHz(120);
        const t = now();
        app.pointer = .{ 500 + @as(f32, @floatFromInt(nf % 300)), 150 };
        _ = app.frame(.palette);
        if (prev != 0) {
            iv[nf] = ms(t - prev);
            cpu[nf] = ms(now() - t - app.acquire_ns); // like src/ui: excludes the drawable wait
            nf += 1;
        }
        prev = t;
    }
    var missed: usize = 0;
    for (iv[0..nf]) |x| if (x > 8.333 * 1.5) {
        missed += 1;
    };
    const fi = stat(iv[0..nf]);
    const fc = stat(cpu[0..nf]);
    std.debug.print("120 Hz: {d:.1} fps, missed {d}/{d}, interval p50 {d:.2} p99 {d:.2} max {d:.1} ms, cpu (events+layout+draw-list+encode+submit, excl. drawable wait) p50 {d:.3} p99 {d:.3} ms\n", .{ 1000 / fi.mean, missed, nf, fi.p50, fi.p99, fi.max, fc.p50, fc.p99 });
    std.debug.print("gpu offscreen: {d:.3} ms/frame\n", .{win.gpu.offscreenBench(app.instances[0..app.n], 300)});
}
