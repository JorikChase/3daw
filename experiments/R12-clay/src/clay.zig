//! Thin hand-written Zig binding over Clay v0.14's C API (vendor/clay.h via @cImport).
//! Clay's public authoring API is the CLAY(...) macro; macros do not cross into Zig, so we call
//! what the macro expands to: Clay__OpenElement + Clay__ConfigureOpenElement + Clay__CloseElement
//! (and Clay__OpenTextElement). These are double-underscore but exported (CLAY_DLL_EXPORT) and
//! are exactly what the official bindings (Odin, zclay) wrap.
const std = @import("std");
// The Zig-side translation only needs declarations; arm_neon.h does not translate in 0.16, so the
// header is read without SIMD. The C implementation (clay_impl.c) still compiles with NEON.
pub const c = @cImport({
    @cDefine("CLAY_DISABLE_SIMD", "1");
    @cInclude("clay.h");
});

pub const Decl = c.Clay_ElementDeclaration;
pub const Color = c.Clay_Color;

pub fn str(s: []const u8) c.Clay_String {
    return .{ .isStaticallyAllocated = false, .length = @intCast(s.len), .chars = s.ptr };
}

/// CLAY_SID(label): stable id from a string (our MCP id).
pub fn id(s: []const u8) c.Clay_ElementId {
    return c.Clay__HashString(str(s), 0, 0);
}

pub fn grow() c.Clay_SizingAxis {
    return .{ .size = .{ .minMax = .{ .min = 0, .max = 0 } }, .type = c.CLAY__SIZING_TYPE_GROW };
}
pub fn fit() c.Clay_SizingAxis {
    return .{ .size = .{ .minMax = .{ .min = 0, .max = 0 } }, .type = c.CLAY__SIZING_TYPE_FIT };
}
pub fn fitMax(max: f32) c.Clay_SizingAxis {
    return .{ .size = .{ .minMax = .{ .min = 0, .max = max } }, .type = c.CLAY__SIZING_TYPE_FIT };
}
pub fn fixed(px: f32) c.Clay_SizingAxis {
    return .{ .size = .{ .minMax = .{ .min = px, .max = px } }, .type = c.CLAY__SIZING_TYPE_FIXED };
}
pub fn percent(p: f32) c.Clay_SizingAxis {
    return .{ .size = .{ .percent = p }, .type = c.CLAY__SIZING_TYPE_PERCENT };
}

pub fn pad(all: u16) c.Clay_Padding {
    return .{ .left = all, .right = all, .top = all, .bottom = all };
}
pub fn padXY(x: u16, y: u16) c.Clay_Padding {
    return .{ .left = x, .right = x, .top = y, .bottom = y };
}

/// Opens an element; children are declared until `close()`.
pub fn open(d: Decl) void {
    c.Clay__OpenElement();
    c.Clay__ConfigureOpenElement(d);
}
pub fn close() void {
    c.Clay__CloseElement();
}
/// Leaf element.
pub fn leaf(d: Decl) void {
    open(d);
    close();
}

pub fn text(s: []const u8, cfg: c.Clay_TextElementConfig) void {
    c.Clay__OpenTextElement(str(s), c.Clay__StoreTextElementConfig(cfg));
}

pub fn pointerOver(s: []const u8) bool {
    return c.Clay_PointerOver(id(s));
}
