//! Theme files (D29, D59, A43, A52, R14 §5): JSON that extends `design/tokens.json`.
//!
//!   design/themes/<id>.json
//!   { "$theme": { "id": "console", "name": "Console", "extends": "studio-dark", "variant": "dark" },
//!     "color": { "bg.app": "#05080d", "device.body": "#0b1420", … },          // any token colour key
//!     "tool": { "eq": { "a": "#22e4ff", "b": "#0c3a46" }, … },                 // per-tool neon (A44)
//!     "family": { "of": { "eq": "spectral" }, "colors": { "dynamics": ["#ff8a1e", …] } },
//!     "shape": { "device": { "corner": "chamfer", "size": 12, "frame": "rim", … }, "device[limiter]": {…} },
//!     "control": { "knob": "dial", "ticks": 30, "meter": "led", "handle": "diamond" },
//!     "type": { "case": "upper", "numerals": "seg7", "readout": 26 },
//!     "viz": { "spectrum": "cells", "waveform": "dots", "gr": "cells", "curve": "dots", "cell": [6, 5] },
//!     "density": { "unit": 4, "gutter": 8 }, "glow": 1,
//!     "transform": { "hue": 0, "saturation": 1, "lightness": 0, "contrast": 1 } }
//!
//! Resolution: the `extends` chain is walked up to `base` (= tokens.json with the theme's
//! `variant`), then applied top-down; every key missing in a file keeps the parent's value. After
//! the stack, layout-bearing tokens (sizes, fonts, hit targets) are reset to the base values —
//! a theme cannot change layout, ids or hit sizes — and the A52 transform runs over every colour.
//! A theme that fails a guard rail (§5.4) still loads; `check` lists the warnings.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const lk = @import("look.zig");
const prim = @import("prim.zig");

const Tokens = tk.Tokens;
const Rgba = tk.Rgba;
const Obj = std.json.ObjectMap;
const Value = std.json.Value;

pub const max_chain = 8;

// ------------------------------------------------------------------ applying one file

fn obj(v: ?Value) ?Obj {
    const x = v orelse return null;
    return if (x == .object) x.object else null;
}
fn num(v: ?Value) ?f32 {
    var x = v orelse return null;
    if (x == .object) x = x.object.get("value") orelse return null;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => null,
    };
}
fn str(v: ?Value) ?[]const u8 {
    var x = v orelse return null;
    if (x == .object) x = x.object.get("value") orelse return null;
    return if (x == .string) x.string else null;
}
fn colorOf(v: ?Value) ?Rgba {
    const s = str(v) orelse return null;
    if (s.len == 0 or s[0] != '#') return null;
    return tk.parseHex(s);
}
fn boolOf(v: ?Value) ?bool {
    const x = v orelse return null;
    return if (x == .bool) x.bool else null;
}
fn enumOf(comptime E: type, v: ?Value) ?E {
    const s = str(v) orelse return null;
    return std.meta.stringToEnum(E, s);
}
fn setEnum(comptime E: type, dst: *E, v: ?Value) void {
    if (enumOf(E, v)) |e| dst.* = e;
}
fn setNum(dst: *f32, v: ?Value) void {
    if (num(v)) |x| dst.* = x;
}

/// `x` or `[tl, tr, br, bl]`.
fn perCorner(comptime T: type, v: ?Value, one: fn (?Value) ?T, dst: *[4]T) void {
    const x = v orelse return;
    if (x == .array) {
        for (x.array.items, 0..) |it, i| if (i < 4) {
            if (one(it)) |y| dst[i] = y;
        };
    } else if (one(x)) |y| dst.* = @splat(y);
}
fn cornerOf(v: ?Value) ?prim.Corner {
    return enumOf(prim.Corner, v);
}

fn applyShape(s: *lk.Shape, o: Obj) void {
    perCorner(prim.Corner, o.get("corner"), cornerOf, &s.corner);
    perCorner(f32, o.get("size"), num, &s.size);
    setEnum(lk.Frame, &s.frame, o.get("frame"));
    if (obj(o.get("stroke"))) |st| setNum(&s.stroke, st.get("width")) else setNum(&s.stroke, o.get("stroke"));
    setNum(&s.inset, o.get("inset"));
    setNum(&s.inner, o.get("inner"));
    setNum(&s.brackets, o.get("brackets"));
    if (boolOf(o.get("screws"))) |b| s.screws = b;
    if (boolOf(o.get("tab"))) |b| s.tab = b;
    setEnum(prim.Material, &s.material, o.get("material"));
    setNum(&s.mat, o.get("mat"));
    setNum(&s.glow, o.get("glow"));
}

pub const Warnings = struct {
    buf: [16][120]u8 = undefined,
    len: [16]u8 = @splat(0),
    n: usize = 0,
    pub fn add(w: *Warnings, comptime fmt: []const u8, args: anytype) void {
        if (w.n >= w.buf.len) return;
        const s = std.fmt.bufPrint(&w.buf[w.n], fmt, args) catch w.buf[w.n][0..];
        w.len[w.n] = @intCast(s.len);
        w.n += 1;
    }
    pub fn get(w: *const Warnings, i: usize) []const u8 {
        return w.buf[i][0..w.len[i]];
    }
};

/// One theme file's keys onto `t` (colours, look). Unknown keys warn and are ignored.
pub fn applyFile(t: *Tokens, root: Obj, warn: ?*Warnings) void {
    const l = &t.look;
    if (obj(root.get("color"))) |c| {
        tk.applyColors(t, c);
        inline for (.{
            .{ "device.body", "device_body" }, .{ "display.well", "display_well" }, .{ "device.line", "device_line" },
            .{ "device.rim", "device_rim" },   .{ "screw", "screw" },               .{ "ghost", "ghost" },
            .{ "track.plate", "track_plate" },
        }) |kv| if (colorOf(c.get(kv[0]))) |x| {
            @field(l, kv[1]) = x;
        };
        setNum(&l.clip_tint, c.get("clip.tint"));
        if (num(c.get("selection.lane.alpha"))) |a| t.sel_lane_alpha = @intFromFloat(std.math.clamp(a, 0, 255));
    }
    if (root.get("clipColors")) |cc| if (cc == .array) for (cc.array.items, 0..) |v, i| {
        if (i < 16) if (colorOf(v)) |x| {
            t.clip_colors[i] = x;
        };
    };
    if (obj(root.get("radius"))) |r| {
        setNum(&t.radius_sm, r.get("sm"));
        setNum(&t.radius_md, r.get("md"));
    }
    // D95: meter colours as a list of up to 4 colours (low → clip), or the tokens.json form
    // `{"stops": [{"db", "color"}, …]}`; the dB break points stay unless given.
    if (root.get("meter")) |mv| {
        const arr: ?[]const Value = if (mv == .array) mv.array.items else if (obj(mv)) |mo| (if (mo.get("stops")) |st| (if (st == .array) st.array.items else null) else null) else null;
        if (arr) |items| for (items, 0..) |it, i| if (i < t.meter_stops.len) {
            if (colorOf(it)) |c| t.meter_stops[i].color = c;
            if (obj(it)) |so| {
                if (colorOf(so.get("color"))) |c| t.meter_stops[i].color = c;
                setNum(&t.meter_stops[i].db, so.get("db"));
            }
        };
    }
    if (obj(root.get("tool"))) |tools| {
        var it = tools.iterator();
        while (it.next()) |kv| {
            const tool = std.meta.stringToEnum(lk.Tool, kv.key_ptr.*) orelse {
                if (warn) |w| w.add("tool: unknown tool '{s}'", .{kv.key_ptr.*});
                continue;
            };
            const tc = &l.tool[@intFromEnum(tool)];
            if (colorOf(kv.value_ptr.*)) |a| {
                tc.a = a;
                tc.b = tk.mix(a, l.display_well, 0.8);
            } else if (obj(kv.value_ptr.*)) |o| {
                if (colorOf(o.get("a"))) |a| {
                    tc.a = a;
                    tc.b = tk.mix(a, l.display_well, 0.8);
                }
                if (colorOf(o.get("b"))) |b| tc.b = b;
            }
        }
    }
    if (obj(root.get("family"))) |f| {
        if (obj(f.get("of"))) |of| {
            var it = of.iterator();
            while (it.next()) |kv| {
                const tool = std.meta.stringToEnum(lk.Tool, kv.key_ptr.*) orelse continue;
                setEnum(lk.Family, &l.family[@intFromEnum(tool)], kv.value_ptr.*);
            }
        }
        // a family's colour set assigns its tools' neons in tool order (R14 "bundles")
        if (obj(f.get("colors"))) |cs| {
            var it = cs.iterator();
            while (it.next()) |kv| {
                const fam = std.meta.stringToEnum(lk.Family, kv.key_ptr.*) orelse continue;
                if (kv.value_ptr.* != .array) continue;
                const set = kv.value_ptr.array.items;
                var k: usize = 0;
                for (&l.tool, l.family) |*tc, tf| if (tf == fam and set.len > 0) {
                    if (colorOf(set[k % set.len])) |a| {
                        tc.a = a;
                        tc.b = tk.mix(a, l.display_well, 0.8);
                    }
                    k += 1;
                };
            }
        }
    }
    if (obj(root.get("shape"))) |sh| {
        var it = sh.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const o = obj(kv.value_ptr.*) orelse continue;
            if (std.mem.indexOfScalar(u8, key, '[')) |b| { // qualified: device[eq]
                const close = std.mem.indexOfScalarPos(u8, key, b, ']') orelse continue;
                const tool = std.meta.stringToEnum(lk.Tool, key[b + 1 .. close]) orelse {
                    if (warn) |w| w.add("shape: unknown qualifier '{s}'", .{key});
                    continue;
                };
                var s = l.deviceShape(tool);
                applyShape(&s, o);
                l.tool_shape[@intFromEnum(tool)] = s;
                continue;
            }
            var kb: [32]u8 = undefined;
            const class = std.meta.stringToEnum(lk.Class, dotted(key, &kb)) orelse {
                if (warn) |w| w.add("shape: unknown class '{s}'", .{key});
                continue;
            };
            applyShape(&l.shape[@intFromEnum(class)], o);
        }
    }
    if (obj(root.get("control"))) |c| {
        setEnum(lk.KnobStyle, &l.control.knob, c.get("knob"));
        if (num(c.get("ticks"))) |x| l.control.ticks = @intFromFloat(std.math.clamp(x, 0, 120));
        setEnum(lk.BarStyle, &l.control.bar, c.get("bar"));
        setEnum(lk.ButtonStyle, &l.control.button, c.get("button"));
        setEnum(lk.MeterStyle, &l.control.meter, c.get("meter"));
        setEnum(lk.HandleStyle, &l.control.handle, c.get("handle"));
        setNum(&l.control.segment, c.get("segment"));
        setNum(&l.control.gap, c.get("gap"));
        setEnum(lk.TabStyle, &l.control.tab, c.get("tab"));
    }
    if (obj(root.get("type"))) |ty| {
        setEnum(lk.Case, &l.type.label_case, ty.get("case"));
        setEnum(lk.Numerals, &l.type.numerals, ty.get("numerals"));
        setNum(&l.type.readout, ty.get("readout"));
        if (ty.get("size") != null or ty.get("family") != null)
            if (warn) |w| w.add("type: font families/sizes are layout (D35); ignored in theme v1", .{});
    }
    if (obj(root.get("viz"))) |v| {
        setEnum(lk.VizStyle, &l.viz.spectrum, v.get("spectrum"));
        setEnum(lk.VizStyle, &l.viz.waveform, v.get("waveform"));
        setEnum(lk.VizStyle, &l.viz.gr, v.get("gr"));
        setEnum(lk.VizStyle, &l.viz.pitch, v.get("pitch"));
        setEnum(lk.VizStyle, &l.viz.curve, v.get("curve"));
        setNum(&l.viz.curve_width, v.get("curve.width"));
        setNum(&l.viz.fill_top, v.get("fill.top"));
        if (v.get("cell")) |cv| {
            if (cv == .array) {
                for (cv.array.items, 0..) |it, i| if (i < 2) {
                    if (num(it)) |x| l.viz.cell[i] = x;
                };
            } else if (num(cv)) |x| l.viz.cell = .{ x, x };
        }
        setEnum(lk.DataColour, &l.viz.data_colour, v.get("dataColour"));
        setEnum(lk.WellStyle, &l.viz.well, v.get("well"));
        setEnum(lk.DataInk, &l.viz.data, v.get("data"));
        setEnum(lk.CurveInk, &l.viz.curve_ink, v.get("curveInk"));
        if (boolOf(v.get("monochrome"))) |b| l.viz.monochrome = b;
        setNum(&l.glow, v.get("glow"));
    }
    setNum(&l.glow, root.get("glow"));
    if (root.get("skin")) |sk| {
        if (enumOf(lk.Skin, sk)) |x| l.skin = x else if (warn) |w| w.add("skin: unknown '{s}'", .{str(sk) orelse "?"});
    }
    if (obj(root.get("density"))) |d| {
        setNum(&l.density.unit, d.get("unit"));
        setNum(&l.density.row, d.get("row"));
        setNum(&l.density.gutter, d.get("gutter"));
        setNum(&l.density.margin, d.get("margin"));
    }
    if (obj(root.get("transform"))) |x| {
        setNum(&l.transform.hue, x.get("hue"));
        setNum(&l.transform.saturation, x.get("saturation"));
        setNum(&l.transform.lightness, x.get("lightness"));
        setNum(&l.transform.contrast, x.get("contrast"));
    }
    if (obj(root.get("backdrop"))) |b| {
        setEnum(lk.Backdrop, &l.aero.backdrop, b.get("kind"));
        if (b.get("sky")) |sv| if (sv == .array) for (sv.array.items, 0..) |it, i| if (i < 3) {
            if (colorOf(it)) |c| l.aero.sky[i] = c;
        };
        setNum(&l.aero.floaters, b.get("floaters"));
        setNum(&l.aero.shafts, b.get("shafts"));
    } else if (str(root.get("backdrop"))) |k| {
        if (std.meta.stringToEnum(lk.Backdrop, k)) |e| l.aero.backdrop = e;
    }
    if (obj(root.get("glass"))) |g| {
        setNum(&l.aero.glass, g.get("strength"));
        if (colorOf(g.get("tint"))) |c| l.aero.glass_tint = c;
        setNum(&l.aero.gutter, g.get("gutter"));
        setNum(&l.aero.radius, g.get("radius"));
        if (colorOf(g.get("shadow"))) |c| l.aero.shadow = c;
        setNum(&l.aero.shadow_blur, g.get("shadow.blur"));
    }
    if (obj(root.get("orb"))) |o| setEnum(prim.OrbLook, &l.aero.orb, o.get("look")) else setEnum(prim.OrbLook, &l.aero.orb, root.get("orb"));
    if (obj(root.get("die"))) |d| { // D79 3die extras
        if (boolOf(d.get("status"))) |b| l.die.status = b;
        if (str(d.get("watermark"))) |x| l.die.watermark = lk.Name.from(x);
        setNum(&l.die.watermark_alpha, d.get("watermark.alpha"));
        if (boolOf(d.get("specimen"))) |b| l.die.specimen = b;
        if (boolOf(d.get("orb"))) |b| l.die.orb = b;
        if (boolOf(d.get("round"))) |b| l.die.round = b;
        if (d.get("chevrons")) |cv| if (cv == .array) for (cv.array.items, 0..) |it, i| if (i < 3) {
            if (colorOf(it)) |c| l.die.chevrons[i] = c;
        };
        if (colorOf(d.get("hot"))) |c| l.die.hot = c;
    }
    if (obj(root.get("motion"))) |m| {
        if (boolOf(m.get("enabled"))) |b| l.aero.motion = b;
    }
    if (warn) |w| {
        const known = [_][]const u8{ "$theme", "$meta", "color", "clipColors", "radius", "meter", "tool", "family", "shape", "frame", "material", "control", "type", "viz", "glow", "skin", "density", "transform", "glyphs", "backdrop", "glass", "orb", "motion", "die" };
        var it = root.iterator();
        outer: while (it.next()) |kv| {
            for (known) |k| if (std.mem.eql(u8, k, kv.key_ptr.*)) continue :outer;
            w.add("unknown key '{s}' ignored", .{kv.key_ptr.*});
        }
    }
}

/// "area.header" → "area_header" (class names are Zig identifiers).
fn dotted(key: []const u8, buf: []u8) []const u8 {
    const n = @min(key.len, buf.len);
    for (key[0..n], 0..) |ch, i| buf[i] = if (ch == '.') '_' else ch;
    return buf[0..n];
}

// ------------------------------------------------------------------ layout lock, transform

/// A theme cannot change layout: copy every size/font/hit token back from `base`.
pub fn lockLayout(t: *Tokens, base: *const Tokens) void {
    t.track_h = base.track_h;
    t.track_h_min = base.track_h_min;
    t.header_h = base.header_h;
    t.device_h = base.device_h;
    t.hit_edge = base.hit_edge;
    t.font_sm = base.font_sm;
    t.font_xs = base.font_xs;
    t.font_micro = base.font_micro;
    t.font_xl = base.font_xl;
    t.palette_w = base.palette_w;
    t.palette_row = base.palette_row;
    t.presence_outline = base.presence_outline;
}

fn hsl(c: Rgba) [4]f32 {
    const r = @as(f32, @floatFromInt(c & 0xff)) / 255;
    const g = @as(f32, @floatFromInt((c >> 8) & 0xff)) / 255;
    const b = @as(f32, @floatFromInt((c >> 16) & 0xff)) / 255;
    const mx = @max(r, @max(g, b));
    const mn = @min(r, @min(g, b));
    const l = (mx + mn) / 2;
    var h: f32 = 0;
    var s: f32 = 0;
    if (mx != mn) {
        const d = mx - mn;
        s = if (l > 0.5) d / (2 - mx - mn) else d / (mx + mn);
        h = if (mx == r) (g - b) / d + (if (g < b) @as(f32, 6) else 0) else if (mx == g) (b - r) / d + 2 else (r - g) / d + 4;
        h /= 6;
    }
    return .{ h, s, l, @floatFromInt(c >> 24) };
}
fn hue2rgb(p: f32, q: f32, t_in: f32) f32 {
    var t = t_in;
    if (t < 0) t += 1;
    if (t > 1) t -= 1;
    if (t < 1.0 / 6.0) return p + (q - p) * 6 * t;
    if (t < 0.5) return q;
    if (t < 2.0 / 3.0) return p + (q - p) * (2.0 / 3.0 - t) * 6;
    return p;
}
fn fromHsl(h: f32, s: f32, l: f32, a: f32) Rgba {
    var r = l;
    var g = l;
    var b = l;
    if (s > 0) {
        const q = if (l < 0.5) l * (1 + s) else l + s - l * s;
        const p = 2 * l - q;
        r = hue2rgb(p, q, h + 1.0 / 3.0);
        g = hue2rgb(p, q, h);
        b = hue2rgb(p, q, h - 1.0 / 3.0);
    }
    const B = struct {
        fn byte(x: f32) u8 {
            return @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
        }
    };
    return tk.rgba(B.byte(r), B.byte(g), B.byte(b), @intFromFloat(a));
}

pub fn transformColor(c: Rgba, x: lk.Transform) Rgba {
    const v = hsl(c);
    var h = v[0] + x.hue / 360;
    h -= @floor(h);
    const out = fromHsl(h, std.math.clamp(v[1] * x.saturation, 0, 1), std.math.clamp(v[2] + x.lightness, 0, 1), v[3]);
    if (x.contrast == 1) return out;
    var o: u32 = out & 0xff000000;
    inline for (0..3) |i| {
        const sh: u5 = @intCast(i * 8);
        const ch = @as(f32, @floatFromInt((out >> sh) & 0xff)) / 255;
        const y = std.math.clamp((ch - 0.5) * x.contrast + 0.5, 0, 1);
        o |= @as(u32, @intFromFloat(@round(y * 255))) << sh;
    }
    return o;
}

/// A52: the global transform over every colour of the tokens and the look (not the data ramps,
/// which live in a GPU texture uploaded once).
pub fn applyTransform(t: *Tokens) void {
    const x = t.look.transform;
    if (x.isIdentity()) return;
    inline for (@typeInfo(Tokens).@"struct".fields) |f| {
        if (f.type == Rgba) {
            if (@field(t, f.name) != 0) @field(t, f.name) = transformColor(@field(t, f.name), x); // 0 = unset role
        } else if (@typeInfo(f.type) == .array and @typeInfo(f.type).array.child == Rgba) {
            for (&@field(t, f.name)) |*c| c.* = transformColor(c.*, x);
        }
    }
    for (&t.meter_stops) |*s| s.color = transformColor(s.color, x);
    const l = &t.look;
    inline for (@typeInfo(lk.Look).@"struct".fields) |f| {
        if (f.type == Rgba) @field(l, f.name) = transformColor(@field(l, f.name), x);
    }
    for (&l.tool) |*tc| {
        tc.a = transformColor(tc.a, x);
        tc.b = transformColor(tc.b, x);
    }
}

// ------------------------------------------------------------------ guard rails (R14 §5.4)

fn lin(c: u32, sh: u5) f32 {
    const v = @as(f32, @floatFromInt((c >> sh) & 0xff)) / 255;
    return if (v <= 0.03928) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}
pub fn luminance(c: Rgba) f32 {
    return 0.2126 * lin(c, 0) + 0.7152 * lin(c, 8) + 0.0722 * lin(c, 16);
}
pub fn contrast(a: Rgba, b: Rgba) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}
fn lab(c: Rgba) [3]f32 {
    const r = lin(c, 0);
    const g = lin(c, 8);
    const b = lin(c, 16);
    const X = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047;
    const Y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    const Z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883;
    const F = struct {
        fn f(t: f32) f32 {
            return if (t > 0.008856) std.math.cbrt(t) else 7.787 * t + 16.0 / 116.0;
        }
    };
    return .{ 116 * F.f(Y) - 16, 500 * (F.f(X) - F.f(Y)), 200 * (F.f(Y) - F.f(Z)) };
}
pub fn deltaE(a: Rgba, b: Rgba) f32 {
    const p = lab(a);
    const q = lab(b);
    return @sqrt((p[0] - q[0]) * (p[0] - q[0]) + (p[1] - q[1]) * (p[1] - q[1]) + (p[2] - q[2]) * (p[2] - q[2]));
}

/// `fg` (with its alpha) composited over an opaque `bg`.
pub fn over(fg: Rgba, bg: Rgba) Rgba {
    const a: f32 = @as(f32, @floatFromInt(fg >> 24)) / 255;
    return tk.withAlpha(tk.mix(bg, fg, a), 255);
}

/// R14 §5.4 checks. A failing theme still loads; the warnings go to MCP (`ui_theme_get`).
pub fn check(t: *const Tokens, w: *Warnings) void {
    const l = &t.look;
    // Translucent surfaces are measured where they are drawn: over the window ground (bg.app),
    // and in an Aero look over the glass tint that sits under every area. Measuring the raw
    // colour read an Alien Studio #ffffff1a body as white (a false 1.0:1) and missed the real
    // problem, light glass under white text (polish pass).
    const aero = l.aeroOn() and l.aero.glass > 0;
    const app = over(t.bg_app, tk.rgba(0, 0, 0, 255));
    const ground = if (aero) over(l.aero.glass_tint, app) else app;
    const bgs = [_]struct { []const u8, Rgba }{ .{ "bg.app", app }, .{ "surface.panel", over(t.surface_panel, ground) }, .{ "surface.raised", over(t.surface_raised, ground) }, .{ "device.body", over(l.device_body, ground) } };
    for (bgs, 0..) |bgc, i| {
        if (aero and i == 0) continue; // in Aero bg.app is only the gutters between glass areas
        const cr = contrast(t.text_primary, bgc[1]);
        if (cr < 4.5) w.add("text.primary on {s}: {d:.1}:1 < 4.5", .{ bgc[0], cr });
    }
    inline for (@typeInfo(lk.Tool).@"enum".fields) |f| {
        const cr = contrast(l.tool[f.value].a, l.display_well);
        if (cr < 3) w.add("tool {s} on display.well: {d:.1}:1 < 3", .{ f.name, cr });
    }
    const sem = [_]struct { []const u8, Rgba }{ .{ "accent", t.accent }, .{ "focus.ring", t.focus_ring }, .{ "modulation", t.modulation }, .{ "automation", t.automation }, .{ "state.record", t.state_record }, .{ "state.warn", t.state_warn } };
    for (sem, 0..) |a, i| for (sem[i + 1 ..]) |b| {
        const d = deltaE(a[1], b[1]);
        if (d < 20) w.add("{s} vs {s}: ΔE {d:.0} < 20", .{ a[0], b[0], d });
    };
    if ((t.focus_ring >> 24) == 0) w.add("focus.ring is transparent (D57: never hidden)", .{});
}

// ------------------------------------------------------------------ D196: palettes and readable text

/// The solid colours text is drawn on, as they look on screen (translucent surfaces over the
/// ground under them). Only backgrounds of the text's own side (light on dark, or dark on light)
/// count from `n_core` on: a white data well in a dark look has its own ink (skin.legibleAt).
pub const n_core = 5;
pub fn textGrounds(t: *const Tokens) [9]Rgba {
    const l = &t.look;
    const app = over(t.bg_app, tk.rgba(0, 0, 0, 255));
    const aero = l.aeroOn() and l.aero.glass > 0;
    const g = if (aero) over(l.aero.glass_tint, app) else app;
    const panel = over(t.surface_panel, g);
    return .{
        g,                          panel,                   over(t.surface_raised, g), over(t.area_header, g),
        over(l.device_body, panel), over(l.track_plate, g),  over(t.surface_inset, g),  over(l.display_well, g),
        over(if (t.arrangement_lane != 0) t.arrangement_lane else t.bg_app, g),
    };
}

fn worst(c: Rgba, bgs: []const Rgba) f32 {
    var m: f32 = 99;
    for (bgs) |b| m = @min(m, contrast(over(c, b), b));
    return m;
}

/// Text or icon colour that reads on the fill `bg`: the look's own ink when it holds 4.5:1 there,
/// else black or white, whichever reads better. A translucent fill is judged as it
/// looks over a panel. Every label on a coloured clip, key or button uses this.
pub fn inkOn(t: *const Tokens, bg: Rgba) Rgba {
    const b = over(bg, over(t.surface_panel, over(t.bg_app, tk.rgba(0, 0, 0, 255))));
    for ([_]Rgba{ t.text_on_accent, t.text_primary }) |c| if (c >> 24 == 255 and contrast(c, b) >= 4.5) return c;
    return bw(b);
}

/// The title on a clip's colour: a dark shade of that colour while it reads (4.5:1), else `bw`
/// (dark clip colours, where the dark shade vanished).
pub fn titleInk(col: Rgba) Rgba {
    const c = tk.mix(col, tk.rgba(0, 0, 0, 255), 0.82);
    return if (contrast(c, col) >= 4.5) c else bw(col);
}

/// Black or white, whichever reads better on `bg` (one of them always holds 4.5:1).
pub fn bw(bg: Rgba) Rgba {
    const k = tk.rgba(0, 0, 0, 255);
    const w = tk.rgba(255, 255, 255, 255);
    return if (contrast(k, bg) >= contrast(w, bg)) k else w;
}

/// `c` moved toward `pole` (black or white) just far enough to reach `min`:1 on every `bgs`.
fn reach(c: Rgba, pole: Rgba, bgs: []const Rgba, min: f32) Rgba {
    var k: f32 = 0;
    while (k < 1) : (k += 0.03125) {
        const x = tk.mix(c, pole, k);
        if (worst(x, bgs) >= min) return x;
    }
    return pole;
}

/// Raises text.primary / secondary / dim (and the optional ink roles) to 4.5:1 on every surface
/// they are drawn on; a look that already reads is left exactly as designed. The three levels stay
/// apart: secondary keeps a step over dim.
pub fn fixText(t: *Tokens) void {
    const all = textGrounds(t);
    const core_bg = all[0..n_core];
    const white = tk.rgba(255, 255, 255, 255);
    const black = tk.rgba(0, 0, 0, 255);
    const pole = if (worst(white, core_bg) >= worst(black, core_bg)) white else black;
    t.text_primary = reach(t.text_primary, pole, core_bg, 4.5);
    var bgs: [all.len]Rgba = undefined;
    var n: usize = 0;
    for (all, 0..) |b, i| if (i < n_core or worst(pole, &.{b}) >= 7) {
        bgs[n] = b;
        n += 1;
    };
    t.text_primary = reach(t.text_primary, pole, bgs[0..n], 4.5);
    t.text_dim = reach(t.text_dim, pole, bgs[0..n], 4.5);
    t.text_secondary = reach(t.text_secondary, pole, bgs[0..n], 5.2);
    if (t.control_text != 0) t.control_text = reach(t.control_text, pole, bgs[0..n], 4.5);
    if (t.text_on_accent != 0 and contrast(t.text_on_accent, t.accent) < 4.5)
        t.text_on_accent = if (contrast(white, t.accent) > contrast(black, t.accent)) white else black;
}

/// The colours of `pal` in the shapes, type and drawing of `t` (a look and a palette are chosen
/// apart). An Aero look keeps its glass and sky, tinted from the palette.
pub fn applyPalette(t: *Tokens, pal: *const Tokens) void {
    const old = t.look;
    inline for (@typeInfo(Tokens).@"struct".fields) |f| {
        if (f.type == Rgba or f.type == [8]Rgba or f.type == [10]Rgba or f.type == [16]Rgba) @field(t, f.name) = @field(pal, f.name);
    }
    t.meter_stops = pal.meter_stops;
    t.sel_lane_alpha = pal.sel_lane_alpha;
    const l = &t.look;
    inline for (@typeInfo(lk.Look).@"struct".fields) |f| {
        if (f.type == Rgba) @field(l, f.name) = @field(pal.look, f.name);
    }
    l.tool = pal.look.tool;
    l.light = pal.look.light;
    l.die.chevrons = pal.look.die.chevrons;
    l.die.hot = pal.look.die.hot;
    // a palette made for glass (translucent surfaces) used without it: the colours it shows
    const g = textGrounds(pal);
    if (!(old.aeroOn() and old.aero.glass > 0)) {
        t.bg_app = g[0];
        t.surface_panel = g[1];
        t.surface_raised = g[2];
        t.area_header = g[3];
        l.device_body = g[4];
        l.track_plate = g[5];
        t.surface_inset = g[6];
        l.display_well = g[7];
        t.surface_hover = over(t.surface_hover, g[0]);
    } else if (!pal.look.aeroOn()) {
        l.aero.sky = .{ tk.mix(g[2], pal.accent, 0.35), tk.mix(g[0], pal.accent, 0.18), g[0] };
        l.aero.glass_tint = tk.withAlpha(g[1], 235);
        l.aero.shadow = tk.rgba(0, 0, 0, 70);
    } else {
        l.aero.sky = pal.look.aero.sky;
        l.aero.glass_tint = pal.look.aero.glass_tint;
        l.aero.shadow = pal.look.aero.shadow;
        l.aero.backdrop = pal.look.aero.backdrop;
        l.aero.shafts = pal.look.aero.shafts;
        l.aero.floaters = pal.look.aero.floaters;
    }
    fixText(t);
}

/// The nearest colour to `c` that has `min`:1 on `bg` (moved toward black or white, whichever reads).
pub fn readable(c: Rgba, bg: Rgba, min: f32) Rgba {
    const white = tk.rgba(255, 255, 255, 255);
    const black = tk.rgba(0, 0, 0, 255);
    return reach(c, if (contrast(white, bg) >= contrast(black, bg)) white else black, &.{bg}, min);
}

/// A colour from hue (0–360), saturation and lightness (0–1): the "your own colours" strips.
pub fn colorAt(h: f32, s: f32, l: f32) Rgba {
    return fromHsl(h / 360, s, l, 255);
}

/// Your own palette from three colours: background, main colour, second colour. `base` gives the
/// clip colours and tool hues. Everything else is derived, and contrast is fixed here: a
/// background in the middle greys moves to where text reads, and every signal colour gets 3:1.
pub fn paletteFrom(base: *const Tokens, bg_in: Rgba, main_in: Rgba, second_in: Rgba) Tokens {
    const white = tk.rgba(255, 255, 255, 255);
    const black = tk.rgba(0, 0, 0, 255);
    const light = contrast(black, bg_in) > contrast(white, bg_in) * 1.15;
    const ink = if (light) black else white;
    const away = if (light) white else black;
    const bg = reach(bg_in | 0xff000000, away, &.{ink}, if (light) 11 else 10);
    const S = struct {
        fn on(c: Rgba, b: Rgba) Rgba {
            return readable(c | 0xff000000, b, 3);
        }
    };
    var t = base.*;
    t.bg_app = tk.mix(bg, black, if (light) 0.08 else 0.3);
    t.surface_panel = bg;
    t.surface_inset = if (light) tk.mix(bg, white, 0.5) else tk.mix(bg, black, 0.45);
    t.surface_raised = tk.mix(bg, ink, 0.07);
    t.surface_hover = tk.mix(bg, ink, 0.14);
    t.area_header = tk.mix(bg, ink, 0.04);
    t.line_divider = tk.mix(bg, black, if (light) 0.25 else 0.55);
    t.line_grid = tk.mix(bg, ink, 0.06);
    t.line_grid_bar = tk.mix(bg, ink, 0.14);
    t.state_hover = tk.withAlpha(ink, 20);
    t.state_pressed = tk.withAlpha(ink, 48);
    t.waveform_body = tk.mix(bg, black, 0.4);
    t.text_primary = tk.mix(ink, bg, 0.08);
    t.text_secondary = tk.mix(ink, bg, 0.28);
    t.text_dim = tk.mix(ink, bg, 0.42);
    t.accent = S.on(main_in, bg);
    t.accent_soft = tk.mix(bg, t.accent, 0.3);
    t.selection_inactive = tk.mix(bg, t.accent, 0.15);
    t.modulation = S.on(second_in, bg);
    t.focus_ring = ink;
    t.automation = S.on(base.automation, bg);
    t.state_play = S.on(base.state_play, bg);
    t.state_record = S.on(base.state_record, bg);
    t.state_warn = S.on(base.state_warn, bg);
    t.text_on_accent = if (contrast(white, t.accent) > contrast(black, t.accent)) white else black;
    t.control_fill = tk.mix(bg, ink, 0.3);
    t.control_well = t.surface_inset;
    t.arrangement_lane = tk.mix(t.bg_app, t.surface_inset, 0.5);
    t.control_text = t.text_primary;
    t.loop_bar = t.accent;
    t.overlay_glass = tk.withAlpha(bg, 184);
    t.overlay_border = tk.withAlpha(ink, 26);
    const l = &t.look;
    l.light = light;
    l.aero.backdrop = .none;
    l.device_body = tk.mix(bg, ink, 0.02);
    l.display_well = t.surface_inset;
    l.device_line = t.line_divider;
    l.device_rim = t.surface_hover;
    l.track_plate = t.surface_raised;
    l.screw = t.line_grid_bar;
    l.ghost = tk.withAlpha(ink, 28);
    for (&l.tool, 0..) |*tc, i| {
        tc.a = S.on(if (i % 3 == 0) t.accent else if (i % 3 == 1) t.modulation else tk.mix(t.accent, t.modulation, 0.5), l.display_well);
        tc.b = tk.mix(l.display_well, tc.a, 0.3);
    }
    for (&t.meter_stops) |*m| m.color = S.on(m.color, l.display_well);
    fixText(&t);
    return t;
}

// ------------------------------------------------------------------ resolving a stack

/// Reads a theme file by id (or null if missing); bytes owned by the caller's allocator.
pub const Reader = struct {
    ctx: ?*const anyopaque = null,
    read: *const fn (ctx: ?*const anyopaque, gpa: std.mem.Allocator, id: []const u8) ?[]u8,
};

pub const Resolved = struct {
    tokens: Tokens,
    /// ids from the theme itself up to (excluding) base
    chain: [max_chain]lk.Name = undefined,
    chain_len: usize = 0,
    warnings: Warnings = .{},
};

pub const Error = error{ ThemeNotFound, BadThemeJson, ExtendsLoop } || std.mem.Allocator.Error;

/// Theme `id` on top of `tokens_json` (bytes of design/tokens.json; "" = built-in defaults).
/// "base" / "" → tokens.json dark; "studio-dark" / "studio-light" resolve even without files.
pub fn resolve(gpa: std.mem.Allocator, tokens_json: []const u8, reader: Reader, id: []const u8) Error!Resolved {
    return resolveWith(gpa, tokens_json, reader, id, null);
}

/// `resolve` plus a live JSON patch (theme-file keys) applied on top of the whole stack.
pub fn resolveWith(gpa: std.mem.Allocator, tokens_json: []const u8, reader: Reader, id: []const u8, overlay: ?[]const u8) Error!Resolved {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Resolved = .{ .tokens = undefined };
    var docs: [max_chain]Obj = undefined;
    var n: usize = 0;
    var variant: ?[]const u8 = null;
    var cur: []const u8 = id;
    var name: []const u8 = id;
    while (cur.len > 0 and !std.mem.eql(u8, cur, "base")) {
        if (n == max_chain) return error.ExtendsLoop;
        for (out.chain[0..n]) |seen| if (std.mem.eql(u8, seen.slice(), cur)) return error.ExtendsLoop;
        const bytes = reader.read(reader.ctx, a, cur) orelse builtin(cur) orelse return error.ThemeNotFound;
        const parsed = std.json.parseFromSliceLeaky(Value, a, bytes, .{}) catch return error.BadThemeJson;
        if (parsed != .object) return error.BadThemeJson;
        docs[n] = parsed.object;
        out.chain[n] = lk.Name.from(cur);
        const meta = obj(parsed.object.get("$theme"));
        if (n == 0) if (meta) |m| if (str(m.get("name"))) |nm| {
            name = nm;
        };
        if (variant == null) if (meta) |m| if (str(m.get("variant"))) |v| {
            variant = v;
        };
        n += 1;
        cur = if (meta) |m| (str(m.get("extends")) orelse "base") else "base";
    }
    out.chain_len = n;
    const var_name = variant orelse "dark";
    const base: Tokens = if (tokens_json.len == 0) tk.defaults() else tk.parse(a, tokens_json, var_name) catch return error.BadThemeJson;
    var t = base;
    t.look.light = std.mem.eql(u8, var_name, "light");
    if (t.look.light) lightLookDefaults(&t);
    var i = n;
    while (i > 0) {
        i -= 1;
        applyFile(&t, docs[i], &out.warnings);
    }
    if (overlay) |ov| if (ov.len > 0) {
        const parsed = std.json.parseFromSliceLeaky(Value, a, ov, .{}) catch return error.BadThemeJson;
        if (parsed != .object) return error.BadThemeJson;
        applyFile(&t, parsed.object, &out.warnings);
    };
    // a rim-framed theme that predates the `skin` key is a Console-family theme
    if (t.look.skin == .studio and t.look.framed()) t.look.skin = .console;
    lockLayout(&t, &base);
    applyTransform(&t);
    fixText(&t); // D196: text reads at 4.5:1 in every look
    t.look.id = lk.Name.from(if (id.len == 0) "base" else id);
    t.look.name = lk.Name.from(name);
    out.tokens = t;
    return out;
}

/// The light variant's look colours, derived from its tokens.
fn lightLookDefaults(t: *Tokens) void {
    t.look.device_body = t.surface_panel;
    t.look.display_well = t.surface_inset;
    t.look.device_line = t.line_divider;
    t.look.device_rim = t.surface_hover;
    t.look.track_plate = t.surface_raised;
    t.look.screw = t.line_grid_bar;
    t.look.ghost = tk.parseHex("#0000001c");
}

/// Studio Dark / Light resolve without their files (fallback when design/themes is missing).
fn builtin(id: []const u8) ?[]u8 {
    if (std.mem.eql(u8, id, "studio-dark")) return @constCast(
        \\{"$theme":{"id":"studio-dark","name":"Studio Dark","extends":"base","variant":"dark"}}
    );
    if (std.mem.eql(u8, id, "studio-light")) return @constCast(
        \\{"$theme":{"id":"studio-light","name":"Studio Light","extends":"base","variant":"light"}}
    );
    return null;
}

// ------------------------------------------------------------------ store: files, hot reload

// directory listing through plain externs too (macOS dirent layout, as in areas_view); the web
// page's opendir returns null, and `list` then reads `<dir>/.index`
const Dir = opaque {};
const Dirent = extern struct { d_ino: u64, d_seekoff: u64, d_reclen: u16, d_namlen: u16, d_type: u8, d_name: [1024]u8 };
extern fn opendir(path: [*:0]const u8) ?*Dir;
extern fn closedir(d: *Dir) c_int;
extern fn readdir(d: *Dir) ?*Dirent;
// plain externs (not std.c): the web build (src/web) has no libc; its page implements these
extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fclose(f: *anyopaque) c_int;
extern fn fread(ptr: [*]u8, size: usize, n: usize, f: *anyopaque) usize;

fn readPath(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    var pb: [1024]u8 = undefined;
    const z = std.fmt.bufPrintZ(&pb, "{s}", .{path}) catch return null;
    const f = fopen(z.ptr, "rb") orelse return null;
    defer _ = fclose(f);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const got = fread(&chunk, 1, chunk.len, f);
        if (got == 0) break;
        list.appendSlice(gpa, chunk[0..got]) catch {
            list.deinit(gpa);
            return null;
        };
        if (list.items.len > 1 << 20) break;
    }
    return list.toOwnedSlice(gpa) catch null;
}

/// Theme files in `<dir>/<id>.json` over `tokens_path`. Polls the chain + tokens.json every
/// `poll_ns` and reloads when their bytes change (hot reload, like D53 panels). A broken edit keeps
/// the previous tokens and records the error.
pub const Store = struct {
    gpa: std.mem.Allocator,
    dir: [512]u8 = undefined,
    dir_len: usize = 0,
    tokens_path: [512]u8 = undefined,
    tokens_len: usize = 0,
    id: lk.Name = lk.Name.from("classic"),
    hash: u64 = 0,
    last_poll: u64 = 0,
    poll_ns: u64 = 300 * std.time.ns_per_ms,
    err: [160]u8 = undefined,
    err_len: usize = 0,
    warnings: Warnings = .{},
    /// Bumped on every successful (re)load.
    generation: u32 = 0,
    chain: [max_chain]lk.Name = undefined,
    chain_len: usize = 0,
    /// Live patch over the current theme (MCP `ui_theme_patch`), owned.
    patch: ?[]u8 = null,

    pub fn deinit(s: *Store) void {
        if (s.patch) |b| s.gpa.free(b);
        s.patch = null;
    }

    /// Replace the live patch ("" / "{}" clears) and re-resolve the current theme.
    pub fn setPatch(s: *Store, json: []const u8) Error!Tokens {
        const old = s.patch;
        const trimmed = std.mem.trim(u8, json, " \t\r\n");
        s.patch = if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "{}")) null else try s.gpa.dupe(u8, trimmed);
        const t = s.loadKeepPatch(s.id.slice()) catch |e| {
            if (s.patch) |b| s.gpa.free(b);
            s.patch = old;
            return e;
        };
        if (old) |b| s.gpa.free(b);
        return t;
    }

    pub fn init(gpa: std.mem.Allocator, tokens_path: []const u8, dir: []const u8) Store {
        var s: Store = .{ .gpa = gpa };
        s.dir_len = @min(dir.len, s.dir.len);
        @memcpy(s.dir[0..s.dir_len], dir[0..s.dir_len]);
        s.tokens_len = @min(tokens_path.len, s.tokens_path.len);
        @memcpy(s.tokens_path[0..s.tokens_len], tokens_path[0..s.tokens_len]);
        return s;
    }

    /// `design/tokens.json` → `design/themes`.
    pub fn defaultDir(tokens_path: []const u8, buf: []u8) []const u8 {
        const d = std.fs.path.dirname(tokens_path) orelse ".";
        return std.fmt.bufPrint(buf, "{s}/themes", .{d}) catch "design/themes";
    }

    fn readerFn(ctx: ?*const anyopaque, gpa: std.mem.Allocator, id: []const u8) ?[]u8 {
        const s: *const Store = @ptrCast(@alignCast(ctx.?));
        for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return null; // ids only, no paths
        var pb: [700]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.json", .{ s.dir[0..s.dir_len], id }) catch return null;
        return readPath(gpa, p);
    }

    fn stackHash(s: *const Store, chain: []const lk.Name) u64 {
        var h = std.hash.Wyhash.init(0x7e3e);
        if (readPath(s.gpa, s.tokens_path[0..s.tokens_len])) |b| {
            h.update(b);
            s.gpa.free(b);
        }
        for (chain) |id| {
            h.update(id.slice());
            if (readerFn(s, s.gpa, id.slice())) |b| {
                h.update(b);
                s.gpa.free(b);
            }
        }
        return h.final();
    }

    /// Resolves `id` from disk; on success it becomes the current theme (and any live patch is
    /// dropped).
    pub fn load(s: *Store, id: []const u8) Error!Tokens {
        const t = try s.loadKeepPatch(id);
        if (s.patch) |b| {
            s.gpa.free(b);
            s.patch = null;
            return s.loadKeepPatch(id);
        }
        return t;
    }

    /// Look `id` in palette `pal` ("" = its own colours) for one panel; the app's look stays.
    pub fn mixOf(s: *Store, id: []const u8, pal: []const u8) Error!Tokens {
        const tj = readPath(s.gpa, s.tokens_path[0..s.tokens_len]);
        defer if (tj) |b| s.gpa.free(b);
        const rd: Reader = .{ .ctx = s, .read = readerFn };
        var r = try resolve(s.gpa, tj orelse "", rd, id);
        if (pal.len > 0 and !std.mem.eql(u8, pal, id)) {
            const q = try resolve(s.gpa, tj orelse "", rd, pal);
            applyPalette(&r.tokens, &q.tokens);
        }
        return r.tokens;
    }

    fn loadKeepPatch(s: *Store, id: []const u8) Error!Tokens {
        const tj = readPath(s.gpa, s.tokens_path[0..s.tokens_len]);
        defer if (tj) |b| s.gpa.free(b);
        const r = resolveWith(s.gpa, tj orelse "", .{ .ctx = s, .read = readerFn }, id, s.patch) catch |e| {
            s.setErr("{s}: {s}", .{ id, @errorName(e) });
            return e;
        };
        s.id = lk.Name.from(id);
        s.chain = r.chain;
        s.chain_len = r.chain_len;
        s.hash = s.stackHash(r.chain[0..r.chain_len]);
        s.err_len = 0;
        s.warnings = r.warnings;
        check(&r.tokens, &s.warnings);
        s.generation +%= 1;
        return r.tokens;
    }

    /// New tokens when a file of the current stack changed since the last load (hot reload).
    pub fn poll(s: *Store, force: bool) ?Tokens {
        const now = core.rt.clockNs(8);
        if (!force and now -% s.last_poll < s.poll_ns) return null;
        s.last_poll = now;
        if (s.chain_len == 0) return null; // nothing loaded from disk yet
        const h0 = s.stackHash(s.chain[0..s.chain_len]);
        if (h0 == s.hash) return null;
        s.hash = h0; // a broken edit is reported once, not every poll
        const tj = readPath(s.gpa, s.tokens_path[0..s.tokens_len]);
        defer if (tj) |b| s.gpa.free(b);
        const r = resolveWith(s.gpa, tj orelse "", .{ .ctx = s, .read = readerFn }, s.id.slice(), s.patch) catch |e| {
            s.setErr("{s}: {s} (keeping the last good version)", .{ s.id.slice(), @errorName(e) });
            return null;
        };
        s.chain = r.chain;
        s.chain_len = r.chain_len;
        s.hash = s.stackHash(r.chain[0..r.chain_len]);
        s.err_len = 0;
        s.warnings = r.warnings;
        check(&r.tokens, &s.warnings);
        s.generation +%= 1;
        return r.tokens;
    }

    fn setErr(s: *Store, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.bufPrint(&s.err, fmt, args) catch s.err[0..];
        s.err_len = m.len;
    }
    pub fn lastError(s: *const Store) []const u8 {
        return s.err[0..s.err_len];
    }

    pub const Entry = struct { id: lk.Name, name: lk.Name };

    /// One listed file name: a theme (`<id>.json` with a "$theme" header) joins `out`.
    fn addListed(s: *const Store, nm: []const u8, out: []Entry, n_: *usize) void {
        var n = n_.*;
        defer n_.* = n;
        if (!std.mem.endsWith(u8, nm, ".json") or nm.len == 0 or nm[0] == '.') return;
        const id = nm[0 .. nm.len - 5];
        var dup = false;
        for (out[0..n]) |e| dup = dup or std.mem.eql(u8, e.id.slice(), id);
        if (dup or n == out.len) return;
        var name = lk.Name.from(id);
        var is_theme = true;
        if (readerFn(s, s.gpa, id)) |b| {
            defer s.gpa.free(b);
            if (std.json.parseFromSlice(Value, s.gpa, b, .{})) |p| {
                defer p.deinit();
                // a JSON file without a "$theme" header is not a theme (e.g. the
                // classic-tuning.json proposal): keep it out of the picker (polish pass)
                is_theme = p.value == .object and obj(p.value.object.get("$theme")) != null;
                if (p.value == .object) if (obj(p.value.object.get("$theme"))) |m| if (str(m.get("name"))) |x| {
                    name = lk.Name.from(x);
                };
            } else |_| {}
        }
        if (!is_theme) return;
        out[n] = .{ .id = lk.Name.from(id), .name = name };
        n += 1;
    }

    /// Theme ids in the folder (plus the built-in Studio pair), sorted, deduplicated.
    pub fn list(s: *const Store, out: []Entry) []Entry {
        var n: usize = 0;
        for ([_][]const u8{ "studio-dark", "studio-light" }) |b| if (n < out.len) {
            out[n] = .{ .id = lk.Name.from(b), .name = lk.Name.from(if (b[7] == 'd') "Studio Dark" else "Studio Light") };
            n += 1;
        };
        var pb: [520]u8 = undefined;
        const dz = std.fmt.bufPrintZ(&pb, "{s}", .{s.dir[0..s.dir_len]}) catch return out[0..n];
        if (opendir(dz.ptr)) |d| {
            defer _ = closedir(d);
            while (readdir(d)) |de| s.addListed(de.d_name[0..de.d_namlen], out, &n);
        } else {
            // no directory listing (the web build): `<dir>/.index`, one file name per line
            var ib: [700]u8 = undefined;
            const ip = std.fmt.bufPrint(&ib, "{s}/.index", .{s.dir[0..s.dir_len]}) catch return out[0..n];
            if (readPath(s.gpa, ip)) |b| {
                defer s.gpa.free(b);
                var lines = std.mem.tokenizeAny(u8, b, "\r\n");
                while (lines.next()) |nm| s.addListed(nm, out, &n);
            }
        }
        std.sort.insertion(Entry, out[0..n], {}, struct {
            fn lt(_: void, x: Entry, y: Entry) bool {
                return std.mem.lessThan(u8, x.name.slice(), y.name.slice());
            }
        }.lt);
        return out[0..n];
    }
};

// ------------------------------------------------------------------ MCP views

/// `ui_theme_list`: [{id, name, current}].
pub fn writeList(s: *const Store, w: *std.json.Stringify) !void {
    var buf: [64]Store.Entry = undefined;
    try w.beginObject();
    try w.objectField("themes");
    try w.beginArray();
    for (s.list(&buf)) |e| try w.write(.{ .id = e.id.slice(), .name = e.name.slice(), .current = std.mem.eql(u8, e.id.slice(), s.id.slice()) });
    try w.endArray();
    try w.objectField("current");
    try w.write(s.id.slice());
    try w.endObject();
}

fn hexStr(buf: *[9]u8, c: Rgba) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ c & 0xff, (c >> 8) & 0xff, (c >> 16) & 0xff }) catch "";
}

/// `ui_theme_get`: the current theme and its resolved look.
pub fn writeInfo(s: *const Store, t: *const Tokens, w: *std.json.Stringify) !void {
    const l = &t.look;
    try w.beginObject();
    try w.objectField("id");
    try w.write(l.id.slice());
    try w.objectField("name");
    try w.write(l.name.slice());
    try w.objectField("chain");
    try w.beginArray();
    for (s.chain[0..s.chain_len]) |c| try w.write(c.slice());
    try w.write("base");
    try w.endArray();
    try w.objectField("dir");
    try w.write(s.dir[0..s.dir_len]);
    try w.objectField("variant");
    try w.write(if (l.light) "light" else "dark");
    try w.objectField("patched");
    try w.write(s.patch != null);
    try w.objectField("error");
    try w.write(s.lastError());
    try w.objectField("warnings");
    try w.beginArray();
    for (0..s.warnings.n) |i| try w.write(s.warnings.get(i));
    try w.endArray();
    try w.objectField("look");
    try w.write(.{
        .skin = @tagName(l.skin),
        .framed = l.framed(),
        .tab = @tagName(l.control.tab),
        .well = @tagName(l.viz.well),
        .knob = @tagName(l.control.knob),
        .meter = @tagName(l.control.meter),
        .handle = @tagName(l.control.handle),
        .numerals = @tagName(l.type.numerals),
        .case = @tagName(l.type.label_case),
        .spectrum = @tagName(l.viz.spectrum),
        .waveform = @tagName(l.viz.waveform),
        .gr = @tagName(l.viz.gr),
        .curve = @tagName(l.viz.curve),
        .glow = l.glow,
        .density = l.density,
        .transform = l.transform,
    });
    try w.objectField("tools");
    try w.beginObject();
    inline for (@typeInfo(lk.Tool).@"enum".fields) |f| {
        var b: [9]u8 = undefined;
        try w.objectField(f.name);
        try w.write(hexStr(&b, l.tool[f.value].a));
    }
    try w.endObject();
    var b1: [9]u8 = undefined;
    var b2: [9]u8 = undefined;
    var b3: [9]u8 = undefined;
    try w.objectField("colors");
    try w.write(.{ .@"bg.app" = hexStr(&b1, t.bg_app), .accent = hexStr(&b2, t.accent), .@"device.body" = hexStr(&b3, l.device_body) });
    try w.endObject();
}

// ------------------------------------------------------------------ tests

const TestFiles = struct {
    files: []const struct { []const u8, []const u8 },
    fn read(ctx: ?*const anyopaque, gpa: std.mem.Allocator, id: []const u8) ?[]u8 {
        const s: *const TestFiles = @ptrCast(@alignCast(ctx.?));
        for (s.files) |f| if (std.mem.eql(u8, f[0], id)) return gpa.dupe(u8, f[1]) catch null;
        return null;
    }
};

test "resolve: extends stack, per-key inheritance, layout lock, qualifiers" {
    const files = TestFiles{ .files = &.{
        .{
            "parent",
            \\{"$theme":{"name":"Parent","extends":"studio-dark"},
            \\ "color":{"bg.app":"#010203","device.body":"#0b1420"},
            \\ "tool":{"eq":"#22e4ff"},
            \\ "shape":{"device":{"corner":"chamfer","size":12,"frame":"rim","stroke":3,"screws":true}},
            \\ "control":{"knob":"dial","ticks":30},"viz":{"spectrum":"cells","cell":[7,6]},"glow":1}
        },
        .{
            "child",
            \\{"$theme":{"name":"Child","extends":"parent"},
            \\ "color":{"accent":"#ff0000"},
            \\ "shape":{"device[limiter]":{"corner":["chamfer","square","chamfer","square"],"size":[12,0,12,0]}},
            \\ "type":{"numerals":"seg7","size":{"sm":30}},
            \\ "bogus":1}
        },
    } };
    const r = try resolve(std.testing.allocator, "", .{ .ctx = &files, .read = TestFiles.read }, "child");
    const t = r.tokens;
    try std.testing.expectEqual(@as(usize, 3), r.chain_len); // child, parent, studio-dark (built-in)
    try std.testing.expectEqualStrings("Child", t.look.name.slice());
    try std.testing.expectEqual(tk.parseHex("#010203"), t.bg_app); // from parent
    try std.testing.expectEqual(tk.parseHex("#ff0000"), t.accent); // from child
    try std.testing.expectEqual(tk.parseHex("#22e4ff"), t.look.neon(.eq));
    try std.testing.expect(t.look.framed());
    try std.testing.expectEqual(lk.KnobStyle.dial, t.look.control.knob);
    try std.testing.expectEqual(lk.VizStyle.cells, t.look.viz.spectrum);
    try std.testing.expectEqual(@as(f32, 7), t.look.viz.cell[0]);
    try std.testing.expectEqual(lk.Numerals.seg7, t.look.type.numerals);
    const lim = t.look.deviceShape(.limiter);
    try std.testing.expectEqual(prim.Corner.square, lim.corner[1]);
    try std.testing.expectEqual(@as(f32, 3), lim.stroke); // inherited from device
    try std.testing.expect(lim.screws);
    try std.testing.expectEqual(prim.Corner.chamfer, t.look.deviceShape(.eq).corner[1]); // unqualified tools: device shape
    // layout cannot change; unknown keys and font sizes warn
    try std.testing.expectEqual(tk.defaults().font_sm, t.font_sm);
    var saw_bogus = false;
    for (0..r.warnings.n) |i| saw_bogus = saw_bogus or std.mem.indexOf(u8, r.warnings.get(i), "bogus") != null;
    try std.testing.expect(saw_bogus);
}

test "resolve: loops, missing themes, studio built-ins, light variant" {
    const files = TestFiles{ .files = &.{
        .{ "a", "{\"$theme\":{\"extends\":\"b\"}}" },
        .{ "b", "{\"$theme\":{\"extends\":\"a\"}}" },
        .{ "bad", "{not json" },
    } };
    const rd: Reader = .{ .ctx = &files, .read = TestFiles.read };
    try std.testing.expectError(error.ExtendsLoop, resolve(std.testing.allocator, "", rd, "a"));
    try std.testing.expectError(error.ThemeNotFound, resolve(std.testing.allocator, "", rd, "nope"));
    try std.testing.expectError(error.BadThemeJson, resolve(std.testing.allocator, "", rd, "bad"));
    const sd = try resolve(std.testing.allocator, "", rd, "studio-dark");
    try std.testing.expect(!sd.tokens.look.framed());
    try std.testing.expectEqual(tk.defaults().bg_app, sd.tokens.bg_app);
    const js =
        \\{"themes":{"dark":{"color":{"bg.app":{"value":"#111111"}}},"light":{"color":{"bg.app":{"value":"#eeeeee"}}}}}
    ;
    const sl = try resolve(std.testing.allocator, js, rd, "studio-light");
    try std.testing.expectEqual(tk.parseHex("#eeeeee"), sl.tokens.bg_app);
    try std.testing.expect(sl.tokens.look.light);
}

test "A52 transform: hue rotation, saturation, contrast" {
    const red = tk.parseHex("#ff0000");
    try std.testing.expectEqual(tk.parseHex("#00ff00"), transformColor(red, .{ .hue = 120 }));
    const grey = transformColor(red, .{ .saturation = 0 });
    try std.testing.expectEqual(grey & 0xff, (grey >> 8) & 0xff);
    const mid = transformColor(tk.parseHex("#808080"), .{ .contrast = 3 });
    try std.testing.expect(@abs(@as(i32, @intCast(mid & 0xff)) - 0x80) <= 2); // mid grey stays put
    try std.testing.expectEqual(tk.parseHex("#ffffff"), transformColor(tk.parseHex("#c0c0c0"), .{ .contrast = 3 }));
    var t = tk.defaults();
    t.look.transform = .{ .hue = 180 };
    const before = t.accent;
    applyTransform(&t);
    try std.testing.expect(t.accent != before);
    try std.testing.expectEqual(tk.defaults().track_h, t.track_h);
}

test "guard rails flag low contrast and clashing semantic colours" {
    var t = tk.defaults();
    t.text_primary = t.bg_app;
    t.focus_ring = t.accent;
    var w: Warnings = .{};
    check(&t, &w);
    try std.testing.expect(w.n >= 2);
    try std.testing.expect(contrast(tk.parseHex("#ffffff"), tk.parseHex("#000000")) > 20.9);
    try std.testing.expect(deltaE(tk.parseHex("#ff0000"), tk.parseHex("#ff0000")) < 0.01);
}

fn writeTestFile(path: [:0]const u8, bytes: []const u8) !void {
    const f = std.c.fopen(path.ptr, "wb") orelse return error.Open;
    defer _ = std.c.fclose(f);
    if (std.c.fwrite(bytes.ptr, 1, bytes.len, f) != bytes.len) return error.Write;
}

test "Store: loads from a folder, lists, hot-reloads on change, keeps the last good version" {
    var db: [128]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&db, "/tmp/3daw-theme-test-{d}", .{core.rt.pid()});
    _ = std.c.mkdir(dir.ptr, 0o755);
    var pb: [256]u8 = undefined;
    const tj = try std.fmt.bufPrintZ(&pb, "{s}/tokens.json", .{dir});
    var pb2: [256]u8 = undefined;
    const themes = try std.fmt.bufPrintZ(&pb2, "{s}/themes", .{dir});
    _ = std.c.mkdir(themes.ptr, 0o755);
    var pb3: [256]u8 = undefined;
    const neon = try std.fmt.bufPrintZ(&pb3, "{s}/neon.json", .{themes});
    defer {
        _ = std.c.unlink(neon.ptr);
        _ = std.c.unlink(tj.ptr);
        _ = std.c.rmdir(themes.ptr);
        _ = std.c.rmdir(dir.ptr);
    }
    try writeTestFile(tj, "{\"themes\":{\"dark\":{\"color\":{\"bg.app\":\"#101010\"}}}}");
    try writeTestFile(neon, "{\"$theme\":{\"name\":\"Neon\"},\"color\":{\"accent\":\"#00ff00\"}}");
    var s = Store.init(std.testing.allocator, tj, Store.defaultDir(tj, &db));
    const t = try s.load("neon");
    try std.testing.expectEqual(tk.parseHex("#00ff00"), t.accent);
    try std.testing.expectEqual(tk.parseHex("#101010"), t.bg_app);
    try std.testing.expect(s.poll(true) == null); // unchanged
    var buf: [8]Store.Entry = undefined;
    const l = s.list(&buf);
    try std.testing.expectEqual(@as(usize, 3), l.len); // Neon + the Studio pair
    try std.testing.expectEqualStrings("Neon", l[0].name.slice());
    try writeTestFile(neon, "{\"$theme\":{\"name\":\"Neon\"},\"color\":{\"accent\":\"#0000ff\"}}");
    const t2 = s.poll(true) orelse return error.NoReload;
    try std.testing.expectEqual(tk.parseHex("#0000ff"), t2.accent);
    try writeTestFile(neon, "{broken");
    try std.testing.expect(s.poll(true) == null);
    try std.testing.expect(s.lastError().len > 0);
    try std.testing.expectError(error.ThemeNotFound, s.load("../etc/passwd"));
    try std.testing.expectEqualStrings("neon", s.id.slice()); // a failed load keeps the theme
}

test "shipped themes resolve and Console is framed" {
    var s = Store.init(std.testing.allocator, "design/tokens.json", "design/themes");
    const c = s.load("console") catch |e| {
        if (e == error.ThemeNotFound) return error.SkipZigTest; // run from another cwd
        return e;
    };
    try std.testing.expect(c.look.framed());
    try std.testing.expectEqualStrings("Console", c.look.name.slice());
    try std.testing.expectEqual(lk.Numerals.seg7, c.look.type.numerals);
    try std.testing.expect(c.look.glow > 0);
    for (0..s.warnings.n) |i| std.debug.print("  console theme check: {s}\n", .{s.warnings.get(i)});
    const d = try s.load("studio-dark");
    try std.testing.expect(!d.look.framed());
    const base_warnings = s.warnings.n; // tokens.json's own pairs (accent/warn, automation/record)
    // D77 default: Classic = Studio Dark on R18's Live 12 ladder, unframed, passes the guard rails
    const cl = try s.load("classic");
    try std.testing.expect(!cl.look.framed());
    try std.testing.expectEqualStrings("Classic", cl.look.name.slice());
    try std.testing.expectEqual(tk.parseHex("#35373a"), cl.surface_panel);
    try std.testing.expect(s.warnings.n <= base_warnings); // Classic adds no guard-rail failures
    try std.testing.expectEqual(lk.Skin.console, c.look.skin);
    try std.testing.expectEqual(lk.Skin.studio, cl.look.skin);
    // the R14 / D64 built-in looks: each its own skin, none adds guard-rail failures, and none
    // changes layout (lockLayout; the full render check is in theme_test.zig)
    for ([_][]const u8{ "terminal", "field", "minimal" }) |id| {
        const x = s.load(id) catch |e| {
            if (e == error.ThemeNotFound) continue; // a look not built yet
            return e;
        };
        try std.testing.expectEqualStrings(id, @tagName(x.look.skin));
        for (0..s.warnings.n) |i| std.debug.print("  {s} theme check: {s}\n", .{ id, s.warnings.get(i) });
        try std.testing.expect(s.warnings.n <= base_warnings);
        try std.testing.expectEqual(d.track_h, x.track_h);
    }
    const l = try s.load("studio-light");
    try std.testing.expect(l.look.light);
    try std.testing.expect(theme_contrastOk(&l));
}

fn theme_contrastOk(t: *const Tokens) bool {
    return contrast(t.text_primary, t.bg_app) >= 4.5;
}

fn hasWarning(w: *const Warnings, needle: []const u8) bool {
    for (0..w.n) |i| if (std.mem.indexOf(u8, w.get(i), needle) != null) return true;
    return false;
}

test "polish: guard measures translucent surfaces over the ground and the Aero glass" {
    var t = tk.defaults();
    // a faint white panel over a dark ground reads dark: no warning from its raw colour
    t.surface_panel = tk.parseHex("#ffffff10");
    var w: Warnings = .{};
    check(&t, &w);
    try std.testing.expect(!hasWarning(&w, "surface.panel"));
    // white text on light Aero glass is flagged where it sits
    t.look.aero.backdrop = .lagoon;
    t.look.aero.glass = 1;
    t.look.aero.glass_tint = tk.parseHex("#c4f2ffe0");
    t.surface_raised = tk.parseHex("#ffffff26");
    t.text_primary = tk.parseHex("#f2fbff");
    var w2: Warnings = .{};
    check(&t, &w2);
    try std.testing.expect(hasWarning(&w2, "text.primary on surface.raised"));
    const g = over(tk.parseHex("#ffffff80"), tk.parseHex("#000000"));
    try std.testing.expect(((g & 0xff) >= 0x7f and (g & 0xff) <= 0x81) and (g >> 24) == 0xff);
}

test "polish: shipped Alien Studio moods keep text.primary readable on their glass" {
    var s = Store.init(std.testing.allocator, "design/tokens.json", "design/themes");
    for ([_][]const u8{ "alien-studio", "alien-studio-daylight", "alien-studio-abyss" }) |id| {
        _ = s.load(id) catch |e| {
            if (e == error.ThemeNotFound) return error.SkipZigTest;
            return e;
        };
        for (0..s.warnings.n) |i| if (std.mem.startsWith(u8, s.warnings.get(i), "text.primary on")) {
            std.debug.print("{s}: {s}\n", .{ id, s.warnings.get(i) });
            return error.LowContrast;
        };
    }
}

test "polish-2: 3die Paper Data: tool colours read on its white wells, clip titles on pale clips" {
    var s = Store.init(std.testing.allocator, "design/tokens.json", "design/themes");
    const t = s.load("3die-paper") catch |e| {
        if (e == error.ThemeNotFound) return error.SkipZigTest;
        return e;
    };
    for (0..s.warnings.n) |i| try std.testing.expect(!std.mem.startsWith(u8, s.warnings.get(i), "tool "));
    const skin = @import("skin.zig");
    const l = &t.look;
    for (t.clip_colors) |col| {
        const fill = tk.mix(col, l.display_well, 1 - l.clip_tint);
        const under = tk.mix(fill, col, 40.0 / 255.0);
        try std.testing.expect(contrast(skin.legibleAt(&t, col, under, 4.5), under) >= 4.5);
    }
}

/// D95 theme experiments: the looks offered next to the existing ones (Layouts ▸ Looks).
pub const experiments = [_][]const u8{ "soft-console", "soft-console-light", "arcade", "warm-paper", "nocturne" };

test "D95: theme experiments are readable: text AA on every surface, meters and tool colours 3:1, semantics apart" {
    var s = Store.init(std.testing.allocator, "design/tokens.json", "design/themes");
    for (experiments) |id| {
        const t = s.load(id) catch |e| {
            if (e == error.ThemeNotFound) return error.SkipZigTest;
            return e;
        };
        for (0..s.warnings.n) |i| {
            std.debug.print("{s}: {s}\n", .{ id, s.warnings.get(i) });
            return error.ThemeWarning;
        }
        const app = over(t.bg_app, tk.rgba(0, 0, 0, 255));
        const grounds = [_]Rgba{ app, over(t.surface_panel, app), over(t.area_header, app), over(t.surface_raised, app), over(t.look.device_body, app) };
        for ([_]Rgba{ t.text_primary, t.text_secondary, t.text_dim }) |txt| for (grounds) |g|
            try std.testing.expect(contrast(txt, g) >= 4.5);
        try std.testing.expect(contrast(t.text_on_accent, t.accent) >= 4.5);
        const inset = over(t.surface_inset, app);
        for (t.meter_stops) |m| try std.testing.expect(contrast(m.color, inset) >= 3);
        try std.testing.expect(t.radius_sm >= 5 and t.radius_md >= 8); // rounded
    }
}

test "D95: a theme's meter key recolours the meter stops and keeps their dB points" {
    var s = Store.init(std.testing.allocator, "design/tokens.json", "design/themes");
    const t = s.load("arcade") catch |e| {
        if (e == error.ThemeNotFound) return error.SkipZigTest;
        return e;
    };
    try std.testing.expectEqual(tk.parseHex("#ff3d6e"), t.meter_stops[3].color);
    try std.testing.expectEqual(@as(f32, -6), t.meter_stops[2].db);
}

test "polish: the theme list skips JSON files that are not themes" {
    var s = Store.init(std.testing.allocator, "design/tokens.json", "design/themes");
    var buf: [64]Store.Entry = undefined;
    for (s.list(&buf)) |e| try std.testing.expect(!std.mem.eql(u8, e.id.slice(), "classic-tuning"));
}

test "ink on any fill holds 4.5:1: clips, keys, buttons, with and without a look's own ink" {
    var x: u32 = 0;
    while (x < 512) : (x += 1) {
        const bg = tk.rgba(@intCast((x & 7) * 36), @intCast((x >> 3 & 7) * 36), @intCast((x >> 6 & 7) * 36), 255);
        try std.testing.expect(contrast(titleInk(bg), bg) >= 4.5);
        try std.testing.expect(contrast(bw(bg), bg) >= 4.5);
        for ([_]Rgba{ 0, tk.rgba(0, 0, 0, 255), tk.rgba(255, 255, 255, 255) }) |own| {
            const t: Tokens = .{ .text_on_accent = own };
            try std.testing.expect(contrast(inkOn(&t, bg), bg) >= 4.5);
        }
    }
}
