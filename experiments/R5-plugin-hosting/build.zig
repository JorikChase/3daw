// R5 experiment: Zig host that runs a test buffer through one VST3, one AU and one CLAP plugin.
// Prereq: ./fetch.sh && cmake -S shim -B build/shim -DCMAKE_BUILD_TYPE=Release && cmake --build build/shim
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    // Zig's translate-c does not dedupe `#pragma once` across "../x.h" paths, which the CLAP
    // headers use; flatten clap.h with clang -E first and translate it as its own module.
    const flatten = b.addSystemCommand(&.{ "clang", "-E", "-P" });
    flatten.addArg("-I");
    flatten.addDirectoryArg(b.path("vendor/clap/include"));
    flatten.addFileArg(b.path("src/clap_inc.h"));
    flatten.addArg("-o");
    const clap_flat = flatten.addOutputFileArg("clap_flat.h");

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(b.path("shim"));

    const tc_clap = b.addTranslateC(.{ .root_source_file = clap_flat, .target = target, .optimize = optimize });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("c", tc.createModule());
    mod.addImport("clap_c", tc_clap.createModule());
    mod.addLibraryPath(b.path("build/shim"));
    mod.addRPath(b.path("build/shim"));
    mod.linkSystemLibrary("tdaw_pluginhost", .{});

    const exe = b.addExecutable(.{ .name = "r5host", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |a| run.addArgs(a);
    b.step("run", "Run the R5 hosting experiment").dependOn(&run.step);
}
