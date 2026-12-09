//! Build wiring for src/fxplug (D71: our devices as VST3 / AU / CLAP plugins).
//!
//! Products:
//!   * `zig build fxplug`: one static library per device, `zig-out/fxplug/libtdaw_fx_<kind>.a`,
//!     each exporting `clap_entry`. src/fxplug/CMakeLists.txt (clap-wrapper) links them into
//!     `3DAW <Device>.clap / .vst3 / .component` bundles (scripts: src/fxplug/build-plugins.sh).
//!   * `test-fxplug`: param-table tests + a round trip of every device through 3DAW's own plugin
//!     host (src/plugins, CLAP path) using a dynamic build of each device.
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub const kinds = [_][]const u8{ "eq", "shaper", "compressor", "delay", "saturator", "limiter", "multiband", "tune", "reverb", "scope", "correlation", "spectrum", "loudness", "width", "sampler", "drums", "specimen" };

fn pluginModule(b: *std.Build, c: *Ctx, kind: []const u8, optimize: std.builtin.OptimizeMode, export_entry: bool) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption([]const u8, "kind", kind);
    opts.addOption(bool, "export_entry", export_entry);
    const m = b.createModule(.{ .root_source_file = b.path("src/fxplug/entry.zig"), .target = c.target, .optimize = optimize, .link_libc = true });
    m.addOptions("fxplug_build", opts);
    addDeps(m, c);
    return m;
}

var audiofile: ?*std.Build.Module = null;

fn addDeps(m: *std.Build.Module, c: *Ctx) void {
    // the app's ExtAudioFile decoder (instruments load their sample files with it)
    const af = audiofile orelse blk: {
        const x = m.owner.createModule(.{ .root_source_file = m.owner.path("src/app/audiofile.zig"), .target = c.target, .link_libc = true });
        x.addImport("platform", c.platform);
        if (c.target.result.os.tag == .macos) x.linkFramework("AudioToolbox", .{});
        audiofile = x;
        break :blk x;
    };
    m.addImport("audiofile", af);
    m.addImport("core", c.core);
    m.addImport("dsp", c.dsp);
    m.addImport("io", c.io);
    m.addImport("engine", c.engine);
}

pub fn add(b: *std.Build, c: *Ctx) void {
    // plugins ship optimised whatever the app's mode (realtime DSP)
    const rel: std.builtin.OptimizeMode = if (c.optimize == .Debug) .ReleaseFast else c.optimize;
    const step = b.step("fxplug", "Static libraries of the 3DAW devices as CLAP plugins (for clap-wrapper)");
    const opts = b.addOptions();
    for (kinds) |kind| {
        const lib = b.addLibrary(.{ .name = b.fmt("tdaw_fx_{s}", .{kind}), .linkage = .static, .root_module = pluginModule(b, c, kind, rel, false) });
        lib.bundle_compiler_rt = true;
        step.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "fxplug" } } }).step);
        // a dylib of each device for the round-trip tests (3DAW's host loads CLAP dylibs directly)
        const dyn = b.addLibrary(.{ .name = b.fmt("tdaw_fx_{s}", .{kind}), .linkage = .dynamic, .root_module = pluginModule(b, c, kind, rel, true) });
        opts.addOptionPath(kind, dyn.getEmittedBin());
    }
    const tmod = b.createModule(.{ .root_source_file = b.path("src/fxplug/root.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    addDeps(tmod, c);
    tmod.addImport("plugins", c.plugins);
    opts.addOption([]const u8, "bundles", b.pathFromRoot("src/fxplug/build/bundles"));
    tmod.addOptions("fxplug_test", opts);
    if (c.target.result.os.tag == .macos) tmod.linkFramework("AudioToolbox", .{}); // tests_bundles: AudioComponentRegister (no install)
    c.addTests(b, "fxplug", tmod);
}
