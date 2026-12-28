//! 3DAW build. Integrator-owned. Module wiring lives in each `src/<mod>/build_part.zig`
//! so M1 workstreams never edit this file (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("buildcfg/ctx.zig").Ctx;

pub fn build(b: *std.Build) void {
    var c: Ctx = .{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .test_all = b.step("test", "All unit + golden-audio tests"),
    };
    // Order matters: later modules import earlier ones.
    @import("src/core/build_part.zig").add(b, &c);
    @import("src/platform/build_part.zig").add(b, &c); // Linux / Windows OS layer (D66)
    @import("src/collab/build_part.zig").add(b, &c);
    @import("src/plugins/build_part.zig").add(b, &c);
    @import("src/dsp/build_part.zig").add(b, &c);
    @import("src/io/build_part.zig").add(b, &c);
    @import("src/sounds/build_part.zig").add(b, &c);
    @import("src/link/build_part.zig").add(b, &c); // D139: Ableton Link SDK (GPL)
    @import("src/synth/build_part.zig").add(b, &c); // D194: synth engine (GPL)
    @import("src/engine/build_part.zig").add(b, &c);
    @import("src/fxplug/build_part.zig").add(b, &c); // D71: our devices as VST3/AU/CLAP
    @import("src/mcp/build_part.zig").add(b, &c);
    @import("src/ui/build_part.zig").add(b, &c);
    @import("src/appcore/build_part.zig").add(b, &c); // shared desktop/web app core
    @import("src/app/build_part.zig").add(b, &c);
    @import("src/web/build_part.zig").add(b, &c);
    @import("buildcfg/ports.zig").add(b, c.optimize); // Linux / Windows cross builds (D66)
}
