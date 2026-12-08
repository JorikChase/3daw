//! Root of one plugin binary for the device kind chosen at build time (build_part.zig).
//!   * dynamic build (tests, 3DAW's own host): exports `clap_entry` directly.
//!   * static build (clap-wrapper, CMakeLists.txt): exports tdaw_fx_init / _deinit /
//!     _get_factory; clap-wrapper's per-format entry (entry.cpp) builds `clap_entry` from them,
//!     so the same static library becomes the .clap, the .vst3 and the .component.
const std = @import("std");
const opts = @import("fxplug_build");
const plugin = @import("plugin.zig");

pub const kind = std.meta.stringToEnum(plugin.Kind, opts.kind) orelse @compileError("unknown fxplug kind");
const E = plugin.Entry(kind);

comptime {
    if (opts.export_entry) {
        @export(&E.entry, .{ .name = "clap_entry" });
    } else {
        @export(&tdaw_fx_init, .{ .name = "tdaw_fx_init" });
        @export(&tdaw_fx_deinit, .{ .name = "tdaw_fx_deinit" });
        @export(&tdaw_fx_get_factory, .{ .name = "tdaw_fx_get_factory" });
    }
}

fn tdaw_fx_init(path: [*:0]const u8) callconv(.c) bool {
    return E.entry.init(path);
}
fn tdaw_fx_deinit() callconv(.c) void {
    E.entry.deinit();
}
fn tdaw_fx_get_factory(id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    return E.entry.get_factory(id);
}
