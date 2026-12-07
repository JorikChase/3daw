//! Theme-driven drawing of the shared pieces (D59, R14 §5): module frames, header tabs, keys,
//! dials, LED bars and meters, 7-segment readouts, diamond handles, cell / dotted data.
//! Every function draws inside the rect it is given: a theme changes how things look, never
//! where they are or what they hit. Panels call these when `t.look` asks for it (Console);
//! with the Studio look the callers keep their original drawing.
const std = @import("std");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const lk = @import("look.zig");

const Rect = draw.Rect;
const Emitter = draw.Emitter;
const Tokens = tk.Tokens;
const Rgba = tk.Rgba;

/// Framed (Console-class) look in effect.
pub fn framed(t: *const Tokens) bool {
    return t.look.framed();
}

/// The tool a device kind maps to (A44 neon per tool). Takes the tag name so this file does
/// not depend on core.
pub fn toolNamed(kind: []const u8) lk.Tool {
    return std.meta.stringToEnum(lk.Tool, kind) orelse .plugin;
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

/// The notch tab carrying a module title ("01 EQ") and an optional neon code after it.
/// Returns the right edge of the code text.
pub fn tab(e: *Emitter, t: *const Tokens, x: f32, y: f32, h: f32, title: []const u8, code: []const u8, color: Rgba, clip: Rect) f32 {
    var b: [64]u8 = undefined;
    const ttl = caps(t, &b, title);
    const tw = e.measure(.micro, ttl);
    const w = tw + 10 + h * 0.8;
    prim.tab(e, .{ .x = x, .y = y, .w = w, .h = h }, color, clip);
    e.text(.micro, ttl, x + 5, y + h / 2 + 3.2, onColor(color), clip);
    var right = x + w;
    if (code.len > 0) {
        var b2: [64]u8 = undefined;
        const c = caps(t, &b2, code);
        e.text(.micro, c, x + w + 5, y + h / 2 + 3.2, tk.withAlpha(color, 220), clip);
        right += 5 + e.measure(.micro, c);
    }
    return right;
}

/// Black or white ink for text on `c` (R14 `tool.*.on`).
pub fn onColor(c: Rgba) Rgba {
    const r: f32 = @floatFromInt(c & 0xff);
    const g: f32 = @floatFromInt((c >> 8) & 0xff);
    const b: f32 = @floatFromInt((c >> 16) & 0xff);
    return if (0.299 * r + 0.587 * g + 0.114 * b > 140) tk.rgba(3, 6, 12, 255) else tk.rgba(240, 246, 255, 255);
}

// ------------------------------------------------------------------ keys, chips, bars

/// A chamfered key / chip: outline at rest, neon fill + glow when on.
pub fn key(e: *Emitter, t: *const Tokens, r: Rect, label: []const u8, on: bool, color: Rgba, clip: Rect) void {
    const l = &t.look;
    const s = l.shapeOf(.button);
    var st = s.style();
    if (on) {
        st.glow = glow(t, 3);
        prim.shape(e, r, tk.withAlpha(color, 230), st, clip);
    } else {
        prim.shape(e, r, l.device_body, st, clip);
        st.stroke = @max(1, s.stroke * 0.75);
        prim.shape(e, r, l.device_line, st, clip);
    }
    if (label.len > 0) {
        var b: [48]u8 = undefined;
        const lb = caps(t, &b, label);
        const lw = e.measure(.micro, lb);
        e.text(.micro, lb, r.x + (r.w - lw) / 2, r.y + r.h / 2 + 3.5, if (on) onColor(color) else t.text_secondary, clip);
    }
}

/// Parameter bar, Console: LED cells along the bar in the tool neon over ghost cells.
pub fn bar(e: *Emitter, t: *const Tokens, r: Rect, u: f32, color: Rgba, clip: Rect) void {
    const l = &t.look;
    prim.shape(e, r, l.display_well, .{}, clip);
    const inner = r.inset(1);
    if (inner.w <= 2) return;
    const seg = @max(1.5, l.control.segment);
    prim.ledBar(e, inner, u, color, .{ .cell = seg, .gap = l.control.gap, .off = tk.withAlpha(color, 26), .vertical = r.h > r.w }, clip, null);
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
    prim.shape(e, r, l.display_well, .{}, clip);
    const u = std.math.clamp(@abs(db) / range_db, 0, 1);
    prim.ledBar(e, r.inset(1), u, color, .{ .cell = @max(1.5, l.control.segment), .gap = l.control.gap, .off = tk.withAlpha(color, 24), .vertical = r.h > r.w }, clip, null);
}

/// A number in the theme's numerals: 7-segment (with ghost 8s) when the theme says so and the
/// text has only 7-segment characters, else the font. `h` = digit height. Returns the width.
pub fn readout(e: *Emitter, t: *const Tokens, x: f32, y: f32, h: f32, s: []const u8, color: Rgba, clip: Rect) f32 {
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
    try std.testing.expectEqual(tk.rgba(3, 6, 12, 255), onColor(tk.parseHex("#00e5ff")));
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
