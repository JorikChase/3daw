//! Root of the `test-ui` module: the headless part of src/ui (no GPU, no OS window), so the
//! tests build and run without the Dawn SDK. The full library root is `root.zig`.
pub const types = @import("types.zig");
pub const tokens = @import("tokens.zig");
pub const draw = @import("draw.zig");
pub const view = @import("view.zig");
pub const layout = @import("layout/kit.zig");
/// R14 §6 renderer primitives (shapes, plots, arcs, 7-segment, LED bars).
pub const prim = @import("prim.zig");

test {
    _ = tokens;
    _ = view;
    _ = layout;
    _ = prim;
    _ = @import("view_test.zig");
}
