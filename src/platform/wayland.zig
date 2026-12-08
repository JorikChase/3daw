//! Wayland through libwayland-client.so.0 (+ libxkbcommon.so.0 for key text), dlopen'd: no
//! headers or wayland-scanner at build time. The core interfaces (wl_surface, wl_seat, …) are
//! data symbols of libwayland-client; xdg-shell's are written out below the way wayland-scanner
//! would generate them. Requests go through `wl_proxy_marshal_flags`, called with a fixed-arity
//! prototype per request (the C ABI passes these integer/pointer varargs like normal arguments).
//!
//! Until a GPU surface draws, the window shows a wl_shm buffer in the background colour (a
//! surface without a buffer is never mapped). No server-side decorations yet: GNOME needs
//! client-side ones (libdecor), KDE / wlroots offer zxdg_decoration_manager_v1 (TODO, README).
const std = @import("std");
const dl = @import("dl.zig");
const W = @import("window.zig");

pub const Proxy = opaque {};
pub const Interface = extern struct {
    name: [*:0]const u8,
    version: c_int,
    method_count: c_int,
    methods: ?[*]const Message,
    event_count: c_int,
    events: ?[*]const Message,
};
pub const Message = extern struct { name: [*:0]const u8, signature: [*:0]const u8, types: ?[*]const ?*const Interface };
const WlArray = extern struct { size: usize, alloc: usize, data: ?*anyopaque };

pub const Lib = struct {
    wl_display_connect: *const fn (?[*:0]const u8) callconv(.c) ?*Proxy,
    wl_display_disconnect: *const fn (*Proxy) callconv(.c) void,
    wl_display_roundtrip: *const fn (*Proxy) callconv(.c) c_int,
    wl_display_dispatch_pending: *const fn (*Proxy) callconv(.c) c_int,
    wl_display_flush: *const fn (*Proxy) callconv(.c) c_int,
    wl_display_get_fd: *const fn (*Proxy) callconv(.c) c_int,
    wl_display_prepare_read: *const fn (*Proxy) callconv(.c) c_int,
    wl_display_read_events: *const fn (*Proxy) callconv(.c) c_int,
    wl_display_cancel_read: *const fn (*Proxy) callconv(.c) void,
    wl_proxy_marshal_flags: *const anyopaque,
    wl_proxy_add_listener: *const fn (*Proxy, *const anyopaque, ?*anyopaque) callconv(.c) c_int,
    wl_proxy_get_version: *const fn (*Proxy) callconv(.c) u32,
    wl_proxy_destroy: *const fn (*Proxy) callconv(.c) void,
    wl_registry_interface: *const Interface,
    wl_compositor_interface: *const Interface,
    wl_surface_interface: *const Interface,
    wl_seat_interface: *const Interface,
    wl_pointer_interface: *const Interface,
    wl_keyboard_interface: *const Interface,
    wl_shm_interface: *const Interface,
    wl_shm_pool_interface: *const Interface,
    wl_buffer_interface: *const Interface,
};

pub const Xkb = struct {
    xkb_context_new: *const fn (c_int) callconv(.c) ?*anyopaque,
    xkb_context_unref: *const fn (*anyopaque) callconv(.c) void,
    xkb_keymap_new_from_string: *const fn (*anyopaque, [*:0]const u8, c_int, c_int) callconv(.c) ?*anyopaque,
    xkb_keymap_unref: *const fn (*anyopaque) callconv(.c) void,
    xkb_state_new: *const fn (*anyopaque) callconv(.c) ?*anyopaque,
    xkb_state_unref: *const fn (*anyopaque) callconv(.c) void,
    xkb_state_update_mask: *const fn (*anyopaque, u32, u32, u32, u32, u32, u32) callconv(.c) c_int,
    xkb_state_key_get_one_sym: *const fn (*anyopaque, u32) callconv(.c) u32,
    xkb_state_key_get_utf8: *const fn (*anyopaque, u32, [*]u8, usize) callconv(.c) c_int,
    xkb_state_mod_name_is_active: *const fn (*anyopaque, [*:0]const u8, c_int) callconv(.c) c_int,
};

var lib_once: ?Lib = null;
var xkb_once: ?Xkb = null;
var tried = false;
fn libs() ?*const Lib {
    if (!tried) {
        tried = true;
        lib_once = dl.load(Lib, &.{ "libwayland-client.so.0", "libwayland-client.so" });
        xkb_once = dl.load(Xkb, &.{ "libxkbcommon.so.0", "libxkbcommon.so" });
    }
    return if (lib_once) |*l| l else null;
}

// ------------------------------------------------------------------ xdg-shell (stable, v1)

fn msg(comptime name: [:0]const u8, comptime sig: [:0]const u8, comptime types: []const ?*const Interface) Message {
    return .{ .name = name, .signature = sig, .types = types.ptr };
}
const n1 = [_]?*const Interface{null};
const n2 = [_]?*const Interface{ null, null };
const n4 = [_]?*const Interface{ null, null, null, null };

pub const xdg_toplevel_interface: Interface = .{
    .name = "xdg_toplevel",
    .version = 1,
    .method_count = 14,
    .methods = &[_]Message{
        msg("destroy", "", &.{}),          msg("set_parent", "?o", &n1),         msg("set_title", "s", &n1),
        msg("set_app_id", "s", &n1),       msg("show_window_menu", "ouii", &n4), msg("move", "ou", &n2),
        msg("resize", "ouu", &n4),         msg("set_max_size", "ii", &n2),       msg("set_min_size", "ii", &n2),
        msg("set_maximized", "", &.{}),    msg("unset_maximized", "", &.{}),     msg("set_fullscreen", "?o", &n1),
        msg("unset_fullscreen", "", &.{}), msg("set_minimized", "", &.{}),
    },
    .event_count = 2,
    .events = &[_]Message{ msg("configure", "iia", &n4), msg("close", "", &.{}) },
};
pub const xdg_surface_interface: Interface = .{
    .name = "xdg_surface",
    .version = 1,
    .method_count = 5,
    .methods = &[_]Message{
        msg("destroy", "", &.{}),
        msg("get_toplevel", "n", &[_]?*const Interface{&xdg_toplevel_interface}),
        msg("get_popup", "n?oo", &n4),
        msg("set_window_geometry", "iiii", &n4),
        msg("ack_configure", "u", &n1),
    },
    .event_count = 1,
    .events = &[_]Message{msg("configure", "u", &n1)},
};
pub const xdg_wm_base_interface: Interface = .{
    .name = "xdg_wm_base",
    .version = 1,
    .method_count = 4,
    .methods = &[_]Message{
        msg("destroy", "", &.{}),
        msg("create_positioner", "n", &n1),
        msg("get_xdg_surface", "no", &[_]?*const Interface{ &xdg_surface_interface, null }),
        msg("pong", "u", &n1),
    },
    .event_count = 1,
    .events = &[_]Message{msg("ping", "u", &n1)},
};

// ------------------------------------------------------------------ requests

const flag_destroy: u32 = 1;

/// `wl_proxy_marshal_flags(proxy, opcode, interface, version, flags, args...)`.
fn marshal(l: *const Lib, p: *Proxy, opcode: u32, iface: ?*const Interface, flags: u32, args: anytype) ?*Proxy {
    const A = @TypeOf(args);
    const fields = @typeInfo(A).@"struct".fields;
    const ver = l.wl_proxy_get_version(p);
    const f = l.wl_proxy_marshal_flags;
    return switch (fields.len) {
        0 => @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(p, opcode, iface, ver, flags),
        1 => @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32, fields[0].type) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(p, opcode, iface, ver, flags, args[0]),
        2 => @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32, fields[0].type, fields[1].type) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(p, opcode, iface, ver, flags, args[0], args[1]),
        3 => @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32, fields[0].type, fields[1].type, fields[2].type) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(p, opcode, iface, ver, flags, args[0], args[1], args[2]),
        4 => @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32, fields[0].type, fields[1].type, fields[2].type, fields[3].type) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(p, opcode, iface, ver, flags, args[0], args[1], args[2], args[3]),
        6 => @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32, fields[0].type, fields[1].type, fields[2].type, fields[3].type, fields[4].type, fields[5].type) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(p, opcode, iface, ver, flags, args[0], args[1], args[2], args[3], args[4], args[5]),
        else => @compileError("arity"),
    };
}

/// wl_registry.bind with an explicit version (≤ what the compositor offers).
fn bind(l: *const Lib, registry: *Proxy, name: u32, iface: *const Interface, version: u32) ?*Proxy {
    const f = l.wl_proxy_marshal_flags;
    return @as(*const fn (*Proxy, u32, ?*const Interface, u32, u32, u32, [*:0]const u8, u32, ?*anyopaque) callconv(.c) ?*Proxy, @ptrCast(@alignCast(f)))(registry, 0, iface, version, 0, name, iface.name, version, null);
}

// ------------------------------------------------------------------ window

const BTN_LEFT: u32 = 0x110;
const BTN_RIGHT: u32 = 0x111;
const BTN_MIDDLE: u32 = 0x112;

pub const Window = struct {
    gpa: std.mem.Allocator,
    l: *const Lib,
    xkb: ?*const Xkb,
    display: *Proxy,
    registry: *Proxy = undefined,
    compositor: ?*Proxy = null,
    wm_base: ?*Proxy = null,
    shm: ?*Proxy = null,
    seat: ?*Proxy = null,
    pointer: ?*Proxy = null,
    keyboard: ?*Proxy = null,
    surface: *Proxy = undefined,
    xdg_surface: *Proxy = undefined,
    toplevel: *Proxy = undefined,
    buffer: ?*Proxy = null,
    buf_w: i32 = 0,
    buf_h: i32 = 0,
    w: i32,
    h: i32,
    scale: f32 = 1,
    background: u32,
    gpu_surface: bool,
    px: f32 = 0,
    py: f32 = 0,
    mods: W.Mods = .{},
    clicks: W.Clicks = .{},
    pending: std.ArrayList(W.Event) = .empty,
    xkb_ctx: ?*anyopaque = null,
    xkb_map: ?*anyopaque = null,
    xkb_state: ?*anyopaque = null,

    pub fn create(gpa: std.mem.Allocator, opts: W.Options) !*Window {
        const l = libs() orelse return error.NoWayland;
        const d = l.wl_display_connect(null) orelse return error.NoDisplay;
        errdefer l.wl_display_disconnect(d);
        const self = try gpa.create(Window);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .l = l, .xkb = if (xkb_once) |*x| x else null, .display = d, .w = @intCast(opts.width), .h = @intCast(opts.height), .background = opts.background, .gpu_surface = opts.gpu_surface };
        if (self.xkb) |x| self.xkb_ctx = x.xkb_context_new(0);
        self.registry = marshal(l, d, 1, l.wl_registry_interface, 0, .{@as(?*anyopaque, null)}) orelse return error.NoRegistry;
        _ = l.wl_proxy_add_listener(self.registry, &registry_listener, self);
        _ = l.wl_display_roundtrip(d);
        const comp = self.compositor orelse return error.NoCompositor;
        const wm = self.wm_base orelse return error.NoXdgShell;
        _ = l.wl_proxy_add_listener(wm, &wm_listener, self);
        self.surface = marshal(l, comp, 0, l.wl_surface_interface, 0, .{@as(?*anyopaque, null)}) orelse return error.NoSurface;
        self.xdg_surface = marshal(l, wm, 2, &xdg_surface_interface, 0, .{ @as(?*anyopaque, null), self.surface }) orelse return error.NoSurface;
        _ = l.wl_proxy_add_listener(self.xdg_surface, &xdg_surface_listener, self);
        self.toplevel = marshal(l, self.xdg_surface, 1, &xdg_toplevel_interface, 0, .{@as(?*anyopaque, null)}) orelse return error.NoSurface;
        _ = l.wl_proxy_add_listener(self.toplevel, &toplevel_listener, self);
        _ = marshal(l, self.toplevel, 2, null, 0, .{opts.title.ptr});
        _ = marshal(l, self.toplevel, 3, null, 0, .{@as([*:0]const u8, "3daw")});
        _ = marshal(l, self.surface, 6, null, 0, .{}); // commit: ask for the first configure
        _ = l.wl_display_roundtrip(d);
        return self;
    }

    pub fn destroy(self: *Window) void {
        const l = self.l;
        if (self.buffer) |b| _ = marshal(l, b, 0, null, flag_destroy, .{});
        _ = marshal(l, self.toplevel, 0, null, flag_destroy, .{});
        _ = marshal(l, self.xdg_surface, 0, null, flag_destroy, .{});
        _ = marshal(l, self.surface, 0, null, flag_destroy, .{});
        if (self.xkb) |x| {
            if (self.xkb_state) |s| x.xkb_state_unref(s);
            if (self.xkb_map) |m| x.xkb_keymap_unref(m);
            if (self.xkb_ctx) |c| x.xkb_context_unref(c);
        }
        l.wl_display_disconnect(self.display);
        self.pending.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn native(self: *Window) W.Native {
        return .{ .wayland = .{ .display = self.display, .surface = self.surface } };
    }

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        _ = marshal(self.l, self.toplevel, 2, null, 0, .{title.ptr});
        _ = self.l.wl_display_flush(self.display);
    }

    /// No wl_data_device yet: hand the text to `wl-copy` (wl-clipboard) when it is installed.
    pub fn copyToClipboard(_: *Window, text: []const u8) void {
        const S = struct {
            extern "c" fn popen(cmd: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
            extern "c" fn pclose(f: *anyopaque) c_int;
            extern "c" fn fwrite(p: [*]const u8, size: usize, n: usize, f: *anyopaque) usize;
        };
        const f = S.popen("wl-copy 2>/dev/null", "w") orelse return;
        _ = S.fwrite(text.ptr, 1, text.len, f);
        _ = S.pclose(f);
    }

    fn pump(self: *Window, timeout_ms: i32) void {
        const l = self.l;
        const d = self.display;
        while (l.wl_display_prepare_read(d) != 0) _ = l.wl_display_dispatch_pending(d);
        _ = l.wl_display_flush(d);
        var p = [_]std.c.pollfd{.{ .fd = l.wl_display_get_fd(d), .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&p, 1, timeout_ms) > 0) _ = l.wl_display_read_events(d) else l.wl_display_cancel_read(d);
        _ = l.wl_display_dispatch_pending(d);
    }

    pub fn wait(self: *Window, timeout_ms: i32) void {
        if (self.pending.items.len > 0) return;
        self.pump(timeout_ms);
    }

    pub fn poll(self: *Window, out: *std.ArrayList(W.Event), gpa: std.mem.Allocator) void {
        self.pump(0);
        out.appendSlice(gpa, self.pending.items) catch {};
        self.pending.clearRetainingCapacity();
    }

    fn push(self: *Window, e: W.Event) void {
        self.pending.append(self.gpa, e) catch {};
    }

    /// A wl_shm buffer of the current size in the background colour, attached and committed.
    fn present(self: *Window) void {
        const l = self.l;
        const shm = self.shm orelse return;
        if (self.buffer != null and self.buf_w == self.w and self.buf_h == self.h) {
            _ = marshal(l, self.surface, 6, null, 0, .{});
            return;
        }
        const stride: i32 = self.w * 4;
        const size: usize = @intCast(stride * self.h);
        const L = std.os.linux;
        const fd_raw = L.memfd_create("3daw-shm", 0);
        if (L.errno(fd_raw) != .SUCCESS) return;
        const fd: i32 = @intCast(fd_raw);
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, @intCast(size)) != 0) return;
        const mem = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (mem == std.c.MAP_FAILED) return;
        const px: [*]u32 = @ptrCast(@alignCast(mem));
        @memset(px[0 .. size / 4], self.background);
        _ = std.c.munmap(@alignCast(mem), size);
        const pool = marshal(l, shm, 0, l.wl_shm_pool_interface, 0, .{ @as(?*anyopaque, null), fd, @as(i32, @intCast(size)) }) orelse return;
        const buf = marshal(l, pool, 0, l.wl_buffer_interface, 0, .{ @as(?*anyopaque, null), @as(i32, 0), self.w, self.h, stride, @as(u32, 1) }); // XRGB8888
        _ = marshal(l, pool, 1, null, flag_destroy, .{}); // wl_shm_pool.destroy
        if (self.buffer) |old| _ = marshal(l, old, 0, null, flag_destroy, .{});
        self.buffer = buf;
        self.buf_w = self.w;
        self.buf_h = self.h;
        _ = marshal(l, self.surface, 1, null, 0, .{ buf, @as(i32, 0), @as(i32, 0) }); // attach
        _ = marshal(l, self.surface, 2, null, 0, .{ @as(i32, 0), @as(i32, 0), self.w, self.h }); // damage
        _ = marshal(l, self.surface, 6, null, 0, .{}); // commit
    }

    // ---- listeners (libwayland calls these from dispatch on this thread)

    fn self_(data: ?*anyopaque) *Window {
        return @ptrCast(@alignCast(data.?));
    }

    fn onGlobal(data: ?*anyopaque, reg: *Proxy, name: u32, iface: [*:0]const u8, version: u32) callconv(.c) void {
        const s = self_(data);
        const l = s.l;
        const n = std.mem.span(iface);
        if (std.mem.eql(u8, n, "wl_compositor")) s.compositor = bind(l, reg, name, l.wl_compositor_interface, @min(version, 4)) else if (std.mem.eql(u8, n, "xdg_wm_base")) s.wm_base = bind(l, reg, name, &xdg_wm_base_interface, 1) else if (std.mem.eql(u8, n, "wl_shm")) s.shm = bind(l, reg, name, l.wl_shm_interface, 1) else if (std.mem.eql(u8, n, "wl_seat") and s.seat == null) {
            s.seat = bind(l, reg, name, l.wl_seat_interface, @min(version, 5));
            if (s.seat) |seat| _ = l.wl_proxy_add_listener(seat, &seat_listener, s);
        }
    }
    fn onGlobalRemove(_: ?*anyopaque, _: *Proxy, _: u32) callconv(.c) void {}
    const registry_listener = [_]*const anyopaque{ @ptrCast(&onGlobal), @ptrCast(&onGlobalRemove) };

    fn onPing(data: ?*anyopaque, wm: *Proxy, serial: u32) callconv(.c) void {
        _ = marshal(self_(data).l, wm, 3, null, 0, .{serial});
    }
    const wm_listener = [_]*const anyopaque{@ptrCast(&onPing)};

    fn onSurfaceConfigure(data: ?*anyopaque, xs: *Proxy, serial: u32) callconv(.c) void {
        const s = self_(data);
        _ = marshal(s.l, xs, 4, null, 0, .{serial}); // ack_configure
        if (!s.gpu_surface) s.present(); // with a GPU surface, its next present commits
    }
    const xdg_surface_listener = [_]*const anyopaque{@ptrCast(&onSurfaceConfigure)};

    fn onToplevelConfigure(data: ?*anyopaque, _: *Proxy, w: i32, h: i32, _: *WlArray) callconv(.c) void {
        const s = self_(data);
        if (w <= 0 or h <= 0 or (w == s.w and h == s.h)) return;
        s.w = w;
        s.h = h;
        s.push(.{ .resize = .{ .w = @floatFromInt(w), .h = @floatFromInt(h), .scale = s.scale } });
    }
    fn onToplevelClose(data: ?*anyopaque, _: *Proxy) callconv(.c) void {
        self_(data).push(.close);
    }
    const toplevel_listener = [_]*const anyopaque{ @ptrCast(&onToplevelConfigure), @ptrCast(&onToplevelClose) };

    fn onCaps(data: ?*anyopaque, seat: *Proxy, caps: u32) callconv(.c) void {
        const s = self_(data);
        const l = s.l;
        if (caps & 1 != 0 and s.pointer == null) {
            s.pointer = marshal(l, seat, 0, l.wl_pointer_interface, 0, .{@as(?*anyopaque, null)});
            if (s.pointer) |p| _ = l.wl_proxy_add_listener(p, &pointer_listener, s);
        }
        if (caps & 2 != 0 and s.keyboard == null) {
            s.keyboard = marshal(l, seat, 1, l.wl_keyboard_interface, 0, .{@as(?*anyopaque, null)});
            if (s.keyboard) |k| _ = l.wl_proxy_add_listener(k, &keyboard_listener, s);
        }
    }
    fn onSeatName(_: ?*anyopaque, _: *Proxy, _: [*:0]const u8) callconv(.c) void {}
    const seat_listener = [_]*const anyopaque{ @ptrCast(&onCaps), @ptrCast(&onSeatName) };

    fn fixed(v: i32) f32 {
        return @as(f32, @floatFromInt(v)) / 256.0;
    }
    fn onEnter(data: ?*anyopaque, _: *Proxy, _: u32, _: ?*Proxy, x: i32, y: i32) callconv(.c) void {
        const s = self_(data);
        s.px = fixed(x);
        s.py = fixed(y);
    }
    fn onLeave(_: ?*anyopaque, _: *Proxy, _: u32, _: ?*Proxy) callconv(.c) void {}
    fn onMotion(data: ?*anyopaque, _: *Proxy, _: u32, x: i32, y: i32) callconv(.c) void {
        const s = self_(data);
        s.px = fixed(x);
        s.py = fixed(y);
        s.push(.{ .pointer_move = .{ .x = s.px, .y = s.py, .mods = s.mods } });
    }
    fn onButton(data: ?*anyopaque, _: *Proxy, _: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const s = self_(data);
        const b: W.Button = switch (button) {
            BTN_RIGHT => .right,
            BTN_MIDDLE => .middle,
            else => .left,
        };
        if (state == 1) {
            const c = s.clicks.press(time, s.px, s.py);
            s.push(.{ .pointer_down = .{ .x = s.px, .y = s.py, .button = b, .mods = s.mods, .clicks = c } });
        } else s.push(.{ .pointer_up = .{ .x = s.px, .y = s.py, .button = b, .mods = s.mods } });
    }
    fn onAxis(data: ?*anyopaque, _: *Proxy, _: u32, axis: u32, value: i32) callconv(.c) void {
        const s = self_(data);
        const v = -fixed(value); // wl: positive = down; ours: positive dy = content moves down
        s.push(.{ .scroll = .{ .x = s.px, .y = s.py, .dx = if (axis == 1) v else 0, .dy = if (axis == 0) v else 0, .mods = s.mods } });
    }
    fn onPtrFrame(_: ?*anyopaque, _: *Proxy) callconv(.c) void {}
    fn onAxisSource(_: ?*anyopaque, _: *Proxy, _: u32) callconv(.c) void {}
    fn onAxisStop(_: ?*anyopaque, _: *Proxy, _: u32, _: u32) callconv(.c) void {}
    fn onAxisDiscrete(_: ?*anyopaque, _: *Proxy, _: u32, _: i32) callconv(.c) void {}
    const pointer_listener = [_]*const anyopaque{ @ptrCast(&onEnter), @ptrCast(&onLeave), @ptrCast(&onMotion), @ptrCast(&onButton), @ptrCast(&onAxis), @ptrCast(&onPtrFrame), @ptrCast(&onAxisSource), @ptrCast(&onAxisStop), @ptrCast(&onAxisDiscrete) };

    fn onKeymap(data: ?*anyopaque, _: *Proxy, format: u32, fd: i32, size: u32) callconv(.c) void {
        const s = self_(data);
        defer _ = std.c.close(fd);
        const x = s.xkb orelse return;
        const ctx = s.xkb_ctx orelse return;
        if (format != 1) return; // XKB_V1
        const mem = std.c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (mem == std.c.MAP_FAILED) return;
        defer _ = std.c.munmap(@alignCast(mem), size);
        const map = x.xkb_keymap_new_from_string(ctx, @ptrCast(mem), 1, 0) orelse return;
        const st = x.xkb_state_new(map) orelse {
            x.xkb_keymap_unref(map);
            return;
        };
        if (s.xkb_state) |o| x.xkb_state_unref(o);
        if (s.xkb_map) |o| x.xkb_keymap_unref(o);
        s.xkb_map = map;
        s.xkb_state = st;
    }
    fn onKbEnter(data: ?*anyopaque, _: *Proxy, _: u32, _: ?*Proxy, _: *WlArray) callconv(.c) void {
        self_(data).push(.{ .focus = true });
    }
    fn onKbLeave(data: ?*anyopaque, _: *Proxy, _: u32, _: ?*Proxy) callconv(.c) void {
        self_(data).push(.{ .focus = false });
    }
    fn onKey(data: ?*anyopaque, _: *Proxy, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const s = self_(data);
        if (state != 1) return; // pressed (repeat: TODO, wl_keyboard.repeat_info)
        var e: W.Event = .{ .key = .{ .keysym = evdevKeysym(key), .mods = s.mods } };
        if (s.xkb) |x| if (s.xkb_state) |st| {
            e.key.keysym = x.xkb_state_key_get_one_sym(st, key + 8);
            var buf: [8]u8 = @splat(0);
            const n = x.xkb_state_key_get_utf8(st, key + 8, &buf, buf.len);
            if (n > 0 and n < buf.len and buf[0] >= 0x20 and buf[0] != 0x7f) {
                e.key.text = buf;
                e.key.text_len = @intCast(n);
            }
        };
        s.push(e);
    }
    fn onModifiers(data: ?*anyopaque, _: *Proxy, _: u32, dep: u32, lat: u32, lock: u32, group: u32) callconv(.c) void {
        const s = self_(data);
        const x = s.xkb orelse return;
        const st = s.xkb_state orelse return;
        _ = x.xkb_state_update_mask(st, dep, lat, lock, 0, 0, group);
        const eff: c_int = 1 << 3; // XKB_STATE_MODS_EFFECTIVE
        s.mods = .{
            .shift = x.xkb_state_mod_name_is_active(st, "Shift", eff) > 0,
            .ctrl = x.xkb_state_mod_name_is_active(st, "Control", eff) > 0,
            .alt = x.xkb_state_mod_name_is_active(st, "Mod1", eff) > 0,
            .super = x.xkb_state_mod_name_is_active(st, "Mod4", eff) > 0,
        };
    }
    fn onRepeat(_: ?*anyopaque, _: *Proxy, _: i32, _: i32) callconv(.c) void {}
    const keyboard_listener = [_]*const anyopaque{ @ptrCast(&onKeymap), @ptrCast(&onKbEnter), @ptrCast(&onKbLeave), @ptrCast(&onKey), @ptrCast(&onModifiers), @ptrCast(&onRepeat) };
};

/// Keysyms for the keys the UI binds when xkbcommon is missing (evdev codes, linux/input-event-codes.h).
pub fn evdevKeysym(code: u32) u32 {
    return switch (code) {
        1 => 0xff1b, // Escape
        14 => 0xff08, // BackSpace
        15 => 0xff09, // Tab
        28 => 0xff0d, // Return
        57 => 0x20, // space
        103 => 0xff52, // Up
        105 => 0xff51, // Left
        106 => 0xff53, // Right
        108 => 0xff54, // Down
        111 => 0xffff, // Delete
        102 => 0xff50, // Home
        107 => 0xff57, // End
        2...10 => '1' + code - 2,
        11 => '0',
        16...25 => "qwertyuiop"[code - 16],
        30...38 => "asdfghjkl"[code - 30],
        44...50 => "zxcvbnm"[code - 44],
        else => 0,
    };
}

test "evdev fallback keysyms" {
    try std.testing.expectEqual(@as(u32, 'a'), evdevKeysym(30));
    try std.testing.expectEqual(@as(u32, '0'), evdevKeysym(11));
    try std.testing.expectEqual(@as(u32, 0xff0d), evdevKeysym(28));
}
