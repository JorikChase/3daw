//! Minimal Objective-C runtime bridge + Cocoa window for the R4 experiment.
//! Zig owns the window (D9): NSWindow + layer-hosting NSView backed by a CAMetalLayer,
//! which WebGPU (Dawn or wgpu-native) renders into via WGPUSurfaceSourceMetalLayer.
//! No AppKit nib, no Swift, no ObjC source files: everything goes through objc_msgSend.
const std = @import("std");

pub const id = ?*anyopaque;
pub const SEL = ?*anyopaque;
pub const Class = ?*anyopaque;

pub extern fn objc_getClass(name: [*:0]const u8) Class;
pub extern fn sel_registerName(name: [*:0]const u8) SEL;
extern fn objc_msgSend() void;
extern fn objc_allocateClassPair(super: Class, name: [*:0]const u8, extra: usize) Class;
extern fn objc_registerClassPair(cls: Class) void;
extern fn class_addMethod(cls: Class, name: SEL, imp: *const anyopaque, types: [*:0]const u8) bool;

pub const CGPoint = extern struct { x: f64, y: f64 };
pub const CGSize = extern struct { width: f64, height: f64 };
pub const CGRect = extern struct { origin: CGPoint, size: CGSize };
pub const CAFrameRateRange = extern struct { minimum: f32, maximum: f32, preferred: f32 };

pub fn cls(name: [*:0]const u8) id {
    return objc_getClass(name);
}

/// Typed objc_msgSend. `args` must be a tuple of concrete (non-comptime) types.
pub fn msg(comptime R: type, obj: id, sel_name: [*:0]const u8, args: anytype) R {
    const s = sel_registerName(sel_name);
    const fields = @typeInfo(@TypeOf(args)).@"struct".fields;
    const f = &objc_msgSend;
    return switch (fields.len) {
        0 => @as(*const fn (id, SEL) callconv(.c) R, @ptrCast(f))(obj, s),
        1 => @as(*const fn (id, SEL, fields[0].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0]),
        2 => @as(*const fn (id, SEL, fields[0].type, fields[1].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1]),
        3 => @as(*const fn (id, SEL, fields[0].type, fields[1].type, fields[2].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1], args[2]),
        4 => @as(*const fn (id, SEL, fields[0].type, fields[1].type, fields[2].type, fields[3].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1], args[2], args[3]),
        5 => @as(*const fn (id, SEL, fields[0].type, fields[1].type, fields[2].type, fields[3].type, fields[4].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1], args[2], args[3], args[4]),
        else => @compileError("too many args"),
    };
}

pub fn nsString(s: [*:0]const u8) id {
    return msg(id, cls("NSString"), "stringWithUTF8String:", .{s});
}

// ---------------------------------------------------------------------------
// Events forwarded from Cocoa into Zig.

pub const Input = struct {
    scroll_dx: f64 = 0, // accumulated since last frame, in points
    scroll_dy: f64 = 0,
    click: ?CGPoint = null, // in view points, top-left origin
    quit: bool = false,
    keys: [16]Key = undefined, // queued since last frame
    n_keys: usize = 0,
};

pub const Key = struct { code: u16, flags: u64 };
pub const MOD_SHIFT: u64 = 1 << 17;
pub const MOD_ALT: u64 = 1 << 19;
pub const MOD_CMD: u64 = 1 << 20;
pub const KEY_V: u16 = 9; // kVK_ANSI_V: physical key, layout-independent

pub var input: Input = .{};
pub var tick_fn: ?*const fn (link_ts: f64, target_ts: f64) void = null;
var view_height: f64 = 0;

fn onScroll(self: id, _: SEL, ev: id) callconv(.c) void {
    _ = self;
    const precise = msg(bool, ev, "hasPreciseScrollingDeltas", .{});
    const k: f64 = if (precise) 1.0 else 12.0;
    input.scroll_dx -= msg(f64, ev, "scrollingDeltaX", .{}) * k;
    input.scroll_dy -= msg(f64, ev, "scrollingDeltaY", .{}) * k;
}

fn onMouseDown(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = msg(CGPoint, ev, "locationInWindow", .{});
    const local = msg(CGPoint, self, "convertPoint:fromView:", .{ p, @as(id, null) });
    const b = msg(CGRect, self, "bounds", .{});
    input.click = .{ .x = local.x, .y = b.size.height - local.y };
}

fn onKeyDown(_: id, _: SEL, ev: id) callconv(.c) void {
    if (input.n_keys >= input.keys.len) return;
    input.keys[input.n_keys] = .{ .code = msg(u16, ev, "keyCode", .{}), .flags = msg(u64, ev, "modifierFlags", .{}) };
    input.n_keys += 1;
}

fn yes(_: id, _: SEL) callconv(.c) bool {
    return true;
}

fn onTick(_: id, _: SEL, link: id) callconv(.c) void {
    if (@import("c.zig").c.getenv("R4_DEBUG") != null) std.debug.print("tick\n", .{});
    const ts = msg(f64, link, "timestamp", .{});
    const tts = msg(f64, link, "targetTimestamp", .{});
    if (tick_fn) |f| f(ts, tts);
}

fn onProbe(_: id, _: SEL, _: id) callconv(.c) void {
    std.debug.print("timer fired (run loop alive)\n", .{});
}

fn onWindowClose(_: id, _: SEL, _: id) callconv(.c) void {
    input.quit = true;
}

var classes_registered = false;
fn registerClasses() void {
    if (classes_registered) return;
    classes_registered = true;
    const view_cls = objc_allocateClassPair(objc_getClass("NSView"), "R4View", 0);
    _ = class_addMethod(view_cls, sel_registerName("scrollWheel:"), @ptrCast(&onScroll), "v@:@");
    _ = class_addMethod(view_cls, sel_registerName("mouseDown:"), @ptrCast(&onMouseDown), "v@:@");
    _ = class_addMethod(view_cls, sel_registerName("acceptsFirstResponder"), @ptrCast(&yes), "c@:");
    _ = class_addMethod(view_cls, sel_registerName("keyDown:"), @ptrCast(&onKeyDown), "v@:@");
    _ = class_addMethod(view_cls, sel_registerName("acceptsFirstMouse:"), @ptrCast(&yes), "c@:@");
    objc_registerClassPair(view_cls);

    const tgt_cls = objc_allocateClassPair(objc_getClass("NSObject"), "R4Target", 0);
    _ = class_addMethod(tgt_cls, sel_registerName("tick:"), @ptrCast(&onTick), "v@:@");
    _ = class_addMethod(tgt_cls, sel_registerName("probe:"), @ptrCast(&onProbe), "v@:@");
    _ = class_addMethod(tgt_cls, sel_registerName("windowWillClose:"), @ptrCast(&onWindowClose), "v@:@");
    objc_registerClassPair(tgt_cls);
}

pub const Window = struct {
    app: id,
    window: id,
    view: id,
    layer: id,
    target: id,
    display_link: id = null,

    pub fn create(width: f64, height: f64, title: [*:0]const u8, transparent: bool) Window {
        registerClasses();
        const app = msg(id, cls("NSApplication"), "sharedApplication", .{});
        _ = msg(bool, app, "setActivationPolicy:", .{@as(i64, 0)}); // Regular
        // Benchmarks use a non-activating NSPanel so the window can appear over a full-screen app
        // without stealing focus (macOS 14 cooperative activation keeps background apps' NSWindows
        // off the active full-screen Space). R4_NO_FLOAT=1 → plain NSWindow.
        const float = @import("c.zig").c.getenv("R4_NO_FLOAT") == null;
        const style: u64 = 1 | 2 | 4 | 8 | (1 << 15) | (if (float) @as(u64, 1 << 7) else 0); // titled|closable|mini|resizable|fullSizeContentView|nonactivatingPanel
        const rect = CGRect{ .origin = .{ .x = 120, .y = 120 }, .size = .{ .width = width, .height = height } };
        var win = msg(id, cls(if (float) "NSPanel" else "NSWindow"), "alloc", .{});
        win = msg(id, win, "initWithContentRect:styleMask:backing:defer:", .{ rect, style, @as(u64, 2), false });
        msg(void, win, "setTitle:", .{nsString(title)});
        msg(void, win, "setTitlebarAppearsTransparent:", .{true});
        msg(void, win, "setReleasedWhenClosed:", .{false});
        // join the active Space (incl. over a full-screen app) so the display link ticks when launched from a shell
        msg(void, win, "setCollectionBehavior:", .{@as(u64, (1 << 0) | (1 << 8))});

        var view = msg(id, cls("R4View"), "alloc", .{});
        view = msg(id, view, "initWithFrame:", .{rect});
        const layer = msg(id, cls("CAMetalLayer"), "layer", .{});
        const scale = msg(f64, win, "backingScaleFactor", .{});
        msg(void, layer, "setContentsScale:", .{scale});
        msg(void, view, "setLayer:", .{layer}); // layer-hosting view
        msg(void, view, "setWantsLayer:", .{true});

        if (transparent) {
            msg(void, win, "setOpaque:", .{false});
            msg(void, win, "setBackgroundColor:", .{msg(id, cls("NSColor"), "clearColor", .{})});
            msg(void, layer, "setOpaque:", .{false});
        } else {
            msg(void, layer, "setOpaque:", .{true});
        }
        msg(void, win, "setContentView:", .{view});
        msg(void, win, "makeFirstResponder:", .{view});

        const target = msg(id, msg(id, cls("R4Target"), "alloc", .{}), "init", .{});
        msg(void, win, "setDelegate:", .{target});
        msg(void, win, "center", .{});
        msg(void, win, "makeKeyAndOrderFront:", .{@as(id, null)});
        if (float) {
            // Benchmarks must run in a *visible* window: an occluded CAMetalLayer is not composited,
            // wgpu returns Occluded and CADisplayLink pauses. Float above other apps for the run.
            msg(void, win, "setLevel:", .{@as(i64, 25)}); // NSStatusWindowLevel
            msg(void, win, "orderFrontRegardless", .{});
        }
        msg(void, app, "finishLaunching", .{});
        msg(void, app, "activateIgnoringOtherApps:", .{true});
        return .{ .app = app, .window = win, .view = view, .layer = layer, .target = target };
    }

    /// Size of the drawable in physical pixels.
    pub fn pixelSize(self: *const Window) struct { w: u32, h: u32, scale: f64 } {
        const b = msg(CGRect, self.view, "bounds", .{});
        const scale = msg(f64, self.window, "backingScaleFactor", .{});
        return .{ .w = @intFromFloat(b.size.width * scale), .h = @intFromFloat(b.size.height * scale), .scale = scale };
    }

    pub fn occlusionVisible(self: *const Window) bool {
        return (msg(u64, self.window, "occlusionState", .{}) & (1 << 1)) != 0;
    }

    pub fn maxFps(self: *const Window) i64 {
        const screen = msg(id, self.window, "screen", .{});
        return msg(i64, screen, "maximumFramesPerSecond", .{});
    }

    /// CADisplayLink from the view (macOS 14+), pinned to `hz`. Calls `tick_fn` every frame.
    pub fn startDisplayLink(self: *Window, hz: f32) void {
        const src_obj: id = if (@import("c.zig").c.getenv("R4_SCREEN_LINK") != null) msg(id, self.window, "screen", .{}) else self.view;
        const link = msg(id, src_obj, "displayLinkWithTarget:selector:", .{ self.target, sel_registerName("tick:") });
        if (@import("c.zig").c.getenv("R4_DEBUG") != null) std.debug.print("link={?} paused={} occl={d} visible={} onActiveSpace={}\n", .{ link, msg(bool, link, "isPaused", .{}), msg(u64, self.window, "occlusionState", .{}), msg(bool, self.window, "isVisible", .{}), msg(bool, self.window, "isOnActiveSpace", .{}) });
        if (@import("c.zig").c.getenv("R4_NO_RANGE") == null)
            msg(void, link, "setPreferredFrameRateRange:", .{CAFrameRateRange{ .minimum = hz, .maximum = hz, .preferred = hz }});
        const rl = msg(id, cls("NSRunLoop"), "mainRunLoop", .{});
        msg(void, link, "addToRunLoop:forMode:", .{ rl, nsString("kCFRunLoopCommonModes") });
        if (@import("c.zig").c.getenv("R4_DEBUG") != null) {
            const tm = msg(id, cls("NSTimer"), "timerWithTimeInterval:target:selector:userInfo:repeats:", .{ @as(f64, 0.5), self.target, sel_registerName("probe:"), @as(id, null), true });
            msg(void, rl, "addTimer:forMode:", .{ tm, nsString("kCFRunLoopCommonModes") });
        }
        self.display_link = link;
    }

    /// Drain pending events without blocking (spin loop mode).
    pub fn pumpEvents(self: *Window) void {
        const distant_past = msg(id, cls("NSDate"), "distantPast", .{});
        const mode = nsString("kCFRunLoopDefaultMode");
        while (true) {
            const ev = msg(id, self.app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(u64, std.math.maxInt(u64)), distant_past, mode, true });
            if (ev == null) break;
            msg(void, self.app, "sendEvent:", .{ev});
        }
    }

    /// Hand control to Cocoa (display-link mode); returns only on stop.
    pub fn run(self: *Window) void {
        msg(void, self.app, "run", .{});
    }

    pub fn stopDisplayLink(self: *Window) void {
        if (self.display_link) |l| msg(void, l, "invalidate", .{});
        self.display_link = null;
    }
};
