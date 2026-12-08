//! Plugin hosting stub for the WebAssembly build (docs/web/README.md) and, until hosting is
//! ported, Windows (docs/ports/README.md): VST3/AU/CLAP and the sandbox are not available there. Same `types` and an `Instance` with the methods the engine calls,
//! so `src/engine` compiles unchanged; no instance is ever created on the web (the loader is null).
pub const types = @import("types.zig");

pub const Format = types.Format;
pub const Info = types.Info;
pub const Param = types.Param;
pub const ParamEvent = types.ParamEvent;
pub const ModEvent = types.ModEvent;
pub const Events = types.Events;
pub const ParamTouch = types.ParamTouch;
pub const TouchPhase = types.TouchPhase;
pub const Rect = types.Rect;

/// Same shape as host.zig's, so code that loads plugins compiles; loading always fails here.
pub const LoadOptions = struct { sandbox: bool = false, offline: bool = false };
pub fn loadInfo(_: @import("std").mem.Allocator, _: Info, _: f64, _: u32, _: LoadOptions) !*Instance {
    return error.Unsupported;
}
/// False here: callers (tests) skip what needs a real plugin.
pub const available = false;

pub const desktop_only = "Plugins (VST3, AU, CLAP) and the plugin sandbox run in the desktop app only";

pub const Instance = struct {
    name: []const u8 = "",

    pub fn process(_: *Instance, _: []const []const f32, out: []const []f32, frames: u32) void {
        for (out) |o| @memset(o[0..frames], 0);
    }
    pub fn processEvents(self: *Instance, in: []const []const f32, out: []const []f32, frames: u32, _: types.Events) void {
        self.process(in, out, frames);
    }
    pub fn latency(_: *const Instance) u32 {
        return 0;
    }
    pub fn deinit(_: *Instance) void {}
};
