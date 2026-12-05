//! Build wiring for the 3DAW app executable. Integrator-owned.
//!   `app` module  = src/app/app.zig (App: project, history, media, engine, mcp.Host methods)
//!   `3daw` exe    = src/app/main.zig (headless loop + MCP server; `3daw mcp` stdio bridge)
//!   `test-app`    = tests/app/flow.zig (MCP end-to-end against the real App), also in `test`
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const app = b.createModule(.{
        .root_source_file = b.path("src/app/app.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "core", "dsp", "io", "engine", "mcp" }, [_]*std.Build.Module{ c.core, c.dsp, c.io, c.engine, c.mcp }) |n, m| app.addImport(n, m);

    // `ui` (WS-D) is not imported yet; the seam is `uiFrame` in main.zig.
    const mod = b.createModule(.{
        .root_source_file = b.path("src/app/main.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("app", app);
    mod.addImport("mcp", c.mcp);
    const exe = b.addExecutable(.{ .name = "3daw", .root_module = mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run 3DAW").dependOn(&run.step);

    const tmod = b.createModule(.{
        .root_source_file = b.path("tests/app/flow.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "core", "dsp", "io", "engine", "mcp", "app" }, [_]*std.Build.Module{ c.core, c.dsp, c.io, c.engine, c.mcp, app }) |n, m| tmod.addImport(n, m);
    const t = b.addTest(.{ .root_module = tmod, .name = "app-flow" });
    const trun = b.addRunArtifact(t);
    trun.has_side_effects = true; // binds a socket; never cache
    b.step("test-app", "App end-to-end: MCP flow against the real App + null test").dependOn(&trun.step);
    c.test_all.dependOn(&trun.step);
}
