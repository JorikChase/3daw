//! Win32 window — a stub that compiles: `create` reports no window, so a Windows build runs
//! headless (MCP, offline render) until this is written. Plan (docs/ports/README.md):
//! RegisterClassExW + CreateWindowExW (WS_OVERLAPPEDWINDOW, per-monitor-v2 DPI awareness),
//! PeekMessageW loop translating WM_MOUSEMOVE / WM_*BUTTON* / WM_MOUSEWHEEL / WM_KEYDOWN +
//! WM_CHAR / WM_SIZE / WM_DPICHANGED / WM_CLOSE / WM_DROPFILES into `window.Event`, clipboard via
//! OpenClipboard + SetClipboardData(CF_UNICODETEXT), the HWND for Dawn's
//! SurfaceSourceWindowsHWND.
const std = @import("std");
const W = @import("window.zig");

pub const Window = struct {
    pub fn create(_: std.mem.Allocator, _: W.Options) !*Window {
        return error.Unsupported;
    }
    pub fn destroy(_: *Window) void {}
    pub fn poll(_: *Window, _: *std.ArrayList(W.Event), _: std.mem.Allocator) void {}
    pub fn wait(_: *Window, _: i32) void {}
    pub fn native(_: *Window) W.Native {
        return .{ .win32 = .{ .hwnd = undefined, .hinstance = null } };
    }
    pub fn setTitle(_: *Window, _: [:0]const u8) void {}
    pub fn copyToClipboard(_: *Window, _: []const u8) void {}
};
