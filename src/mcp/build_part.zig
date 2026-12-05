//! Build wiring for src/mcp. Owned by this module's workstream (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/mcp/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    c.mcp = mod;
    c.addTests(b, "mcp", mod);

    // End-to-end: real server on an ephemeral loopback port + fake Host + MCP client over HTTP.
    // Part of `zig build test-mcp` (registered by addTests above).
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/mcp/e2e.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    e2e_mod.addImport("core", c.core);
    e2e_mod.addImport("mcp", mod);
    const e2e = b.addTest(.{ .root_module = e2e_mod, .name = "mcp-e2e" });
    const run_e2e = b.addRunArtifact(e2e);
    run_e2e.has_side_effects = true; // binds a socket; never cache
    const step = b.top_level_steps.get("test-mcp").?;
    step.step.dependOn(&run_e2e.step);
}
