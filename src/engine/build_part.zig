//! Build wiring for src/engine. Owned by this module's workstream (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/engine/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    mod.addImport("dsp", c.dsp);
    mod.addImport("io", c.io);
    mod.addImport("plugins", c.plugins);
    // WS-P's CLAP test plugin (64-sample delay × gain) for the PDC golden test
    const tp_mod = b.createModule(.{ .root_source_file = b.path("src/plugins/testplug.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    const tp = b.addLibrary(.{ .name = "tdaw_testplug_engine", .linkage = .dynamic, .root_module = tp_mod });
    const opts = b.addOptions();
    opts.addOptionPath("testplug", tp.getEmittedBin());
    mod.addOptions("engine_test", opts);
    mod.linkFramework("CoreAudio", .{});
    mod.linkFramework("CoreMIDI", .{}); // M4: MIDI input
    mod.linkFramework("CoreFoundation", .{});
    c.engine = mod;
    c.addTests(b, "engine", mod);
}
