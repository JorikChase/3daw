//! Where the shim dylib, the helper executable and the catalog live.
//! Lookup order: env override → absolute path baked in by build_part (dev builds) → next to the
//! running executable (installed app: zig-out/bin, or Contents/MacOS + ../Frameworks).
const std = @import("std");
const sys = @import("sys.zig");
const opts = @import("plugins_build");

const linux = @import("builtin").os.tag == .linux;
pub const shim_name = if (linux) "libtdaw_pluginhost.so" else "libtdaw_pluginhost.dylib";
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

/// struct passwd: BSD/macOS layout, or glibc's (no change/class/expire).
const Passwd = if (linux)
    extern struct { name: ?[*:0]u8, passwd: ?[*:0]u8, uid: u32, gid: u32, gecos: ?[*:0]u8, dir: ?[*:0]u8, shell: ?[*:0]u8 }
else
    extern struct { name: ?[*:0]u8, passwd: ?[*:0]u8, uid: u32, gid: u32, change: c_long, class: ?[*:0]u8, gecos: ?[*:0]u8, dir: ?[*:0]u8, shell: ?[*:0]u8, expire: c_long };
extern "c" fn getpwuid(uid: u32) ?*Passwd;
extern "c" fn getuid() u32;

/// The user's real home folder from the user database, NOT $HOME: test runs and screenshot
/// scripts start the app with HOME=<scratch>, and the plugin cache must still be the machine's.
pub fn realHome(buf: []u8) ?[]const u8 {
    if (getpwuid(getuid())) |pw| if (pw.dir) |d| return std.fmt.bufPrint(buf, "{s}", .{std.mem.span(d)}) catch null;
    const home = sys.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}", .{std.mem.span(home)}) catch null;
}

/// Machine-wide scan cache + blocklist: TDAW_PLUGIN_CACHE (a file path; tests and e2e point it at
/// a temp dir), else <real home>/Library/Caches/3DAW/plugins/catalog.json. Shared by every
/// prefs folder and every HOME override, so a fresh-prefs run never rescans (and never reopens
/// a plugin that shows a dialog).
pub fn defaultCachePath(buf: []u8) ?[]const u8 {
    if (sys.getenv("TDAW_PLUGIN_CACHE")) |e| {
        const s = std.mem.span(e);
        if (s.len > 0) return std.fmt.bufPrint(buf, "{s}", .{s}) catch null;
    }
    var hb: [1024]u8 = undefined;
    const home = realHome(&hb) orelse return null;
    // Linux: the XDG cache folder (~/.cache), as other hosts there
    if (linux) return std.fmt.bufPrint(buf, "{s}/.cache/3DAW/plugins/catalog.json", .{home}) catch null;
    return std.fmt.bufPrint(buf, "{s}/Library/Caches/3DAW/plugins/catalog.json", .{home}) catch null;
}
