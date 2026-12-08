const render = @import("render.zig");
const graph = @import("graph.zig");
pub const Par = struct {
    pub fn segment(_: *Par, _: *render.Renderer, _: *const graph.Graph, _: []f32, _: []f32) bool {
        return false;
    }
};
