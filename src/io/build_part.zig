//! Build wiring for src/io. Owned by this module's workstream (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/io/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    mod.addImport("dsp", c.dsp);
    // D94: the pattern format + shipped library (design/patterns/*.zon, embedded), shared with ui
    c.patterns = @import("../../buildcfg/ctx.zig").patternsModule(b, c.core, c.target, c.optimize);
    mod.addImport("patterns", c.patterns);
    c.io = mod;
    c.addTests(b, "io", mod);

    // Read-only plug-in check of Live sets (docs/plugcheck.md)
    const pmod = b.createModule(.{ .root_source_file = b.path("src/io/plugcheck_main.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    pmod.addImport("io", mod);
    const pexe = b.addExecutable(.{ .name = "plugcheck", .root_module = pmod });
    const prun = b.addRunArtifact(pexe);
    if (b.args) |args| prun.addArgs(args);
    b.step("plugcheck", "Read-only plug-in check of Ableton Live sets (docs/plugcheck.md)").dependOn(&prun.step);
    c.addTests(b, "patterns", c.patterns);
}
