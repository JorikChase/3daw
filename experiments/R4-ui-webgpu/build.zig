const std = @import("std");

pub const Backend = enum { wgpu, dawn };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const backend = b.option(Backend, "backend", "WebGPU implementation: wgpu (wgpu-native) or dawn") orelse .wgpu;

    const opts = b.addOptions();
    opts.addOption(Backend, "backend", backend);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addOptions("build_options", opts);
    mod.addIncludePath(b.path("deps/stb"));
    mod.addCSourceFile(.{ .file = b.path("src/stb_impl.c"), .flags = &.{"-O2"} });

    switch (backend) {
        .wgpu => {
            mod.addIncludePath(b.path("deps/wgpu/include"));
            mod.addObjectFile(b.path("deps/wgpu/lib/libwgpu_native.a"));
        },
        .dawn => {
            mod.addIncludePath(b.path("deps/dawn/sdk/include"));
            mod.addObjectFile(b.path("deps/dawn/sdk/lib/libwebgpu_dawn.a"));
            mod.linkSystemLibrary("c++", .{});
        },
    }
    for ([_][]const u8{ "Metal", "QuartzCore", "AppKit", "Foundation", "CoreFoundation", "CoreGraphics", "IOKit", "IOSurface", "CoreVideo" }) |fw|
        mod.linkFramework(fw, .{});
    mod.linkSystemLibrary("objc", .{});

    const exe = b.addExecutable(.{
        .name = b.fmt("r4-timeline-{s}", .{@tagName(backend)}),
        .root_module = mod,
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the timeline").dependOn(&run.step);
}
