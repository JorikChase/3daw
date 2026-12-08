//! Root of one plugin binary: `clap_entry` for the device kind chosen at build time
//! (src/fxplug/build_part.zig). clap-wrapper links this static library into .clap/.vst3/.component.
const std = @import("std");
const opts = @import("fxplug_build");
const plugin = @import("plugin.zig");

pub const kind = std.meta.stringToEnum(plugin.Kind, opts.kind) orelse @compileError("unknown fxplug kind");

export const clap_entry = plugin.Entry(kind).entry;
