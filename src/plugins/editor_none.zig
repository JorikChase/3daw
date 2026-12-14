//! Plugin editors where no backend exists yet (Windows: HWND embedding, TODO). Every editor
//! request fails cleanly (`contentView` is null, so CLAP `attach` reports NoEditor).
const Rect = @import("types.zig").Rect;

pub const clap_api = @import("clap_abi.zig").WINDOW_API_WIN32;

pub fn ensureApp(_: bool) void {}
pub fn backgroundOnly() void {}
pub fn pumpEvents() void {}

pub const Window = struct {
    pub fn create(_: []const u8, _: u32, _: u32) Window {
        return .{};
    }
    pub fn contentView(_: Window) ?*anyopaque {
        return null;
    }
    pub fn setContentSize(_: Window, _: u32, _: u32) void {}
    pub fn show(_: Window) void {}
    pub fn isVisible(_: Window) bool {
        return false;
    }
    pub fn destroy(_: Window) void {}
};

pub const View = struct {
    pub fn create(_: *anyopaque, _: Rect) View {
        return .{};
    }
    pub fn nsView(_: View) ?*anyopaque {
        return null;
    }
    pub fn setRect(_: View, _: Rect) void {}
    pub fn size(_: View) [2]f64 {
        return .{ 0, 0 };
    }
    pub fn setSize(_: View, _: f64, _: f64) void {}
    pub fn destroy(_: View) void {}
};

pub fn firstSubviewSize(_: *anyopaque) ?[2]f64 {
    return null;
}
pub fn windowContentSize(_: Window) [2]f64 {
    return .{ 0, 0 };
}
