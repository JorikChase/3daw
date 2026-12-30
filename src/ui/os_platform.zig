//! The OS side of `GpuWindow` on Linux / Windows (macOS: objc.zig, the reference), with the
//! same API objc.zig gives window.zig: one main window from src/platform/window.zig (Wayland or
//! X11; Win32 later), its events translated into the shared `T.Event` queue, and the native
//! handles the WebGPU surface is made from (wgpu-native, docs/ports/README.md).
//!
//! Shortcuts: the UI is written with ⌘; here Ctrl acts as ⌘ and Super as Ctrl.
//! Not yet: detached area windows (D68, `AuxWindow.create` is null), cursors, docked plugin
//! editors on Wayland (X11 has them through `contentView`), Wayland drag-and-drop.
const std = @import("std");
const T = @import("types.zig");
const pw = @import("platform").window;
const SurfaceSource = @import("gpu.zig").SurfaceSource;

pub const CGPoint = extern struct { x: f64, y: f64 };
pub const CGSize = extern struct { width: f64, height: f64 };
pub const CGRect = extern struct { origin: CGPoint, size: CGSize };

pub var queue: std.ArrayList(T.Event) = .empty;
pub var queue_gpa: std.mem.Allocator = undefined;
pub var should_close: bool = false;
pub var topbar_hit_empty: ?*const fn (ctx: *anyopaque, x: f32, y: f32) bool = null;
pub var topbar_hit_ctx: ?*anyopaque = null;
pub var live_resize_cb: ?*const fn (ctx: *anyopaque) void = null;
pub var live_resize_ctx: ?*anyopaque = null;
var text_buf: [4096]u8 = undefined;
var text_len: usize = 0;
var events: std.ArrayList(pw.Event) = .empty;
var main_win: ?*Window = null;

pub fn shutdown() void {
    queue.deinit(queue_gpa);
    events.deinit(queue_gpa);
    queue = .empty;
    events = .empty;
}
pub fn clearQueue() void {
    queue.clearRetainingCapacity();
    text_len = 0;
}
pub fn reduceMotion() bool {
    return false; // TODO: org.gnome.desktop.interface enable-animations / gtk-enable-animations
}
/// D187: no portable "reduce transparency" setting to read yet (Windows: UISettings.AdvancedEffectsEnabled).
pub fn reduceTransparency() bool {
    return false;
}
pub fn setCursor(_: T.Cursor) void {} // TODO: X11 cursor font / wp_cursor_shape_v1
pub fn copyToClipboard(text: []const u8) void {
    if (main_win) |w| w.pw.copyToClipboard(text);
}

fn push(e: T.Event) void {
    queue.append(queue_gpa, e) catch {};
}
fn keepText(s: []const u8) ?[]const u8 {
    if (text_len + s.len > text_buf.len) return null;
    @memcpy(text_buf[text_len..][0..s.len], s);
    defer text_len += s.len;
    return text_buf[text_len..][0..s.len];
}

fn mods(m: pw.Mods) T.Mods {
    return .{ .shift = m.shift, .alt = m.alt, .cmd = m.ctrl, .ctrl = m.super };
}

/// X11 / xkb keysym → the UI's keys.
pub fn mapKeysym(sym: u32) T.Key {
    return switch (sym) {
        'a'...'z' => std.meta.stringToEnum(T.Key, &[_]u8{@intCast(sym)}) orelse .other,
        'A'...'Z' => std.meta.stringToEnum(T.Key, &[_]u8{@intCast(sym + 32)}) orelse .other,
        ' ' => .space,
        0xff0d, 0xff8d => .enter,
        0xff1b => .escape,
        0xff08 => .backspace,
        0xffff => .delete,
        0xff09, 0xfe20 => .tab,
        0xff50 => .home,
        0xff51 => .left,
        0xff52 => .up,
        0xff53 => .right,
        0xff54 => .down,
        '=', '+', 0xffab => .equal,
        '-', 0xffad => .minus,
        '/' => .slash,
        0xffbe...0xffc6 => std.meta.stringToEnum(T.Key, &[_]u8{ 'f', @intCast('1' + sym - 0xffbe) }) orelse .other,
        0xffc9 => .f12,
        else => .other,
    };
}

fn digitKey(sym: u32) ?T.Key {
    if (sym < '0' or sym > '9') return null;
    const names = [_]T.Key{ .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9 };
    return names[sym - '0'];
}

/// Ctrl+V: the clipboard's text through wl-paste / xclip / xsel (whichever exists).
fn pasteText() void {
    const S = struct {
        extern "c" fn popen(cmd: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
        extern "c" fn pclose(f: *anyopaque) c_int;
        extern "c" fn fread(p: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
    };
    const f = S.popen("wl-paste -n 2>/dev/null || xclip -selection clipboard -o 2>/dev/null || xsel -bo 2>/dev/null", "r") orelse return;
    var buf: [1024]u8 = undefined;
    const n = S.fread(&buf, 1, buf.len, f);
    _ = S.pclose(f);
    if (n > 0) if (keepText(buf[0..n])) |t| push(.{ .text = .{ .text = t } });
}

pub const max_aux = 8;

/// D68 detached windows: not on this platform yet (the view keeps them docked).
pub const AuxWindow = struct {
    pub fn create(_: f64, _: f64, _: ?[2]f32, _: [*:0]const u8, _: [2]f32) ?AuxWindow {
        return null;
    }
    pub fn surfaceSource(_: *const AuxWindow) SurfaceSource {
        return .{ .metal = null };
    }
    pub fn setOffset(_: *const AuxWindow, _: [2]f32) void {}
    pub fn closedByUser(_: *const AuxWindow) bool {
        return true;
    }
    pub fn sizePoints(_: *const AuxWindow) struct { w: f32, h: f32, scale: f32 } {
        return .{ .w = 0, .h = 0, .scale = 1 };
    }
    pub fn screenTopLeft(_: *const AuxWindow) [2]f32 {
        return .{ 0, 0 };
    }
    pub fn close(_: *AuxWindow) void {}
};

pub const Window = struct {
    pw: pw.Window,
    w: f32,
    h: f32,
    scale: f32,

    pub fn create(gpa: std.mem.Allocator, width: f64, height: f64, title: [*:0]const u8, _: bool, _: bool) !Window {
        queue_gpa = gpa;
        should_close = false;
        const s: f32 = if (std.c.getenv("TDAW_SCALE")) |v| std.fmt.parseFloat(f32, std.mem.span(v)) catch 1 else 1;
        const win = try pw.Window.create(gpa, .{
            .width = @intFromFloat(width * s),
            .height = @intFromFloat(height * s),
            .title = std.mem.span(title),
            .gpu_surface = true,
        });
        return .{ .pw = win, .w = @floatCast(width), .h = @floatCast(height), .scale = s };
    }

    pub fn surfaceSource(self: *const Window) SurfaceSource {
        return switch (self.pw.native()) {
            .x11 => |x| .{ .xlib = .{ .display = x.display, .window = x.window } },
            .wayland => |x| .{ .wayland = .{ .display = x.display, .surface = x.surface } },
            .win32 => |x| .{ .hwnd = .{ .hinstance = x.hinstance, .hwnd = x.hwnd } },
        };
    }

    /// X11: the window's XID, so docked plugin editors become its children (editor_x11.zig).
    pub fn contentView(self: *const Window) ?*anyopaque {
        return switch (self.pw.native()) {
            .x11 => |x| @ptrFromInt(x.window),
            else => null,
        };
    }
    /// Docked editors are child windows placed by editor_x11.View itself.
    pub fn placeSubview(_: *const Window, _: ?*anyopaque, _: ?[4]f64) void {}

    pub fn sizePoints(self: *const Window) struct { w: f32, h: f32, scale: f32 } {
        return .{ .w = self.w, .h = self.h, .scale = self.scale };
    }
    pub fn viewGeometry(self: *const Window) struct { view: CGRect, content: CGRect, layer: CGRect } {
        const r: CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = self.w, .height = self.h } };
        return .{ .view = r, .content = r, .layer = r };
    }
    pub fn setContentSize(_: *Window, _: f64, _: f64) void {} // TODO: XResizeWindow / xdg min/max
    pub fn snap(_: *Window, _: T.WindowSnap) void {}
    pub fn visible(_: *const Window) bool {
        return !should_close;
    }
    /// Refresh rate: TDAW_HZ, else 60 (TODO: XRandR / wl_output.mode).
    pub fn maxFps(_: *const Window) i64 {
        if (std.c.getenv("TDAW_HZ")) |v| return std.fmt.parseInt(i64, std.mem.span(v), 10) catch 60;
        return 60;
    }

    pub fn pumpEvents(self: *Window) void {
        main_win = self;
        events.clearRetainingCapacity();
        self.pw.poll(&events, queue_gpa);
        for (events.items) |e| switch (e) {
            .pointer_down => |p| if (p.button != .middle) push(.{ .pointer_down = .{ .x = p.x, .y = p.y, .button = if (p.button == .right) .right else .left, .mods = mods(p.mods), .clicks = p.clicks } }),
            .pointer_up => |p| if (p.button != .middle) push(.{ .pointer_up = .{ .x = p.x, .y = p.y, .mods = mods(p.mods) } }),
            .pointer_move => |p| push(.{ .pointer_move = .{ .x = p.x, .y = p.y, .mods = mods(p.mods) } }),
            .scroll => |p| push(.{ .scroll = .{ .x = p.x, .y = p.y, .dx = p.dx, .dy = p.dy, .mods = mods(p.mods) } }),
            .key => |k| {
                const m = mods(k.mods);
                if (m.cmd and k.keysym == 'q') should_close = true; // Ctrl+Q, as ⌘Q
                const key = digitKey(k.keysym) orelse mapKeysym(k.keysym);
                push(.{ .key = .{ .key = key, .mods = m } });
                if (m.cmd and (k.keysym == 'v' or k.keysym == 'V')) {
                    pasteText();
                } else if (!m.cmd and !m.ctrl and k.text_len > 0) {
                    if (keepText(k.text[0..k.text_len])) |t| push(.{ .text = .{ .text = t } });
                }
            },
            .resize => |r| {
                self.w = r.w / self.scale * r.scale;
                self.h = r.h / self.scale * r.scale;
            },
            .focus => {},
            .close => should_close = true,
        };
    }

    pub fn close(self: *Window) void {
        if (main_win == self) main_win = null;
        self.pw.destroy();
    }
    pub fn screenTopLeft(_: *const Window) [2]f32 {
        return .{ 0, 0 };
    }
};

test "keysyms map to the UI's keys" {
    try std.testing.expectEqual(T.Key.a, mapKeysym('a'));
    try std.testing.expectEqual(T.Key.z, mapKeysym('Z'));
    try std.testing.expectEqual(T.Key.digit7, digitKey('7').?);
    try std.testing.expectEqual(T.Key.enter, mapKeysym(0xff0d));
    try std.testing.expectEqual(T.Key.f3, mapKeysym(0xffc0));
    try std.testing.expectEqual(T.Key.f12, mapKeysym(0xffc9));
    try std.testing.expectEqual(T.Key.equal, mapKeysym('+'));
}
