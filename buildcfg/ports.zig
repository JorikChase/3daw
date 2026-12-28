//! Cross-target builds for the Linux / Windows ports (D66, docs/ports/README.md).
//!
//!   zig build ports        — compile the headless test binaries (core, dsp, io, platform,
//!                            engine with no audio device, mcp, sounds, ui without a window)
//!                            for x86_64-linux-gnu,
//!                            aarch64-linux-gnu and x86_64-windows-gnu into zig-out/ports/<triple>/
//!   zig build test-linux   — the same for the two Linux targets, and run them where this machine
//!                            can: natively on Linux, under qemu with `-fqemu`, else compile only
//!
//! The app itself cross-compiles with `zig build -Dtarget=<triple>` (no GPU: the no-GPU window).
const std = @import("std");

pub const targets = [_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu" };

pub fn add(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    const all = b.step("ports", "Cross-compile the headless test binaries for Linux (x86_64, aarch64) and Windows");
    const linux = b.step("test-linux", "Headless Linux tests (core/dsp/io/platform/engine, null device): run natively, under -fqemu, or compile only");
    for (targets) |triple| {
        const q = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("bad triple");
        const t = b.resolveTargetQuery(q);
        const is_linux = t.result.os.tag == .linux;
        for (headless(b, t, optimize)) |tb| {
            const inst = b.addInstallArtifact(tb.exe, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("ports/{s}", .{triple}) } } });
            all.dependOn(&inst.step);
            if (is_linux) {
                linux.dependOn(&inst.step);
                const run = b.addRunArtifact(tb.exe);
                run.skip_foreign_checks = true; // no Linux / qemu here: compiled and installed only
                run.has_side_effects = true;
                linux.dependOn(&run.step);
            }
        }
    }
}

const Built = struct { name: []const u8, exe: *std.Build.Step.Compile };

/// The module graph of core → dsp → io → platform → plugins → engine for `t`, without the app,
/// the UI or the plugin helper, and a test binary per module.
fn headless(b: *std.Build, t: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) [8]Built {
    const M = struct {
        fn mod(bb: *std.Build, path: []const u8, tt: std.Build.ResolvedTarget, o: std.builtin.OptimizeMode) *std.Build.Module {
            return bb.createModule(.{ .root_source_file = bb.path(path), .target = tt, .optimize = o, .link_libc = true });
        }
    };
    const core = M.mod(b, "src/core/root.zig", t, optimize);
    const dsp = M.mod(b, "src/dsp/root.zig", t, optimize);
    dsp.addImport("core", core);
    const io = M.mod(b, "src/io/root.zig", t, optimize);
    io.addImport("core", core);
    io.addImport("dsp", dsp);
    const patterns = @import("ctx.zig").patternsModule(b, core, t, optimize); // D94
    io.addImport("patterns", patterns);
    const platform = M.mod(b, "src/platform/root.zig", t, optimize);
    const popts = b.addOptions();
    popts.addOption([]const u8, "shim", "");
    popts.addOption([]const u8, "plughost", "");
    popts.addOption([]const u8, "testplug", "");
    // Windows: no plugin hosting yet (the sandbox is POSIX); the engine gets the web build's stub
    const plugins = M.mod(b, if (t.result.os.tag == .windows) "src/plugins/web_stub.zig" else "src/plugins/root.zig", t, optimize);
    plugins.addImport("core", core);
    plugins.addImport("platform", platform);
    plugins.addOptions("plugins_build", popts);
    // the engine's PDC test loads this CLAP test plugin (built for the same target)
    const tp = b.addLibrary(.{ .name = "tdaw_testplug", .linkage = .dynamic, .root_module = M.mod(b, "src/plugins/testplug.zig", t, optimize) });
    const eopts = b.addOptions();
    eopts.addOptionPath("testplug", tp.getEmittedBin());
    const engine = M.mod(b, "src/engine/root.zig", t, optimize);
    engine.addImport("core", core);
    engine.addImport("dsp", dsp);
    engine.addImport("io", io);
    engine.addImport("plugins", plugins);
    engine.addImport("synth", @import("../src/synth/build_part.zig").stub(b, core, t, optimize)); // D194
    engine.addImport("platform", platform);
    // D139: the Link SDK stub (`available = false`) in the cross builds for now
    const link = M.mod(b, "src/link/root.zig", t, optimize);
    const lopts = b.addOptions();
    lopts.addOption(bool, "available", false);
    link.addOptions("link_build", lopts);
    engine.addImport("link", link);
    engine.addOptions("engine_test", eopts);
    const mcp = M.mod(b, "src/mcp/root.zig", t, optimize);
    mcp.addImport("core", core);
    const sounds = M.mod(b, "src/sounds/root.zig", t, optimize);
    sounds.addImport("core", core);
    sounds.addImport("io", io);
    sounds.addCSourceFile(.{ .file = b.path("src/sounds/vendor/stb_vorbis.c"), .flags = &.{ "-O2", "-DSTB_VORBIS_NO_STDIO", "-w" } });
    // the UI without a window: layout, hit-testing, input → requests (src/ui/headless.zig)
    const ui = M.mod(b, "src/ui/headless.zig", t, optimize);
    ui.addImport("core", core);
    ui.addImport("patterns", patterns);
    ui.addAnonymousImport("guide_lib", .{ .root_source_file = b.path("design/guides/lib.zig") }); // D166
    var out: [8]Built = undefined;
    for ([_][]const u8{ "core", "dsp", "io", "platform", "engine", "mcp", "sounds", "ui" }, [_]*std.Build.Module{ core, dsp, io, platform, engine, mcp, sounds, ui }, 0..) |n, m, i| {
        out[i] = .{ .name = n, .exe = b.addTest(.{ .root_module = m, .name = b.fmt("test-{s}", .{n}) }) };
    }
    return out;
}
