//! Draw list: 64-byte GPU instances, one pipeline, one instanced draw per frame (R4).
//! Pure: the emitter only fills an array; the GPU layer uploads it.
const std = @import("std");
const tk = @import("tokens.zig");

pub const Kind = enum(u32) {
    rect = 0,
    glyph = 1,
    audio_clip = 2,
    audio_rainbow = 3,
    audio_band3 = 4,
    audio_spectrogram = 5,
    triangle = 6, // right-pointing, fills the rect (play icon)
    segment = 7, // EQ v2: anti-aliased thick line
    vfade = 8, // EQ v2: alpha fades top → bottom
    // R14 §6 (theme system): see `prim.zig` for the packing of the high `kind` bits.
    shape = 9, // rect SDF v2: per-corner square/round/chamfer, stroke-only, materials, glow
    plot = 10, // AA polyline / fill / cells / dots from per-frame plot data (one quad per curve)
    arc = 11, // ring/arc segment or tick ring (dials), round caps, glow
    iso = 13, // D107/D108: 3MAGIC isometric pixel prism per tile element (magic_ui.zig)
    orb = 12, // D78: glass sphere filled with glowing liquid (level, tilt, waveform, strata, bubbles)
    /// R22: Liquid Glass shape refracting what was drawn before it (glass.zig packs the fields:
    /// uv = (shape half w, half h, px per pt, morph), radius = corner px, color = tint,
    /// extra = profile + 16·shadow flag). See docs/research/R22-liquid-glass.md.
    glass = 14,
};

/// Low 8 bits of `Instance.kind` are the `Kind`; the rest are per-kind flags (prim.zig).
pub fn kindOf(k: u32) Kind {
    return @enumFromInt(k & 0xff);
}

pub const Instance = extern struct {
    rect: [4]f32, // x, y, w, h physical px
    uv: [4]f32, // glyph uv · audio: slice0, slice1, level base, level length
    clip: [4]f32, // x0, y0, x1, y1 physical px
    color: u32,
    kind: u32,
    radius: f32,
    extra: f32 = 0, // audio: waveform alpha
};
comptime {
    std.debug.assert(@sizeOf(Instance) == 64);
}

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    pub fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
    pub fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }
};

pub fn lumOf(c: tk.Rgba) f32 {
    return (0.2126 * @as(f32, @floatFromInt(c & 255)) + 0.7152 * @as(f32, @floatFromInt((c >> 8) & 255)) + 0.0722 * @as(f32, @floatFromInt((c >> 16) & 255))) / 255;
}

/// Dark backing under light text, light under dark.
pub fn backingVariant(text: tk.Rgba) u32 {
    return if (lumOf(text) > 0.5) backing_dark else backing_light;
}

/// A D187 text backing: core rect x0..x1, y0..y1 (px), feathered by `feather` px.
pub fn backingInstance(x0: f32, y0: f32, x1: f32, y1: f32, feather: f32, variant: u32, text: tk.Rgba, s: f32) Instance {
    return .{
        .rect = .{ x0 - feather, y0 - feather, x1 - x0 + 2 * feather, y1 - y0 + 2 * feather },
        .uv = .{ (x1 - x0) / 2, (y1 - y0) / 2, s, feather },
        .clip = .{ 0, 0, 1e9, 1e9 },
        .color = text, // the shader's contrast target
        .kind = @intFromEnum(Kind.glass) | pane_flag,
        .radius = @min((y1 - y0) / 2, 5 * s),
        .extra = @floatFromInt(variant),
    };
}

pub const Glyph = struct { x0: f32, y0: f32, x1: f32, y1: f32, u0: f32, v0: f32, u1: f32, v1: f32 };

pub const Face = enum(u8) { sm = 0, xs_medium = 1, micro = 2, xl = 3 };

/// Next code point of UTF-8 `s` at `i.*` (advances `i`); an invalid byte is returned as itself.
pub fn nextCp(s: []const u8, i: *usize) u21 {
    const b = s[i.*];
    const n = std.unicode.utf8ByteSequenceLength(b) catch {
        i.* += 1;
        return b;
    };
    if (i.* + n > s.len) {
        i.* += 1;
        return b;
    }
    const cp = std.unicode.utf8Decode(s[i.* .. i.* + n]) catch {
        i.* += 1;
        return b;
    };
    i.* += n;
    return cp;
}

/// Text backend. The real one is the stb atlas (text.zig); headless tests use none
/// (measure ≈ 0.55 em per char, no glyph quads).
pub const Glyphs = struct {
    ctx: *const anyopaque,
    /// Advances `x` (physical px); returns the quad unless the glyph is blank.
    glyph: *const fn (ctx: *const anyopaque, face: Face, cp: u21, x: *f32, y: f32) ?Glyph,
    /// Face size in points (for approximate metrics).
    size_pt: *const fn (ctx: *const anyopaque, face: Face) f32,
};

/// Samples of every `Kind.plot` in this frame, uploaded once per frame (GPU binding 6).
pub const PlotData = struct {
    buf: []f32,
    n: usize = 0,
    pub fn reset(p: *PlotData) void {
        p.n = 0;
    }
    pub fn slice(p: *const PlotData) []const f32 {
        return p.buf[0..p.n];
    }
    /// Reserves `len` floats; null when the frame's budget is spent.
    pub fn alloc(p: *PlotData, len: usize) ?struct { off: usize, s: []f32 } {
        if (p.n + len > p.buf.len) return null;
        const off = p.n;
        p.n += len;
        return .{ .off = off, .s = p.buf[off..p.n] };
    }
};

/// D123: which slider knob is glass this frame, and how far (0…1 each).
pub const GlassKnob = struct { rect: Rect = .{}, grow: f32 = 0, glass: f32 = 0 };

/// D187 floating glass (float_glass.zig, aero_pane.wgsl): Kind.glass with this bit is a pane or
/// a text backing; `extra` = variant (low 4 bits) + edge style (bits 4-5).
pub const pane_flag: u32 = 1 << 24;
pub const backing_dark: u32 = 5; // under light text: veils the backdrop dark until 4.5:1
pub const backing_light: u32 = 6; // under dark text: veils it light
/// Alien Studio Frutiger Aero bubble-rect flags on Kind.rect (ui.wgsl `aeroBubbleRect`).
pub const aero_bubble_flag: u32 = 1 << 16;
pub const aero_panel_flag: u32 = 1 << 17;

pub const GlassPane = struct {
    idx: usize, // the pane's instance index in `out`
    rect: [4]f32, // its shape, px (x0, y0, x1, y1)
    backs: u16 = 0,
};

pub const Emitter = struct {
    out: []Instance,
    n: usize = 0,
    s: f32, // points → px
    /// Text scale (D164 round 2): a panel drawn at a design size and scaled to fit sets `s` to
    /// s·k and this to k, so glyphs (rasterised at the atlas size) shrink with everything else.
    ts: f32 = 1,
    glyphs: ?Glyphs = null,
    face_pt: [4]f32 = .{ 11, 10, 9, 18 },
    /// Per-frame plot samples (Kind.plot reads them from GPU storage); null = plots are skipped.
    plot_data: ?*PlotData = null,
    /// An outer clip (px) every primitive is also cut to: for a custom painter that clips to its
    /// own rect and would otherwise ignore the area's (the EQ display; polish-3). null = none.
    bound: ?[4]f32 = null,
    /// D123: the slider knob being dragged (or still turning back to white), so a slider drawn
    /// in exactly this rect draws its knob as the glass bubble (glass_slider.zig).
    glass_knob: GlassKnob = .{},
    /// D187: the floating glass pane being drawn (float_glass.zig). Text whose run lies inside it
    /// gets a soft contrast backing, inserted right after the pane so it joins the pane's glass run.
    glass_pane: ?GlassPane = null,
    /// Alien Studio Frutiger Aero: every non-hairline rect upgrades to circular bubble radii with
    /// curved-dome Fresnel / meniscus / caustic light physics in ui.wgsl.
    aero_bubbles: bool = false,

    pub fn px(e: *const Emitter, r: Rect) [4]f32 {
        return .{ r.x * e.s, r.y * e.s, (r.x + r.w) * e.s, (r.y + r.h) * e.s };
    }

    pub fn push(e: *Emitter, inst: Instance) void {
        if (e.n >= e.out.len) return;
        e.out[e.n] = inst;
        if (e.bound) |b| {
            const c = &e.out[e.n].clip;
            c.* = .{ @max(c[0], b[0]), @max(c[1], b[1]), @min(c[2], b[2]), @min(c[3], b[3]) };
        }
        e.n += 1;
    }

    pub fn rect(e: *Emitter, r: Rect, color: tk.Rgba, radius: f32, clip: Rect) void {
        if (r.w <= 0 or r.h <= 0) return;
        var kind: u32 = @intFromEnum(Kind.rect);
        var rad = radius;
        if (e.aero_bubbles) {
            const mn = @min(r.w, r.h);
            const alpha = color >> 24;
            if (mn >= 6 and alpha >= 16) {
                if (mn <= 46) {
                    // Controls, value fields, buttons, pills, clips, headers: full circular bubble capsule
                    rad = mn * 0.5;
                    kind |= aero_bubble_flag;
                } else {
                    // Larger panels/containers: smooth generous glass bubble radius with gentle sheen
                    rad = @max(radius, @min(22.0, mn * 0.25));
                    kind |= aero_bubble_flag | aero_panel_flag;
                }
            }
        }
        e.push(.{ .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s }, .uv = @splat(0), .clip = e.px(clip), .color = color, .kind = kind, .radius = rad * e.s });
    }

    pub fn triangle(e: *Emitter, r: Rect, color: tk.Rgba, clip: Rect) void {
        e.push(.{ .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s }, .uv = @splat(0), .clip = e.px(clip), .color = color, .kind = @intFromEnum(Kind.triangle), .radius = 0 });
    }

    /// Anti-aliased line from (x0, y0) to (x1, y1), `width` points thick (EQ v2 curves).
    pub fn segment(e: *Emitter, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, color: tk.Rgba, clip: Rect) void {
        const h = width * 0.5 + 1;
        const r: Rect = .{ .x = @min(x0, x1) - h, .y = @min(y0, y1) - h, .w = @abs(x1 - x0) + 2 * h, .h = @abs(y1 - y0) + 2 * h };
        e.push(.{ .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s }, .uv = .{ x0 * e.s, y0 * e.s, x1 * e.s, y1 * e.s }, .clip = e.px(clip), .color = color, .kind = @intFromEnum(Kind.segment), .radius = width * 0.5 * e.s });
    }

    /// A rect whose alpha fades from `color` at the top to `bottom_alpha` × that at the bottom.
    pub fn vfade(e: *Emitter, r: Rect, color: tk.Rgba, bottom_alpha: f32, clip: Rect) void {
        if (r.w <= 0 or r.h <= 0) return;
        e.push(.{ .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s }, .uv = @splat(0), .clip = e.px(clip), .color = color, .kind = @intFromEnum(Kind.vfade), .radius = 0, .extra = bottom_alpha });
    }

    pub fn audio(e: *Emitter, r: Rect, prm: [4]f32, clip: Rect, color: tk.Rgba, kind: Kind, alpha: f32) void {
        e.push(.{ .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s }, .uv = prm, .clip = e.px(clip), .color = color, .kind = @intFromEnum(kind), .radius = 0, .extra = alpha });
    }

    /// Text width in points.
    pub fn measure(e: *const Emitter, face: Face, s: []const u8) f32 {
        if (e.glyphs) |g| {
            var x: f32 = 0;
            var i: usize = 0;
            while (i < s.len) _ = g.glyph(g.ctx, face, nextCp(s, &i), &x, 0);
            return x * e.ts / e.s;
        }
        const n = std.unicode.utf8CountCodepoints(s) catch s.len;
        return @as(f32, @floatFromInt(n)) * e.face_pt[@intFromEnum(face)] * 0.55;
    }

    /// Draws `s` with its baseline at `baseline` (points).
    pub fn text(e: *Emitter, face: Face, s: []const u8, x_pt: f32, baseline: f32, color: tk.Rgba, clip: Rect) void {
        const g = e.glyphs orelse return;
        const c = e.px(clip);
        var x = @round(x_pt * e.s);
        const y = @round(baseline * e.s);
        var i: usize = 0;
        if (e.ts != 1) {
            // scaled: lay the glyphs out at atlas size from 0, then scale them about the origin
            const x0 = x_pt * e.s;
            const y0 = baseline * e.s;
            var lx: f32 = 0;
            while (i < s.len) {
                if (x0 + lx * e.ts > c[2]) break;
                const q = g.glyph(g.ctx, face, nextCp(s, &i), &lx, 0) orelse continue;
                e.push(.{ .rect = .{ x0 + q.x0 * e.ts, y0 + q.y0 * e.ts, (q.x1 - q.x0) * e.ts, (q.y1 - q.y0) * e.ts }, .uv = .{ q.u0, q.v0, q.u1, q.v1 }, .clip = c, .color = color, .kind = @intFromEnum(Kind.glyph), .radius = 0 });
            }
            return;
        }
        while (i < s.len) {
            if (x > c[2]) break;
            const q = g.glyph(g.ctx, face, nextCp(s, &i), &x, y) orelse continue;
            e.push(.{ .rect = .{ q.x0, q.y0, q.x1 - q.x0, q.y1 - q.y0 }, .uv = .{ q.u0, q.v0, q.u1, q.v1 }, .clip = c, .color = color, .kind = @intFromEnum(Kind.glyph), .radius = 0 });
        }
        if (e.glass_pane != null) e.textBacking(face, @round(x_pt * e.s), @min(x, c[2]), y, color);
    }

    /// D187: a soft backing under a text run inside the current glass pane. Runs on the same row
    /// that touch or nearly touch merge into one backing; at most 96 per pane.
    pub fn textBacking(e: *Emitter, face: Face, x0: f32, x1: f32, base: f32, color: tk.Rgba) void {
        const gp = if (e.glass_pane) |*g| g else return;
        if (x1 <= x0) return;
        const fp = e.face_pt[@intFromEnum(face)] * e.s;
        const pad = 3 * e.s;
        const feather = 6 * e.s;
        const b = [4]f32{ x0 - pad, base - fp * 0.92 - pad, x1 + pad, base + fp * 0.28 + pad };
        const cy = (b[1] + b[3]) / 2;
        if (cy < gp.rect[1] or cy > gp.rect[3] or b[0] > gp.rect[2] or b[2] < gp.rect[0]) return;
        const r = [4]f32{ @max(b[0], gp.rect[0]), @max(b[1], gp.rect[1]), @min(b[2], gp.rect[2]), @min(b[3], gp.rect[3]) };
        const lum = lumOf(color);
        const variant = backingVariant(color);
        // merge with the previous backing on the same row
        if (gp.backs > 0) {
            const prev = &e.out[gp.idx + gp.backs];
            const p0 = prev.rect[0] + feather;
            const p1 = prev.rect[0] + prev.rect[2] - feather;
            const py0 = prev.rect[1] + feather;
            const py1 = prev.rect[1] + prev.rect[3] - feather;
            if (@as(u32, @intFromFloat(prev.extra)) == variant and @abs((py0 + py1) / 2 - cy) < fp * 0.4 and r[0] < p1 + 14 * e.s and r[2] > p0 - 14 * e.s) {
                const n0 = @min(p0, r[0]);
                const n1 = @max(p1, r[2]);
                const m0 = @min(py0, r[1]);
                const m1 = @max(py1, r[3]);
                // keep the harder contrast target: the dimmer light text, the brighter dark text
                const pc = prev.color;
                const keep = if (variant == backing_dark) (if (lumOf(pc) < lum) pc else color) else (if (lumOf(pc) > lum) pc else color);
                prev.* = backingInstance(n0, m0, n1, m1, feather, variant, keep, e.s);
                return;
            }
        }
        if (gp.backs >= 96 or e.n >= e.out.len) return;
        const at = gp.idx + 1 + gp.backs;
        if (at > e.n) return;
        std.mem.copyBackwards(Instance, e.out[at + 1 .. e.n + 1], e.out[at..e.n]);
        e.out[at] = backingInstance(r[0], r[1], r[2], r[3], feather, variant, color, e.s);
        e.n += 1;
        gp.backs += 1;
    }
};

test "nextCp: UTF-8 code points, invalid bytes pass through one at a time" {
    const s = "a∞č\xff";
    var i: usize = 0;
    try std.testing.expectEqual(@as(u21, 'a'), nextCp(s, &i));
    try std.testing.expectEqual(@as(u21, 0x221E), nextCp(s, &i));
    try std.testing.expectEqual(@as(u21, 0x010D), nextCp(s, &i));
    try std.testing.expectEqual(@as(u21, 0xff), nextCp(s, &i));
    try std.testing.expectEqual(s.len, i);
}

test "Emitter.bound cuts every primitive's clip to the outer bound (polish-3)" {
    var buf: [4]Instance = undefined;
    var e: Emitter = .{ .out = &buf, .s = 2 };
    e.bound = e.px(.{ .x = 0, .y = 0, .w = 50, .h = 50 });
    e.rect(.{ .x = 10, .y = 10, .w = 80, .h = 80 }, 0xffffffff, 0, .{ .x = 0, .y = 0, .w = 100, .h = 100 });
    e.bound = null;
    e.rect(.{ .x = 10, .y = 10, .w = 80, .h = 80 }, 0xffffffff, 0, .{ .x = 0, .y = 0, .w = 100, .h = 100 });
    try std.testing.expectEqual([4]f32{ 0, 0, 100, 100 }, buf[0].clip);
    try std.testing.expectEqual([4]f32{ 0, 0, 200, 200 }, buf[1].clip);
}
