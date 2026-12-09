//! OS window interface for the Linux / Windows ports (macOS: src/ui/objc.zig, the reference).
//! A window delivers platform events (pointer, keys as keysyms + text, scroll, resize, close)
//! and exposes the native handles a GPU surface is made from (Dawn / wgpu: X11 display+window,
//! Wayland display+surface, Win32 HWND). Drawing is the GPU layer's job; without a GPU SDK the
//! backends only clear to a colour (docs/ports/README.md).
const std = @import("std");
const builtin = @import("builtin");
pub const x11 = @import("x11.zig");
pub const wayland = @import("wayland.zig");
pub const win32 = @import("win32.zig");

pub const Mods = packed struct(u8) { shift: bool = false, ctrl: bool = false, alt: bool = false, super: bool = false, _: u4 = 0 };
pub const Button = enum(u8) { left, right, middle };

pub const Event = union(enum) {
    pointer_down: struct { x: f32, y: f32, button: Button, mods: Mods, clicks: u8 },
    pointer_up: struct { x: f32, y: f32, button: Button, mods: Mods },
    pointer_move: struct { x: f32, y: f32, mods: Mods },
    /// Pixels (positive dy = content moves down, as on macOS).
    scroll: struct { x: f32, y: f32, dx: f32, dy: f32, mods: Mods },
    /// `keysym`: X11 / xkb keysym (same numbering); `text`: UTF-8 the key typed (may be empty).
    key: struct { keysym: u32, mods: Mods, text: [8]u8 = @splat(0), text_len: u8 = 0 },
    /// Content size in logical points and the scale to pixels.
    resize: struct { w: f32, h: f32, scale: f32 },
    focus: bool,
    close,
};

pub const Native = union(enum) {
    x11: struct { display: *anyopaque, window: u64 },
    wayland: struct { display: *anyopaque, surface: *anyopaque },
    win32: struct { hwnd: *anyopaque, hinstance: ?*anyopaque },
};

pub const Options = struct {
    width: u32 = 1280,
    height: u32 = 800,
    title: [:0]const u8 = "3DAW",
    /// Clear colour (0xRRGGBB) until a GPU surface draws.
    background: u32 = 0x1e1f22,
    /// A GPU surface presents into this window: Wayland then attaches no wl_shm buffer of its own.
    gpu_surface: bool = false,
};

/// Only this OS's backends are compiled in.
pub const Window = switch (builtin.os.tag) {
    .linux => union(enum) {
        x11: *x11.Window,
        wayland: *wayland.Window,
        pub const create = createWindow;
        pub const destroy = Methods.destroy;
        pub const poll = Methods.poll;
        pub const wait = Methods.wait;
        pub const native = Methods.native;
        pub const setTitle = Methods.setTitle;
        pub const copyToClipboard = Methods.copyToClipboard;
    },
    else => union(enum) {
        win32: *win32.Window,
        pub const create = createWindow;
        pub const destroy = Methods.destroy;
        pub const poll = Methods.poll;
        pub const wait = Methods.wait;
        pub const native = Methods.native;
        pub const setTitle = Methods.setTitle;
        pub const copyToClipboard = Methods.copyToClipboard;
    },
};

/// Linux: Wayland when WAYLAND_DISPLAY is set (unless TDAW_WINDOW=x11), else X11.
fn createWindow(gpa: std.mem.Allocator, opts: Options) !Window {
    switch (builtin.os.tag) {
        .linux => {
            const force: ?[]const u8 = if (std.c.getenv("TDAW_WINDOW")) |f| std.mem.span(f) else null;
            const want_x11 = force != null and std.mem.eql(u8, force.?, "x11");
            if (!want_x11 and std.c.getenv("WAYLAND_DISPLAY") != null) {
                if (wayland.Window.create(gpa, opts)) |w| return .{ .wayland = w } else |e| {
                    std.log.info("window: Wayland failed ({t}), trying X11 (XWayland)", .{e});
                }
            }
            return .{ .x11 = try x11.Window.create(gpa, opts) };
        },
        .windows => return .{ .win32 = try win32.Window.create(gpa, opts) },
        else => return error.Unsupported,
    }
}

const Methods = struct {
    fn destroy(w: Window) void {
        switch (w) {
            inline else => |x| x.destroy(),
        }
    }
    /// Reads pending OS events into `out` (never blocks).
    fn poll(w: Window, out: *std.ArrayList(Event), gpa: std.mem.Allocator) void {
        switch (w) {
            inline else => |x| x.poll(out, gpa),
        }
    }
    /// Blocks until an event arrives or `timeout_ms` passes (frame pacing without a GPU).
    fn wait(w: Window, timeout_ms: i32) void {
        switch (w) {
            inline else => |x| x.wait(timeout_ms),
        }
    }
    fn native(w: Window) Native {
        return switch (w) {
            inline else => |x| x.native(),
        };
    }
    fn setTitle(w: Window, title: [:0]const u8) void {
        switch (w) {
            inline else => |x| x.setTitle(title),
        }
    }
    fn copyToClipboard(w: Window, text: []const u8) void {
        switch (w) {
            inline else => |x| x.copyToClipboard(text),
        }
    }
};

/// Double-click counting shared by the backends (same rule as AppKit's default: 500 ms, 4 px).
pub const Clicks = struct {
    last_ms: u64 = 0,
    x: f32 = 0,
    y: f32 = 0,
    n: u8 = 0,
    pub fn press(c: *Clicks, ms: u64, x: f32, y: f32) u8 {
        if (ms -% c.last_ms < 500 and @abs(x - c.x) < 4 and @abs(y - c.y) < 4) c.n +|= 1 else c.n = 1;
        c.last_ms = ms;
        c.x = x;
        c.y = y;
        return c.n;
    }
};

test "clicks: double within 500 ms and 4 px" {
    var c: Clicks = .{};
    try std.testing.expectEqual(@as(u8, 1), c.press(1000, 10, 10));
    try std.testing.expectEqual(@as(u8, 2), c.press(1200, 11, 10));
    try std.testing.expectEqual(@as(u8, 1), c.press(1900, 11, 10));
}
