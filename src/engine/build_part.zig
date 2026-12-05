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
    mod.linkFramework("CoreAudio", .{});
    mod.linkFramework("CoreFoundation", .{});
    c.engine = mod;
    c.addTests(b, "engine", mod);
}
