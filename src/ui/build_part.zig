//! Build wiring for src/ui (WS-D). Two modules from one directory:
//!   * `test-ui`: root `headless.zig` — layout, hit-testing, input → requests, tree. No GPU, no
//!     SDK needed, so `zig build test-ui` always runs.
//!   * `c.ui` (root `root.zig`): the full library the app links — Cocoa window from Zig, WebGPU
//!     via Dawn (D40), stb_truetype text. Dawn + fonts come from `src/ui/fetch-deps.sh`
//!     (git-ignored `src/ui/deps/`). Without them the library still compiles, and
//!     `Window.create` returns error.GpuUnavailable (so `zig build` stays green for everyone).
//!   * `bench-ui`: 200-track, 120 Hz benchmark executable (`zig build bench-ui -- --seconds 10`).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

const dawn_lib = "src/ui/deps/dawn/sdk/lib/libwebgpu_dawn.a";

fn exists(b: *std.Build, rel: []const u8) bool {
    const io = b.graph.io;
    std.Io.Dir.cwd().access(io, b.pathFromRoot(rel), .{}) catch return false;
    return true;
}

pub fn add(b: *std.Build, c: *Ctx) void {
    // headless tests
    const hmod = b.createModule(.{
        .root_source_file = b.path("src/ui/headless.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    hmod.addImport("core", c.core);
    hmod.addImport("patterns", c.patterns); // D94 pattern list
    addSrcmap(b, hmod);
    c.addTests(b, "ui", hmod);
    // D110: the 3MAGIC sound pipeline rendered through the engine (a test-only module, so the
    // pipeline files stay in the ui module of the app)
    const mmod = b.createModule(.{ .root_source_file = b.path("src/ui/magic/render_test.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    mmod.addImport("core", c.core);
    mmod.addImport("dsp", c.dsp);
    mmod.addImport("io", c.io);
    mmod.addImport("engine", c.engine);
    c.addTests(b, "magic", mmod);

    // The Dawn SDK in src/ui/deps is a macOS build; Linux / Windows need their own
    // (docs/ports/README.md), so other targets build the no-GPU window.
    const have_gpu = gpuAvailable(b, c.target);
    c.ui = fullModule(b, c.core, c.patterns, c.platform, c.target, c.optimize, have_gpu);

    // 200-track benchmark (D49 modes, synthesised media, summaries from src/io/summary.zig).
    // Its own ReleaseFast copies of core/ui/summary: a separate compilation, so no file is in two
    // modules of one build.
    const rcore = b.createModule(.{ .root_source_file = b.path("src/core/root.zig"), .target = c.target, .optimize = .ReleaseFast });
    const rui = fullModule(b, rcore, @import("../../buildcfg/ctx.zig").patternsModule(b, rcore, c.target, .ReleaseFast), c.platform, c.target, .ReleaseFast, have_gpu);
    const smod = b.createModule(.{ .root_source_file = b.path("src/io/summary.zig"), .target = c.target, .optimize = .ReleaseFast });
    const bmod = b.createModule(.{
        .root_source_file = b.path("src/ui/bench.zig"),
        .target = c.target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    bmod.addImport("core", rcore);
    bmod.addImport("ui", rui);
    bmod.addImport("summary", smod);
    const exe = b.addExecutable(.{ .name = "bench-ui", .root_module = bmod });
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("bench-ui", "UI benchmark: 200 tracks at 120 Hz, D49 modes (needs src/ui/fetch-deps.sh)").dependOn(&run.step);

    // R14 §6 primitives: GPU pixel checks + docs/theme/primitives.png + frame cost (opt-in, GUI).
    const gmod = b.createModule(.{ .root_source_file = b.path("src/ui/golden.zig"), .target = c.target, .optimize = .ReleaseFast, .link_libc = true });
    gmod.addImport("ui", rui);
    const gexe = b.addExecutable(.{ .name = "golden-ui", .root_module = gmod });
    const grun = b.addRunArtifact(gexe);
    grun.setCwd(b.path("."));
    b.step("golden-ui", "GPU pixel tests of the renderer primitives (needs Dawn + a GUI session)").dependOn(&grun.step);

    // R22 Liquid Glass: renders our glass over captured backdrops for the comparison with Apple's
    // (experiments/R22-liquid-glass, docs/research/R22-liquid-glass.md), or `--bench N`. Opt-in, GUI.
    const r22mod = b.createModule(.{ .root_source_file = b.path("src/ui/r22.zig"), .target = c.target, .optimize = .ReleaseFast, .link_libc = true });
    r22mod.addImport("ui", rui);
    const r22exe = b.addExecutable(.{ .name = "r22-glass", .root_module = r22mod });
    const r22run = b.addRunArtifact(r22exe);
    r22run.setCwd(b.path("."));
    if (b.args) |args| r22run.addArgs(args);
    b.step("r22-glass", "R22: render 3DAW Liquid Glass over captured backdrops / bench (needs Dawn + a GUI session)").dependOn(&r22run.step);
}

/// The WebGPU library per target: Dawn on macOS (src/ui/fetch-deps.sh), wgpu-native on Linux
/// (src/ui/fetch-deps-ports.sh, docs/ports/README.md). Windows waits for its app shell.
fn wgpuDir(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    const t = target.result;
    return b.fmt("src/ui/deps/wgpu/{s}-{s}-{s}", .{ @tagName(t.cpu.arch), @tagName(t.os.tag), @tagName(t.abi) });
}

fn gpuAvailable(b: *std.Build, target: std.Build.ResolvedTarget) bool {
    return switch (target.result.os.tag) {
        .macos => exists(b, dawn_lib),
        .linux => exists(b, b.fmt("{s}/lib/libwgpu_native.a", .{wgpuDir(b, target)})),
        else => false,
    };
}

fn fullModule(b: *std.Build, core: *std.Build.Module, patterns: *std.Build.Module, platform: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, have_gpu: bool) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption(bool, "have_gpu", have_gpu);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/ui/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("core", core);
    mod.addImport("patterns", patterns); // D94 pattern list
    addSrcmap(b, mod);
    mod.addImport("platform", platform); // os_platform.zig (Linux / Windows window)
    mod.addOptions("ui_build", opts);
    mod.addIncludePath(b.path("src/ui/vendor"));
    mod.addCSourceFile(.{ .file = b.path("src/ui/vendor/stb_impl.c"), .flags = &.{"-O2"} });
    if (have_gpu and target.result.os.tag == .linux) {
        const dir = wgpuDir(b, target);
        mod.addIncludePath(b.path(b.fmt("{s}/include", .{dir})));
        mod.addObjectFile(b.path(b.fmt("{s}/lib/libwgpu_native.a", .{dir})));
        for ([_][]const u8{ "dl", "pthread", "m" }) |l| mod.linkSystemLibrary(l, .{});
        // Rust's panic machinery needs an unwinder (_Unwind_*): Zig's libunwind comes with libc++.
        mod.link_libcpp = true;
    } else if (have_gpu) {
        mod.addIncludePath(b.path("src/ui/deps/dawn/sdk/include"));
        mod.addObjectFile(b.path(dawn_lib));
        mod.linkSystemLibrary("c++", .{});
        for ([_][]const u8{ "Metal", "QuartzCore", "AppKit", "Foundation", "CoreFoundation", "CoreGraphics", "IOKit", "IOSurface", "CoreVideo" }) |fw|
            mod.linkFramework(fw, .{});
        mod.linkSystemLibrary("objc", .{});
    }
    return mod;
}

/// The Inspector's source map (src/ui/devtools): `ui_srcmap`, generated from src/ui at build time
/// by tools/ui_srcmap_gen.zig (id pattern -> file:line + excerpt). One generator run per build.
pub fn addSrcmap(b: *std.Build, mod: *std.Build.Module) void {
    const S = struct {
        var out: ?std.Build.LazyPath = null;
        var owner: ?*std.Build = null;
    };
    if (S.owner != b) {
        const gen = b.addExecutable(.{ .name = "ui_srcmap_gen", .root_module = b.createModule(.{
            .root_source_file = b.path("tools/ui_srcmap_gen.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }) });
        const run = b.addRunArtifact(gen);
        run.addDirectoryArg(b.path("src/ui"));
        S.out = run.addOutputFileArg("ui_srcmap.zig");
        S.owner = b;
    }
    mod.addAnonymousImport("ui_srcmap", .{ .root_source_file = S.out.? });
    // D166: the shipped workflow guides (design/guides/*.zon, embedded) ride along with the map
    mod.addAnonymousImport("guide_lib", .{ .root_source_file = b.path("design/guides/lib.zig") });
}
