//! Build wiring for src/link (D139): module `link` (c.link). When src/link/fetch-deps.sh has
//! fetched Ableton's Link SDK (GPL-2.0-or-later) into src/link/deps/link, its `abl_link` C
//! binding is compiled into a static library (header-only C++ + asio-standalone) and
//! `link.available` is true; without it, and on the web build, the module is the same API with
//! `available = false`.
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

const sdk = "src/link/deps/link";

fn exists(b: *std.Build, rel: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, b.pathFromRoot(rel), .{}) catch return false;
    return true;
}

/// Whether this target gets the real SDK.
pub fn haveSdk(b: *std.Build, target: std.Build.ResolvedTarget) bool {
    const os = target.result.os.tag;
    if (os != .macos and os != .linux) return false; // web (wasm), Windows: not wired yet
    return exists(b, sdk ++ "/extensions/abl_link/src/abl_link.cpp") and exists(b, sdk ++ "/modules/asio-standalone/asio/include/asio.hpp");
}

/// The `link` module for `target` (the web build calls this too and gets the stub).
pub fn module(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return moduleEx(b, target, optimize, false);
}

fn moduleEx(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, dynamic: bool) *std.Build.Module {
    const have = haveSdk(b, target);
    const opts = b.addOptions();
    opts.addOption(bool, "available", have);
    const mod = b.createModule(.{ .root_source_file = b.path("src/link/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addOptions("link_build", opts);
    if (have) {
        mod.linkLibrary(library(b, target, dynamic));
        if (dynamic) {
            mod.addRPathSpecial("@executable_path");
            mod.addRPathSpecial("@loader_path");
        }
    }
    return mod;
}

/// libabl_link (.a or .dylib under D199), once per (os, arch, linkage), always optimised.
fn library(b: *std.Build, target: std.Build.ResolvedTarget, dynamic: bool) *std.Build.Step.Compile {
    const Key = struct { os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch, dynamic: bool };
    const S = struct {
        var owner: ?*std.Build = null;
        var libs: [8]?*std.Build.Step.Compile = @splat(null);
        var keys: [8]Key = undefined;
        var n: usize = 0;
    };
    if (S.owner != b) {
        S.owner = b;
        S.n = 0;
    }
    const key: Key = .{ .os = target.result.os.tag, .arch = target.result.cpu.arch, .dynamic = dynamic };
    for (0..S.n) |i| if (std.meta.eql(S.keys[i], key)) return S.libs[i].?;
    const os = target.result.os.tag;
    const lmod = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true, .link_libcpp = true });
    const flags: []const []const u8 = &.{ "-std=c++17", "-fexceptions", "-Wno-deprecated-declarations" };
    lmod.addCSourceFile(.{ .file = b.path(sdk ++ "/extensions/abl_link/src/abl_link.cpp"), .flags = flags });
    lmod.addIncludePath(b.path(sdk ++ "/include"));
    lmod.addIncludePath(b.path(sdk ++ "/extensions/abl_link/include"));
    lmod.addIncludePath(b.path(sdk ++ "/modules/asio-standalone/asio/include"));
    lmod.addCMacro("LINK_PLATFORM_UNIX", "1");
    if (os == .macos) lmod.addCMacro("LINK_PLATFORM_MACOSX", "1") else lmod.addCMacro("LINK_PLATFORM_LINUX", "1");
    if (os == .linux) lmod.linkSystemLibrary("atomic", .{});
    const lib = b.addLibrary(.{ .name = "abl_link", .linkage = if (dynamic) .dynamic else .static, .root_module = lmod });
    if (dynamic) {
        const inst = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .bin } });
        b.getInstallStep().dependOn(&inst.step);
    }
    if (S.n < S.libs.len) {
        S.libs[S.n] = lib;
        S.keys[S.n] = key;
        S.n += 1;
    }
    return lib;
}

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = moduleEx(b, c.target, c.audio_optimize, c.dynamic_deps);
    c.link = mod;
    c.addTests(b, "link", mod);
}
