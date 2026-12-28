//! src/ui — 3DAW M1 user interface (WS-D). See docs/m1/WS-D.md.
//!
//!   var win = try ui.Window.create(gpa, "design/tokens.json", .{ .summaries = …, .response = … });
//!   while (!win.shouldClose()) {
//!       win.waitFrame();                                   // display-paced (CVDisplayLink)
//!       for (win.frame(&project, status)) |req| { … }      // apply edits via core.History
//!   }
//!   win.tree(writer) · win.inject(event) · win.screenshot(gpa, null) → PNG
pub const core = @import("core");
pub const types = @import("types.zig");
pub const tokens = @import("tokens.zig");
pub const draw = @import("draw.zig");
pub const view = @import("view.zig");
/// D111 ⌘R render dialog.
pub const render = @import("render_ui.zig");
/// D119 crash recovery dialog.
pub const recovery = @import("recovery_ui.zig");
/// D120 missing media dialog.
pub const missing = @import("missing_ui.zig");
/// R14 §6 renderer primitives (shapes, plots, arcs, 7-segment, LED bars).
pub const prim = @import("prim.zig");
/// R22 Liquid Glass: glass shapes, toggle, slider bubble (Kind.glass; docs/research/R22-liquid-glass.md).
pub const glass = @import("glass.zig");
/// D109: the glass switch in the Aero and 3die looks.
pub const glass_switch = @import("glass_switch.zig");
/// D123: the bubble slider in the Aero and 3die looks.
pub const glass_slider = @import("glass_slider.zig");
/// D59 / R14 §5 theme files (look + loader, hot reload, guard rails).
pub const look = @import("look.zig");
pub const theme = @import("theme.zig");
pub const panel_looks = @import("panel_looks.zig");
pub const skin = @import("skin.zig");
/// D65/D78 Alien Studio: animation clock + springs, backdrop/glass/orb editors.
pub const anim = @import("anim.zig");
pub const aero = @import("aero_ui.zig");
/// D55 layout kit (panels, overlays) and D53 ZON panels.
pub const layout = @import("layout/kit.zig");
pub const panels = @import("layout/panels.zig");
pub const window = @import("window.zig");
pub const png = @import("png.zig");
/// Cocoa bridge (no Dawn needed); `simulateOsEvent` is a test hook for the OS-side queue.
pub const platform = @import("objc.zig");

pub const Window = window.Window;
pub const View = view.View;
pub const Status = types.Status;
pub const Meter = types.Meter;
pub const Request = types.Request;
pub const Transport = types.Transport;
pub const Event = types.Event;
pub const Key = types.Key;
pub const Mods = types.Mods;
pub const SummaryProvider = types.SummaryProvider;
pub const SummaryInfo = types.SummaryInfo;
pub const SummaryLevel = types.SummaryLevel;
pub const ResponseFn = types.ResponseFn;
pub const Options = types.Options;

test {
    _ = recovery; // D119 dialog unit test
}
