//! Plugin editor windows per OS. The host side is the same everywhere: a floating `Window` or a
//! docked `View` (D54) whose native handle the plugin attaches to (CLAP gui `set_parent`, VST3 /
//! AU through the JUCE shim). macOS: NSWindow / NSView (the reference); Linux: X11 windows
//! (CLAP "x11", VST3 kPlatformTypeX11EmbedWindowID; Wayland sessions run them through XWayland,
//! as every Linux host does today); elsewhere: no editors yet.
const builtin = @import("builtin");
const impl = switch (builtin.os.tag) {
    .macos => @import("editor_cocoa.zig"),
    .linux => @import("editor_x11.zig"),
    else => @import("editor_none.zig"),
};

pub const Window = impl.Window;
pub const View = impl.View;
pub const ensureApp = impl.ensureApp;
/// This process may never become the active app (no Dock icon, no focus): plugharvest children.
pub const backgroundOnly = impl.backgroundOnly;
pub const pumpEvents = impl.pumpEvents;
pub const firstSubviewSize = impl.firstSubviewSize;
pub const windowContentSize = impl.windowContentSize;
/// CLAP gui API string for `is_api_supported` / `create` / `set_parent`.
pub const clap_api = impl.clap_api;
