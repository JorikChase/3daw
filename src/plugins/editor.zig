//! Plugin editor windows: one plain NSWindow per open editor, created from Zig through the ObjC
//! runtime (main thread only). The plugin's view becomes a child of the window's contentView
//! (VST3/AU through the JUCE shim, CLAP through clap.gui set_parent). Never inside the app's
//! layer-hosting Metal view (R5 §2.4).
const std = @import("std");

const id = ?*anyopaque;
const SEL = ?*anyopaque;
extern fn objc_getClass(name: [*:0]const u8) id;
extern fn sel_registerName(name: [*:0]const u8) SEL;
extern fn objc_msgSend() void;
extern fn objc_autoreleasePoolPush() ?*anyopaque;
extern fn objc_autoreleasePoolPop(p: ?*anyopaque) void;

const CGPoint = extern struct { x: f64, y: f64 };
const CGSize = extern struct { width: f64, height: f64 };
const CGRect = extern struct { origin: CGPoint, size: CGSize };

fn msg(comptime R: type, obj: id, sel_name: [*:0]const u8, args: anytype) R {
    const s = sel_registerName(sel_name);
    const fields = @typeInfo(@TypeOf(args)).@"struct".fields;
    const f = &objc_msgSend;
    return switch (fields.len) {
        0 => @as(*const fn (id, SEL) callconv(.c) R, @ptrCast(f))(obj, s),
        1 => @as(*const fn (id, SEL, fields[0].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0]),
        2 => @as(*const fn (id, SEL, fields[0].type, fields[1].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1]),
        3 => @as(*const fn (id, SEL, fields[0].type, fields[1].type, fields[2].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1], args[2]),
        4 => @as(*const fn (id, SEL, fields[0].type, fields[1].type, fields[2].type, fields[3].type) callconv(.c) R, @ptrCast(f))(obj, s, args[0], args[1], args[2], args[3]),
        else => @compileError("too many args"),
    };
}

fn nsString(s: [*:0]const u8) id {
    return msg(id, objc_getClass("NSString"), "stringWithUTF8String:", .{s});
}

/// Makes sure NSApp exists. `standalone`: this process has no UI of its own (sandbox child,
/// tests): become an accessory app so the window can come to the front.
pub fn ensureApp(standalone: bool) void {
    const app = msg(id, objc_getClass("NSApplication"), "sharedApplication", .{});
    if (standalone) {
        _ = msg(bool, app, "setActivationPolicy:", .{@as(i64, 1)}); // Accessory
        msg(void, app, "activateIgnoringOtherApps:", .{true});
    }
}

/// Dispatches pending AppKit events (for processes that don't run [NSApp run]).
pub fn pumpEvents() void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const app = msg(id, objc_getClass("NSApplication"), "sharedApplication", .{});
    const past = msg(id, objc_getClass("NSDate"), "distantPast", .{});
    const mode = nsString("kCFRunLoopDefaultMode");
    var n: u32 = 0;
    while (n < 64) : (n += 1) {
        const ev = msg(id, app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(u64, std.math.maxInt(u64)), past, mode, true });
        if (ev == null) break;
        msg(void, app, "sendEvent:", .{ev});
    }
}

pub const Window = struct {
    win: id,

    pub fn create(title: []const u8, w: u32, h: u32) Window {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const rect: CGRect = .{ .origin = .{ .x = 200, .y = 200 }, .size = .{ .width = @floatFromInt(@max(w, 100)), .height = @floatFromInt(@max(h, 60)) } };
        const style: u64 = 1 | 2 | 4; // titled | closable | miniaturizable
        const alloc = msg(id, objc_getClass("NSWindow"), "alloc", .{});
        const win = msg(id, alloc, "initWithContentRect:styleMask:backing:defer:", .{ rect, style, @as(u64, 2), false });
        msg(void, win, "setReleasedWhenClosed:", .{false});
        msg(void, win, "setAnimationBehavior:", .{@as(i64, 2)}); // none: no close animation outliving the window
        var tb: [256]u8 = undefined;
        const tz = std.fmt.bufPrintZ(&tb, "{s}", .{title}) catch "Plugin";
        msg(void, win, "setTitle:", .{nsString(tz.ptr)});
        msg(void, win, "center", .{});
        return .{ .win = win };
    }

    /// The NSView* the plugin attaches to.
    pub fn contentView(w: Window) ?*anyopaque {
        return msg(id, w.win, "contentView", .{});
    }

    pub fn setContentSize(w: Window, width: u32, height: u32) void {
        msg(void, w.win, "setContentSize:", .{CGSize{ .width = @floatFromInt(width), .height = @floatFromInt(height) }});
    }

    pub fn show(w: Window) void {
        msg(void, w.win, "makeKeyAndOrderFront:", .{@as(id, null)});
    }

    /// False once the user closed it with the title-bar button.
    pub fn isVisible(w: Window) bool {
        return msg(bool, w.win, "isVisible", .{});
    }

    pub fn destroy(w: Window) void {
        msg(void, w.win, "orderOut:", .{@as(id, null)});
        msg(void, w.win, "close", .{});
        // AppKit may still hold the window in queued events / the current autorelease pool:
        // hand our reference to the next pool drain instead of freeing it now.
        msg(void, w.win, "autorelease", .{});
    }
};
