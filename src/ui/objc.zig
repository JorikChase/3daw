//! Objective-C runtime bridge + Cocoa window, all from Zig (D9, R4): NSWindow (or a
//! non-activating NSPanel for benchmarks/CI), a layer-hosting NSView with a CAMetalLayer that
//! WebGPU renders into, and OS input (mouse, scroll, keys, file drops) converted into
//! `types.Event`s in a queue the window drains every frame.
const std = @import("std");
const T = @import("types.zig");

pub const id = ?*anyopaque;
pub const SEL = ?*anyopaque;
pub const Class = ?*anyopaque;

pub extern fn objc_getClass(name: [*:0]const u8) Class;
pub extern fn sel_registerName(name: [*:0]const u8) SEL;
extern fn objc_msgSend() void;
extern fn objc_allocateClassPair(super: Class, name: [*:0]const u8, extra: usize) Class;
extern fn objc_registerClassPair(cls: Class) void;
extern fn class_addMethod(cls: Class, name: SEL, imp: *const anyopaque, types: [*:0]const u8) bool;
extern fn objc_autoreleasePoolPush() ?*anyopaque;
extern fn objc_autoreleasePoolPop(p: ?*anyopaque) void;

pub const CGPoint = extern struct { x: f64, y: f64 };
pub const CGSize = extern struct { width: f64, height: f64 };
pub const CGRect = extern struct { origin: CGPoint, size: CGSize };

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
        else => @compileError("too many args"),
    };
}

/// D65: System Settings › Accessibility › Display › Reduce motion.
pub fn reduceMotion() bool {
    const ws = msg(id, cls("NSWorkspace"), "sharedWorkspace", .{});
    if (ws == null) return false;
    return msg(bool, ws, "accessibilityDisplayShouldReduceMotion", .{});
}

/// D187: System Settings ▸ Accessibility ▸ Display ▸ Reduce transparency.
pub fn reduceTransparency() bool {
    const ws = msg(id, cls("NSWorkspace"), "sharedWorkspace", .{});
    if (ws == null) return false;
    return msg(bool, ws, "accessibilityDisplayShouldReduceTransparency", .{});
}

pub fn nsString(s: [*:0]const u8) id {
    return msg(id, cls("NSString"), "stringWithUTF8String:", .{s});
}

// ---------------------------------------------------------------- event queue (main thread only)

pub var queue: std.ArrayList(T.Event) = .empty;
pub var queue_gpa: std.mem.Allocator = undefined;
var drop_arena: std.heap.ArenaAllocator = undefined;
/// True between `Window.create` and `shutdown`: events arriving outside that (e.g. AppKit
/// delivering a late mouseMoved while the window closes) are dropped, not allocated.
var active: bool = false;

/// Frees the event queue and the text/drop arena (called by ui.Window.deinit). Safe to call
/// twice; a later `Window.create` starts fresh.
pub fn shutdown() void {
    if (!active) return;
    active = false;
    queue.deinit(queue_gpa);
    queue = .empty;
    drop_arena.deinit();
}
pub var should_close: bool = false;
/// Synchronous hit-check called from `onMouseDown`: returns true only when (x, y) is empty,
/// non-interactive topbar chrome (no button, dropdown, menu, or dialog under the pointer).
pub var topbar_hit_empty: ?*const fn (ctx: *anyopaque, x: f32, y: f32) bool = null;
pub var topbar_hit_ctx: ?*anyopaque = null;
/// Synchronous redraw callback invoked from `windowDidResize:` during AppKit live-resize tracking.
pub var live_resize_cb: ?*const fn (ctx: *anyopaque) void = null;
pub var live_resize_ctx: ?*anyopaque = null;
var in_live_resize: bool = false;
var saved_normal_frame: ?CGRect = null;

/// Call after the window has drained `queue` (drop paths live until then).
pub fn clearQueue() void {
    queue.clearRetainingCapacity();
    _ = drop_arena.reset(.retain_capacity);
}

fn push(e: T.Event) void {
    if (!active) return;
    queue.append(queue_gpa, e) catch {};
}

fn mods(flags: u64) T.Mods {
    return .{ .shift = flags & (1 << 17) != 0, .ctrl = flags & (1 << 18) != 0, .alt = flags & (1 << 19) != 0, .cmd = flags & (1 << 20) != 0 };
}

fn evPoint(view: id, ev: id) [2]f32 {
    const p = msg(CGPoint, ev, "locationInWindow", .{});
    const local = msg(CGPoint, view, "convertPoint:fromView:", .{ p, @as(id, null) });
    const b = msg(CGRect, view, "bounds", .{});
    const o = auxOffset(view);
    return .{ @as(f32, @floatCast(local.x)) + o[0], @as(f32, @floatCast(b.size.height - local.y)) + o[1] };
}

// ---------------------------------------------------------------- D68 detached area windows

/// A detached area's OS window: events from its view are moved into the area's virtual region
/// of the one UI view (`offset`), so the same hit testing and MCP ids work there.
pub const max_aux = 8;
const AuxSlot = struct { view: id = null, window: id = null, offset: [2]f32 = .{ 0, 0 }, closed: bool = false };
var aux_slots: [max_aux]AuxSlot = @splat(.{});

fn auxOffset(view: id) [2]f32 {
    for (aux_slots) |s| if (s.view != null and s.view == view) return s.offset;
    return .{ 0, 0 };
}

fn onAuxClose(_: id, _: SEL, note: id) callconv(.c) void {
    const win = msg(id, note, "object", .{});
    for (&aux_slots) |*s| if (s.window != null and s.window == win) {
        s.closed = true;
    };
}

/// Height of the primary screen (AppKit screen coordinates have a bottom-left origin).
fn primaryHeight() f64 {
    const screens = msg(id, cls("NSScreen"), "screens", .{});
    if (screens == null or msg(u64, screens, "count", .{}) == 0) return 0;
    const s0 = msg(id, screens, "objectAtIndex:", .{@as(u64, 0)});
    return msg(CGRect, s0, "frame", .{}).size.height;
}

/// Top-left of a window's content area on screen, in points with a top-left origin.
pub fn contentTopLeft(win: id) [2]f32 {
    const content = msg(id, win, "contentView", .{});
    const fr = msg(CGRect, content, "frame", .{});
    const scr = msg(CGRect, win, "convertRectToScreen:", .{fr});
    return .{ @floatCast(scr.origin.x), @floatCast(primaryHeight() - scr.origin.y - scr.size.height) };
}

pub const AuxWindow = struct {
    slot: usize,
    window: id,
    view: id,
    layer: id,

    /// A titled, resizable window (another monitor is fine) with a Metal layer, events offset by
    /// `offset`. `screen`: content top-left on screen (top-left origin), else cascaded.
    pub fn surfaceSource(self: *const AuxWindow) @import("gpu.zig").SurfaceSource {
        return .{ .metal = self.layer };
    }

    pub fn create(w: f64, h: f64, screen: ?[2]f32, title: [*:0]const u8, offset: [2]f32) ?AuxWindow {
        registerClasses();
        var slot: ?usize = null;
        for (aux_slots, 0..) |s, k| if (s.view == null) {
            slot = k;
            break;
        };
        const k = slot orelse return null;
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const style: u64 = 1 | 2 | 4 | 8; // titled|closable|miniaturizable|resizable
        const rect = CGRect{ .origin = .{ .x = 200, .y = 200 }, .size = .{ .width = w, .height = h } };
        var win = msg(id, cls("NSWindow"), "alloc", .{});
        win = msg(id, win, "initWithContentRect:styleMask:backing:defer:", .{ rect, style, @as(u64, 2), false });
        msg(void, win, "setTitle:", .{nsString(title)});
        msg(void, win, "setReleasedWhenClosed:", .{false});
        msg(void, win, "setAcceptsMouseMovedEvents:", .{true});
        const local = CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = rect.size };
        var view = msg(id, cls("TDAWView"), "alloc", .{});
        view = msg(id, view, "initWithFrame:", .{local});
        const layer = msg(id, cls("CAMetalLayer"), "layer", .{});
        msg(void, layer, "setContentsScale:", .{msg(f64, win, "backingScaleFactor", .{})});
        msg(void, layer, "setOpaque:", .{true});
        msg(void, view, "setLayer:", .{layer});
        msg(void, view, "setWantsLayer:", .{true});
        msg(void, view, "setAutoresizingMask:", .{@as(u64, 2 | 16)});
        msg(void, win, "setContentView:", .{view});
        msg(void, win, "makeFirstResponder:", .{view});
        const delegate = msg(id, msg(id, cls("TDAWAuxDelegate"), "alloc", .{}), "init", .{});
        msg(void, win, "setDelegate:", .{delegate});
        if (screen) |sc| {
            // setFrameTopLeftPoint takes the window frame's top-left (title bar included)
            const fr = msg(CGRect, win, "frame", .{});
            const title_h = fr.size.height - h;
            msg(void, win, "setFrameTopLeftPoint:", .{CGPoint{ .x = sc[0], .y = primaryHeight() - sc[1] + title_h }});
        } else msg(void, win, "center", .{});
        msg(void, win, "makeKeyAndOrderFront:", .{@as(id, null)});
        aux_slots[k] = .{ .view = view, .window = win, .offset = offset };
        return .{ .slot = k, .window = win, .view = view, .layer = layer };
    }

    pub fn setOffset(a: *const AuxWindow, offset: [2]f32) void {
        aux_slots[a.slot].offset = offset;
    }

    /// The user closed it (red button); cleared by `close`.
    pub fn closedByUser(a: *const AuxWindow) bool {
        return aux_slots[a.slot].closed;
    }

    pub fn sizePoints(a: *const AuxWindow) struct { w: f32, h: f32, scale: f32 } {
        const b = msg(CGRect, a.view, "bounds", .{});
        const scale = msg(f64, a.window, "backingScaleFactor", .{});
        msg(void, a.layer, "setContentsScale:", .{scale});
        return .{ .w = @floatCast(b.size.width), .h = @floatCast(b.size.height), .scale = @floatCast(scale) };
    }

    pub fn screenTopLeft(a: *const AuxWindow) [2]f32 {
        return contentTopLeft(a.window);
    }

    pub fn close(a: *AuxWindow) void {
        const win = a.window;
        aux_slots[a.slot] = .{}; // first, so windowWillClose finds no slot
        msg(void, win, "setDelegate:", .{@as(id, null)});
        msg(void, win, "close", .{});
        msg(void, win, "release", .{}); // alloc'd here, not released on close
    }
};

fn onMouseDown(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    const clicks = msg(i64, ev, "clickCount", .{});
    // Only empty non-interactive topbar chrome drags/zooms the main window; buttons & dropdowns never drag it.
    const o = auxOffset(self);
    if (o[0] == 0 and o[1] == 0) {
        if (topbar_hit_empty) |is_empty| if (topbar_hit_ctx) |ctx| if (is_empty(ctx, p[0], p[1])) {
            const win = msg(id, self, "window", .{});
            if (win != null) {
                if (clicks >= 2) {
                    snapWindow(win, .fill_toggle);
                } else {
                    msg(void, win, "performWindowDragWithEvent:", .{ev});
                }
                return;
            }
        };
    }
    push(.{ .pointer_down = .{ .x = p[0], .y = p[1], .mods = mods(msg(u64, ev, "modifierFlags", .{})), .clicks = @intCast(std.math.clamp(clicks, 1, 255)) } });
}
fn onRightMouseDown(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    push(.{ .pointer_down = .{ .x = p[0], .y = p[1], .button = .right, .mods = mods(msg(u64, ev, "modifierFlags", .{})) } });
}
fn onMouseDragged(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    push(.{ .pointer_move = .{ .x = p[0], .y = p[1], .mods = mods(msg(u64, ev, "modifierFlags", .{})) } });
}
fn onMouseMoved(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    push(.{ .pointer_move = .{ .x = p[0], .y = p[1], .mods = mods(msg(u64, ev, "modifierFlags", .{})) } });
}

/// A modifier pressed or let go (no key event): a pointer move where the pointer is, so a drag
/// in progress sees it at once (⌥ switches a move into a copy, as in Live).
fn onFlagsChanged(self: id, _: SEL, ev: id) callconv(.c) void {
    if (!active) return;
    const win = msg(id, self, "window", .{});
    if (win == null) return;
    const wp = msg(CGPoint, win, "mouseLocationOutsideOfEventStream", .{});
    const local = msg(CGPoint, self, "convertPoint:fromView:", .{ wp, @as(id, null) });
    const b = msg(CGRect, self, "bounds", .{});
    if (local.x < 0 or local.y < 0 or local.x > b.size.width or local.y > b.size.height) return;
    const o = auxOffset(self);
    push(.{ .pointer_move = .{ .x = @as(f32, @floatCast(local.x)) + o[0], .y = @as(f32, @floatCast(b.size.height - local.y)) + o[1], .mods = mods(msg(u64, ev, "modifierFlags", .{})) } });
}

fn onMouseUp(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    push(.{ .pointer_up = .{ .x = p[0], .y = p[1], .mods = mods(msg(u64, ev, "modifierFlags", .{})) } });
}
fn onScroll(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    const precise = msg(bool, ev, "hasPreciseScrollingDeltas", .{});
    const k: f64 = if (precise) 1.0 else 12.0;
    push(.{ .scroll = .{
        .x = p[0],
        .y = p[1],
        .dx = @floatCast(-msg(f64, ev, "scrollingDeltaX", .{}) * k),
        .dy = @floatCast(-msg(f64, ev, "scrollingDeltaY", .{}) * k),
        .mods = mods(msg(u64, ev, "modifierFlags", .{})),
    } });
}

fn onMagnify(self: id, _: SEL, ev: id) callconv(.c) void {
    const p = evPoint(self, ev);
    push(.{ .magnify = .{ .x = p[0], .y = p[1], .amount = @floatCast(msg(f64, ev, "magnification", .{})) } });
}

var cursor_shown: T.Cursor = .arrow;
/// Show the view's cursor (set every frame while not the arrow: AppKit resets it).
pub fn setCursor(c: T.Cursor) void {
    if (c == .arrow and cursor_shown == .arrow) return;
    cursor_shown = c;
    const name: [*:0]const u8 = switch (c) {
        .arrow => "arrowCursor",
        .resize_ew, .stretch => "resizeLeftRightCursor",
        .resize_ns => "resizeUpDownCursor",
        .pointing_hand => "pointingHandCursor",
        .open_hand => "openHandCursor",
        .closed_hand => "closedHandCursor",
        .copy => "dragCopyCursor",
    };
    msg(void, msg(id, cls("NSCursor"), name, .{}), "set", .{});
}

/// macOS virtual key codes (physical keys, layout-independent).
fn mapKey(code: u16) T.Key {
    return switch (code) {
        9 => .v,
        49 => .space,
        117 => .delete,
        51 => .backspace,
        6 => .z,
        17 => .t,
        5 => .g,
        0 => .a,
        8 => .c,
        2 => .d,
        32 => .u,
        38 => .j,
        37 => .l,
        40 => .k,
        29 => .digit0,
        18 => .digit1,
        19 => .digit2,
        20 => .digit3,
        21 => .digit4,
        23 => .digit5,
        22 => .digit6,
        26 => .digit7,
        28 => .digit8,
        25 => .digit9,
        11 => .b,
        14 => .e,
        4 => .h,
        34 => .i,
        46 => .m,
        16 => .y,
        41 => .semicolon,
        39 => .quote,
        45 => .n,
        31 => .o,
        35 => .p,
        15 => .r,
        1 => .s,
        13 => .w,
        7 => .x,
        44 => .slash,
        33 => .bracket_left,
        30 => .bracket_right,
        111 => .f12,
        122 => .f1,
        120 => .f2,
        99 => .f3,
        118 => .f4,
        96 => .f5,
        97 => .f6,
        98 => .f7,
        100 => .f8,
        101 => .f9,
        109 => .f10,
        103 => .f11,
        116 => .page_up,
        121 => .page_down,
        24, 69 => .equal, // =/+ and keypad +
        27, 78 => .minus, // - and keypad -
        48 => .tab,
        3 => .f,
        53 => .escape,
        36, 76 => .enter,
        115 => .home,
        123 => .left,
        124 => .right,
        126 => .up,
        125 => .down,
        else => .other,
    };
}
/// Test hook: feed an event through the same OS-side queue the Cocoa handlers use (text and
/// drop paths copied into the queue's arena), for leak checks of the platform layer.
pub fn simulateOsEvent(e: T.Event) void {
    if (!active) return;
    switch (e) {
        .text => |t| pushText(t.text),
        .file_drop => |d| {
            const a = drop_arena.allocator();
            const paths = a.alloc([]const u8, d.paths.len) catch return;
            for (d.paths, 0..) |pth, i| paths[i] = a.dupe(u8, pth) catch return;
            push(.{ .file_drop = .{ .x = d.x, .y = d.y, .paths = paths } });
        },
        else => push(e),
    }
}

fn pushText(s: []const u8) void {
    if (!active) return;
    if (s.len == 0) return;
    for (s) |b| if (b < 0x20 or b == 0x7f) return; // control characters are keys, not text
    if (s.len >= 3 and s[0] == 0xEF and s[1] >= 0x9C and s[1] <= 0xA3) return; // U+F700.. function keys
    const t = drop_arena.allocator().dupe(u8, s) catch return;
    push(.{ .text = .{ .text = t } });
}

fn onKeyDown(_: id, _: SEL, ev: id) callconv(.c) void {
    if (!active) return;
    const flags = msg(u64, ev, "modifierFlags", .{});
    const code = msg(u16, ev, "keyCode", .{});
    const cmd = flags & (1 << 20) != 0;
    if (code == 12 and cmd) should_close = true; // Cmd+Q (no menu bar)
    push(.{ .key = .{ .key = mapKey(code), .mods = mods(flags), .repeat = msg(bool, ev, "isARepeat", .{}) } });
    if (cmd and code == 9) { // Cmd+V: paste text into the focused field (⌘K, Join)
        const pb = msg(id, cls("NSPasteboard"), "generalPasteboard", .{});
        const str = msg(id, pb, "stringForType:", .{nsString("public.utf8-plain-text")});
        if (str != null) if (msg(?[*:0]const u8, str, "UTF8String", .{})) |cs| {
            const t = drop_arena.allocator().dupe(u8, std.mem.span(cs)) catch return;
            push(.{ .text = .{ .text = t } });
        };
        return;
    }
    if (cmd or flags & (1 << 18) != 0) return;
    const chars = msg(id, ev, "characters", .{});
    if (chars == null) return;
    if (msg(?[*:0]const u8, chars, "UTF8String", .{})) |cs| pushText(std.mem.span(cs));
}

fn onKeyUp(_: id, _: SEL, ev: id) callconv(.c) void {
    if (!active) return;
    push(.{ .key_up = .{ .key = mapKey(msg(u16, ev, "keyCode", .{})) } });
}

// ---------------------------------------------------------------- file dialogs (platform.file_dialog)

const fd = @import("platform").file_dialog;

/// platform.file_dialog's macOS backend, installed with the window.
pub const dialog_backend: fd.Backend = .{ .open = dialogOpen, .save = dialogSave };

fn nsStringZ(a: std.mem.Allocator, s: []const u8) !id {
    return nsString((try a.dupeZ(u8, s)).ptr);
}

fn setCommon(a: std.mem.Allocator, panel: id, title: []const u8, exts: []const []const u8, folder: []const u8) !void {
    msg(void, panel, "setMessage:", .{try nsStringZ(a, title)});
    if (exts.len > 0) {
        const arr = msg(id, cls("NSMutableArray"), "array", .{});
        for (exts) |e| msg(void, arr, "addObject:", .{try nsStringZ(a, e)});
        msg(void, panel, "setAllowedFileTypes:", .{arr});
    }
    if (folder.len > 0) {
        const url = msg(id, cls("NSURL"), "fileURLWithPath:isDirectory:", .{ try nsStringZ(a, folder), true });
        msg(void, panel, "setDirectoryURL:", .{url});
    }
}

fn urlPath(a: std.mem.Allocator, url: id) !?[]const u8 {
    if (url == null or !msg(bool, url, "isFileURL", .{})) return null;
    const cstr = msg(?[*:0]const u8, msg(id, url, "path", .{}), "UTF8String", .{}) orelse return null;
    return try a.dupe(u8, std.mem.span(cstr));
}

/// NSOpenPanel, modal on the main thread (audio keeps running on its own thread).
fn dialogOpen(a: std.mem.Allocator, o: fd.OpenOpts, folder: []const u8) anyerror![]const []const u8 {
    const panel = msg(id, cls("NSOpenPanel"), "openPanel", .{});
    if (panel == null) return &.{};
    msg(void, panel, "setAllowsMultipleSelection:", .{o.multi});
    msg(void, panel, "setCanChooseDirectories:", .{o.folders or o.folders_only});
    msg(void, panel, "setCanChooseFiles:", .{!o.folders_only});
    msg(void, panel, "setTreatsFilePackagesAsDirectories:", .{false});
    try setCommon(a, panel, o.title, o.exts, folder);
    if (msg(i64, panel, "runModal", .{}) != 1) return &.{}; // NSModalResponseOK
    const urls = msg(id, panel, "URLs", .{});
    if (urls == null) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (0..msg(u64, urls, "count", .{})) |i| if (try urlPath(a, msg(id, urls, "objectAtIndex:", .{@as(u64, i)}))) |p| try out.append(a, p);
    return out.items;
}

/// NSSavePanel (asks before overwriting), modal on the main thread.
fn dialogSave(a: std.mem.Allocator, o: fd.SaveOpts, folder: []const u8) anyerror!?[]const u8 {
    const panel = msg(id, cls("NSSavePanel"), "savePanel", .{});
    if (panel == null) return null;
    msg(void, panel, "setCanCreateDirectories:", .{true});
    try setCommon(a, panel, o.title, if (o.ext.len > 0) &.{o.ext} else &.{}, folder);
    if (o.name.len > 0) msg(void, panel, "setNameFieldStringValue:", .{try nsStringZ(a, o.name)});
    if (msg(i64, panel, "runModal", .{}) != 1) return null;
    return try urlPath(a, msg(id, panel, "URL", .{}));
}

/// For `Request.copy_text` (Share dialog): put text on the general pasteboard.
pub fn copyToClipboard(text: []const u8) void {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{text[0..@min(text.len, buf.len - 1)]}) catch return;
    const pb = msg(id, cls("NSPasteboard"), "generalPasteboard", .{});
    _ = msg(i64, pb, "clearContents", .{});
    _ = msg(bool, pb, "setString:forType:", .{ nsString(z.ptr), nsString("public.utf8-plain-text") });
}

fn yes(_: id, _: SEL) callconv(.c) bool {
    return true;
}
fn no(_: id, _: SEL) callconv(.c) bool {
    return false;
}
fn yesWithArg(_: id, _: SEL, _: id) callconv(.c) bool {
    return true;
}

// file drops: NSDraggingDestination on the view
fn onDragEnter(_: id, _: SEL, _: id) callconv(.c) u64 {
    return 1; // NSDragOperationCopy
}
fn onPerformDrag(self: id, _: SEL, info: id) callconv(.c) bool {
    if (!active) return false;
    const pb = msg(id, info, "draggingPasteboard", .{});
    const classes = msg(id, cls("NSArray"), "arrayWithObject:", .{cls("NSURL")});
    const urls = msg(id, pb, "readObjectsForClasses:options:", .{ classes, @as(id, null) });
    if (urls == null) return false;
    const n = msg(u64, urls, "count", .{});
    const a = drop_arena.allocator();
    const paths = a.alloc([]const u8, n) catch return false;
    var k: usize = 0;
    for (0..n) |i| {
        const url = msg(id, urls, "objectAtIndex:", .{@as(u64, i)});
        if (!msg(bool, url, "isFileURL", .{})) continue;
        const cstr = msg(?[*:0]const u8, msg(id, url, "path", .{}), "UTF8String", .{}) orelse continue;
        paths[k] = a.dupe(u8, std.mem.span(cstr)) catch continue;
        k += 1;
    }
    const wp = msg(CGPoint, info, "draggingLocation", .{});
    const local = msg(CGPoint, self, "convertPoint:fromView:", .{ wp, @as(id, null) });
    const b = msg(CGRect, self, "bounds", .{});
    if (k > 0) push(.{ .file_drop = .{ .x = @floatCast(local.x), .y = @floatCast(b.size.height - local.y), .paths = paths[0..k] } });
    return k > 0;
}

fn onWindowClose(_: id, _: SEL, _: id) callconv(.c) void {
    should_close = true;
}

fn onWindowResize(_: id, _: SEL, _: id) callconv(.c) void {
    if (!active or in_live_resize) return;
    if (live_resize_cb) |cb| if (live_resize_ctx) |ctx| {
        in_live_resize = true;
        defer in_live_resize = false;
        cb(ctx);
    };
}

fn screenVisibleFrame(win: id) CGRect {
    var scr = msg(id, win, "screen", .{});
    if (scr == null) scr = msg(id, cls("NSScreen"), "mainScreen", .{});
    if (scr == null) return .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1440, .height = 900 } };
    return msg(CGRect, scr, "visibleFrame", .{});
}

fn rectNear(a: CGRect, b: CGRect) bool {
    return @abs(a.origin.x - b.origin.x) <= 6 and @abs(a.origin.y - b.origin.y) <= 6 and
        @abs(a.size.width - b.size.width) <= 6 and @abs(a.size.height - b.size.height) <= 6;
}

fn onWindowStandardFrame(_: id, _: SEL, win: id, _: CGRect) callconv(.c) CGRect {
    return screenVisibleFrame(win);
}

fn snapWindow(win: id, mode: T.WindowSnap) void {
    const vf = screenVisibleFrame(win);
    const cur = msg(CGRect, win, "frame", .{});
    const half_w = @floor(vf.size.width * 0.5);
    const left_r = CGRect{ .origin = vf.origin, .size = .{ .width = half_w, .height = vf.size.height } };
    const right_r = CGRect{ .origin = .{ .x = vf.origin.x + half_w, .y = vf.origin.y }, .size = .{ .width = vf.size.width - half_w, .height = vf.size.height } };
    const is_snapped = rectNear(cur, vf) or rectNear(cur, left_r) or rectNear(cur, right_r);
    if (!is_snapped) saved_normal_frame = cur;

    const target: CGRect = switch (mode) {
        .fill_toggle => if (rectNear(cur, vf)) (saved_normal_frame orelse CGRect{
            .origin = .{ .x = vf.origin.x + @floor((vf.size.width - @min(1440.0, vf.size.width * 0.85)) * 0.5), .y = vf.origin.y + @floor((vf.size.height - @min(900.0, vf.size.height * 0.85)) * 0.5) },
            .size = .{ .width = @min(1440.0, vf.size.width * 0.85), .height = @min(900.0, vf.size.height * 0.85) },
        }) else vf,
        .left_half => left_r,
        .right_half => right_r,
        .center => blk: {
            const base = saved_normal_frame orelse CGRect{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = @min(1440.0, vf.size.width * 0.85), .height = @min(900.0, vf.size.height * 0.85) },
            };
            const w = @min(base.size.width, vf.size.width);
            const h = @min(base.size.height, vf.size.height);
            break :blk .{ .origin = .{ .x = vf.origin.x + @floor((vf.size.width - w) * 0.5), .y = vf.origin.y + @floor((vf.size.height - h) * 0.5) }, .size = .{ .width = w, .height = h } };
        },
    };
    msg(void, win, "setFrame:display:animate:", .{ target, true, true });
}

var classes_registered = false;
fn registerClasses() void {
    if (classes_registered) return;
    classes_registered = true;
    const v = objc_allocateClassPair(objc_getClass("NSView"), "TDAWView", 0);
    const add = struct {
        fn m(c: Class, name: [*:0]const u8, imp: *const anyopaque, types: [*:0]const u8) void {
            _ = class_addMethod(c, sel_registerName(name), imp, types);
        }
    }.m;
    add(v, "mouseDown:", @ptrCast(&onMouseDown), "v@:@");
    add(v, "rightMouseDown:", @ptrCast(&onRightMouseDown), "v@:@");
    add(v, "rightMouseDragged:", @ptrCast(&onMouseDragged), "v@:@"); // D81 press-drag-release menus
    add(v, "rightMouseUp:", @ptrCast(&onMouseUp), "v@:@");
    add(v, "mouseDragged:", @ptrCast(&onMouseDragged), "v@:@");
    add(v, "mouseUp:", @ptrCast(&onMouseUp), "v@:@");
    add(v, "mouseMoved:", @ptrCast(&onMouseMoved), "v@:@"); // hover (⌘K chips reveal, presence)
    add(v, "scrollWheel:", @ptrCast(&onScroll), "v@:@");
    add(v, "magnifyWithEvent:", @ptrCast(&onMagnify), "v@:@");
    add(v, "keyDown:", @ptrCast(&onKeyDown), "v@:@");
    add(v, "keyUp:", @ptrCast(&onKeyUp), "v@:@");
    add(v, "flagsChanged:", @ptrCast(&onFlagsChanged), "v@:@");
    add(v, "acceptsFirstResponder", @ptrCast(&yes), "c@:");
    add(v, "acceptsFirstMouse:", @ptrCast(&yesWithArg), "c@:@");
    add(v, "mouseDownCanMoveWindow", @ptrCast(&no), "c@:");
    add(v, "draggingEntered:", @ptrCast(&onDragEnter), "Q@:@");
    add(v, "draggingUpdated:", @ptrCast(&onDragEnter), "Q@:@");
    add(v, "performDragOperation:", @ptrCast(&onPerformDrag), "c@:@");
    objc_registerClassPair(v);
    const d = objc_allocateClassPair(objc_getClass("NSObject"), "TDAWDelegate", 0);
    add(d, "windowWillClose:", @ptrCast(&onWindowClose), "v@:@");
    add(d, "windowDidResize:", @ptrCast(&onWindowResize), "v@:@");
    add(d, "windowWillUseStandardFrame:defaultFrame:", @ptrCast(&onWindowStandardFrame), "{CGRect={CGPoint=dd}{CGSize=dd}}@:@{CGRect={CGPoint=dd}{CGSize=dd}}");
    objc_registerClassPair(d);
    const ad = objc_allocateClassPair(objc_getClass("NSObject"), "TDAWAuxDelegate", 0);
    add(ad, "windowWillClose:", @ptrCast(&onAuxClose), "v@:@");
    objc_registerClassPair(ad);
}

pub const Window = struct {
    app: id,
    window: id,
    view: id,
    layer: id,
    delegate: id,

    /// `--offscreen`: the next window is created but never ordered in or activated, and the app
    /// stays an accessory (no Dock icon, never frontmost).
    pub var hidden: bool = false;

    pub fn create(gpa: std.mem.Allocator, width: f64, height: f64, title: [*:0]const u8, transparent: bool, float_panel: bool) Window {
        shutdown(); // a previous window's queue (repeated open/close)
        queue_gpa = gpa;
        drop_arena = std.heap.ArenaAllocator.init(gpa);
        should_close = false;
        active = true;
        if (fd.backend == null) fd.backend = dialog_backend;
        registerClasses();
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const app = msg(id, cls("NSApplication"), "sharedApplication", .{});
        _ = msg(bool, app, "setActivationPolicy:", .{@as(i64, if (hidden) 1 else 0)});
        // titled|closable|miniaturizable|resizable|fullSizeContentView (+ nonactivatingPanel)
        const style: u64 = 1 | 2 | 4 | 8 | (1 << 15) | (if (float_panel) @as(u64, 1 << 7) else 0);
        const rect = CGRect{ .origin = .{ .x = 120, .y = 120 }, .size = .{ .width = width, .height = height } };
        // Subviews are positioned in their superview's coordinates: origin (0,0), never the
        // window's screen origin (that bug offset the whole UI by 120 pt right/up in M1).
        const local = CGRect{ .origin = .{ .x = 0, .y = 0 }, .size = rect.size };
        var win = msg(id, cls(if (float_panel) "NSPanel" else "NSWindow"), "alloc", .{});
        win = msg(id, win, "initWithContentRect:styleMask:backing:defer:", .{ rect, style, @as(u64, 2), false });
        msg(void, win, "setTitle:", .{nsString(title)});
        msg(void, win, "setTitlebarAppearsTransparent:", .{true});
        msg(void, win, "setTitleVisibility:", .{@as(i64, 1)}); // hidden: the transport bar is the chrome
        msg(void, win, "setMovableByWindowBackground:", .{false});
        msg(void, win, "setContentMinSize:", .{CGSize{ .width = 640, .height = 400 }});
        msg(void, win, "setReleasedWhenClosed:", .{false});
        msg(void, win, "setAcceptsMouseMovedEvents:", .{true});
        saved_normal_frame = null;

        var view = msg(id, cls("TDAWView"), "alloc", .{});
        view = msg(id, view, "initWithFrame:", .{local});
        const layer = msg(id, cls("CAMetalLayer"), "layer", .{});
        msg(void, layer, "setContentsScale:", .{msg(f64, win, "backingScaleFactor", .{})});
        msg(void, view, "setLayer:", .{layer});
        msg(void, view, "setWantsLayer:", .{true});
        const types = msg(id, cls("NSArray"), "arrayWithObject:", .{nsString("public.file-url")});
        msg(void, view, "registerForDraggedTypes:", .{types});
        if (transparent) {
            msg(void, win, "setOpaque:", .{false});
            msg(void, win, "setBackgroundColor:", .{msg(id, cls("NSColor"), "clearColor", .{})});
            msg(void, layer, "setOpaque:", .{false});
        } else msg(void, layer, "setOpaque:", .{true});
        // R5: plugin editors (NSViews) go beside the Metal view, so contentView is a plain container
        var container = msg(id, cls("NSView"), "alloc", .{});
        container = msg(id, container, "initWithFrame:", .{local});
        msg(void, view, "setAutoresizingMask:", .{@as(u64, 2 | 16)}); // width|height sizable
        msg(void, container, "addSubview:", .{view});
        msg(void, win, "setContentView:", .{container});
        msg(void, win, "makeFirstResponder:", .{view});
        const delegate = msg(id, msg(id, cls("TDAWDelegate"), "alloc", .{}), "init", .{});
        msg(void, win, "setDelegate:", .{delegate});
        msg(void, win, "center", .{});
        if (hidden) {
            msg(void, app, "finishLaunching", .{});
            return .{ .app = app, .window = win, .view = view, .layer = layer, .delegate = delegate };
        }
        msg(void, win, "makeKeyAndOrderFront:", .{@as(id, null)});
        if (float_panel) {
            // benchmarks/CI must be composited even when a full-screen app owns the Space (R4 §2)
            msg(void, win, "setCollectionBehavior:", .{@as(u64, (1 << 0) | (1 << 8))});
            msg(void, win, "setLevel:", .{@as(i64, 25)});
            msg(void, win, "orderFrontRegardless", .{});
        } else {
            // Enable native macOS green-button hover menu (Fill / Left / Right / Fullscreen)
            msg(void, win, "setCollectionBehavior:", .{@as(u64, 1 << 7)});
        }
        msg(void, app, "finishLaunching", .{});
        msg(void, app, "activateIgnoringOtherApps:", .{true});
        return .{ .app = app, .window = win, .view = view, .layer = layer, .delegate = delegate };
    }

    /// The window's content view: a plain container whose first subview is the Metal view.
    /// Plugin editor NSViews (D54) are added to it as later subviews, so they draw above Metal.
    /// The CAMetalLayer the GPU surface is made from.
    pub fn surfaceSource(self: *const Window) @import("gpu.zig").SurfaceSource {
        return .{ .metal = self.layer };
    }

    pub fn contentView(self: *const Window) id {
        return msg(id, self.window, "contentView", .{});
    }

    /// Adds `sub` to the content view (once) and sets its frame from a top-left rect in window
    /// points (the container is not flipped: y = height - top - h). `rect == null` removes it.
    pub fn placeSubview(self: *const Window, sub: id, rect: ?[4]f64) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const content = self.contentView();
        const r = rect orelse return msg(void, sub, "removeFromSuperview", .{});
        if (msg(id, sub, "superview", .{}) != content) msg(void, content, "addSubview:", .{sub});
        const b = msg(CGRect, content, "bounds", .{});
        const frame = CGRect{ .origin = .{ .x = r[0], .y = b.size.height - r[1] - r[3] }, .size = .{ .width = r[2], .height = r[3] } };
        msg(void, sub, "setFrame:", .{frame});
    }

    /// In native fullscreen (NSWindowStyleMaskFullScreen): the window buttons are hidden.
    pub fn fullscreen(self: *const Window) bool {
        return msg(u64, self.window, "styleMask", .{}) & (1 << 14) != 0;
    }

    pub fn sizePoints(self: *const Window) struct { w: f32, h: f32, scale: f32 } {
        const b = msg(CGRect, self.view, "bounds", .{});
        const scale = msg(f64, self.window, "backingScaleFactor", .{});
        msg(void, self.layer, "setContentsScale:", .{scale});
        return .{ .w = @floatCast(b.size.width), .h = @floatCast(b.size.height), .scale = @floatCast(scale) };
    }

    /// The Metal view's frame vs the window's content area, in points (layout check).
    pub fn viewGeometry(self: *const Window) struct { view: CGRect, content: CGRect, layer: CGRect } {
        const content = msg(id, self.window, "contentView", .{});
        return .{
            .view = msg(CGRect, self.view, "frame", .{}),
            .content = msg(CGRect, content, "bounds", .{}),
            .layer = msg(CGRect, self.layer, "frame", .{}),
        };
    }

    pub fn setContentSize(self: *Window, w: f64, h: f64) void {
        msg(void, self.window, "setContentSize:", .{CGSize{ .width = w, .height = h }});
    }

    pub fn snap(self: *Window, mode: T.WindowSnap) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        snapWindow(self.window, mode);
    }

    pub fn visible(self: *const Window) bool {
        return (msg(u64, self.window, "occlusionState", .{}) & (1 << 1)) != 0;
    }

    pub fn maxFps(self: *const Window) i64 {
        const screen = msg(id, self.window, "screen", .{});
        if (screen == null) return 60;
        return msg(i64, screen, "maximumFramesPerSecond", .{});
    }

    pub fn pumpEvents(self: *Window) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        const distant_past = msg(id, cls("NSDate"), "distantPast", .{});
        const mode = nsString("kCFRunLoopDefaultMode");
        while (true) {
            const ev = msg(id, self.app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(u64, std.math.maxInt(u64)), distant_past, mode, true });
            if (ev == null) break;
            msg(void, self.app, "sendEvent:", .{ev});
        }
    }

    pub fn close(self: *Window) void {
        msg(void, self.window, "close", .{});
    }

    /// Top-left of the content area on screen (points, top-left origin).
    pub fn screenTopLeft(self: *const Window) [2]f32 {
        return contentTopLeft(self.window);
    }
};
