//! `zig build web`: the WebAssembly build (docs/web/README.md). One wasm module with shared
//! memory (wasm threads): the page instantiates it for the UI + control thread, the AudioWorklet
//! instantiates the same module on the same memory for the engine's audio thread.
//! Output: zig-out/web/{index.html, 3daw.js, worklet.js, 3daw.wasm, fonts/…}.
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    // native tests of the platform pieces (MemFs, zip) running src/io like the browser does
    const tmod = b.createModule(.{ .root_source_file = b.path("src/web/tests.zig"), .target = c.target, .optimize = c.optimize });
    tmod.addImport("core", c.core);
    tmod.addImport("io", c.io);
    c.addTests(b, "web", tmod);

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .atomics, .bulk_memory, .mutable_globals, .sign_ext, .nontrapping_fptoint, .simd128 }),
    });
    const optimize: std.builtin.OptimizeMode = if (b.option(bool, "web-debug", "Debug wasm build") orelse false) .Debug else .ReleaseSafe;
    const M = struct {
        fn mod(bb: *std.Build, path: []const u8, t: std.Build.ResolvedTarget, o: std.builtin.OptimizeMode) *std.Build.Module {
            return bb.createModule(.{ .root_source_file = bb.path(path), .target = t, .optimize = o, .single_threaded = false });
        }
    };
    const core = M.mod(b, "src/core/root.zig", target, optimize);
    const dsp = M.mod(b, "src/dsp/root.zig", target, optimize);
    dsp.addImport("core", core);
    const io = M.mod(b, "src/io/root.zig", target, optimize);
    io.addImport("core", core);
    io.addImport("dsp", dsp);
    const plugins = M.mod(b, "src/plugins/web_stub.zig", target, optimize);
    plugins.addImport("core", core);
    const engine = M.mod(b, "src/engine/root.zig", target, optimize);
    engine.addImport("core", core);
    engine.addImport("dsp", dsp);
    engine.addImport("io", io);
    engine.addImport("plugins", plugins);
    const eopts = b.addOptions();
    eopts.addOption([]const u8, "testplug", "");
    engine.addOptions("engine_test", eopts);
    const ui = M.mod(b, "src/ui/web.zig", target, optimize);
    ui.addImport("core", core);
    ui.addIncludePath(b.path("src/ui/vendor"));
    ui.addCSourceFile(.{ .file = b.path("src/web/stb_web.c"), .flags = &.{ "-O2", "-ffreestanding" } });
    const main = M.mod(b, "src/web/main.zig", target, optimize);
    for ([_]struct { []const u8, *std.Build.Module }{ .{ "core", core }, .{ "dsp", dsp }, .{ "io", io }, .{ "engine", engine }, .{ "ui", ui } }) |imp| main.addImport(imp[0], imp[1]);

    const exe = b.addExecutable(.{ .name = "3daw", .root_module = main });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.import_memory = true;
    exe.shared_memory = true;
    exe.initial_memory = 128 << 20;
    exe.max_memory = 2048 << 20;
    exe.import_symbols = true;

    const step = b.step("web", "WebAssembly build → zig-out/web (serve with scripts/web-serve.py)");
    const inst = b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "web" } } });
    step.dependOn(&inst.step);
    step.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("src/web/static"), .install_dir = .{ .custom = "web" }, .install_subdir = "" }).step);
    step.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("design/themes"), .install_dir = .{ .custom = "web" }, .install_subdir = "design/themes" }).step);
    step.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("design/presets"), .install_dir = .{ .custom = "web" }, .install_subdir = "design/presets" }).step);
    step.dependOn(&b.addInstallFileWithDir(b.path("design/tokens.json"), .{ .custom = "web/design" }, "tokens.json").step);
    for ([_][]const u8{ "Inter-Regular.ttf", "Inter-Medium.ttf", "Inter-LICENSE.txt" }) |f|
        step.dependOn(&b.addInstallFileWithDir(b.path(b.fmt("src/ui/deps/fonts/{s}", .{f})), .{ .custom = "web/fonts" }, f).step);
}
