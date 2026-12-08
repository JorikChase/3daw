//! Glyph atlas (stb_truetype, MIT/public domain, vendored): Inter Regular/Medium (OFL) baked at
//! the token type sizes × backing scale into one R8 atlas: ASCII, Latin-1, Latin Extended-A
//! (Czech and most European names) and a small symbol set the UI uses (∞ − … ⌘ ♯ ♭ …); no
//! shaping/kerning (R4: HarfBuzz + FreeType is the production plan).
const std = @import("std");
const draw = @import("draw.zig");
const is_wasm = @import("builtin").cpu.arch.isWasm();
pub const c = @cImport({
    if (is_wasm) @cInclude("stddef.h") else @cInclude("stdio.h"); // web build (src/web): no libc, fonts arrive as bytes
    @cInclude("stb_truetype.h");
});

pub const atlas_w = 2048;
pub const atlas_h = 1024;
const first_ch = 32;
const n_ch = 95;
/// U+00A0..U+017F: Latin-1 Supplement + Latin Extended-A, one contiguous range.
const latin_first = 0xA0;
const n_latin = 0x180 - 0xA0;
/// Symbols used in UI text (value displays, shortcuts, music).
pub const symbols = [_]u21{ 0x221E, 0x2212, 0x2013, 0x2014, 0x2026, 0x2022, 0x2192, 0x2190, 0x2191, 0x2193, 0x2318, 0x21E7, 0x2325, 0x2303, 0x266F, 0x266D, 0x2713, 0x2715, 0x2248, 0x2264, 0x2265, 0x00D7 };
const n_faces = 4;

pub const Atlas = struct {
    pixels: []u8,
    chars: [n_faces][n_ch]c.stbtt_packedchar = undefined,
    latin: [n_faces][n_latin]c.stbtt_packedchar = undefined,
    sym: [n_faces][symbols.len]c.stbtt_packedchar = undefined,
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
        return initBytes(gpa, reg, med, sizes, scale);
    }

    /// Same, from font bytes (Inter Regular, Inter Medium).
    pub fn initBytes(gpa: std.mem.Allocator, reg: []const u8, med: []const u8, sizes: [n_faces]f32, scale: f32) !Atlas {
        const pixels = try gpa.alloc(u8, atlas_w * atlas_h);
        @memset(pixels, 0);
        var a = Atlas{ .pixels = pixels, .size_pt = sizes };
        var pc: c.stbtt_pack_context = undefined;
        if (c.stbtt_PackBegin(&pc, pixels.ptr, atlas_w, atlas_h, 0, 1, null) == 0) return error.PackFailed;
        c.stbtt_PackSetOversampling(&pc, 1, 1);
        for (0..n_faces) |i| {
            const data = if (i == 1) med else reg;
            if (c.stbtt_PackFontRange(&pc, data.ptr, 0, sizes[i] * scale, first_ch, n_ch, &a.chars[i]) == 0) return error.PackFailed;
            if (c.stbtt_PackFontRange(&pc, data.ptr, 0, sizes[i] * scale, latin_first, n_latin, &a.latin[i]) == 0) return error.PackFailed;
            var cps: [symbols.len]c_int = undefined;
            for (symbols, &cps) |s, *o| o.* = s;
            var range: c.stbtt_pack_range = std.mem.zeroes(c.stbtt_pack_range);
            range.font_size = sizes[i] * scale;
            range.array_of_unicode_codepoints = &cps;
            range.num_chars = symbols.len;
            range.chardata_for_range = &a.sym[i];
            if (c.stbtt_PackFontRanges(&pc, data.ptr, 0, &range, 1) == 0) return error.PackFailed;
        }
        c.stbtt_PackEnd(&pc);
        return a;
    }

    pub fn deinit(a: *Atlas, gpa: std.mem.Allocator) void {
        gpa.free(a.pixels);
    }

    fn glyphFn(ctx: *const anyopaque, face: draw.Face, ch: u21, x: *f32, y: f32) ?draw.Glyph {
        const a: *const Atlas = @ptrCast(@alignCast(ctx));
        const fi = @intFromEnum(face);
        const table: [*c]const c.stbtt_packedchar, const idx: c_int = if (ch >= first_ch and ch < first_ch + n_ch)
            .{ &a.chars[fi], @intCast(ch - first_ch) }
        else if (ch >= latin_first and ch < latin_first + n_latin)
            .{ &a.latin[fi], @intCast(ch - latin_first) }
        else if (std.mem.indexOfScalar(u21, &symbols, ch)) |k|
            .{ &a.sym[fi], @intCast(k) }
        else {
            x.* += a.size_pt[fi] * 0.3;
            return null;
        };
        var q: c.stbtt_aligned_quad = undefined;
        var px = x.*;
        var py = y;
        c.stbtt_GetPackedQuad(table, atlas_w, atlas_h, idx, &px, &py, &q, 1);
        x.* = px;
        if (ch == ' ' or ch == 0xA0) return null;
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
