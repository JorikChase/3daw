//! Glyph atlas (stb_truetype, MIT/public domain, vendored): Inter Regular/Medium (OFL) baked at
//! the token type sizes × backing scale into one R8 atlas. ASCII only, no shaping/kerning
//! (R4: HarfBuzz + FreeType is the production plan, after M1).
const std = @import("std");
const draw = @import("draw.zig");
pub const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("stb_truetype.h");
});

pub const atlas_w = 1024;
pub const atlas_h = 512;
const first_ch = 32;
const n_ch = 95;
const n_faces = 4;

pub const Atlas = struct {
    pixels: []u8,
    chars: [n_faces][n_ch]c.stbtt_packedchar = undefined,
    size_pt: [n_faces]f32,

    pub fn readFile(gpa: std.mem.Allocator, path: [:0]const u8) ![]u8 {
        const f = c.fopen(path.ptr, "rb") orelse return error.FileNotFound;
        defer _ = c.fclose(f);
        _ = c.fseek(f, 0, c.SEEK_END);
        const n: usize = @intCast(c.ftell(f));
        _ = c.fseek(f, 0, c.SEEK_SET);
        const buf = try gpa.alloc(u8, n);
        errdefer gpa.free(buf);
        if (c.fread(buf.ptr, 1, n, f) != n) return error.ReadFailed;
        return buf;
    }

    /// sizes in points per face (sm, xs medium, micro, xl); scale = backing scale factor
    pub fn init(gpa: std.mem.Allocator, assets_dir: []const u8, sizes: [n_faces]f32, scale: f32) !Atlas {
        var pb: [1024]u8 = undefined;
        const reg = try readFile(gpa, try std.fmt.bufPrintZ(&pb, "{s}/fonts/Inter-Regular.ttf", .{assets_dir}));
        defer gpa.free(reg);
        const med = try readFile(gpa, try std.fmt.bufPrintZ(&pb, "{s}/fonts/Inter-Medium.ttf", .{assets_dir}));
        defer gpa.free(med);
        const pixels = try gpa.alloc(u8, atlas_w * atlas_h);
        @memset(pixels, 0);
        var a = Atlas{ .pixels = pixels, .size_pt = sizes };
        var pc: c.stbtt_pack_context = undefined;
        if (c.stbtt_PackBegin(&pc, pixels.ptr, atlas_w, atlas_h, 0, 1, null) == 0) return error.PackFailed;
        c.stbtt_PackSetOversampling(&pc, 1, 1);
        for (0..n_faces) |i| {
            const data = if (i == 1) med else reg;
            if (c.stbtt_PackFontRange(&pc, data.ptr, 0, sizes[i] * scale, first_ch, n_ch, &a.chars[i]) == 0) return error.PackFailed;
        }
        c.stbtt_PackEnd(&pc);
        return a;
    }

    pub fn deinit(a: *Atlas, gpa: std.mem.Allocator) void {
        gpa.free(a.pixels);
    }

    fn glyphFn(ctx: *const anyopaque, face: draw.Face, ch: u8, x: *f32, y: f32) ?draw.Glyph {
        const a: *const Atlas = @ptrCast(@alignCast(ctx));
        const fi = @intFromEnum(face);
        if (ch < first_ch or ch >= first_ch + n_ch) {
            x.* += a.size_pt[fi] * 0.3;
            return null;
        }
        var q: c.stbtt_aligned_quad = undefined;
        var px = x.*;
        var py = y;
        c.stbtt_GetPackedQuad(&a.chars[fi], atlas_w, atlas_h, ch - first_ch, &px, &py, &q, 1);
        x.* = px;
        if (ch == ' ') return null;
        return .{ .x0 = q.x0, .y0 = q.y0, .x1 = q.x1, .y1 = q.y1, .u0 = q.s0, .v0 = q.t0, .u1 = q.s1, .v1 = q.t1 };
    }

    fn sizeFn(ctx: *const anyopaque, face: draw.Face) f32 {
        const a: *const Atlas = @ptrCast(@alignCast(ctx));
        return a.size_pt[@intFromEnum(face)];
    }

    pub fn glyphs(a: *const Atlas) draw.Glyphs {
        return .{ .ctx = a, .glyph = glyphFn, .size_pt = sizeFn };
    }
};
