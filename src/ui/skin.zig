//! Theme-driven drawing of the shared pieces (D59, R14 §5): module frames, header tabs, keys,
//! dials, LED bars and meters, 7-segment readouts, diamond handles, cell / dotted data.
//! Every function draws inside the rect it is given: a theme changes how things look, never
//! where they are or what they hit. Panels call these when `t.look` asks for it (Console);
//! with the Studio look the callers keep their original drawing.
const std = @import("std");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const die = @import("die.zig");
const lk = @import("look.zig");

const Rect = draw.Rect;
const Emitter = draw.Emitter;
const Tokens = tk.Tokens;
const Rgba = tk.Rgba;

/// An R14 instrument skin (Console, Terminal, Field, Minimal) is in effect.
pub fn framed(t: *const Tokens) bool {
    return t.look.skinned();
}

/// The tool a device kind maps to (A44 neon per tool). Takes the tag name so this file does
/// not depend on core.
pub fn toolNamed(kind: []const u8) lk.Tool {
    if (std.meta.stringToEnum(lk.Tool, kind)) |t| return t;
    // D79 analysis devices share one neon
    for ([_][]const u8{ "scope", "correlation", "spectrum", "loudness", "width" }) |a| if (std.mem.eql(u8, a, kind)) return .analyzer;
    return .plugin;
}

pub fn neon(t: *const Tokens, tool: lk.Tool) Rgba {
    return t.look.neon(tool);
}

/// `s` in the theme's label case (into `buf`).
pub fn caps(t: *const Tokens, buf: []u8, s: []const u8) []const u8 {
    if (t.look.type.label_case != .upper) return s;
    const n = @min(s.len, buf.len);
    for (s[0..n], 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    return buf[0..n];
}

fn glow(t: *const Tokens, r: f32) f32 {
    return t.look.glowOf(r);
}

// ------------------------------------------------------------------ frames

pub const FrameOpts = struct {
    /// Outer rim colour (tool neon); null = the theme's neutral rim.
    color: ?Rgba = null,
    /// Fill the body (false: frame only, drawn over content).
    fill: bool = true,
    /// Override the class shape (e.g. `device[limiter]`).
    shape: ?lk.Shape = null,
};

/// A shaped, framed box of an element class: body (material), outer rim (neon, glowing),
/// inner rim, corner brackets and screws, as the theme's shape for `class` says.
pub fn frame(e: *Emitter, t: *const Tokens, r: Rect, class: lk.Class, o: FrameOpts, clip: Rect) void {
    const l = &t.look;
    const s = o.shape orelse l.shapeOf(class);
    const rim = o.color orelse l.device_rim;
    if (o.fill) {
        const body = switch (class) {
            .display => l.display_well,
            .track_header => l.track_plate,
            .transport, .device, .overlay => l.device_body,
            else => t.surface_panel,
        };
        var st = s.style();
        st.material = s.material;
        st.mat = s.mat;
        prim.shape(e, r, body, st, clip);
    }
    switch (s.frame) {
        .none => {},
        .line => {
            var st = s.style();
            st.material = .flat;
            st.stroke = s.stroke;
            st.glow = glow(t, s.glow);
            prim.shape(e, r, rim, st, clip);
        },
        .rim => {
            var st = s.style();
            st.material = .flat;
            st.stroke = s.stroke;
            st.glow = glow(t, s.glow);
            prim.shape(e, r, tk.withAlpha(rim, 150), st, clip);
            if (s.inner > 0 and r.w > 2 * s.inset + 4 and r.h > 2 * s.inset + 4) {
                var si = s.insetStyle(s.inset);
                si.stroke = s.inner;
                prim.shape(e, r.inset(s.inset), l.device_line, si, clip);
            }
        },
    }
    if (s.brackets > 0) prim.brackets(e, r.inset(-1), s.brackets, 2, rim, clip);
    if (s.screws and r.w > 60 and r.h > 40) {
        const d: f32 = 4;
        const k = s.inset + 4;
        prim.screw(e, r.x + r.w - k, r.y + r.h - k, d, l.screw, l.device_body, clip);
        prim.screw(e, r.x + k, r.y + r.h - k, d, l.screw, l.device_body, clip);
    }
}

/// A module / header title in the theme's tab style (Console notch plate, Terminal inset title,
/// Field pill, Minimal plain text) and an optional neon code after it ("01 EQ"). Returns the
/// right edge of the code text.
pub fn tab(e: *Emitter, t: *const Tokens, x: f32, y: f32, h: f32, title: []const u8, code: []const u8, color: Rgba, clip: Rect) f32 {
    var b: [64]u8 = undefined;
    const ttl = caps(t, &b, title);
    const tw = e.measure(.micro, ttl);
    const style = t.look.control.tab;
    const w = switch (style) {
        .notch => tw + 10 + h * 0.8,
        .pill => tw + 4 + h,
        .inset => tw + 8,
        .text => tw + 2,
        .tag => tw + 20,
    };
    const ty = y + h / 2 + 3.2;
    switch (style) {
        .notch => {
            prim.tab(e, .{ .x = x, .y = y, .w = w, .h = h }, color, clip);
            e.text(.micro, ttl, x + 5, ty, onColor(color), clip);
        },
        .pill => {
            e.rect(.{ .x = x, .y = y, .w = w, .h = h }, color, h / 2, clip);
            e.text(.micro, ttl, x + 2 + h / 2, ty, onColor(color), clip);
        },
        .inset => {
            // break the frame's top hairline behind the title
            e.rect(.{ .x = x, .y = y, .w = w, .h = h }, t.look.device_body, 0, clip);
            e.text(.micro, ttl, x + 4, ty, color, clip);
        },
        .text => e.text(.micro, ttl, x + 1, ty, color, clip),
        .tag => _ = @import("die.zig").tag(e, t, x, y, h, title, 0, color, false, clip),
    }
    var right = x + w;
    if (code.len > 0) {
        var b2: [64]u8 = undefined;
        const c = caps(t, &b2, code);
        e.text(.micro, c, x + w + 5, ty, tk.withAlpha(color, 220), clip);
        right += 5 + e.measure(.micro, c);
    }
    return right;
}

/// A track / clip colour as the theme draws it (grey of the same lightness when monochrome).
pub fn trackColor(t: *const Tokens, rgb24: u32) Rgba {
    const c = tk.fromRgb24(rgb24);
    if (!t.look.viz.monochrome) return c;
    const r: f32 = @floatFromInt(c & 0xff);
    const g: f32 = @floatFromInt((c >> 8) & 0xff);
    const b: f32 = @floatFromInt((c >> 16) & 0xff);
    const y: u8 = @intFromFloat(std.math.clamp(0.299 * r + 0.587 * g + 0.114 * b, 0, 255));
    return tk.rgba(y, y, y, 255);
}

/// `fg` as text on `bg`: mixed toward the theme's text colour until it reaches 3:1 (light themes
/// such as 3die Paper Data use pale clip colours that vanish on paper).
pub fn legible(t: *const Tokens, fg: Rgba, bg: Rgba) Rgba {
    return legibleAt(t, fg, bg, 3);
}

/// `fg` moved toward text.primary until it reaches `min`:1 on `bg` (4.5 for small text).
pub fn legibleAt(t: *const Tokens, fg: Rgba, bg: Rgba, min: f32) Rgba {
    const th = @import("theme.zig");
    var c = fg;
    var k: f32 = 0.125;
    while (th.contrast(c, bg) < min and k <= 1) : (k += 0.125) c = tk.mix(fg, t.text_primary, k);
    return c;
}

/// Black or white ink for text on `c` (R14 `tool.*.on`).
pub fn onColor(c: Rgba) Rgba {
    return @import("theme.zig").bw(c | 0xff000000);
}

// ------------------------------------------------------------------ keys, chips, bars

/// A chamfered key / chip: outline at rest, neon fill + glow when on.
pub fn key(e: *Emitter, t: *const Tokens, r: Rect, label: []const u8, on: bool, color: Rgba, clip: Rect) void {
    keyAs(e, t, r, label, on, color, false, clip);
}

/// `key` with the label as written (`plain`): for the narrow parts of one switch, where capitals
/// do not fit and must not mix with small letters.
pub fn keyAs(e: *Emitter, t: *const Tokens, r: Rect, label: []const u8, on: bool, color: Rgba, plain: bool, clip: Rect) void {
    const l = &t.look;
    const s = l.shapeOf(.button);
    var st = s.style();
    if (on) {
        st.glow = glow(t, 3);
        prim.shape(e, r, tk.withAlpha(color, 230), st, clip);
    } else if (s.frame == .none) {
        // borderless looks (Field): a quiet filled key
        prim.shape(e, r, t.surface_raised, st, clip);
    } else {
        prim.shape(e, r, l.device_body, st, clip);
        st.stroke = @max(1, s.stroke * 0.75);
        prim.shape(e, r, l.device_line, st, clip);
    }
    if (label.len > 0) {
        var b: [48]u8 = undefined;
        var lb = caps(t, &b, label);
        if (plain or e.measure(.micro, lb) > r.w - 4) lb = label; // capitals would touch the edges
        const lw = e.measure(.micro, lb);
        e.text(.micro, lb, r.x + (r.w - lw) / 2, r.y + r.h / 2 + 3.5, if (on) onColor(color) else t.text_secondary, clip);
    }
}

/// Parameter bar in the theme's bar style: LED cells over ghost cells (`outline`, Console), a
/// hairline box with a 1 px value rule (`rule`, Terminal) or a solid fill (`fill`; rounded when
/// the control shape is round: Field's fat slider track).
pub fn bar(e: *Emitter, t: *const Tokens, r: Rect, u_in: f32, color: Rgba, clip: Rect) void {
    const l = &t.look;
    const u = std.math.clamp(u_in, 0, 1);
    const vert = r.h > r.w;
    switch (l.control.bar) {
        .outline => {
            prim.shape(e, r, l.display_well, .{}, clip);
            const inner = r.inset(1);
            if (inner.w <= 2) return;
            const seg = @max(1.5, l.control.segment);
            prim.ledBar(e, inner, u, color, .{ .cell = seg, .gap = l.control.gap, .off = tk.withAlpha(color, 26), .vertical = vert }, clip, null);
        },
        .rule => {
            prim.shape(e, r, l.device_line, .{ .stroke = 1 }, clip);
            if (vert) {
                const hh = (r.h - 2) * u;
                e.rect(.{ .x = r.x + 1, .y = r.y + r.h - 1 - hh, .w = r.w - 2, .h = hh }, tk.withAlpha(color, 40), 0, clip);
                e.rect(.{ .x = r.x + 1, .y = r.y + r.h - 1 - hh, .w = r.w - 2, .h = 1 }, color, 0, clip);
            } else {
                const ww = (r.w - 2) * u;
                e.rect(.{ .x = r.x + 1, .y = r.y + 1, .w = ww, .h = r.h - 2 }, tk.withAlpha(color, 40), 0, clip);
                e.rect(.{ .x = r.x + 1, .y = r.y + r.h - 2, .w = ww, .h = 1 }, color, 0, clip);
            }
        },
        .fill => {
            const round = l.shapeOf(.control).corner[0] == .round;
            const rad: f32 = if (round) @min(r.w, r.h) / 2 else 0;
            e.rect(r, l.display_well, rad, clip);
            if (vert) {
                const hh = r.h * u;
                if (hh > 0.5) e.rect(.{ .x = r.x, .y = r.y + r.h - hh, .w = r.w, .h = hh }, color, @min(rad, hh / 2), clip);
            } else {
                const ww = r.w * u;
                if (ww > 0.5) e.rect(.{ .x = r.x, .y = r.y, .w = ww, .h = r.h }, color, @min(rad, ww / 2), clip);
            }
        },
    }
}

// ------------------------------------------------------------------ dials

pub const DialOpts = struct {
    bipolar: bool = false,
    hot: bool = false,
    pressed: bool = false,
    focused: bool = false,
    disabled: bool = false,
};

/// Console dial: a lit tick ring (ticks up to the value in the neon, the rest ghost), a dark
/// face, a glowing value arc inside the ticks and a pointer line. `r` is the hit rect; the dial
/// is the largest circle inside it.
pub fn dial(e: *Emitter, t: *const Tokens, r: Rect, u_in: f32, color: Rgba, o: DialOpts, clip: Rect) void {
    const l = &t.look;
    const u = std.math.clamp(u_in, 0, 1);
    switch (l.control.knob) {
        .dial => {},
        .field => return fieldKnob(e, t, r, u, color, o, clip),
        .slider => return sliderKnob(e, t, r, u, color, o, clip),
        .ring, .wedge, .disc => return arcKnob(e, t, r, u, color, o, clip),
    }
    const d = @min(r.w, r.h);
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const ro = d / 2;
    const a0 = prim.dial_a0;
    const a1 = prim.dial_a1;
    const n: f32 = @floatFromInt(@max(4, l.control.ticks));
    const step = (a1 - a0) / n;
    const tick_len = @max(2, d * 0.1);
    const col = if (o.disabled) tk.withAlpha(color, 90) else color;
    // ghost ticks, then the lit range (snapped to ticks)
    prim.arc(e, cx, cy, ro, a0, a1, l.device_line, .{ .thickness = tick_len, .tick_step = step, .tick_w = @max(1, d * 0.025) }, clip);
    const av = a0 + (a1 - a0) * u;
    const from = if (o.bipolar) a0 + (a1 - a0) * 0.5 else a0;
    const lo = @min(from, av);
    const hi = @max(from, av);
    const k0 = @ceil((lo - a0) / step - 1e-3);
    const k1 = @floor((hi - a0) / step + 1e-3);
    if (k1 >= k0) prim.arc(e, cx, cy, ro, a0 + k0 * step, a0 + k1 * step, col, .{ .thickness = tick_len, .tick_step = step, .tick_w = @max(1, d * 0.025), .glow = glow(t, 2) }, clip);
    // face
    const fr = ro - tick_len - @max(1.5, d * 0.05);
    if (fr <= 2) return;
    const face = Rect{ .x = cx - fr, .y = cy - fr, .w = 2 * fr, .h = 2 * fr };
    prim.shape(e, face, if (o.hot or o.pressed) t.surface_hover else l.device_body, .{ .corner = @splat(.round), .size = @splat(fr), .material = .gradient, .mat = 0.35 }, clip);
    prim.shape(e, face, l.device_line, .{ .corner = @splat(.round), .size = @splat(fr), .stroke = 1 }, clip);
    // value arc inside the face rim
    if (hi > lo + 1e-3) prim.arc(e, cx, cy, fr - 1, lo, hi, col, .{ .thickness = @max(1.5, d * 0.05), .round_caps = true, .glow = glow(t, 4) }, clip);
    // pointer
    const px = @sin(av);
    const py = -@cos(av);
    e.segment(cx + px * fr * 0.25, cy + py * fr * 0.25, cx + px * fr * 0.78, cy + py * fr * 0.78, @max(1.2, d * 0.045), if (o.pressed) col else t.text_primary, clip);
    if (o.focused) {
        // dashed focus ring (D57): a tick ring of short arcs
        prim.arc(e, cx, cy, ro + 3, -std.math.pi, std.math.pi, t.focus_ring, .{ .thickness = 1.2, .tick_step = std.math.pi / 16.0, .tick_w = 3 }, clip);
    }
}

/// Terminal: a numeric drag field in the knob's rect — hairline box, the value as a 1 px rule
/// along the bottom (from the centre when bipolar); focused or pressed = inverted (neon fill).
fn fieldKnob(e: *Emitter, t: *const Tokens, r_in: Rect, u: f32, color: Rgba, o: DialOpts, clip: Rect) void {
    const l = &t.look;
    const h = @min(r_in.h, @max(12, r_in.w * 0.42));
    const r = Rect{ .x = r_in.x, .y = r_in.y + (r_in.h - h) / 2, .w = r_in.w, .h = h };
    const col = if (o.disabled) tk.withAlpha(color, 90) else color;
    if (o.pressed or o.focused) e.rect(r, tk.withAlpha(col, 60), 0, clip);
    prim.shape(e, r, if (o.hot or o.pressed) col else l.device_rim, .{ .stroke = 1 }, clip);
    const iw = r.w - 4;
    const from: f32 = if (o.bipolar) 0.5 else 0;
    const a = @min(from, u);
    const b = @max(from, u);
    e.rect(.{ .x = r.x + 2 + iw * a, .y = r.y + r.h - 3, .w = @max(1, iw * (b - a)), .h = 1 }, col, 0, clip);
    // the value tick
    e.rect(.{ .x = r.x + 2 + iw * u - 0.5, .y = r.y + 2, .w = 1, .h = r.h - 4 }, col, 0, clip);
}

/// Field: a fat slider across the knob's rect — pill track, value fill, round thumb.
fn sliderKnob(e: *Emitter, t: *const Tokens, r: Rect, u: f32, color: Rgba, o: DialOpts, clip: Rect) void {
    const l = &t.look;
    const th = @max(4, @min(14, r.h * 0.3));
    const thumb = @max(th + 2, @min(22, r.h * 0.55));
    const x0 = r.x + thumb / 2;
    const x1 = r.x + r.w - thumb / 2;
    const cy = r.y + r.h / 2;
    const col = if (o.disabled) tk.withAlpha(color, 90) else color;
    e.rect(.{ .x = r.x, .y = cy - th / 2, .w = r.w, .h = th }, l.display_well, th / 2, clip);
    const from = if (o.bipolar) x0 + (x1 - x0) * 0.5 else r.x;
    const xv = x0 + (x1 - x0) * u;
    const a = @min(from, xv);
    const b = @max(from, xv);
    if (b - a > 0.5) e.rect(.{ .x = a, .y = cy - th / 2, .w = b - a, .h = th }, col, th / 2, clip);
    const tr = Rect{ .x = xv - thumb / 2, .y = cy - thumb / 2, .w = thumb, .h = thumb };
    if (o.focused) e.rect(tr.inset(-2), t.focus_ring, thumb / 2 + 2, clip);
    e.rect(tr, if (o.hot or o.pressed) t.focus_ring else t.text_primary, thumb / 2, clip);
}

/// Minimal: a thin value arc over a hairline track, a short pointer; no face, no ticks.
fn arcKnob(e: *Emitter, t: *const Tokens, r: Rect, u: f32, color: Rgba, o: DialOpts, clip: Rect) void {
    const l = &t.look;
    const d = @min(r.w, r.h);
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const ro = d / 2 - 1;
    const a0 = prim.dial_a0;
    const a1 = prim.dial_a1;
    const col = if (o.disabled) tk.withAlpha(color, 90) else color;
    const w = @max(1.5, d * 0.06);
    prim.arc(e, cx, cy, ro - w / 2, a0, a1, if (o.hot) t.text_dim else l.device_rim, .{ .thickness = 1 }, clip);
    const av = a0 + (a1 - a0) * u;
    const from = if (o.bipolar) a0 + (a1 - a0) * 0.5 else a0;
    if (@abs(av - from) > 1e-3) prim.arc(e, cx, cy, ro - w / 2, @min(from, av), @max(from, av), col, .{ .thickness = w, .glow = glow(t, 2) }, clip);
    const px = @sin(av);
    const py = -@cos(av);
    e.segment(cx + px * ro * 0.35, cy + py * ro * 0.35, cx + px * (ro - w - 1), cy + py * (ro - w - 1), 1.2, if (o.pressed) col else t.text_primary, clip);
    if (o.focused) prim.arc(e, cx, cy, ro + 2, -std.math.pi, std.math.pi, t.focus_ring, .{ .thickness = 1 }, clip);
}

// ------------------------------------------------------------------ display wells

/// The colours of a display well for a tool, by the theme's `viz` options: Console / Terminal /
/// Minimal draw data in the neon (or grey) on a near-black well; Field makes the well the tool's
/// neon field and draws the data in ink (R14 §4.2).
pub const Well = struct {
    bg: Rgba,
    /// data masses: spectra, GR, histories, cells
    data: Rgba,
    /// the main curve (EQ sum, transfer curve, shaper curve)
    curve: Rgba,
    /// handles / points
    handle: Rgba,
    /// grid lines
    grid: Rgba,
    /// labels on the well
    label: Rgba,
    /// faint secondary data (pre spectrum, raw pitch)
    ghost: Rgba,
    /// the well is a neon field (ink data)
    field: bool,
};

pub fn well(t: *const Tokens, neon_c: Rgba) Well {
    const l = &t.look;
    if (l.viz.well == .tool) {
        const ink = onColor(neon_c);
        return .{ .bg = neon_c, .data = ink, .curve = tk.parseHex("#ffffff"), .handle = ink, .grid = tk.withAlpha(ink, 38), .label = tk.withAlpha(ink, 170), .ghost = tk.withAlpha(ink, 70), .field = true };
    }
    return .{
        .bg = l.display_well,
        .data = if (l.viz.data == .text) t.text_secondary else neon_c,
        .curve = if (l.viz.curve_ink == .tool) neon_c else t.text_primary,
        .handle = neon_c,
        .grid = l.device_line,
        .label = t.text_dim,
        .ghost = tk.withAlpha(t.text_secondary, 60),
        .field = false,
    };
}

/// Fill a display well (shape and material of the `display` class) in the well colour.
pub fn wellRect(e: *Emitter, t: *const Tokens, r: Rect, w: Well, clip: Rect) void {
    prim.shape(e, r, w.bg, t.look.shapeOf(.display).style(), clip);
}

/// Data in the theme style `style` with `cell` pitch: Console cells, Terminal / Minimal lines,
/// Field terrain. `ys` 0 = top … 1 = bottom of `r`.
pub fn data(e: *Emitter, t: *const Tokens, r: Rect, ys: []const f32, color: Rgba, style: lk.VizStyle, cell: [2]f32, clip: Rect) void {
    switch (style) {
        .cells => prim.plot(e, r, ys, color, .{ .mode = .cells, .cell = cell, .fill = 0.06 }, clip),
        .dots => prim.plot(e, r, ys, color, .{ .mode = .dots, .cell = .{ cell[0], 0 }, .width = 1.6 }, clip),
        .terrain => prim.plot(e, r, ys, color, .{ .mode = .fill, .fill = 1, .no_line = true }, clip),
        .line => prim.plot(e, r, ys, color, .{ .width = 1, .glow = glow(t, 2) }, clip),
    }
}

/// Data hanging from the top (GR): cells from the top, or a filled mass from the top.
pub fn dataTop(e: *Emitter, t: *const Tokens, r: Rect, ys: []const f32, color: Rgba, style: lk.VizStyle, cell: [2]f32, clip: Rect) void {
    switch (style) {
        .cells, .dots => prim.plot(e, r, ys, color, .{ .mode = .cells_top, .cell = cell, .fill = 0.05 }, clip),
        .terrain => prim.plot(e, r, ys, color, .{ .mode = .fill_top, .fill = 1, .no_line = true }, clip),
        .line => {
            // ys are depths from the top: draw the boundary line
            prim.plot(e, r, ys, color, .{ .mode = .fill_top, .fill = 0.18, .width = 1, .glow = glow(t, 2) }, clip);
        },
    }
}

// ------------------------------------------------------------------ meters, readouts

fn meterAt(u: f32) Rgba {
    // green → yellow → red over the top of the scale (LED meter)
    return if (u > 0.92) tk.parseHex("#ff3b3b") else if (u > 0.78) tk.parseHex("#fff04a") else tk.parseHex("#b6ff00");
}

/// LED meter for one or two channels (dBFS, −60..+6) in `r` (vertical when taller than wide).
pub fn meterLed(e: *Emitter, t: *const Tokens, r: Rect, peak_db: [2]f32, channels: usize, clip: Rect) void {
    const l = &t.look;
    prim.shape(e, r, l.display_well, .{}, clip);
    const vert = r.h >= r.w;
    const n: f32 = @floatFromInt(@max(1, channels));
    const gap: f32 = 1;
    const inner = r.inset(1);
    for (0..@max(1, channels)) |ch| {
        const fc: f32 = @floatFromInt(ch);
        const cr: Rect = if (vert)
            .{ .x = inner.x + fc * (inner.w + gap) / n, .y = inner.y, .w = (inner.w + gap) / n - gap, .h = inner.h }
        else
            .{ .x = inner.x, .y = inner.y + fc * (inner.h + gap) / n, .w = inner.w, .h = (inner.h + gap) / n - gap };
        const u = std.math.clamp((peak_db[ch] + 60) / 66, 0, 1);
        prim.ledBar(e, cr, u, 0, .{ .cell = @max(1.5, l.control.segment), .gap = l.control.gap, .off = tk.withAlpha(t.text_dim, 28), .vertical = vert }, clip, meterAt);
    }
}

/// Gain reduction as LED cells growing from the start of the bar (|dB| over `range_db`).
pub fn grLed(e: *Emitter, t: *const Tokens, r: Rect, db: f32, range_db: f32, color: Rgba, clip: Rect) void {
    const l = &t.look;
    const u = std.math.clamp(@abs(db) / range_db, 0, 1);
    if (l.control.meter == .bar) {
        // a solid bar growing from the start (top when vertical)
        const vert = r.h > r.w;
        const round = l.shapeOf(.control).corner[0] == .round and l.viz.well == .tool;
        const rad: f32 = if (round) @min(r.w, r.h) / 2 else 0;
        e.rect(r, l.display_well, rad, clip);
        const f: Rect = if (vert) .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h * u } else .{ .x = r.x, .y = r.y, .w = r.w * u, .h = r.h };
        if (f.w > 0.5 and f.h > 0.5) e.rect(f, color, @min(rad, @min(f.w, f.h) / 2), clip);
        return;
    }
    prim.shape(e, r, l.display_well, .{}, clip);
    prim.ledBar(e, r.inset(1), u, color, .{ .cell = @max(1.5, l.control.segment), .gap = l.control.gap, .off = tk.withAlpha(color, 24), .vertical = r.h > r.w }, clip, null);
}

/// A number in the theme's numerals: 7-segment (with ghost 8s) when the theme says so and the
/// text has only 7-segment characters, else the font. `h` = digit height. Returns the width.
pub fn readout(e: *Emitter, t: *const Tokens, x: f32, y: f32, h: f32, s: []const u8, color: Rgba, clip: Rect) f32 {
    if (t.look.type.numerals == .dots and die.dotable(s)) { // D79 3die: 3DAW Dot, LED off-dots
        return die.dots(e, x, y, h, s, color, .{ .round = t.look.die.round, .off = tk.withAlpha(color, 18), .glow = glow(t, 2) }, clip);
    }
    if (t.look.type.numerals == .seg7 and seg7able(s)) {
        // ghost 8s behind the digits (hardware look), then the digits with glow
        var gb: [32]u8 = undefined;
        const n = @min(s.len, gb.len);
        for (s[0..n], 0..) |ch, i| gb[i] = if (ch == '.' or ch == ':') ch else '8';
        const st: prim.Seg7Style = .{ .glow = glow(t, 3) };
        _ = prim.seg7(e, x, y, h, gb[0..n], tk.withAlpha(color, 22), .{}, clip);
        return prim.seg7(e, x, y, h, s, color, st, clip);
    }
    const face: draw.Face = if (h >= 16) .xl else if (h >= 10) .sm else .micro;
    e.text(face, s, x, y + h, color, clip);
    return e.measure(face, s);
}

pub fn seg7able(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (ch != '.' and ch != ':' and prim.seg7Bits(ch) == null) return false;
    return true;
}

pub fn readoutWidth(t: *const Tokens, e: *const Emitter, h: f32, s: []const u8) f32 {
    if (t.look.type.numerals == .seg7 and seg7able(s)) return prim.seg7Width(s, h, .{});
    if (t.look.type.numerals == .dots and die.dotable(s)) return die.dotWidth(s, h);
    const face: draw.Face = if (h >= 16) .xl else if (h >= 10) .sm else .micro;
    return e.measure(face, s);
}

// ------------------------------------------------------------------ handles

/// A band / point handle in the theme's handle style, centred at (cx, cy), size `d`.
pub fn handle(e: *Emitter, t: *const Tokens, cx: f32, cy: f32, d: f32, color: Rgba, selected: bool, hot: bool, clip: Rect) void {
    const r = Rect{ .x = cx - d / 2, .y = cy - d / 2, .w = d, .h = d };
    switch (t.look.control.handle) {
        .diamond => {
            // a square turned 45°: a chamfer of half the size on every corner
            const big = r.inset(-d * 0.2);
            const st: prim.ShapeStyle = .{ .corner = @splat(.chamfer), .size = @splat(big.w / 2), .glow = glow(t, if (selected or hot) 5 else 3) };
            prim.shape(e, big, if (selected) t.focus_ring else color, st, clip);
            var inner = st;
            inner.glow = 0;
            inner.size = @splat(big.w / 2 - 2.2);
            prim.shape(e, big.inset(1.6), t.look.display_well, inner, clip);
            inner.size = @splat(big.w / 2 - 4);
            prim.shape(e, big.inset(2.8), if (hot or selected) t.focus_ring else color, inner, clip);
        },
        .square => {
            prim.shape(e, r, color, .{ .glow = glow(t, 3) }, clip);
            if (selected) prim.shape(e, r.inset(-2), t.focus_ring, .{ .stroke = 1.2 }, clip);
        },
        .ring => {
            e.rect(r, color, d / 2, clip);
            e.rect(r.inset(2), t.look.display_well, d / 2, clip);
            if (selected) e.rect(r.inset(-2), t.focus_ring, d / 2 + 2, clip);
        },
        .disc => {
            if (selected) e.rect(r.inset(-2), t.focus_ring, d / 2 + 2, clip);
            e.rect(r, color, d / 2, clip);
        },
    }
}

// ------------------------------------------------------------------ data

/// A curve in the theme's style for `kind` (cells / dots / terrain / line). `ys` 0 = top … 1 =
/// bottom of `r`; `color` is the data colour.
pub fn curve(e: *Emitter, t: *const Tokens, r: Rect, ys: []const f32, color: Rgba, style: lk.VizStyle, clip: Rect) void {
    const l = &t.look;
    switch (style) {
        .cells => prim.plot(e, r, ys, color, .{ .mode = .cells, .cell = l.viz.cell, .fill = 0.07 }, clip),
        .dots => prim.plot(e, r, ys, color, .{ .mode = .dots, .cell = .{ l.viz.cell[0] * 0.75, 0 }, .width = l.viz.curve_width, .glow = glow(t, 4) }, clip),
        .terrain => prim.plot(e, r, ys, color, .{ .mode = .fill, .fill = 0.9, .no_line = true }, clip),
        .line => prim.plot(e, r, ys, color, .{ .width = l.viz.curve_width, .glow = glow(t, 3) }, clip),
    }
}

/// Faint cell grid behind data (Console display wells).
pub fn cellGrid(e: *Emitter, t: *const Tokens, r: Rect, clip: Rect) void {
    const l = &t.look;
    prim.shape(e, r, l.display_well, l.shapeOf(.display).style(), clip);
}

test "skin: caps, onColor, seg7able" {
    var t = tk.defaults();
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("eq", caps(&t, &b, "eq"));
    t.look.type.label_case = .upper;
    try std.testing.expectEqualStrings("EQ BAND", caps(&t, &b, "eq band"));
    try std.testing.expectEqual(tk.rgba(0, 0, 0, 255), onColor(tk.parseHex("#00e5ff")));
    try std.testing.expect(seg7able("-6.2"));
    try std.testing.expect(seg7able("033.2.4"));
    try std.testing.expect(!seg7able("4.0:1x"));
    try std.testing.expectEqual(lk.Tool.compressor, toolNamed("compressor"));
    try std.testing.expectEqual(lk.Tool.plugin, toolNamed("nope"));
}

test "skin: a framed module emits fill, rims and screws inside its rect" {
    var out: [64]draw.Instance = undefined;
    var buf: [64]f32 = undefined;
    var pd: draw.PlotData = .{ .buf = &buf };
    var e = Emitter{ .out = &out, .s = 2, .plot_data = &pd };
    var t = tk.defaults();
    t.look.shape[@intFromEnum(lk.Class.device)] = .{ .corner = @splat(.chamfer), .size = @splat(10), .frame = .rim, .stroke = 2, .screws = true };
    const r = Rect{ .x = 10, .y = 10, .w = 200, .h = 100 };
    frame(&e, &t, r, .device, .{ .color = tk.parseHex("#00e5ff") }, .{ .w = 400, .h = 400 });
    try std.testing.expect(e.n >= 4);
    for (out[0..e.n]) |i| {
        if (draw.kindOf(i.kind) != .shape) continue;
        const g: f32 = @floatFromInt((i.kind >> 16) & 0xff); // glow grows the quad only
        try std.testing.expect(i.rect[0] + g >= 20 - 0.01 and i.rect[1] + g >= 20 - 0.01);
        try std.testing.expect(i.rect[0] + i.rect[2] - g <= 420 + 0.01);
    }
}
