const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const fx = b.addModule("fx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const opts = b.addOptions();
    opts.addOption([]const u8, "fixtures_dir", b.pathFromRoot("fixtures"));
    opts.addOption([]const u8, "render_dir", b.pathFromRoot("zig-out/render"));

    const golden = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/golden_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "fx", .module = fx },
            .{ .name = "build_options", .module = opts.createModule() },
        },
    }) });
    const unit = b.addTest(.{ .root_module = fx });

    const test_step = b.step("test", "Unit + golden-audio tests");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    test_step.dependOn(&b.addRunArtifact(golden).step);
}
