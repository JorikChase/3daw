// R2 experiment: Zig builds selected Audacity 3.7.9 C++ sources + a C ABI shim, and calls them.
const std = @import("std");

const au = "../audacity-3.7/"; // shallow clone, git-ignored

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    const lib_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libcpp = true });
    const cxx = &.{ "-std=c++17", "-DDYNAMIC_RANGE_PROCESSOR_API=", "-DTIME_AND_PITCH_API=", "-DUTILITY_API=", "-fno-sanitize=undefined" };
    lib_mod.addCSourceFiles(.{ .root = b.path(au ++ "libraries"), .files = &.{
        "lib-dynamic-range-processor/CompressorProcessor.cpp",
        "lib-dynamic-range-processor/SimpleCompressor/GainReductionComputer.cpp",
        "lib-dynamic-range-processor/SimpleCompressor/LookAheadGainReduction.cpp",
        "lib-time-and-pitch/StaffPad/TimeAndPitch.cpp",
        "lib-time-and-pitch/StaffPad/FourierTransform_pffft.cpp",
    }, .flags = cxx });
    lib_mod.addCSourceFiles(.{ .root = b.path(au ++ "lib-src/pffft"), .files = &.{"pffft.c"}, .flags = &.{"-fno-sanitize=undefined"} });
    lib_mod.addCSourceFiles(.{ .root = b.path("."), .files = &.{"au3shim.cpp"}, .flags = cxx });
    inline for (.{
        "libraries/lib-dynamic-range-processor",
        "libraries/lib-time-and-pitch",
        "libraries/lib-time-and-pitch/StaffPad",
        "libraries/lib-utility",
        "lib-src/pffft",
    }) |inc| lib_mod.addIncludePath(b.path(au ++ inc));
    lib_mod.addIncludePath(b.path("."));

    const lib = b.addLibrary(.{ .name = "au3shim", .linkage = .static, .root_module = lib_mod });
    b.installArtifact(lib);

    const exe_mod = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    exe_mod.addIncludePath(b.path("."));
    exe_mod.linkLibrary(lib);
    const exe = b.addExecutable(.{ .name = "au3shim-demo", .root_module = exe_mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run the Audacity-DSP-from-Zig demo").dependOn(&run.step);
}
