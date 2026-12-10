//! R23: headless isometric tile map (RCT-style per-tile element runs) for 3MAGIC.
//! `zig build test` runs the unit tests; `zig build bench` runs the benchmark (ReleaseFast).
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const tmod = b.createModule(.{ .root_source_file = b.path("src/tilemap.zig"), .target = target, .optimize = .Debug });
    const tests = b.addTest(.{ .root_module = tmod });
    b.step("test", "Tile map unit tests").dependOn(&b.addRunArtifact(tests).step);

    const tm_fast = b.createModule(.{ .root_source_file = b.path("src/tilemap.zig"), .target = target, .optimize = .ReleaseFast });
    const bmod = b.createModule(.{ .root_source_file = b.path("src/bench.zig"), .target = target, .optimize = .ReleaseFast, .link_libc = true });
    bmod.addImport("tilemap", tm_fast);
    const exe = b.addExecutable(.{ .name = "r23-bench", .root_module = bmod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |a| run.addArgs(a);
    b.step("bench", "Run the tile map benchmark").dependOn(&run.step);
}
