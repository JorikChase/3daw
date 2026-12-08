//! Build wiring for src/appcore: the app core shared by the desktop app and the browser build
//! (docs/arch/app-core.md). Integrator-owned.
//!   `c.appcore` = src/appcore/core.zig (imports core, dsp, io, engine, ui)
//!   `test-appcore` = its unit tests (automation recorder, EQ controller), also in `test`
//! The web build makes its own copy against its wasm modules (src/web/build_part.zig).
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    c.appcore = module(b, c.target, c.optimize, true, .{ .core = c.core, .dsp = c.dsp, .io = c.io, .engine = c.engine, .ui = c.ui });
    c.addTests(b, "appcore", c.appcore);
}

pub const Deps = struct { core: *std.Build.Module, dsp: *std.Build.Module, io: *std.Build.Module, engine: *std.Build.Module, ui: *std.Build.Module };

pub fn module(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, libc: bool, d: Deps) *std.Build.Module {
    const m = b.createModule(.{
        .root_source_file = b.path("src/appcore/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = libc,
    });
    m.addImport("core", d.core);
    m.addImport("dsp", d.dsp);
    m.addImport("io", d.io);
    m.addImport("engine", d.engine);
    m.addImport("ui", d.ui);
    return m;
}
