//! Build wiring for src/plugins (WS-P). Integrator: add `plugins: *std.Build.Module = undefined`
//! to buildcfg/ctx.zig's Ctx and `@import("src/plugins/build_part.zig").add(b, &c);` after core in
//! build.zig. `add` takes `anytype` so it already works with today's Ctx (it skips c.plugins).
//!
//! Products:
//!   * module `plugins` (c.plugins) — imports `core`; links AppKit/Foundation/objc (editor windows).
//!     No JUCE at link time: libtdaw_pluginhost.dylib is dlopened (VST3/AU unavailable without it).
//!   * exe `3daw-plughost` — scanner + sandbox child; installed to zig-out/bin.
//!   * `libtdaw_pluginhost.dylib` — built by src/plugins/fetch-deps.sh (cmake), copied to zig-out/bin
//!     if present. Ship it next to the app binary (or Contents/Frameworks).
//!   * `test-plugins` — offline tests (+ libtdaw_testplug.dylib, a CLAP test plugin).
const std = @import("std");

fn pre(b: *std.Build) []const u8 {
    // standalone dev build (src/plugins/build_dev.zig) has src/plugins as its build root
    return if (std.mem.endsWith(u8, b.build_root.path orelse "", "src/plugins")) "" else "src/plugins/";
}

fn p(b: *std.Build, rel: []const u8) std.Build.LazyPath {
    return b.path(b.fmt("{s}{s}", .{ pre(b), rel }));
}

fn exists(b: *std.Build, rel: []const u8) bool {
    const io = b.graph.io;
    std.Io.Dir.cwd().access(io, b.pathFromRoot(rel), .{}) catch return false;
    return true;
}

const Paths = struct { plughost: ?std.Build.LazyPath = null, testplug: ?std.Build.LazyPath = null };

fn module(b: *std.Build, c: anytype, paths: Paths) *std.Build.Module {
    const opts = b.addOptions();
    const shim_rel = b.fmt("{s}deps/build/libtdaw_pluginhost.dylib", .{pre(b)});
    opts.addOption([]const u8, "shim", if (exists(b, shim_rel)) b.pathFromRoot(shim_rel) else "");
    if (paths.plughost) |x| opts.addOptionPath("plughost", x) else opts.addOption([]const u8, "plughost", "");
    if (paths.testplug) |x| opts.addOptionPath("testplug", x) else opts.addOption([]const u8, "testplug", "");
    const mod = b.createModule(.{
        .root_source_file = p(b, "root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    if (@hasField(@TypeOf(c.*), "platform")) mod.addImport("platform", c.platform); // editor_x11 (Linux)
    mod.addOptions("plugins_build", opts);
    if (c.target.result.os.tag == .macos) {
        mod.linkFramework("AppKit", .{});
        mod.linkFramework("Foundation", .{});
        mod.linkFramework("CoreFoundation", .{});
        mod.linkFramework("AudioToolbox", .{}); // meta.zig: AU registry listing (no instances)
        mod.linkFramework("CoreGraphics", .{}); // meta.zig: scan child stuck in a dialog
        mod.linkSystemLibrary("objc", .{});
    }
    return mod;
}

pub fn add(b: *std.Build, c: anytype) void {
    // Windows: the scanner / sandbox helper is POSIX (posix_spawn, shm, named semaphores) and
    // plugin hosting there is not ported yet (docs/ports/README.md): no helper, no tests.
    if (c.target.result.os.tag == .windows) {
        const mod = b.createModule(.{ .root_source_file = p(b, "web_stub.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
        mod.addImport("core", c.core);
        if (@hasField(@TypeOf(c.*), "plugins")) c.plugins = mod;
        return;
    }
    // helper executable (its own copy of the module: it must not embed its own path)
    const child_mod = module(b, c, .{});
    const exe_mod = b.createModule(.{ .root_source_file = p(b, "plughost.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    exe_mod.addImport("plugins", child_mod);
    const exe = b.addExecutable(.{ .name = "3daw-plughost", .root_module = exe_mod });
    b.installArtifact(exe);
    const shim_rel = b.fmt("{s}deps/build/libtdaw_pluginhost.dylib", .{pre(b)});
    if (exists(b, shim_rel)) b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(shim_rel), .bin, "libtdaw_pluginhost.dylib").step);

    // library module for the app/engine
    const mod = module(b, c, .{ .plughost = exe.getEmittedBin() });
    if (@hasField(@TypeOf(c.*), "plugins")) c.plugins = mod;

    // tests: + CLAP test plugin
    const tp_mod = b.createModule(.{ .root_source_file = p(b, "testplug.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    const tp = b.addLibrary(.{ .name = "tdaw_testplug", .linkage = .dynamic, .root_module = tp_mod });
    const tmod = module(b, c, .{ .plughost = exe.getEmittedBin(), .testplug = tp.getEmittedBin() });
    c.addTests(b, "plugins", tmod);
}
