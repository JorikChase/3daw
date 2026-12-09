//! D71: 3DAW devices as plugins (CLAP; VST3 + AUv2 through clap-wrapper). See
//! docs/plugins/fx-as-plugins.md.
pub const params = @import("params.zig");
pub const plugin = @import("plugin.zig");
pub const instplug = @import("instplug.zig");

test {
    _ = params;
    _ = @import("tests.zig");
    _ = @import("tests_bundles.zig");
    _ = @import("tests_inst.zig");
}
