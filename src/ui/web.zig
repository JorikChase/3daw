//! Root of the `ui` module in the WebAssembly build (src/web, docs/web/README.md): the same view,
//! layout, themes, text atlas and shader as the desktop app; only the platform layer (canvas,
//! input, WebGPU, audio, files) lives in src/web. No Cocoa, no Dawn.
pub const core = @import("core");
pub const types = @import("types.zig");
pub const tokens = @import("tokens.zig");
pub const draw = @import("draw.zig");
pub const view = @import("view.zig");
pub const prim = @import("prim.zig");
pub const look = @import("look.zig");
pub const theme = @import("theme.zig");
pub const panel_looks = @import("panel_looks.zig");
pub const skin = @import("skin.zig");
pub const layout = @import("layout/kit.zig");
pub const panels = @import("layout/panels.zig");
pub const text = @import("text.zig");
/// The renderer's one shader (src/ui/ui.wgsl); the browser compiles the same source.
pub const wgsl = @embedFile("ui.wgsl") ++ @embedFile("aero_pane.wgsl"); // + R28b prototype panes
/// R22 Liquid Glass: the backdrop passes (blit, blur) and the measured profile LUT.
pub const glass_wgsl = @embedFile("glass.wgsl");
pub const glass_lut = @import("glass_lut.zig");
pub const glass = @import("glass.zig");
/// D111 render dialog helpers (applyLoaded / finished), as on the desktop.
pub const render = @import("render_ui.zig");

pub const View = view.View;
pub const Status = types.Status;
pub const Request = types.Request;
pub const Event = types.Event;
pub const Key = types.Key;
pub const Mods = types.Mods;
