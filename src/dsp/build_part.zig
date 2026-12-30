//! Build wiring for src/dsp. Owned by this module's workstream (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/dsp/root.zig"),
        .target = c.target,
        .optimize = c.audio_optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    c.dsp = mod;
    c.addTests(b, "dsp", mod);
}
