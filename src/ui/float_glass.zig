//! D187 floating glass (R28b, docs/research/R28b-liquid-aero.md). Floating surfaces — menus, the
//! command palette, dialogs, floating areas, tooltips — are Clear glass with edge dispersion
//! (aero_pane.wgsl variant 1) over whatever lies under them, and text inside them gets a soft
//! backing that holds 4.5:1 contrast (draw.zig `textBacking`). The look decides the edge: the
//! default and other looks use Brutal glass (hard 1 pt border, hard offset shadow, small radius),
//! Aero looks (Alien Studio; Greenhouse via `Edge.sky`) use Aero sky (sky tint, lit rim, gloss,
//! soft shadow). Docked areas stay solid. With glass off (Settings ▸ Glass) or macOS Reduce
//! Transparency, `panel` returns false and the caller draws its solid background as before: no
//! glass instance, so no backdrop passes either.
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const Rect = draw.Rect;

pub const Variant = enum(u4) { frost = 0, clear = 1, sky = 2, brutal = 3, opaque_rt = 4 };
pub const Edge = enum(u2) { own = 0, brutal = 1, sky = 2 };

/// Glass is drawn: the setting is on and the OS doesn't ask for reduced transparency.
pub fn on(v: anytype) bool {
    return !v.glass_off and !v.os_reduce_transparency;
}

/// The look's edge treatment: Aero looks get Aero sky, every other look Brutal glass.
pub fn edgeOf(v: anytype) Edge {
    return if (v.tok.look.aeroOn()) .sky else .brutal;
}

/// One pane instance; `r` is the shape in points (the quad is padded for its shadow).
pub fn paneInstance(variant: Variant, edge: Edge, r: Rect, radius: f32, tint: tk.Rgba, s: f32) draw.Instance {
    const pad: f32 = if (edge == .brutal) 8 else 28;
    return .{
        .rect = .{ (r.x - pad) * s, (r.y - pad) * s, (r.w + 2 * pad) * s, (r.h + 2 * pad) * s },
        .uv = .{ r.w / 2 * s, r.h / 2 * s, s, 1 },
        .clip = .{ 0, 0, 1e9, 1e9 },
        .color = tint,
        .kind = @intFromEnum(draw.Kind.glass) | draw.pane_flag,
        .radius = @min(radius, @min(r.w, r.h) / 2) * s,
        .extra = @floatFromInt(@as(u32, @intFromEnum(variant)) | (@as(u32, @intFromEnum(edge)) << 4)),
    };
}

/// The corner radius the edge style allows (Brutal is nearly square).
pub fn radiusFor(edge: Edge, radius: f32) f32 {
    return if (edge == .brutal) @min(radius, 3) else @max(radius, 10);
}

/// Draws the floating surface `r` as Clear glass in `edge`'s style and arms text backings for
/// what is drawn inside it. False when glass is off: draw the solid background instead.
pub fn panelStyled(v: anytype, e: *draw.Emitter, r: Rect, radius: f32, edge: Edge) bool {
    if (!on(v)) return false;
    return panelRaw(e, r, radius, edge);
}

fn panelRaw(e: *draw.Emitter, r: Rect, radius: f32, edge: Edge) bool {
    if (r.w < 8 or r.h < 8) return false;
    const tint: tk.Rgba = if (edge == .sky) tk.rgba(70, 170, 235, 36) else 0;
    const at = e.n;
    e.push(paneInstance(.clear, edge, r, radiusFor(edge, radius), tint, e.s));
    if (e.n == at) return false; // list full
    e.glass_pane = .{ .idx = at, .rect = .{ r.x * e.s, r.y * e.s, (r.x + r.w) * e.s, (r.y + r.h) * e.s } };
    return true;
}

/// A glass panel full of text (menus, the palette, the shortcut list): the glass shows at the rim
/// and as a hint of what is behind; `fill` over it keeps the lines behind from mixing with the
/// panel's own (the soft backings alone leave them readable between the words).
pub const veil_alpha = 218;
pub fn list(v: anytype, e: *draw.Emitter, r: Rect, radius: f32, fill: tk.Rgba) bool {
    if (!panel(v, e, r, radius)) return false;
    e.rect(r.inset(1.5), tk.withAlpha(fill, veil_alpha), @max(0, radiusFor(edgeOf(v), radius) - 1.5), r);
    end(e); // the fill holds the contrast alone; backings would show as patches through it
    return true;
}

pub fn panel(v: anytype, e: *draw.Emitter, r: Rect, radius: f32) bool {
    return panelStyled(v, e, r, radius, edgeOf(v));
}

/// D191: a floating area with its own glass setting. `.auto` = `panel`; `.solid` never draws
/// glass; `.clear` draws it even with the app setting on Solid (Reduce Transparency still wins).
pub fn panelFor(v: anytype, e: *draw.Emitter, r: Rect, radius: f32, g: @import("area_tree.zig").Glass) bool {
    return switch (g) {
        .auto => panel(v, e, r, radius),
        .solid => false,
        .clear => !v.os_reduce_transparency and panelRaw(e, r, radius, edgeOf(v)),
    };
}

/// A layout-kit painter (`.custom = float_glass.drawKit`, `.custom_ctx = k.keep(Kit, float_glass.kit(v, solid, radius))`)
/// for dialogs: Clear glass when glass is on, else the solid fill it replaced.
pub const Kit = struct { glass: bool, edge: Edge, solid: tk.Rgba, radius: f32 };

pub fn kit(v: anytype, solid: tk.Rgba, radius: f32) Kit {
    return .{ .glass = on(v), .edge = edgeOf(v), .solid = solid, .radius = radius };
}

pub fn drawKit(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Kit = @ptrCast(@alignCast(ctx));
    if (c.glass and panelRaw(e, r, c.radius, c.edge)) {
        // dialogs are all labels and values: filled like `list`
        e.rect(r.inset(1.5), tk.withAlpha(c.solid, veil_alpha), @max(0, radiusFor(c.edge, c.radius) - 1.5), clip);
        return end(e);
    }
    e.rect(r, c.solid, c.radius, clip);
}

/// Stops text backings (after the pane's content, when other text may follow inside its rect).
pub fn end(e: *draw.Emitter) void {
    e.glass_pane = null;
}

test "pane instance packs variant, edge and the pane flag" {
    const i = paneInstance(.clear, .sky, .{ .x = 10, .y = 20, .w = 100, .h = 50 }, 80, 0, 2);
    try std.testing.expectEqual(draw.Kind.glass, draw.kindOf(i.kind));
    try std.testing.expect(i.kind & draw.pane_flag != 0);
    try std.testing.expectEqual(@as(f32, 1 | 2 << 4), i.extra);
    try std.testing.expectEqual(@as(f32, 50), i.radius); // clamped to half the short side, px
    try std.testing.expectEqual(@as(f32, 100), i.uv[0]);
}

test "text inside a pane gets one merged backing right after the pane" {
    var buf: [32]draw.Instance = undefined;
    var e: draw.Emitter = .{ .out = &buf, .s = 1 };
    const V = struct { glass_off: bool = false, os_reduce_transparency: bool = false };
    // no glyph source: drive textBacking through a fake text run by hand
    try std.testing.expect(panelStyled(V{}, &e, .{ .x = 0, .y = 0, .w = 200, .h = 100 }, 6, .brutal));
    e.rect(.{ .x = 4, .y = 4, .w = 10, .h = 10 }, 0xffffffff, 0, .{ .w = 300, .h = 300 });
    try std.testing.expectEqual(@as(usize, 2), e.n);
    e.textBacking(.sm, 20, 60, 30, 0xffffffff); // white text: dark backing
    e.textBacking(.sm, 64, 90, 30, 0xffffffff); // same row, 4 px on: merges
    e.textBacking(.sm, 20, 60, 60, 0xff202020); // dark text on the next row: light backing
    e.textBacking(.sm, 20, 60, 300, 0xffffffff); // outside the pane: nothing
    try std.testing.expectEqual(@as(usize, 4), e.n);
    try std.testing.expectEqual(@as(f32, draw.backing_dark), buf[1].extra); // right after the pane
    try std.testing.expectEqual(@as(f32, draw.backing_light), buf[2].extra);
    try std.testing.expectEqual(draw.Kind.rect, draw.kindOf(buf[3].kind)); // content follows
    try std.testing.expect(buf[1].rect[0] + buf[1].rect[2] > 90); // merged run reaches x 90
    try std.testing.expect(!panelStyled(V{ .glass_off = true }, &e, .{ .x = 0, .y = 0, .w = 200, .h = 100 }, 6, .brutal));
    try std.testing.expect(!panelStyled(V{ .os_reduce_transparency = true }, &e, .{ .x = 0, .y = 0, .w = 200, .h = 100 }, 6, .brutal));
}
