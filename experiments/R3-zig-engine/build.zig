const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.linkFramework("CoreAudio", .{});
    mod.linkFramework("CoreFoundation", .{});

    const exe = b.addExecutable(.{ .name = "r3", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the R3 engine experiment").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests (lock-free queue, PDC, sample-accurate events, offline==realtime)")
        .dependOn(&b.addRunArtifact(tests).step);
}
