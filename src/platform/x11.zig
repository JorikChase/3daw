//! X11 through libX11.so.6, dlopen'd (no headers at build time): the app window on X11 /
//! XWayland and plugin editor windows (CLAP "x11" API, VST3 kPlatformTypeX11EmbedWindowID).
//! Event struct offsets are Xlib's on LP64 (Xlib.h): every event starts with type, serial,
//! send_event, display, window.
const std = @import("std");
const dl = @import("dl.zig");
const W = @import("window.zig");

pub const Display = opaque {};
pub const XWindow = c_ulong;
pub const Atom = c_ulong;
/// XEvent is a union padded to 24 longs.
pub const XEvent = extern struct { type: c_int align(8), pad: [47]c_int = @splat(0) };

pub const Lib = struct {
    XOpenDisplay: *const fn (?[*:0]const u8) callconv(.c) ?*Display,
    XCloseDisplay: *const fn (*Display) callconv(.c) c_int,
    XDefaultScreen: *const fn (*Display) callconv(.c) c_int,
    XRootWindow: *const fn (*Display, c_int) callconv(.c) XWindow,
    XCreateSimpleWindow: *const fn (*Display, XWindow, c_int, c_int, c_uint, c_uint, c_uint, c_ulong, c_ulong) callconv(.c) XWindow,
    XSelectInput: *const fn (*Display, XWindow, c_long) callconv(.c) c_int,
    XMapWindow: *const fn (*Display, XWindow) callconv(.c) c_int,
    XUnmapWindow: *const fn (*Display, XWindow) callconv(.c) c_int,
    XDestroyWindow: *const fn (*Display, XWindow) callconv(.c) c_int,
    XStoreName: *const fn (*Display, XWindow, [*:0]const u8) callconv(.c) c_int,
    XResizeWindow: *const fn (*Display, XWindow, c_uint, c_uint) callconv(.c) c_int,
    XMoveResizeWindow: *const fn (*Display, XWindow, c_int, c_int, c_uint, c_uint) callconv(.c) c_int,
    XReparentWindow: *const fn (*Display, XWindow, XWindow, c_int, c_int) callconv(.c) c_int,
    XInternAtom: *const fn (*Display, [*:0]const u8, c_int) callconv(.c) Atom,
    XSetWMProtocols: *const fn (*Display, XWindow, [*]Atom, c_int) callconv(.c) c_int,
    XPending: *const fn (*Display) callconv(.c) c_int,
    XNextEvent: *const fn (*Display, *XEvent) callconv(.c) c_int,
    XFlush: *const fn (*Display) callconv(.c) c_int,
    XConnectionNumber: *const fn (*Display) callconv(.c) c_int,
    XLookupString: *const fn (*anyopaque, [*]u8, c_int, *c_ulong, ?*anyopaque) callconv(.c) c_int,
    XSetSelectionOwner: *const fn (*Display, Atom, XWindow, c_ulong) callconv(.c) c_int,
    XChangeProperty: *const fn (*Display, XWindow, Atom, Atom, c_int, c_int, [*]const u8, c_int) callconv(.c) c_int,
    XSendEvent: *const fn (*Display, XWindow, c_int, c_long, *XEvent) callconv(.c) c_int,
    XInitThreads: *const fn () callconv(.c) c_int,
};

var lib_once: ?Lib = null;
var lib_tried = false;
pub fn lib() ?*const Lib {
    if (!lib_tried) {
        lib_tried = true;
        lib_once = dl.load(Lib, &.{ "libX11.so.6", "libX11.so" });
        if (lib_once) |*l| _ = l.XInitThreads(); // plugin editors may touch Xlib from their threads
    }
    return if (lib_once) |*l| l else null;
}

pub const KeyPressMask: c_long = 1 << 0;
pub const KeyReleaseMask: c_long = 1 << 1;
pub const ButtonPressMask: c_long = 1 << 2;
pub const ButtonReleaseMask: c_long = 1 << 3;
pub const PointerMotionMask: c_long = 1 << 6;
pub const ExposureMask: c_long = 1 << 15;
pub const StructureNotifyMask: c_long = 1 << 17;
pub const FocusChangeMask: c_long = 1 << 21;

const KeyPress = 2;
const ButtonPress = 4;
const ButtonRelease = 5;
const MotionNotify = 6;
const FocusIn = 9;
const FocusOut = 10;
const ConfigureNotify = 22;
const SelectionRequest = 30;
const ClientMessage = 33;

/// Field at byte offset `off` of an event (LP64 layouts from Xlib.h).
fn at(comptime T: type, ev: *const XEvent, off: usize) T {
    const p: [*]const u8 = @ptrCast(ev);
    return std.mem.bytesToValue(T, p[off..][0..@sizeOf(T)]);
}
fn put(comptime T: type, ev: *XEvent, off: usize, v: T) void {
    const p: [*]u8 = @ptrCast(ev);
    @memcpy(p[off..][0..@sizeOf(T)], std.mem.asBytes(&v));
}

// XKeyEvent / XButtonEvent / XMotionEvent:
// type 0, serial 8, send_event 16, display 24, window 32, root 40, subwindow 48, time 56,
// x 64, y 68, x_root 72, y_root 76, state 80, keycode/button 84.
const o_time = 56;
const o_x = 64;
const o_y = 68;
const o_state = 80;
const o_detail = 84;
// XConfigureEvent: event 32, window 40, x 48, y 52, width 56, height 60.
const o_cfg_w = 56;
const o_cfg_h = 60;
// XClientMessageEvent: window 32, message_type 40, format 48, data.l[0] 56.
const o_cm_data = 56;
// XSelectionRequestEvent: owner 32, requestor 40, selection 48, target 56, property 64, time 72.
// XSelectionEvent:        requestor 32, selection 40, target 48, property 56, time 64.

fn mods(state: c_uint) W.Mods {
    return .{ .shift = state & 1 != 0, .ctrl = state & 4 != 0, .alt = state & 8 != 0, .super = state & 64 != 0 };
}

pub const Window = struct {
    gpa: std.mem.Allocator,
    x: *const Lib,
    d: *Display,
    win: XWindow,
    wm_delete: Atom,
    clipboard: Atom,
    utf8: Atom,
    targets: Atom,
    clip_text: std.ArrayList(u8) = .empty,
    clicks: W.Clicks = .{},
    w: f32,
    h: f32,
    scale: f32 = 1,

    pub fn create(gpa: std.mem.Allocator, opts: W.Options) !*Window {
        const x = lib() orelse return error.NoX11;
        const d = x.XOpenDisplay(null) orelse return error.NoDisplay;
        errdefer _ = x.XCloseDisplay(d);
        const scr = x.XDefaultScreen(d);
        const win = x.XCreateSimpleWindow(d, x.XRootWindow(d, scr), 0, 0, opts.width, opts.height, 0, 0, opts.background);
        _ = x.XSelectInput(d, win, KeyPressMask | KeyReleaseMask | ButtonPressMask | ButtonReleaseMask | PointerMotionMask | ExposureMask | StructureNotifyMask | FocusChangeMask);
        _ = x.XStoreName(d, win, opts.title.ptr);
        var wm_delete = x.XInternAtom(d, "WM_DELETE_WINDOW", 0);
        _ = x.XSetWMProtocols(d, win, @ptrCast(&wm_delete), 1);
        _ = x.XMapWindow(d, win);
        _ = x.XFlush(d);
        const self = try gpa.create(Window);
        const s: f32 = if (std.c.getenv("TDAW_SCALE")) |v| std.fmt.parseFloat(f32, std.mem.span(v)) catch 1 else 1;
        self.* = .{
            .gpa = gpa,
            .x = x,
            .d = d,
            .win = win,
            .wm_delete = wm_delete,
            .clipboard = x.XInternAtom(d, "CLIPBOARD", 0),
            .utf8 = x.XInternAtom(d, "UTF8_STRING", 0),
            .targets = x.XInternAtom(d, "TARGETS", 0),
            .w = @as(f32, @floatFromInt(opts.width)) / s,
            .h = @as(f32, @floatFromInt(opts.height)) / s,
            .scale = s,
        };
        return self;
    }

    pub fn destroy(self: *Window) void {
        _ = self.x.XDestroyWindow(self.d, self.win);
        _ = self.x.XCloseDisplay(self.d);
        self.clip_text.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn native(self: *Window) W.Native {
        return .{ .x11 = .{ .display = self.d, .window = self.win } };
    }

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        _ = self.x.XStoreName(self.d, self.win, title.ptr);
        _ = self.x.XFlush(self.d);
    }

    pub fn wait(self: *Window, timeout_ms: i32) void {
        if (self.x.XPending(self.d) > 0) return;
        var p = [_]std.c.pollfd{.{ .fd = self.x.XConnectionNumber(self.d), .events = std.c.POLL.IN, .revents = 0 }};
        _ = std.c.poll(&p, 1, timeout_ms);
    }

    pub fn poll(self: *Window, out: *std.ArrayList(W.Event), gpa: std.mem.Allocator) void {
        const x = self.x;
        while (x.XPending(self.d) > 0) {
            var ev: XEvent = .{ .type = 0 };
            _ = x.XNextEvent(self.d, &ev);
            const e = self.translate(&ev) orelse continue;
            out.append(gpa, e) catch return;
        }
    }

    fn pos(self: *const Window, ev: *const XEvent) [2]f32 {
        return .{ @as(f32, @floatFromInt(at(c_int, ev, o_x))) / self.scale, @as(f32, @floatFromInt(at(c_int, ev, o_y))) / self.scale };
    }

    fn translate(self: *Window, ev: *XEvent) ?W.Event {
        switch (ev.type) {
            KeyPress => {
                var buf: [8]u8 = @splat(0);
                var sym: c_ulong = 0;
                const n = self.x.XLookupString(ev, &buf, buf.len, &sym, null);
                var k: W.Event = .{ .key = .{ .keysym = @truncate(sym), .mods = mods(at(c_uint, ev, o_state)) } };
                if (n > 0 and buf[0] >= 0x20 and buf[0] != 0x7f) {
                    k.key.text = buf;
                    k.key.text_len = @intCast(n);
                }
                return k;
            },
            ButtonPress, ButtonRelease => {
                const p = self.pos(ev);
                const m = mods(at(c_uint, ev, o_state));
                const b = at(c_uint, ev, o_detail);
                if (b >= 4 and b <= 7) { // wheel: one notch = 3 lines
                    if (ev.type == ButtonRelease) return null;
                    const step: f32 = 3 * 16;
                    return .{ .scroll = .{ .x = p[0], .y = p[1], .dx = if (b == 6) step else if (b == 7) -step else 0, .dy = if (b == 4) step else if (b == 5) -step else 0, .mods = m } };
                }
                const btn: W.Button = switch (b) {
                    3 => .right,
                    2 => .middle,
                    else => .left,
                };
                if (ev.type == ButtonRelease) return .{ .pointer_up = .{ .x = p[0], .y = p[1], .button = btn, .mods = m } };
                const c = self.clicks.press(at(c_ulong, ev, o_time), p[0], p[1]);
                return .{ .pointer_down = .{ .x = p[0], .y = p[1], .button = btn, .mods = m, .clicks = c } };
            },
            MotionNotify => {
                const p = self.pos(ev);
                return .{ .pointer_move = .{ .x = p[0], .y = p[1], .mods = mods(at(c_uint, ev, o_state)) } };
            },
            FocusIn => return .{ .focus = true },
            FocusOut => return .{ .focus = false },
            ConfigureNotify => {
                const w = @as(f32, @floatFromInt(at(c_int, ev, o_cfg_w))) / self.scale;
                const h = @as(f32, @floatFromInt(at(c_int, ev, o_cfg_h))) / self.scale;
                if (w == self.w and h == self.h) return null;
                self.w = w;
                self.h = h;
                return .{ .resize = .{ .w = w, .h = h, .scale = self.scale } };
            },
            ClientMessage => {
                if (at(c_long, ev, o_cm_data) == @as(c_long, @bitCast(self.wm_delete))) return .close;
                return null;
            },
            SelectionRequest => {
                self.answerSelection(ev);
                return null;
            },
            else => return null,
        }
    }

    /// Another client pastes: hand it our text (UTF8_STRING / STRING) or the TARGETS list.
    fn answerSelection(self: *Window, req: *const XEvent) void {
        const requestor = at(XWindow, req, 40);
        const selection = at(Atom, req, 48);
        const target = at(Atom, req, 56);
        var property = at(Atom, req, 64);
        const time = at(c_ulong, req, 72);
        const x = self.x;
        if (target == self.targets) {
            const list = [_]Atom{ self.utf8, 31, self.targets }; // 31 = XA_STRING
            _ = x.XChangeProperty(self.d, requestor, property, 4, 32, 0, @ptrCast(&list), list.len); // XA_ATOM, PropModeReplace
        } else if (target == self.utf8 or target == 31) {
            _ = x.XChangeProperty(self.d, requestor, property, target, 8, 0, self.clip_text.items.ptr, @intCast(self.clip_text.items.len));
        } else property = 0;
        var ev: XEvent = .{ .type = 31 }; // SelectionNotify
        put(XWindow, &ev, 32, requestor);
        put(Atom, &ev, 40, selection);
        put(Atom, &ev, 48, target);
        put(Atom, &ev, 56, property);
        put(c_ulong, &ev, 64, time);
        _ = x.XSendEvent(self.d, requestor, 0, 0, &ev);
        _ = x.XFlush(self.d);
    }

    pub fn copyToClipboard(self: *Window, text: []const u8) void {
        self.clip_text.clearRetainingCapacity();
        self.clip_text.appendSlice(self.gpa, text) catch return;
        _ = self.x.XSetSelectionOwner(self.d, self.clipboard, self.win, 0);
        _ = self.x.XFlush(self.d);
    }
};

// ------------------------------------------------------------------ plugin editor windows

/// A top-level window for a floating plugin editor, or a child window inside `parent` for a
/// docked one; the plugin reparents its own window into `win` (CLAP set_parent / VST3 attached).
pub const Embed = struct {
    x: *const Lib,
    d: *Display,
    win: XWindow,
    own_display: bool,

    pub fn create(parent: ?XWindow, title: [:0]const u8, w: u32, h: u32, xy: [2]i32) !Embed {
        const x = lib() orelse return error.NoX11;
        const d = x.XOpenDisplay(null) orelse return error.NoDisplay;
        const root = x.XRootWindow(d, x.XDefaultScreen(d));
        const win = x.XCreateSimpleWindow(d, parent orelse root, xy[0], xy[1], @max(w, 1), @max(h, 1), 0, 0, 0);
        _ = x.XSelectInput(d, win, StructureNotifyMask);
        if (parent == null) _ = x.XStoreName(d, win, title.ptr);
        _ = x.XMapWindow(d, win);
        _ = x.XFlush(d);
        return .{ .x = x, .d = d, .win = win, .own_display = true };
    }
    pub fn resize(e: Embed, w: u32, h: u32) void {
        _ = e.x.XResizeWindow(e.d, e.win, @max(w, 1), @max(h, 1));
        _ = e.x.XFlush(e.d);
    }
    pub fn moveResize(e: Embed, xy: [2]i32, w: u32, h: u32) void {
        _ = e.x.XMoveResizeWindow(e.d, e.win, xy[0], xy[1], @max(w, 1), @max(h, 1));
        _ = e.x.XFlush(e.d);
    }
    /// Drains this connection's events (the editor's own window events go to the plugin's).
    pub fn pump(e: Embed) bool {
        var open = true;
        while (e.x.XPending(e.d) > 0) {
            var ev: XEvent = .{ .type = 0 };
            _ = e.x.XNextEvent(e.d, &ev);
            if (ev.type == 17) open = false; // DestroyNotify
        }
        return open;
    }
    pub fn destroy(e: Embed) void {
        _ = e.x.XDestroyWindow(e.d, e.win);
        if (e.own_display) _ = e.x.XCloseDisplay(e.d);
    }
};

test "XEvent is 24 longs" {
    try std.testing.expectEqual(@as(usize, 192), @sizeOf(XEvent));
}
