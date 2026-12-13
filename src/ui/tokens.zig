//! design/tokens.json → the values the UI draws with (D23). Parsing is pure (bytes in);
//! `defaults()` mirrors tokens v0.3.1 dark so headless tests need no file.
const std = @import("std");

pub const Rgba = u32; // 0xAABBGGRR, i.e. unorm8x4 r,g,b,a in memory

pub fn rgba(r: u8, g: u8, b: u8, a: u8) Rgba {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16) | (@as(u32, a) << 24);
}

fn hexByte(h: []const u8) u8 {
    var v: u8 = 0;
    for (h[0..2]) |ch| {
        const d: u8 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => 0,
        };
        v = v * 16 + d;
    }
    return v;
}

/// "#rrggbb" or "#rrggbbaa" (cheap enough for comptime defaults).
pub fn parseHex(s: []const u8) Rgba {
    const h = if (s.len > 0 and s[0] == '#') s[1..] else s;
    if (h.len < 6) return rgba(255, 0, 255, 255);
    return rgba(hexByte(h[0..2]), hexByte(h[2..4]), hexByte(h[4..6]), if (h.len >= 8) hexByte(h[6..8]) else 255);
}

/// core colours are 0xRRGGBB.
pub fn fromRgb24(c: u32) Rgba {
    return rgba(@truncate(c >> 16), @truncate(c >> 8), @truncate(c), 255);
}

pub fn withAlpha(c: Rgba, a: u8) Rgba {
    return (c & 0x00ffffff) | (@as(u32, a) << 24);
}

pub fn mix(c: Rgba, k: Rgba, t: f32) Rgba {
    var out: u32 = c & 0xff000000;
    inline for (0..3) |i| {
        const sh: u5 = @intCast(i * 8);
        const a: f32 = @floatFromInt((c >> sh) & 0xff);
        const b: f32 = @floatFromInt((k >> sh) & 0xff);
        out |= @as(u32, @intFromFloat(@round(a + (b - a) * t))) << sh;
    }
    return out;
}

pub const ramp_rows = 4;
pub const RampId = enum(u8) { spectrum = 0, heat = 1, ice = 2 };

pub const Tokens = struct {
    bg_app: Rgba = parseHex("#1c1d1f"),
    surface_inset: Rgba = parseHex("#161719"),
    surface_panel: Rgba = parseHex("#26272a"),
    surface_raised: Rgba = parseHex("#303135"),
    surface_hover: Rgba = parseHex("#3a3b40"),
    /// Interaction states (M5): laid over any hovered / pressed control, instantly (D36).
    state_hover: Rgba = parseHex("#ffffff14"),
    state_pressed: Rgba = parseHex("#ffffff30"),
    line_divider: Rgba = parseHex("#0f1011"),
    line_grid: Rgba = parseHex("#2b2c30"),
    line_grid_bar: Rgba = parseHex("#3a3c41"),
    area_header: Rgba = parseHex("#2a2b2e"),
    waveform_body: Rgba = parseHex("#18191b"),
    text_primary: Rgba = parseHex("#e6e6e3"),
    text_secondary: Rgba = parseHex("#a4a5a8"),
    text_dim: Rgba = parseHex("#6b6c71"),
    accent: Rgba = parseHex("#f2a33a"),
    accent_soft: Rgba = parseHex("#4a3a24"),
    selection_inactive: Rgba = parseHex("#36322b"),
    focus_ring: Rgba = parseHex("#ffffff"),
    automation: Rgba = parseHex("#e5484d"),
    modulation: Rgba = parseHex("#4cc2d6"),
    /// D62 shaper module colours by `core.project.ShapeTarget` (R16 B4, provisional until R14);
    /// theme keys `shaper.<kind>` (shaper.volume … shaper.noise).
    shaper_module: [10]Rgba = .{
        parseHex("#f2a33a"), parseHex("#3ac2c2"), parseHex("#9a7bff"), parseHex("#e04fd0"), parseHex("#4fd67a"),
        parseHex("#ff5a36"), parseHex("#e8d23a"), parseHex("#3a9bff"), parseHex("#ff7aa8"), parseHex("#8a9bb0"),
    },
    state_play: Rgba = parseHex("#62d26f"),
    state_record: Rgba = parseHex("#ff4b4b"),
    state_warn: Rgba = parseHex("#f5c542"),
    overlay_glass: Rgba = parseHex("#26272ab8"),
    overlay_border: Rgba = parseHex("#ffffff1a"),
    overlay_shadow: Rgba = parseHex("#00000080"),
    presence: [8]Rgba = .{
        parseHex("#7c8cff"), parseHex("#ff7ccf"), parseHex("#b58cff"), parseHex("#ff9e7a"),
        parseHex("#62a8ff"), parseHex("#d8e36b"), parseHex("#e8a6ff"), parseHex("#9ee6d0"),
    },
    overlay_radius: f32 = 8,
    palette_w: f32 = 640,
    palette_row: f32 = 28,
    presence_outline: f32 = 1.5,
    /// motion.duration.fast (ms): the ⌘? overlay fade-in. 0 under D36 / A10 (instant).
    motion_fast_ms: f32 = 0,
    clip_colors: [16]Rgba = .{
        parseHex("#ff6b6b"), parseHex("#ff9f43"), parseHex("#ffd23f"), parseHex("#c9e265"),
        parseHex("#6bd66b"), parseHex("#3dd9a5"), parseHex("#3cc8e6"), parseHex("#4c9bff"),
        parseHex("#7b7bff"), parseHex("#b072ff"), parseHex("#e66bd8"), parseHex("#ff7aa8"),
        parseHex("#b8a07a"), parseHex("#8f9aa3"), parseHex("#d9d9d9"), parseHex("#5c6570"),
    },
    meter_stops: [4]struct { db: f32, color: Rgba } = .{
        .{ .db = -60, .color = parseHex("#2f9e5b") }, .{ .db = -18, .color = parseHex("#62d26f") },
        .{ .db = -6, .color = parseHex("#f5c542") },  .{ .db = 0, .color = parseHex("#ff4b4b") },
    },
    track_h: f32 = 48,
    track_h_min: f32 = 22,
    header_h: f32 = 26,
    device_h: f32 = 172,
    hit_edge: f32 = 6,
    font_sm: f32 = 11,
    font_xs: f32 = 10,
    font_micro: f32 = 9,
    font_xl: f32 = 18,
    radius_sm: f32 = 2,
    radius_md: f32 = 4,
    waveform_alpha: f32 = 0.9,
    ramps: [ramp_rows][256]Rgba = rampsDefault(),
    /// Optional roles (UX audit, Classic tuning): 0 = unset, the drawing keeps its Studio colour.
    /// (control.fill) value fill of parameter bars; (control.well) their well;
    /// (arrangement.lane) lane background; (text.on.accent) labels on lit controls;
    /// (control.text) labels on unlit buttons; (loop.bar) loop brace while looping.
    control_fill: Rgba = 0,
    control_well: Rgba = 0,
    arrangement_lane: Rgba = 0,
    text_on_accent: Rgba = 0,
    /// (ink.dark) D169: dark ink for labels on light clip / track colours (`View.inkOn`). 0 =
    /// `text.on.accent` keeps that job, as before; a look whose lit controls carry light text sets it.
    ink_dark: Rgba = 0,
    control_text: Rgba = 0,
    loop_bar: Rgba = 0,
    /// (selection.lane.alpha) tint of the selected track's lane, 0–255.
    sel_lane_alpha: u8 = 8,
    /// D59 / R14 §5: shapes, frames, control and data styles, tool neons (theme.zig loads it).
    look: @import("look.zig").Look = .{},
};

fn rampsDefault() [ramp_rows][256]Rgba {
    @setEvalBranchQuota(100_000);
    const spectrum = [_]Stop{ .{ 30, parseHex("#ff3b3b") }, .{ 120, parseHex("#ff8a2a") }, .{ 400, parseHex("#ffd23a") }, .{ 1200, parseHex("#5fe06a") }, .{ 3500, parseHex("#3cc8ff") }, .{ 9000, parseHex("#8a7bff") }, .{ 16000, parseHex("#e07bff") } };
    const heat = [_]Stop{ .{ 30, parseHex("#c0281e") }, .{ 250, parseHex("#ee5a1f") }, .{ 1500, parseHex("#ffb02e") }, .{ 6000, parseHex("#fff2a8") }, .{ 16000, parseHex("#ffffff") } };
    const ice = [_]Stop{ .{ 30, parseHex("#3a6ae0") }, .{ 300, parseHex("#2f8fe8") }, .{ 2000, parseHex("#3cc8e6") }, .{ 8000, parseHex("#b8f2ff") }, .{ 16000, parseHex("#ffffff") } };
    return .{ buildRamp(&spectrum), buildRamp(&heat), buildRamp(&ice), buildRamp(&spectrum) };
}

pub fn defaults() Tokens {
    return .{};
}

const Stop = struct { f32, Rgba };

/// 256 entries on the 30 Hz–16 kHz log axis (io.summary.logPos).
fn buildRamp(stops: []const Stop) [256]Rgba {
    var out: [256]Rgba = undefined;
    const lo = @log(@as(f32, 30));
    const hi = @log(@as(f32, 16000));
    for (0..256) |i| {
        const f = @exp(lo + (hi - lo) * @as(f32, @floatFromInt(i)) / 255.0);
        if (stops.len == 0) {
            out[i] = rgba(255, 255, 255, 255);
        } else if (f <= stops[0][0]) {
            out[i] = stops[0][1];
        } else if (f >= stops[stops.len - 1][0]) {
            out[i] = stops[stops.len - 1][1];
        } else {
            var k: usize = 0;
            while (k + 1 < stops.len and stops[k + 1][0] < f) k += 1;
            const t = (@log(f) - @log(stops[k][0])) / (@log(stops[k + 1][0]) - @log(stops[k][0]));
            out[i] = mix(stops[k][1], stops[k + 1][1], t);
        }
    }
    return out;
}

/// Parses tokens.json; anything missing keeps its default.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, theme: []const u8) !Tokens {
    var t: Tokens = .{};
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const J = struct {
        fn obj(v: ?std.json.Value) ?std.json.ObjectMap {
            const x = v orelse return null;
            return if (x == .object) x.object else null;
        }
        fn num(v: ?std.json.Value) ?f32 {
            var x = v orelse return null;
            if (x == .object) x = x.object.get("value") orelse return null;
            return switch (x) {
                .integer => |i| @floatFromInt(i),
                .float => |f| @floatCast(f),
                else => null,
            };
        }
        fn color(m: std.json.ObjectMap, k: []const u8, dst: *Rgba) void {
            const v = m.get(k) orelse return;
            const s = if (v == .object) (v.object.get("value") orelse return) else v;
            if (s == .string) dst.* = parseHex(s.string);
        }
    };
    if (J.obj(root.get("themes"))) |themes| if (J.obj(themes.get(theme))) |th| if (J.obj(th.get("color"))) |c| applyColors(&t, c);
    if (root.get("clipColors")) |cc| if (cc == .array) for (cc.array.items, 0..) |v, i| {
        if (i < 16 and v == .string) t.clip_colors[i] = parseHex(v.string);
    };
    if (J.obj(root.get("size"))) |s| {
        if (J.num(s.get("track.height.default"))) |v| t.track_h = v;
        if (J.num(s.get("track.height.min"))) |v| t.track_h_min = v;
        if (J.num(s.get("header.height"))) |v| t.header_h = v;
        if (J.num(s.get("device.height"))) |v| t.device_h = v;
        if (J.num(s.get("hit.edge"))) |v| t.hit_edge = v;
        if (J.num(s.get("presence.outline"))) |v| t.presence_outline = v;
    }
    if (J.obj(root.get("type"))) |ty| if (J.obj(ty.get("size"))) |s| {
        if (J.num(s.get("sm"))) |v| t.font_sm = v;
        if (J.num(s.get("xs"))) |v| t.font_xs = v;
        if (J.num(s.get("micro"))) |v| t.font_micro = v;
        if (J.num(s.get("xl"))) |v| t.font_xl = v;
    };
    if (J.obj(root.get("overlay"))) |o| {
        if (J.num(o.get("radius"))) |v| t.overlay_radius = v;
        if (J.num(o.get("palette.width"))) |v| t.palette_w = v;
        if (J.num(o.get("palette.row"))) |v| t.palette_row = v;
    }
    if (J.obj(root.get("motion"))) |m| if (J.obj(m.get("duration"))) |d| {
        if (J.num(d.get("fast"))) |v| t.motion_fast_ms = @max(0, v);
    };
    if (J.obj(root.get("radius"))) |r| {
        if (J.num(r.get("sm"))) |v| t.radius_sm = v;
        if (J.num(r.get("md"))) |v| t.radius_md = v;
    }
    if (J.obj(root.get("meter"))) |m| if (m.get("stops")) |st| if (st == .array) for (st.array.items, 0..) |v, i| {
        if (i >= 4 or v != .object) continue;
        if (J.num(v.object.get("db"))) |db| t.meter_stops[i].db = db;
        J.color(v.object, "color", &t.meter_stops[i].color);
    };
    if (J.obj(root.get("waveform"))) |wf| {
        if (J.num(wf.get("alpha"))) |a| t.waveform_alpha = a;
        if (J.obj(wf.get("presets"))) |presets| {
            const names = [_][]const u8{ "spectrum", "heat", "ice", "spectrum" };
            for (names, 0..) |nm, row| {
                const p = J.obj(presets.get(nm)) orelse continue;
                const st = p.get("stops") orelse continue;
                if (st != .array) continue;
                var stops: [8]Stop = undefined;
                var n: usize = 0;
                for (st.array.items) |sv| {
                    if (n >= 8 or sv != .object) continue;
                    const cs = sv.object.get("color") orelse continue;
                    if (cs != .string or cs.string.len == 0 or cs.string[0] != '#') continue; // "clip"-relative stops: not in M1
                    stops[n] = .{ J.num(sv.object.get("hz")) orelse 1000, parseHex(cs.string) };
                    n += 1;
                }
                if (n > 0) t.ramps[row] = buildRamp(stops[0..n]);
            }
        }
    }
    return t;
}


/// Colour keys of `themes.<variant>.color` (and of a theme file's `color` map) onto `t`.
/// Values are "#rrggbb[aa]" strings or {"value": "..."}; unknown keys are ignored here.
pub fn applyColors(t: *Tokens, c: std.json.ObjectMap) void {
    const J = struct {
        fn color(m: std.json.ObjectMap, k: []const u8, dst: *Rgba) void {
            const v = m.get(k) orelse return;
            const s = if (v == .object) (v.object.get("value") orelse return) else v;
            if (s == .string) dst.* = parseHex(s.string);
        }
    };
        J.color(c, "bg.app", &t.bg_app);
        J.color(c, "surface.inset", &t.surface_inset);
        J.color(c, "surface.panel", &t.surface_panel);
        J.color(c, "surface.raised", &t.surface_raised);
        J.color(c, "surface.hover", &t.surface_hover);
        J.color(c, "line.divider", &t.line_divider);
        J.color(c, "line.grid", &t.line_grid);
        J.color(c, "line.grid.bar", &t.line_grid_bar);
        J.color(c, "area.header", &t.area_header);
        J.color(c, "waveform.body", &t.waveform_body);
        J.color(c, "text.primary", &t.text_primary);
        J.color(c, "text.secondary", &t.text_secondary);
        J.color(c, "text.dim", &t.text_dim);
        J.color(c, "accent", &t.accent);
        J.color(c, "accent.soft", &t.accent_soft);
        J.color(c, "selection.inactive", &t.selection_inactive);
        J.color(c, "focus.ring", &t.focus_ring);
        J.color(c, "state.hover", &t.state_hover);
        J.color(c, "state.pressed", &t.state_pressed);
        J.color(c, "automation", &t.automation);
        J.color(c, "modulation", &t.modulation);
        inline for (.{ "volume", "pan", "filter_cutoff", "time", "width", "drive", "crush", "liquid", "pitch", "noise" }, 0..) |kn, i| J.color(c, "shaper." ++ kn, &t.shaper_module[i]);
        J.color(c, "state.play", &t.state_play);
        J.color(c, "state.record", &t.state_record);
        J.color(c, "state.warn", &t.state_warn);
        J.color(c, "overlay.glass", &t.overlay_glass);
        J.color(c, "overlay.border", &t.overlay_border);
        J.color(c, "overlay.shadow", &t.overlay_shadow);
        J.color(c, "control.fill", &t.control_fill);
        J.color(c, "control.well", &t.control_well);
        J.color(c, "arrangement.lane", &t.arrangement_lane);
        J.color(c, "text.on.accent", &t.text_on_accent);
        J.color(c, "ink.dark", &t.ink_dark);
        J.color(c, "control.text", &t.control_text);
        J.color(c, "loop.bar", &t.loop_bar);
        for (0..8) |i| {
            var kb: [16]u8 = undefined;
            J.color(c, std.fmt.bufPrint(&kb, "presence.{d}", .{i + 1}) catch continue, &t.presence[i]);
        }
    }

test "parse overrides defaults, keeps the rest" {
    const js =
        \\{"themes":{"dark":{"color":{"accent":{"value":"#112233"},"overlay.glass":{"value":"#26272ab8"}}}},
        \\ "size":{"track.height.default":{"value":56}},"waveform":{"alpha":0.5,"presets":{"heat":{"stops":[{"hz":30,"color":"#000000"},{"hz":16000,"color":"#ffffff"}]}}}}
    ;
    const t = try parse(std.testing.allocator, js, "dark");
    try std.testing.expectEqual(rgba(0x11, 0x22, 0x33, 255), t.accent);
    try std.testing.expectEqual(defaults().bg_app, t.bg_app);
    try std.testing.expectEqual(@as(f32, 56), t.track_h);
    try std.testing.expectEqual(@as(f32, 0.5), t.waveform_alpha);
    try std.testing.expectEqual(rgba(0, 0, 0, 255), t.ramps[1][0]);
    try std.testing.expectEqual(rgba(255, 255, 255, 255), t.ramps[1][255]);
}
