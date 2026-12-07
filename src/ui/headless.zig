//! Root of the `test-ui` module: the headless part of src/ui (no GPU, no OS window), so the
//! tests build and run without the Dawn SDK. The full library root is `root.zig`.
pub const types = @import("types.zig");
pub const tokens = @import("tokens.zig");
pub const draw = @import("draw.zig");
pub const view = @import("view.zig");
pub const layout = @import("layout/kit.zig");

test {
    _ = tokens;
    _ = view;
    _ = layout;
    _ = @import("view_test.zig");
    _ = @import("area_tree.zig");
    _ = @import("workspace.zig");
    _ = @import("areas_test.zig");
}
