const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{ .name = "r8-mcp", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the stub window + MCP server").dependOn(&run.step);

    const unit = b.addTest(.{ .root_module = mod });
    b.step("test", "Unit tests").dependOn(&b.addRunArtifact(unit).step);

    // End-to-end: build, start the server, drive it over MCP, check against design/tokens.json.
    const e2e = b.addSystemCommand(&.{ "python3", "-I" });
    e2e.addFileArg(b.path("test/flow_test.py"));
    e2e.addArtifactArg(exe);
    e2e.addFileArg(b.path("../../design/tokens.json"));
    b.step("e2e", "MCP workflow test").dependOn(&e2e.step);
}
