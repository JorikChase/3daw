//! 3DAW plugin hosting (WS-P, R5, D8/D11/D41/D42/D46): VST3 + AU through the JUCE 9 headless C
//! shim (dlopened), CLAP natively in Zig, crash-safe scanning in child processes, and an
//! out-of-process sandbox with the same `Instance` API.
//!
//!   var host = plugins.Host.init(gpa, null);                 // reads the scan cache
//!   const inst = try host.load(gpa, device.plugin, 48000, 512);
//!   inst.process(ins, outs, frames);                         // audio thread
//!   _ = inst.idle();                                         // main thread, every UI frame
pub const types = @import("types.zig");
pub const host = @import("host.zig");
pub const scanner = @import("scanner.zig");
pub const meta = @import("meta.zig");
pub const sandbox = @import("sandbox.zig");
pub const clap = @import("clap.zig");
/// The CLAP ABI as Zig types (also used by src/fxplug, our devices as CLAP plugins, D71).
pub const clap_abi = @import("clap_abi.zig");
pub const juce = @import("juce.zig");
pub const editor = @import("editor.zig");
pub const paths = @import("paths.zig");
pub const sys = @import("sys.zig");

pub const Format = types.Format;
pub const Info = types.Info;
pub const Param = types.Param;
pub const ParamEvent = types.ParamEvent;
pub const ModEvent = types.ModEvent;
pub const Events = types.Events;
pub const ParamTouch = types.ParamTouch;
pub const TouchPhase = types.TouchPhase;
pub const Rect = types.Rect;
pub const Marker = host.Marker;
pub const lastPluginOnThread = host.lastPluginOnThread;
pub const Host = host.Host;
/// Plugin hosting is real here (web_stub.zig says false).
pub const available = true;
pub const Instance = host.Instance;
pub const LoadOptions = host.LoadOptions;
pub const loadInfo = host.loadInfo;
pub const Scanner = scanner.Scanner;
pub const ScanOptions = scanner.Options;
pub const Catalog = scanner.Catalog;

/// Pumps JUCE's message loop (main thread). Instance.idle already does this per instance;
/// call it once per frame if no plugin instance exists yet but the shim was used (scan UI).
pub fn pump() void {
    juce.pump(0);
}

test {
    _ = types;
    _ = @import("meta.zig");
    _ = @import("tests.zig");
    _ = @import("scanner_tests.zig");
}
