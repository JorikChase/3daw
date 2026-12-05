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
    waveform_body: Rgba,
    waveform_alpha: f32,
    /// D28/D49 ramps as 256-entry LUTs on the log-Hz axis (audio.logPos): spectrum, heat, ice.
    ramps: [RAMP_ROWS][256]Rgba,
};

pub const RAMP_ROWS = 4;
pub const RampId = enum(u8) { spectrum = 0, heat = 1, ice = 2 };

fn buildRamp(preset: std.json.ObjectMap) [256]Rgba {
    var hz: [8]f32 = undefined;
    var col: [8]Rgba = undefined;
    var n: usize = 0;
    for (preset.get("stops").?.array.items) |st| {
        if (n >= 8) break;
        const o = st.object;
        const cs = o.get("color").?.string;
        if (cs.len == 0 or cs[0] != '#') continue; // "clip"-relative stops need the clip colour
        hz[n] = switch (o.get("hz").?) {
            .integer => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => 1000,
        };
        col[n] = parseHex(cs);
        n += 1;
    }
    var out: [256]Rgba = undefined;
    const lo = @log(@as(f32, 30));
    const hi = @log(@as(f32, 16000));
    for (0..256) |i| {
        const f = @exp(lo + (hi - lo) * @as(f32, @floatFromInt(i)) / 255.0);
        if (n == 0) {
            out[i] = rgba(255, 255, 255, 255);
        } else if (f <= hz[0]) {
            out[i] = col[0];
        } else if (f >= hz[n - 1]) {
            out[i] = col[n - 1];
        } else {
            var k: usize = 0;
            while (k + 1 < n and hz[k + 1] < f) k += 1;
            const tt = (@log(f) - @log(hz[k])) / (@log(hz[k + 1]) - @log(hz[k]));
            out[i] = mix(col[k], col[k + 1], tt);
        }
    }
    return out;
}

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
    t.waveform_body = C.get(colors, "waveform.body");
    t.waveform_alpha = 0.9;
    if (root.get("waveform")) |wf| {
        if (wf.object.get("alpha") != null) t.waveform_alpha = C.num(wf.object, "alpha");
        const presets = wf.object.get("presets").?.object;
        const names = [_][]const u8{ "spectrum", "heat", "ice", "spectrum" };
        for (names, 0..) |nm, i| {
            t.ramps[i] = if (presets.get(nm)) |p| buildRamp(p.object) else buildRamp(presets.get("spectrum").?.object);
        }
    } else {
        for (0..RAMP_ROWS) |i| {
            for (0..256) |k| t.ramps[i][k] = rgba(@intCast(k), @intCast(255 - k), 128, 255);
        }
    }
    return t;
}
