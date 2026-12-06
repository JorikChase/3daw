//! Where the shim dylib, the helper executable and the catalog live.
//! Lookup order: env override → absolute path baked in by build_part (dev builds) → next to the
//! running executable (installed app: zig-out/bin, or Contents/MacOS + ../Frameworks).
const std = @import("std");
const sys = @import("sys.zig");
const opts = @import("plugins_build");

pub const shim_name = "libtdaw_pluginhost.dylib";
pub const helper_name = "3daw-plughost";

fn find(buf: []u8, env: [*:0]const u8, baked: []const u8, name: []const u8) ?[:0]const u8 {
    if (sys.getenv(env)) |e| {
        const s = std.mem.span(e);
        if (s.len > 0 and sys.exists(s)) return std.fmt.bufPrintZ(buf, "{s}", .{s}) catch null;
    }
    if (baked.len > 0 and sys.exists(baked)) return std.fmt.bufPrintZ(buf, "{s}", .{baked}) catch null;
    var eb: [2048]u8 = undefined;
    const exe = sys.selfExe(&eb) orelse return null;
    const dir = std.fs.path.dirname(exe) orelse return null;
    for ([_][]const u8{ "", "../Frameworks/", "../lib/" }) |sub| {
        const p = std.fmt.bufPrintZ(buf, "{s}/{s}{s}", .{ dir, sub, name }) catch continue;
        if (sys.exists(p)) return p;
    }
    return null;
}

/// libtdaw_pluginhost.dylib (VST3/AU). Env: TDAW_SHIM.
pub fn shimLib(buf: []u8) ?[:0]const u8 {
    return find(buf, "TDAW_SHIM", opts.shim, shim_name);
}

/// The `3daw-plughost` helper (scanner + sandbox child). Env: TDAW_PLUGHOST.
pub fn helperExe(buf: []u8) ?[:0]const u8 {
    return find(buf, "TDAW_PLUGHOST", opts.plughost, helper_name);
}

/// ~/Library/Application Support/3DAW/plugins.json
pub fn defaultCachePath(buf: []u8) ?[]const u8 {
    const home = sys.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/Library/Application Support/3DAW/plugins.json", .{std.mem.span(home)}) catch null;
}
