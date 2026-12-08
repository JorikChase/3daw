//! Runtime library loading for the Linux / Windows backends: every system library (ALSA,
//! PipeWire, X11, Wayland, xkbcommon) is opened with dlopen at run time, so building needs no
//! SDK or headers and a machine without one of them still starts (docs/ports/README.md).
//!
//!   const Alsa = struct { snd_pcm_open: *const fn (...) callconv(.c) c_int, ... };
//!   const a = dl.load(Alsa, &.{ "libasound.so.2" }) orelse return error.NoAlsa;
//!
//! Every field of the table is looked up by its own name. Optional (`?*const fn`) fields may be
//! missing from the library (newer API); a missing required one makes `load` return null.
const std = @import("std");
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(h: ?*anyopaque, sym: [*:0]const u8) ?*anyopaque;
extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(h: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;

const RTLD_NOW: c_int = 2;
const RTLD_LOCAL: c_int = if (builtin.os.tag == .linux) 0 else 4;

/// Opens the first library of `names` that loads.
pub fn open(names: []const [*:0]const u8) ?*anyopaque {
    for (names) |n| {
        const h = if (comptime windows) LoadLibraryA(n) else dlopen(n, RTLD_NOW | RTLD_LOCAL);
        if (h) |x| return x;
    }
    return null;
}

pub fn sym(h: *anyopaque, name: [*:0]const u8) ?*anyopaque {
    return if (comptime windows) GetProcAddress(h, name) else dlsym(h, name);
}

/// Fills table `T` (a struct of C function pointers / data pointers named after their symbols)
/// from the first of `names` that opens.
pub fn load(comptime T: type, names: []const [*:0]const u8) ?T {
    const h = open(names) orelse return null;
    return fill(T, h);
}

pub fn fill(comptime T: type, h: *anyopaque) ?T {
    var t: T = undefined;
    inline for (@typeInfo(T).@"struct".fields) |f| {
        const p = sym(h, f.name ++ "");
        switch (@typeInfo(f.type)) {
            .optional => @field(t, f.name) = if (p) |x| @ptrCast(@alignCast(x)) else null,
            else => @field(t, f.name) = @ptrCast(@alignCast(p orelse return null)),
        }
    }
    return t;
}

/// CLOCK_MONOTONIC in ns: the host time of Linux devices and MIDI (engine `host_time`).
pub fn monotonicNs() u64 {
    if (comptime windows) return 0;
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

test "load: a missing library is null, not a crash" {
    const T = struct { nope: *const fn () callconv(.c) void };
    try std.testing.expect(load(T, &.{"libdoes-not-exist-3daw.so.9"}) == null);
}
