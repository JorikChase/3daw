//! Build wiring for src/engine. Owned by this module's workstream (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    // Production engine module: no test-plugin build dependency during `zig build` / `zig build app` (D199).
    const empty_opts = b.addOptions();
    empty_opts.addOption([]const u8, "testplug", "");
    const mod = engineModule(b, c, empty_opts);
    c.engine = mod;

    // Test-only engine module with WS-P's CLAP test plugin (64-sample delay × gain) for PDC tests.
    const tp_mod = b.createModule(.{ .root_source_file = b.path("src/plugins/testplug.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    const tp = b.addLibrary(.{ .name = "tdaw_testplug_engine", .linkage = .dynamic, .root_module = tp_mod });
    const test_opts = b.addOptions();
    test_opts.addOptionPath("testplug", tp.getEmittedBin());
    const tmod = engineModule(b, c, test_opts);
    c.addTests(b, "engine", tmod);
    addPerf(b, c, tmod);
}

fn engineModule(b: *std.Build, c: *Ctx, test_opts: *std.Build.Step.Options) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/engine/root.zig"),
        .target = c.target,
        .optimize = c.audio_optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    mod.addImport("dsp", c.dsp);
    mod.addImport("io", c.io);
    mod.addImport("plugins", c.plugins);
    mod.addImport("synth", c.synth); // D194
    mod.addImport("link", c.link); // D139: Ableton Link on the audio thread
    mod.addImport("platform", c.platform); // Linux / Windows audio + MIDI devices
    mod.addOptions("engine_test", test_opts);
    if (c.target.result.os.tag == .macos) {
        mod.linkFramework("CoreAudio", .{});
        mod.linkFramework("CoreMIDI", .{}); // M4: MIDI input
        mod.linkFramework("CoreFoundation", .{});
    }
    // Linux / Windows devices are dlopen'd or system DLLs (docs/ports/README.md): no SDK here.
    return mod;
}

/// docs/perf/2026-12.md: the realtime tripwire (librtcheck.dylib), `zig build bench` and
/// `zig build test-rt`.
fn addPerf(b: *std.Build, c: *Ctx, mod: *std.Build.Module) void {
    if (c.target.result.os.tag != .macos) return;
    // The interposer is always optimised: it sits under every malloc of the process.
    const rmod = b.createModule(.{ .root_source_file = b.path("src/engine/rtcheck.zig"), .target = c.target, .optimize = .ReleaseFast, .link_libc = true });
    const rtcheck = b.addLibrary(.{ .name = "rtcheck", .linkage = .dynamic, .root_module = rmod });
    const install_rt = b.addInstallArtifact(rtcheck, .{});
    const rt_path = b.getInstallPath(.lib, "librtcheck.dylib");

    const bmod = b.createModule(.{ .root_source_file = b.path("src/engine/bench.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    bmod.addImport("core", c.core);
    bmod.addImport("io", c.io);
    bmod.addImport("engine", mod);
    const exe = b.addExecutable(.{ .name = "bench-engine", .root_module = bmod });
    const run = b.addRunArtifact(exe);
    run.setEnvironmentVariable("DYLD_INSERT_LIBRARIES", rt_path);
    run.step.dependOn(&install_rt.step);
    if (b.args) |args| run.addArgs(args);
    run.has_side_effects = true;
    b.step("bench-run", "Engine benchmark at the current -Doptimize (use `zig build bench`)").dependOn(&run.step);

    // `zig build bench` = the same at ReleaseFast whatever -Doptimize says (Debug numbers mislead).
    const sub = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "bench-run", "-Doptimize=ReleaseFast", "--" });
    sub.setCwd(b.path("."));
    if (b.args) |args| sub.addArgs(args);
    sub.has_side_effects = true;
    b.step("bench", "Engine perf: 200 tracks, automation, session launches, all FX, analysis; 64/128 buffers; RT audit (docs/perf/2026-12.md)").dependOn(&sub.step);

    // Realtime tripwire over the engine tests: any malloc/lock/wait/syscall inside a cycle fails
    // the `rt tripwire` test at the end (src/engine/tests.zig).
    const t = b.addTest(.{ .root_module = mod, .name = "engine-rt" });
    const trun = b.addRunArtifact(t);
    trun.setEnvironmentVariable("DYLD_INSERT_LIBRARIES", rt_path);
    trun.setEnvironmentVariable("TDAW_RT_STRICT", "1");
    trun.step.dependOn(&install_rt.step); // the dylib must exist before the test process starts
    b.step("test-rt", "Engine tests under the realtime tripwire (no alloc/lock/syscall in a cycle)").dependOn(&trun.step);
}
