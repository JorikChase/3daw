//! Token-styled building blocks on the D55 layout kit: buttons, chips, sliders, knobs, handles.
//! Generic over the kit type (`anytype` = *Kit(Tag)), so headless tests can use any tag.
const std = @import("std");
const draw = @import("../draw.zig");
const tk = @import("../tokens.zig");
const skin = @import("../skin.zig");
const gsl = @import("../glass_slider.zig");

const Rect = draw.Rect;

// ------------------------------------------------------------------ D167 collapsed value controls

/// D167: a number field or slider narrower than this cannot show its value readably; it collapses
/// to one glyph (a letter over a value fill). The drag then maps horizontal = fine, vertical =
/// coarse (`View.valueDelta`); click-to-type and Delete-to-reset work as before.
pub const collapse_w: f32 = 30;
/// Gains of a collapsed control's drag (value units per point, before the control's own scale).
pub const glyph_fine: f32 = 0.2;
pub const glyph_coarse: f32 = 1.0;
/// What the hint line says about a collapsed control.
pub const glyph_hint = "Collapsed: drag ↔ fine, ↕ coarse (⇧ finer) · click to type · Delete resets";

pub fn collapsed(r: Rect) bool {
    return r.w < collapse_w;
}

/// The glyph of a collapsed control: a rounded square (at most its rect), filled from below to
/// the value `u` (0..1), with `glyph` (one letter or symbol) centred on it.
pub fn drawGlyph(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, u: f32, glyph: []const u8, fill: tk.Rgba, clip: Rect) void {
    const d = @min(r.w, r.h + 4);
    const g = Rect{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - @min(d, r.h)) / 2, .w = d, .h = @min(d, r.h) };
    e.rect(g, if (t.control_well != 0) t.control_well else t.surface_inset, t.radius_sm, clip);
    const fh = g.h * std.math.clamp(u, 0, 1);
    e.rect(.{ .x = g.x, .y = g.y + g.h - fh, .w = g.w, .h = fh }, fill, t.radius_sm, clip);
    const one = glyphOf(glyph);
    const gw = e.measure(.micro, one);
    e.text(.micro, one, g.x + (g.w - gw) / 2, g.y + g.h / 2 + 3.5, t.text_primary, g.intersect(clip));
}

/// The first letter (UTF-8 aware) of `s`, or a dot.
pub fn glyphOf(s: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, s, " +-");
    if (trimmed.len == 0) return "\u{2022}";
    const n = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch 1;
    return trimmed[0..@min(n, trimmed.len)];
}

/// D204: shared button chrome respecting `t.look.control.button` (flat, tinted, outline, 3D bevel,
/// pill, chamfered, gel). Never alters rect or hit target size.
pub fn drawButtonChrome(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, on: bool, on_color: tk.Rgba, clip: Rect) void {
    const prim = @import("../prim.zig");
    const st = t.look.control.button;
    const rad = t.radius_sm;
    switch (st) {
        .flat => e.rect(r, if (on) on_color else t.surface_hover, rad, clip),
        .tinted => {
            const bg = if (on) on_color else tk.mix(t.surface_hover, t.accent, 0.14);
            e.rect(r, bg, rad, clip);
            const b = if (on) tk.mix(on_color, 0xffffffff, 0.25) else tk.withAlpha(t.accent, 70);
            drawBorder(e, r, b, clip);
        },
        .outline => {
            const bg = if (on) tk.withAlpha(on_color, 52) else t.surface_panel;
            e.rect(r, bg, rad, clip);
            const b = if (on) on_color else t.line_grid_bar;
            drawBorder(e, r, b, clip);
        },
        .bevel => {
            // Classic Win 3.11 / Win XP / Mac OS 9 / NeXTSTEP tactile 3D bevel
            const base = if (on) on_color else t.surface_raised;
            const hi = if (t.look.light) tk.rgba(255, 255, 255, 235) else tk.mix(base, tk.rgba(255, 255, 255, 255), 0.34);
            const lo = if (t.look.light) tk.rgba(64, 64, 64, 220) else tk.mix(base, tk.rgba(0, 0, 0, 255), 0.55);
            const top_c = if (on) lo else hi;
            const bot_c = if (on) hi else lo;
            e.rect(r, base, @min(rad, 2), clip);
            if (r.w >= 4 and r.h >= 4) {
                e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, top_c, 0, clip);
                e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, top_c, 0, clip);
                e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, bot_c, 0, clip);
                e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, bot_c, 0, clip);
            }
        },
        .pill => {
            const bg = if (on) on_color else t.surface_hover;
            e.rect(r, bg, @min(r.w, r.h) / 2, clip);
        },
        .chamfer => {
            const bg = if (on) on_color else t.surface_raised;
            const cs = @min(5.0, @min(r.w, r.h) * 0.28);
            prim.shape(e, r, bg, .{ .corner = @splat(.chamfer), .size = @splat(cs) }, clip);
            prim.shape(e, r, if (on) tk.mix(on_color, 0xffffffff, 0.25) else t.line_grid_bar, .{ .corner = @splat(.chamfer), .size = @splat(cs), .stroke = 1 }, clip);
        },
        .gel => {
            const bg = if (on) on_color else t.surface_raised;
            const cr = @max(rad, 4);
            e.rect(r, bg, cr, clip);
            if (r.h >= 8) {
                e.rect(.{ .x = r.x + 1, .y = r.y + 1, .w = @max(0, r.w - 2), .h = r.h * 0.44 }, tk.rgba(255, 255, 255, if (t.look.light) 95 else 34), cr, clip);
            }
            drawBorder(e, r, if (on) tk.mix(on_color, 0xff000000, 0.25) else t.line_grid_bar, clip);
        },
    }
}

fn drawBorder(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    if (r.w < 2 or r.h < 2) return;
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, col, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, col, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, col, 0, clip);
    e.rect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, col, 0, clip);
}

pub fn buttonTextColor(t: *const tk.Tokens, on: bool, on_color: tk.Rgba) tk.Rgba {
    const off_c = if (t.control_text != 0) t.control_text else t.text_secondary;
    if (!on) return off_c;
    if (t.look.control.button == .outline) return t.text_primary;
    return @import("../theme.zig").inkOn(t, on_color);
}

pub const BtnChromeCtx = struct { t: *const tk.Tokens, on: bool, color: tk.Rgba };

fn drawBtnChromeKit(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const BtnChromeCtx = @ptrCast(@alignCast(ctx));
    drawButtonChrome(e, c.t, r, c.on, c.color, clip);
}

/// Button / toggle chip: filled when `on`, a micro label centred. Same look as the hand UI.
pub fn button(k: anytype, t: *const tk.Tokens, o: anytype, label: []const u8, on: bool, on_color: tk.Rgba) void {
    if (skin.framed(t)) { // D59: the theme's key behind the same box, label and hit rect
        var opts = o;
        opts.custom = drawKey;
        opts.custom_ctx = k.keep(KeyCtx, .{ .t = t, .label = "", .on = on, .color = on_color });
        opts.main = .center;
        opts.cross = .center;
        k.box(opts);
        defer k.end();
        k.text(label, .{ .face = .micro, .color = if (on) skin.onColor(on_color) else t.text_secondary });
        return;
    }
    var opts = o;
    if (t.look.control.button == .flat) {
        opts.bg = if (on) on_color else t.surface_hover;
        opts.radius = t.radius_sm;
    } else {
        opts.custom = drawBtnChromeKit;
        opts.custom_ctx = k.keep(BtnChromeCtx, .{ .t = t, .on = on, .color = on_color });
    }
    opts.main = .center;
    opts.cross = .center;
    k.box(opts);
    defer k.end();
    k.text(label, .{ .face = .micro, .color = buttonTextColor(t, on, on_color) });
}

pub const KeyCtx = struct { t: *const tk.Tokens, label: []const u8, on: bool, color: tk.Rgba };

pub fn drawKey(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const KeyCtx = @ptrCast(@alignCast(ctx));
    skin.key(e, c.t, r, c.label, c.on, c.color, clip);
}

pub const SliderCtx = struct { t: *const tk.Tokens, u: f32, label: []const u8, fill: tk.Rgba, glyph: []const u8 = "" };

/// Horizontal value bar with a label inside (shaper depth/phase).
pub fn drawSlider(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const SliderCtx = @ptrCast(@alignCast(ctx));
    if (collapsed(r)) return drawGlyph(e, c.t, r, c.u, if (c.glyph.len > 0) c.glyph else c.label, c.fill, clip); // D167
    if (gsl.enabled(c.t)) return gsl.slider(e, c.t, r, c.u, .{ .label = c.label }, clip); // D123
    if (skin.framed(c.t)) {
        skin.bar(e, c.t, r, c.u, c.fill | 0xff000000, clip);
        if (c.label.len > 0) e.text(.micro, c.label, r.x + 5, r.y + r.h / 2 + 3.5, c.t.text_primary, r.intersect(clip));
        return;
    }
    e.rect(r, c.t.surface_inset, c.t.radius_sm, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w * std.math.clamp(c.u, 0, 1), .h = r.h }, c.fill, c.t.radius_sm, clip);
    if (c.label.len > 0) e.text(.micro, c.label, r.x + 5, r.y + r.h / 2 + 3.5, c.t.text_primary, r.intersect(clip));
}

/// A horizontal value bar as a kit leaf (`o` carries id / tag / size): `drawSlider` with a label.
pub fn sliderLeaf(k: anytype, o: anytype, t: *const tk.Tokens, u: f32, label: []const u8, fill: tk.Rgba) void {
    var opts = o;
    opts.custom = drawSlider;
    opts.custom_ctx = k.keep(SliderCtx, .{ .t = t, .u = u, .label = label, .fill = fill });
    k.leaf(opts);
}

pub const BarCtx = struct { t: *const tk.Tokens, u: f32, color: ?tk.Rgba = null, glyph: []const u8 = "" };

/// Parameter bar (generic plugin grid, panel sliders).
pub fn drawBar(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const BarCtx = @ptrCast(@alignCast(ctx));
    if (collapsed(r)) return drawGlyph(e, c.t, r, c.u, c.glyph, c.color orelse c.t.accent, clip); // D167
    if (gsl.enabled(c.t)) return gsl.slider(e, c.t, r, c.u, .{ .disabled = c.color != null and c.color.? == c.t.text_dim }, clip); // D123
    if (skin.framed(c.t)) return skin.bar(e, c.t, r, c.u, c.color orelse c.t.accent, clip);
    e.rect(r, if (c.t.control_well != 0) c.t.control_well else c.t.surface_inset, c.t.radius_sm, clip);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w * std.math.clamp(c.u, 0, 1), .h = r.h }, if (c.t.control_fill != 0) c.t.control_fill else tk.withAlpha(c.t.accent, 170), c.t.radius_sm, clip);
}

pub const KnobCtx = struct { t: *const tk.Tokens, u: f32, color: ?tk.Rgba = null };

/// Rotary: face, a value bar under it and a pointer dot (box renderer, R4).
pub fn drawKnob(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const KnobCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    if (skin.framed(t) or t.look.control.knob == .dial) return skin.dial(e, t, r, c.u, c.color orelse t.accent, .{}, clip);
    const d = @min(r.w, r.h);
    const kr = Rect{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
    e.rect(kr, t.surface_inset, d / 2, clip);
    e.rect(kr.inset(3), t.surface_raised, d / 2, clip);
    e.rect(.{ .x = kr.x + 4, .y = kr.y + kr.h - 5, .w = (kr.w - 8) * std.math.clamp(c.u, 0, 1), .h = 3 }, t.accent, 1, clip);
    const a = (-0.75 + 1.5 * c.u) * std.math.pi;
    const cx = kr.x + d / 2 + @sin(a) * d * 0.3;
    const cy = kr.y + d / 2 - @cos(a) * d * 0.3;
    e.rect(.{ .x = cx - 2, .y = cy - 2, .w = 4, .h = 4 }, t.text_primary, 2, clip);
}

pub const HandleCtx = struct { t: *const tk.Tokens, color: tk.Rgba, size: f32, label: []const u8 = "", selected: bool = false };

/// Round handle centred in its (larger) hit rect: EQ bands, shape points.
pub fn drawHandle(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const HandleCtx = @ptrCast(@alignCast(ctx));
    if (skin.framed(c.t)) return skin.handle(e, c.t, r.x + r.w / 2, r.y + r.h / 2, c.size, c.color, c.selected, false, clip);
    const hr = Rect{ .x = r.x + (r.w - c.size) / 2, .y = r.y + (r.h - c.size) / 2, .w = c.size, .h = c.size };
    if (c.selected) e.rect(hr.inset(-2), c.t.focus_ring, c.size / 2 + 2, clip);
    e.rect(hr, c.color, c.size / 2, clip);
    if (c.label.len > 0) {
        const lw = e.measure(.micro, c.label);
        e.text(.micro, c.label, hr.x + (hr.w - lw) / 2, hr.y + hr.h / 2 + 3.5, tk.rgba(0, 0, 0, 255), clip);
    }
}

pub const DotCtx = struct { color: tk.Rgba, size: f32 };

pub fn drawDot(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const DotCtx = @ptrCast(@alignCast(ctx));
    e.rect(.{ .x = r.x + (r.w - c.size) / 2, .y = r.y + (r.h - c.size) / 2, .w = c.size, .h = c.size }, c.color, c.size / 2, clip);
}
