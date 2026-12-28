//! The engine's own data files (Surge XT, GPL-3.0-or-later), embedded for `shim/cmrc/cmrc.hpp`.
const std = @import("std");

const files = [_]struct { []const u8, []const u8 }{
    .{ "configuration.xml", @embedFile("configuration.xml") },
    .{ "memoryWavetable.wt", @embedFile("memoryWavetable.wt") },
    .{ "windows.wt", @embedFile("windows.wt") },
};

export fn tdaw_synth_resource(name: [*:0]const u8, data: *[*]const u8, len: *usize) callconv(.c) bool {
    for (files) |f| if (std.mem.eql(u8, std.mem.span(name), f[0])) {
        data.* = f[1].ptr;
        len.* = f[1].len;
        return true;
    };
    return false;
}
