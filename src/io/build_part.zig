//! Build wiring for src/io. Owned by this module's workstream (docs/M1_PLAN.md).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/io/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    mod.addImport("dsp", c.dsp);
    // D94: the pattern format + shipped library (design/patterns/*.zon, embedded), shared with ui
    c.patterns = @import("../../buildcfg/ctx.zig").patternsModule(b, c.core, c.target, c.optimize);
    mod.addImport("patterns", c.patterns);
    c.io = mod;
    c.addTests(b, "io", mod);

    // Read-only plug-in check of Live sets (docs/plugcheck.md)
    const pmod = b.createModule(.{ .root_source_file = b.path("src/io/plugcheck_main.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    pmod.addImport("io", mod);
    const pexe = b.addExecutable(.{ .name = "plugcheck", .root_module = pmod });
    const prun = b.addRunArtifact(pexe);
    if (b.args) |args| prun.addArgs(args);
    b.step("plugcheck", "Read-only plug-in check of Ableton Live sets (docs/plugcheck.md)").dependOn(&prun.step);
    c.addTests(b, "patterns", c.patterns);
    addHarvest(b, c, mod);
}

/// plugharvest + plugspec (docs/m3-harvest.md, D180): plug-in states through the sandboxed host.
fn addHarvest(b: *std.Build, c: *Ctx, io_mod: *std.Build.Module) void {
    if (c.target.result.os.tag != .macos) return; // AU + the POSIX sandbox: macOS (the M3 / M1)
    const tp_mod = b.createModule(.{ .root_source_file = b.path("src/plugins/testplug.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    const tp = b.addLibrary(.{ .name = "tdaw_testplug_harvest", .linkage = .dynamic, .root_module = tp_mod });
    const opts = b.addOptions();
    opts.addOptionPath("testplug", tp.getEmittedBin());
    const hmod = b.createModule(.{ .root_source_file = b.path("src/harvest/root.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    hmod.addImport("io", io_mod);
    hmod.addImport("plugins", c.plugins);
    hmod.addOptions("harvest_test", opts);
    c.addTests(b, "harvest", hmod);
    inline for (.{
        .{ "plugharvest", "Read every parameter of each backed-up plug-in state in the installed plug-in (docs/m3-harvest.md)" },
        .{ "plugspec", "D180 black-box study of installed plug-ins' state formats (docs/m3-harvest.md)" },
    }) |t| {
        const m = b.createModule(.{ .root_source_file = b.path("src/harvest/main.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
        m.addImport("harvest", hmod);
        m.addImport("plugins", c.plugins);
        const exe = b.addExecutable(.{ .name = t[0], .root_module = m });
        const run = b.addRunArtifact(exe);
        if (b.args) |args| run.addArgs(args);
        b.step(t[0], t[1]).dependOn(&run.step);
        b.step(t[0] ++ "-install", "Build " ++ t[0] ++ " into zig-out/bin").dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}
