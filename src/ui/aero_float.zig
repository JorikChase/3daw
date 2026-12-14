//! R28b PROTOTYPE: floating "liquid Aero" glass panes over the real UI (docs/research/R28b-liquid-aero.md).
//! Nothing changes unless the environment asks for it:
//!     TDAW_AERO_GLASS=all | frost | clear | sky | brutal | opaque   (comma list allowed, e.g. frost,sky)
//!     TDAW_AERO_GLASS_FOLLOW=1   the first pane is centred on the pointer (move it with MCP ui_hover)
//! The panes are appended after the whole frame (window.zig), so they float over everything and
//! refract it: one Kind.glass instance per pane with bit 24 set (aero_pane.wgsl), then ordinary
//! rects and text on top. Not wired to any setting, theme or panel; this is for discussion only.
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");

pub const pane_flag: u32 = 1 << 24;

pub const Variant = enum(u8) { frost = 0, clear = 1, sky = 2, brutal = 3, opaque_rt = 4 };

const names = [_]struct { []const u8, Variant }{
    .{ "frost", .frost }, .{ "clear", .clear }, .{ "sky", .sky }, .{ "brutal", .brutal }, .{ "opaque", .opaque_rt },
};

pub const Config = struct {
    list: [5]Variant = undefined,
    n: usize = 0,
    follow: bool = false,
};

var cached: ?Config = null;
var bench_frames: u32 = 0;

/// TDAW_AERO_GLASS_BENCH=<file>: true once each time that file appears (checked every 30th
/// frame; the file is deleted), so a script can time the panes after it has built its song.
pub fn benchDue() bool {
    const path = std.c.getenv("TDAW_AERO_GLASS_BENCH") orelse return false;
    bench_frames += 1;
    if (bench_frames % 30 != 0) return false;
    return std.c.unlink(path) == 0;
}

/// The env switch, read once. null = prototype off (the default).
pub fn config() ?Config {
    if (cached) |c| return if (c.n == 0) null else c;
    var c: Config = .{};
    if (std.c.getenv("TDAW_AERO_GLASS")) |raw| {
        const s = std.mem.span(raw);
        if (std.mem.eql(u8, s, "all")) {
            c.list = .{ .frost, .clear, .sky, .brutal, .opaque_rt };
            c.n = 4; // the four looks; opaque only when asked
        } else {
            var it = std.mem.tokenizeScalar(u8, s, ',');
            while (it.next()) |tok| for (names) |nm| if (std.mem.eql(u8, tok, nm[0]) and c.n < c.list.len) {
                c.list[c.n] = nm[1];
                c.n += 1;
            };
        }
    }
    if (std.c.getenv("TDAW_AERO_GLASS_FOLLOW")) |f| c.follow = f[0] != 0 and f[0] != '0';
    cached = c;
    return if (c.n == 0) null else c;
}

/// The pane's glass instance (x, y, w, h in points).
pub fn paneInstance(v: Variant, x: f32, y: f32, w: f32, h: f32, radius: f32, tint: tk.Rgba, s: f32) draw.Instance {
    const pad: f32 = 40; // soft shadow room
    return .{
        .rect = .{ (x - pad) * s, (y - pad) * s, (w + 2 * pad) * s, (h + 2 * pad) * s },
        .uv = .{ w / 2 * s, h / 2 * s, s, 1 },
        .clip = .{ 0, 0, 1e9, 1e9 },
        .color = tint,
        .kind = @intFromEnum(draw.Kind.glass) | pane_flag,
        .radius = @min(radius, @min(w, h) / 2) * s,
        .extra = @floatFromInt(@intFromEnum(v)),
    };
}

const Style = struct { title: []const u8, radius: f32, tint: tk.Rgba, ink: tk.Rgba, sub: tk.Rgba, accent: tk.Rgba, well: tk.Rgba };

fn style(v: Variant) Style {
    return switch (v) {
        .frost => .{ .title = "Frost", .radius = 18, .tint = tk.rgba(40, 70, 95, 40), .ink = tk.rgba(255, 255, 255, 255), .sub = tk.rgba(214, 228, 240, 255), .accent = tk.rgba(120, 220, 255, 255), .well = tk.rgba(255, 255, 255, 34) },
        .clear => .{ .title = "Clear + dispersion", .radius = 26, .tint = tk.rgba(0, 0, 0, 0), .ink = tk.rgba(255, 255, 255, 255), .sub = tk.rgba(235, 240, 245, 255), .accent = tk.rgba(255, 230, 120, 255), .well = tk.rgba(0, 0, 0, 70) },
        .sky => .{ .title = "Aero sky", .radius = 16, .tint = tk.rgba(70, 170, 235, 120), .ink = tk.rgba(5, 42, 72, 255), .sub = tk.rgba(22, 74, 110, 255), .accent = tk.rgba(30, 150, 60, 255), .well = tk.rgba(255, 255, 255, 120) },
        .brutal => .{ .title = "BRUTAL GLASS", .radius = 2, .tint = tk.rgba(0, 0, 0, 0), .ink = tk.rgba(255, 255, 255, 255), .sub = tk.rgba(255, 255, 255, 200), .accent = tk.rgba(242, 238, 58, 255), .well = tk.rgba(255, 255, 255, 40) },
        .opaque_rt => .{ .title = "Reduce Transparency", .radius = 18, .tint = tk.rgba(30, 38, 46, 255), .ink = tk.rgba(255, 255, 255, 255), .sub = tk.rgba(200, 212, 222, 255), .accent = tk.rgba(120, 220, 255, 255), .well = tk.rgba(255, 255, 255, 26) },
    };
}

/// One floating pane with a small inspector inside: title, three parameter rows with value
/// bars, a toggle and body text at the smallest UI size (so legibility can be judged).
pub fn emitPane(e: *draw.Emitter, v: Variant, x: f32, y: f32, w: f32, h: f32) void {
    const st = style(v);
    e.push(paneInstance(v, x, y, w, h, st.radius, st.tint, e.s));
    const clip: draw.Rect = .{ .x = x, .y = y, .w = w, .h = h };
    const ix = x + 16;
    var by = y + 30;
    e.text(.xl, st.title, ix, by, st.ink, clip);
    by += 18;
    e.text(.micro, "R28b prototype · floats over the arrangement", ix, by, st.sub, clip);
    by += 20;
    const rows = [_]struct { []const u8, []const u8, f32 }{
        .{ "Gain", "-3.2 dB", 0.62 }, .{ "Pan", "12 L", 0.38 }, .{ "Send A", "-18 dB", 0.24 },
    };
    const bw = w - 32;
    for (rows) |row| {
        e.text(.sm, row[0], ix, by, st.ink, clip);
        const vw = e.measure(.sm, row[1]);
        e.text(.sm, row[1], ix + bw - vw, by, st.sub, clip);
        by += 7;
        e.rect(.{ .x = ix, .y = by, .w = bw, .h = 4 }, st.well, 2, clip);
        e.rect(.{ .x = ix, .y = by, .w = bw * row[2], .h = 4 }, st.accent, 2, clip);
        by += 18;
    }
    // toggle (Warp) and the smallest body text
    e.text(.sm, "Warp", ix, by + 4, st.ink, clip);
    const tw: f32 = 34;
    const tr: draw.Rect = .{ .x = ix + bw - tw, .y = by - 7, .w = tw, .h = 16 };
    e.rect(tr, st.accent, if (v == .brutal) 1 else 8, clip);
    e.rect(.{ .x = tr.x + tw - 15, .y = tr.y + 1.5, .w = 13, .h = 13 }, tk.rgba(255, 255, 255, 255), if (v == .brutal) 1 else 6.5, clip);
    by += 22;
    e.text(.micro, "Small text over busy clips: 9 pt, must stay ≥ 4.5:1.", ix, by, st.sub, clip);
}

/// After the frame: the configured panes over the arrangement area `arr` (points).
pub fn emit(e: *draw.Emitter, cfg: Config, arr: draw.Rect, win_w: f32, win_h: f32, pointer: [2]f32) void {
    const pw: f32 = 212;
    const ph: f32 = 196;
    if (cfg.follow and pointer[0] >= 0) {
        emitPane(e, cfg.list[0], pointer[0] - pw / 2, pointer[1] - ph / 2, pw, ph);
        return;
    }
    const a: draw.Rect = if (arr.w > 300 and arr.h > 200) arr else .{ .x = 0, .y = 0, .w = win_w, .h = win_h };
    const n = cfg.n;
    // a row of panes across the arrangement's lanes (skip the track headers on the left)
    const gap: f32 = 14;
    const total = @as(f32, @floatFromInt(n)) * pw + @as(f32, @floatFromInt(n -| 1)) * gap;
    var x = a.x + @max(10, (a.w - total) / 2 - 60);
    const y = a.y + @max(40, (a.h - ph) * 0.42);
    for (cfg.list[0..n]) |v| {
        emitPane(e, v, x, y, pw, ph);
        x += pw + gap;
    }
}

test "pane instance packs the variant and the pane flag" {
    const i = paneInstance(.sky, 10, 20, 100, 50, 80, 0, 2);
    try std.testing.expectEqual(draw.Kind.glass, draw.kindOf(i.kind));
    try std.testing.expect(i.kind & pane_flag != 0);
    try std.testing.expectEqual(@as(f32, 2), i.extra);
    try std.testing.expectEqual(@as(f32, 50), i.radius); // clamped to half the short side, in px
    try std.testing.expectEqual(@as(f32, 100), i.uv[0]);
}
