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
    const patterns = @import("../../buildcfg/ctx.zig").patternsModule(b, core, target, optimize); // D94
    io.addImport("patterns", patterns);
    const plugins = M.mod(b, "src/plugins/web_stub.zig", target, optimize);
    plugins.addImport("core", core);
    const engine = M.mod(b, "src/engine/root.zig", target, optimize);
    engine.addImport("core", core);
    engine.addImport("dsp", dsp);
    engine.addImport("io", io);
    engine.addImport("plugins", plugins);
    engine.addImport("synth", @import("../synth/build_part.zig").stub(b, core, target, optimize)); // D194: no engine in the browser yet
    // D139: no Ableton Link in a browser (no UDP multicast): the stub, `available = false`
    const link = M.mod(b, "src/link/root.zig", target, optimize);
    const lopts = b.addOptions();
    lopts.addOption(bool, "available", false);
    link.addOptions("link_build", lopts);
    engine.addImport("link", link);
    // the OS layer is only reached on Linux / Windows; the engine imports it everywhere
    engine.addImport("platform", M.mod(b, "src/platform/root.zig", target, optimize));
    const eopts = b.addOptions();
    eopts.addOption([]const u8, "testplug", "");
    engine.addOptions("engine_test", eopts);
    const ui = M.mod(b, "src/ui/web.zig", target, optimize);
    ui.addImport("core", core);
    ui.addImport("patterns", patterns);
    @import("../ui/build_part.zig").addSrcmap(b, ui);
    ui.addIncludePath(b.path("src/ui/vendor"));
    ui.addCSourceFile(.{ .file = b.path("src/web/stb_web.c"), .flags = &.{ "-O2", "-ffreestanding" } });
    // the app core shared with the desktop (src/appcore): request switch, status, automation
    // recording, takes, Session view, EQ controller
    const appcore = @import("../appcore/build_part.zig").module(b, target, optimize, false, .{ .core = core, .dsp = dsp, .io = io, .engine = engine, .ui = ui });
    const main = M.mod(b, "src/web/main.zig", target, optimize);
    for ([_]struct { []const u8, *std.Build.Module }{ .{ "core", core }, .{ "dsp", dsp }, .{ "io", io }, .{ "engine", engine }, .{ "ui", ui }, .{ "appcore", appcore } }) |imp| main.addImport(imp[0], imp[1]);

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
    // The browser has no directory listing: a `.index` file (one name per line) lets the theme
    // picker and the workspace library find the shipped files (theme.Store.list, areas_view).
    const wf = b.addWriteFiles();
    for ([_][]const u8{ "design/themes", "design/presets" }) |d| {
        const idx = wf.add(b.fmt("{s}/.index", .{d}), listing(b, d));
        step.dependOn(&b.addInstallFileWithDir(idx, .{ .custom = b.fmt("web/{s}", .{d}) }, ".index").step);
    }
    for ([_][]const u8{ "Inter-Regular.ttf", "Inter-Medium.ttf", "Inter-LICENSE.txt" }) |f|
        step.dependOn(&b.addInstallFileWithDir(b.path(b.fmt("src/ui/deps/fonts/{s}", .{f})), .{ .custom = "web/fonts" }, f).step);

    // `zig build test` covers the web build: the wasm always compiles, and with Node installed a
    // headless smoke boots it (scripts/web-smoke.mjs: imports vs. the page's JS, web_init, frames,
    // ⌘K look switch, a workspace switch). Two merges had broken the web build unnoticed.
    c.test_all.dependOn(&exe.step);
    const smoke_step = b.step("test-web-smoke", "Web build + headless smoke in Node (scripts/web-smoke.mjs)");
    if (b.findProgram(&.{"node"}, &.{}) catch null) |node| {
        const smoke = b.addSystemCommand(&.{ node, "scripts/web-smoke.mjs" });
        smoke.addArg(b.getInstallPath(.{ .custom = "web" }, ""));
        smoke.has_side_effects = true;
        smoke.step.dependOn(step);
        smoke_step.dependOn(&smoke.step);
        c.test_all.dependOn(&smoke.step);
    } else smoke_step.dependOn(step);
}

/// File names in `rel` (not starting with '.'), sorted, one per line.
fn listing(b: *std.Build, rel: []const u8) []const u8 {
    const io = b.graph.io;
    var names: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, b.pathFromRoot(rel), .{ .iterate = true }) catch return "";
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file or e.name.len == 0 or e.name[0] == '.') continue;
        names.append(b.allocator, b.dupe(e.name)) catch return "";
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| {
        out.appendSlice(b.allocator, n) catch {};
        out.append(b.allocator, '\n') catch {};
    }
    return out.items;
}
