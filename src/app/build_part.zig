//! Build wiring for the 3DAW app executable. Integrator-owned.
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/app/main.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "core", "dsp", "io", "engine", "mcp", "ui" }, [_]*std.Build.Module{ c.core, c.dsp, c.io, c.engine, c.mcp, c.ui }) |n, m| mod.addImport(n, m);
    const exe = b.addExecutable(.{ .name = "3daw", .root_module = mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run 3DAW").dependOn(&run.step);
}
