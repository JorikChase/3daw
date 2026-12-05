//! Glyph atlas with stb_truetype (MIT/public domain). One R8 atlas, a few baked pixel sizes
//! (scaled by the backing scale factor so text is crisp on Retina). ASCII only: no shaping,
//! no GPOS kerning, no fallback — the report lists what production text needs on top.
const std = @import("std");
const cz = @import("c.zig");
const c = cz.c;

pub const ATLAS_W = 1024;
pub const ATLAS_H = 512;
const FIRST = 32;
const COUNT = 95;

pub const Face = struct {
    chars: [COUNT]c.stbtt_packedchar = undefined,
    px: f32, // baked pixel size (physical)
    ascent: f32,
};

pub const Glyph = struct { x0: f32, y0: f32, x1: f32, y1: f32, u0: f32, v0: f32, u1: f32, v1: f32 };

pub const Atlas = struct {
    pixels: []u8,
    faces: [3]Face,

    /// sizes in points; scale = backing scale factor
    pub fn init(alloc: std.mem.Allocator, regular: [*:0]const u8, medium: [*:0]const u8, sizes_pt: [3]f32, scale: f32) !Atlas {
        const reg = try cz.readFile(alloc, regular);
        const med = try cz.readFile(alloc, medium);
        const pixels = try alloc.alloc(u8, ATLAS_W * ATLAS_H);
        @memset(pixels, 0);
        var pc: c.stbtt_pack_context = undefined;
        if (c.stbtt_PackBegin(&pc, pixels.ptr, ATLAS_W, ATLAS_H, 0, 1, null) == 0) return error.PackFailed;
        c.stbtt_PackSetOversampling(&pc, 1, 1);
        var a = Atlas{ .pixels = pixels, .faces = undefined };
        for (0..3) |i| {
            // face 1 (clip names) uses Medium weight, others Regular
            const data = if (i == 1) med else reg;
            const px = sizes_pt[i] * scale;
            a.faces[i] = .{ .px = px, .ascent = 0 };
            if (c.stbtt_PackFontRange(&pc, data.ptr, 0, px, FIRST, COUNT, &a.faces[i].chars) == 0) return error.PackFailed;
            var info: c.stbtt_fontinfo = undefined;
            _ = c.stbtt_InitFont(&info, data.ptr, 0);
            var asc: c_int = 0;
            var desc: c_int = 0;
            var gap: c_int = 0;
            c.stbtt_GetFontVMetrics(&info, &asc, &desc, &gap);
            a.faces[i].ascent = @as(f32, @floatFromInt(asc)) * c.stbtt_ScaleForPixelHeight(&info, px);
        }
        c.stbtt_PackEnd(&pc);
        return a;
    }

    /// Iterates glyph quads for `s` starting at pen (x, baseline_y) in physical pixels.
    pub fn glyph(self: *const Atlas, face: usize, ch: u8, x: *f32, y: f32) ?Glyph {
        if (ch < FIRST or ch >= FIRST + COUNT) {
            x.* += self.faces[face].px * 0.3;
            return null;
        }
        var q: c.stbtt_aligned_quad = undefined;
        var px = x.*;
        var py = y;
        c.stbtt_GetPackedQuad(&self.faces[face].chars, ATLAS_W, ATLAS_H, ch - FIRST, &px, &py, &q, 1);
        x.* = px;
        if (ch == ' ') return null;
        return .{ .x0 = q.x0, .y0 = q.y0, .x1 = q.x1, .y1 = q.y1, .u0 = q.s0, .v0 = q.t0, .u1 = q.s1, .v1 = q.t1 };
    }

    pub fn measure(self: *const Atlas, face: usize, s: []const u8) f32 {
        var x: f32 = 0;
        for (s) |ch| _ = self.glyph(face, ch, &x, 0);
        return x;
    }
};
