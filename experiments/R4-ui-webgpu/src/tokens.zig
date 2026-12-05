//! Loads colours and sizes from design/tokens.json (D23: the same file the app and the palette page use).
const std = @import("std");
const cz = @import("c.zig");

pub const Rgba = u32; // packed 0xAABBGGRR (little-endian unorm8x4 = r,g,b,a)

pub fn rgba(r: u8, g: u8, b: u8, a: u8) Rgba {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16) | (@as(u32, a) << 24);
}

pub fn parseHex(s: []const u8) Rgba {
    const h = if (s.len > 0 and s[0] == '#') s[1..] else s;
    const r = std.fmt.parseInt(u8, h[0..2], 16) catch 0;
    const g = std.fmt.parseInt(u8, h[2..4], 16) catch 0;
    const b = std.fmt.parseInt(u8, h[4..6], 16) catch 0;
    return rgba(r, g, b, 255);
}

pub fn withAlpha(c: Rgba, a: u8) Rgba {
    return (c & 0x00ffffff) | (@as(u32, a) << 24);
}

/// Mix c toward k by t (0..1), alpha kept from c.
pub fn mix(c: Rgba, k: Rgba, t: f32) Rgba {
    var out: u32 = c & 0xff000000;
    inline for (0..3) |i| {
        const sh: u5 = @intCast(i * 8);
        const a: f32 = @floatFromInt((c >> sh) & 0xff);
        const b: f32 = @floatFromInt((k >> sh) & 0xff);
        const v: u32 = @intFromFloat(@round(a + (b - a) * t));
        out |= v << sh;
    }
    return out;
}

pub const Tokens = struct {
    bg_app: Rgba,
    surface_inset: Rgba,
    surface_panel: Rgba,
    surface_raised: Rgba,
    surface_hover: Rgba,
    line_divider: Rgba,
    line_grid: Rgba,
    line_grid_bar: Rgba,
    text_primary: Rgba,
    text_secondary: Rgba,
    text_dim: Rgba,
    accent: Rgba,
    accent_soft: Rgba,
    automation: Rgba,
    state_play: Rgba,
    state_record: Rgba,
    clip_colors: [16]Rgba,
    clip_color_count: usize,
    track_h: f32,
    track_h_tall: f32,
    header_h: f32,
    font_sm: f32,
    font_xs: f32,
    font_micro: f32,
    radius_sm: f32,
};

pub fn load(alloc: std.mem.Allocator, path: [*:0]const u8, theme: []const u8) !Tokens {
    const raw = try cz.readFile(alloc, path);
    defer alloc.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const colors = root.get("themes").?.object.get(theme).?.object.get("color").?.object;
    const C = struct {
        fn get(m: std.json.ObjectMap, k: []const u8) Rgba {
            const v = m.get(k) orelse return rgba(255, 0, 255, 255);
            return parseHex(v.object.get("value").?.string);
        }
        fn num(m: std.json.ObjectMap, k: []const u8) f32 {
            const v = m.get(k).?;
            const inner = switch (v) {
                .object => |o| o.get("value").?,
                else => v,
            };
            return switch (inner) {
                .integer => |i| @floatFromInt(i),
                .float => |f| @floatCast(f),
                else => 0,
            };
        }
    };
    var t: Tokens = undefined;
    t.bg_app = C.get(colors, "bg.app");
    t.surface_inset = C.get(colors, "surface.inset");
    t.surface_panel = C.get(colors, "surface.panel");
    t.surface_raised = C.get(colors, "surface.raised");
    t.surface_hover = C.get(colors, "surface.hover");
    t.line_divider = C.get(colors, "line.divider");
    t.line_grid = C.get(colors, "line.grid");
    t.line_grid_bar = C.get(colors, "line.grid.bar");
    t.text_primary = C.get(colors, "text.primary");
    t.text_secondary = C.get(colors, "text.secondary");
    t.text_dim = C.get(colors, "text.dim");
    t.accent = C.get(colors, "accent");
    t.accent_soft = C.get(colors, "accent.soft");
    t.automation = C.get(colors, "automation");
    t.state_play = C.get(colors, "state.play");
    t.state_record = C.get(colors, "state.record");
    const cc = root.get("clipColors").?.array.items;
    t.clip_color_count = @min(cc.len, 16);
    for (0..t.clip_color_count) |i| t.clip_colors[i] = parseHex(cc[i].string);
    const size = root.get("size").?.object;
    t.track_h = C.num(size, "track.height.default");
    t.track_h_tall = C.num(size, "track.height.tall");
    t.header_h = C.num(size, "header.height");
    const tsize = root.get("type").?.object.get("size").?.object;
    t.font_sm = C.num(tsize, "sm");
    t.font_xs = C.num(tsize, "xs");
    t.font_micro = C.num(tsize, "micro");
    t.radius_sm = C.num(root.get("radius").?.object, "sm");
    return t;
}
