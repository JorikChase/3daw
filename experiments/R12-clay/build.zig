//! R12: Clay (nicbarker/clay v0.14, zlib) as the layout layer under 3DAW's own WebGPU renderer.
//! Reuses src/ui (renderer, Cocoa window, tokens, glyph atlas) and src/core read-only.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const core = b.createModule(.{ .root_source_file = b.path("../../src/core/root.zig"), .target = target, .optimize = optimize });
    const opts = b.addOptions();
    opts.addOption(bool, "have_gpu", true);
    const ui = b.createModule(.{ .root_source_file = b.path("../../src/ui/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    ui.addImport("core", core);
    ui.addOptions("ui_build", opts);
    ui.addIncludePath(b.path("../../src/ui/vendor"));
    ui.addCSourceFile(.{ .file = b.path("../../src/ui/vendor/stb_impl.c"), .flags = &.{"-O2"} });
    ui.addIncludePath(b.path("../../src/ui/deps/dawn/sdk/include"));
    ui.addObjectFile(b.path("../../src/ui/deps/dawn/sdk/lib/libwebgpu_dawn.a"));
    ui.linkSystemLibrary("c++", .{});
    for ([_][]const u8{ "Metal", "QuartzCore", "AppKit", "Foundation", "CoreFoundation", "CoreGraphics", "IOKit", "IOSurface", "CoreVideo" }) |fw| ui.linkFramework(fw, .{});
    ui.linkSystemLibrary("objc", .{});

    const mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addImport("core", core);
    mod.addImport("ui", ui);
    mod.addIncludePath(b.path("vendor"));
    mod.addCSourceFile(.{ .file = b.path("src/clay_impl.c"), .flags = &.{"-O2"} });
    const exe = b.addExecutable(.{ .name = "r12-clay", .root_module = mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    if (b.args) |a| run.addArgs(a);
    b.step("run", "Run the Clay spike").dependOn(&run.step);

    const tmod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = .Debug, .link_libc = true });
    tmod.addImport("core", core);
    tmod.addImport("ui", ui);
    tmod.addIncludePath(b.path("vendor"));
    tmod.addCSourceFile(.{ .file = b.path("src/clay_impl.c"), .flags = &.{"-O2"} });
    const tests = b.addTest(.{ .root_module = tmod });
    b.step("test", "Headless Clay layout tests").dependOn(&b.addRunArtifact(tests).step);
}
