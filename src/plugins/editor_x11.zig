//! Linux plugin editor windows (editor.zig picks this backend): X11 windows from
//! src/platform/x11.zig. A floating editor is a top-level window; a docked one is a child of the
//! host's X11 window (`parent` = its XID). The plugin reparents its own window into ours.
//! Handles cross the API as `?*anyopaque` holding the XID (CLAP's clap_window union).
const std = @import("std");
const x11 = @import("platform").x11;
const Rect = @import("types.zig").Rect;

pub const clap_api = @import("clap_abi.zig").WINDOW_API_X11;

pub fn ensureApp(_: bool) void {}
pub fn backgroundOnly() void {}
/// Each editor drains its own connection in `isVisible`; nothing global to pump.
pub fn pumpEvents() void {}

fn handle(e: ?x11.Embed) ?*anyopaque {
    const x = e orelse return null;
    return @ptrFromInt(x.win);
}

pub const Window = struct {
    embed: ?x11.Embed,
    size_: [2]u32,

    pub fn create(title: []const u8, w: u32, h: u32) Window {
        var tb: [256]u8 = undefined;
        const tz = std.fmt.bufPrintZ(&tb, "{s}", .{title}) catch "Plugin";
        const e = x11.Embed.create(null, tz, @max(w, 100), @max(h, 60), .{ 200, 200 }) catch |err| blk: {
            std.log.warn("plugin editor: no X11 window ({t})", .{err});
            break :blk null;
        };
        return .{ .embed = e, .size_ = .{ w, h } };
    }
    pub fn contentView(w: Window) ?*anyopaque {
        return handle(w.embed);
    }
    pub fn setContentSize(w: Window, width: u32, height: u32) void {
        if (w.embed) |e| e.resize(width, height);
    }
    pub fn show(_: Window) void {}
    pub fn isVisible(w: Window) bool {
        const e = w.embed orelse return false;
        return e.pump();
    }
    pub fn destroy(w: Window) void {
        if (w.embed) |e| e.destroy();
    }
};

pub const View = struct {
    embed: ?x11.Embed,
    r: Rect,

    pub fn create(parent: *anyopaque, r: Rect) View {
        const e = x11.Embed.create(@intFromPtr(parent), "", @intFromFloat(@max(1, r.w)), @intFromFloat(@max(1, r.h)), .{ @intFromFloat(r.x), @intFromFloat(r.y) }) catch null;
        return .{ .embed = e, .r = r };
    }
    pub fn nsView(v: View) ?*anyopaque {
        return handle(v.embed);
    }
    pub fn setRect(v: View, r: Rect) void {
        if (v.embed) |e| e.moveResize(.{ @intFromFloat(r.x), @intFromFloat(r.y) }, @intFromFloat(@max(1, r.w)), @intFromFloat(@max(1, r.h)));
    }
    pub fn size(v: View) [2]f64 {
        return .{ v.r.w, v.r.h };
    }
    pub fn setSize(v: View, w: f64, h: f64) void {
        if (v.embed) |e| e.resize(@intFromFloat(@max(1, w)), @intFromFloat(@max(1, h)));
    }
    pub fn destroy(v: View) void {
        if (v.embed) |e| e.destroy();
    }
};

/// The plugin's own child window size: not tracked on X11 yet (callers fall back to
/// the size the plugin reports through its gui extension).
pub fn firstSubviewSize(_: *anyopaque) ?[2]f64 {
    return null;
}
pub fn windowContentSize(w: Window) [2]f64 {
    return .{ @floatFromInt(w.size_[0]), @floatFromInt(w.size_[1]) };
}
