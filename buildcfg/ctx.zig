//! Shared build context. Each module's `src/<mod>/build_part.zig` fills in its module and tests.
const std = @import("std");

var test_filters: ?[]const []const u8 = null;

pub const Ctx = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    /// D199: optimize mode for realtime audio/core modules (ReleaseFast under -Ddev=true).
    audio_optimize: std.builtin.OptimizeMode,
    /// D199: fast local dev mode (skip git/date build_id cache-busters, hybrid optimize).
    fast_dev: bool = false,
    /// D199: link heavy external engines (synth, collab, link) as .dylib instead of .a.
    dynamic_deps: bool = false,
    test_all: *std.Build.Step,
    core: *std.Build.Module = undefined,
    platform: *std.Build.Module = undefined,
    dsp: *std.Build.Module = undefined,
    io: *std.Build.Module = undefined,
    sounds: *std.Build.Module = undefined,
    collab: *std.Build.Module = undefined,
    plugins: *std.Build.Module = undefined,
    /// D194: the Synth Station engine (Surge XT when fetched, else a stub).
    synth: *std.Build.Module = undefined,
    /// D139: Ableton Link (the SDK when fetched, else a stub with `available = false`).
    link: *std.Build.Module = undefined,
    engine: *std.Build.Module = undefined,
    mcp: *std.Build.Module = undefined,
    ui: *std.Build.Module = undefined,
    appcore: *std.Build.Module = undefined,
    /// D94: the pattern format + shipped library, shared by io and ui (one module per build).
    patterns: *std.Build.Module = undefined,

    /// Registers `test-<name>` for a module and adds it to `zig build test`.
    pub fn addTests(c: *Ctx, b: *std.Build, name: []const u8, mod: *std.Build.Module) void {
        // `-Dtest-filter=<substring>` (repeatable): run only the matching tests
        if (test_filters == null) test_filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this") orelse &.{};
        const filters = test_filters.?;
        const t = b.addTest(.{ .root_module = mod, .name = name, .filters = filters });
        const run = b.addRunArtifact(t);
        b.step(b.fmt("test-{s}", .{name}), b.fmt("Unit tests for src/{s}", .{name})).dependOn(&run.step);
        c.test_all.dependOn(&run.step);
    }
};

/// D94: `src/io/patterns.zig` (ZON pattern format, render, export) with the shipped library
/// (`design/patterns/*.zon`, embedded) as its own module: `io` re-exports it and the UI's
/// pattern list parses and applies it. One instance per compilation (a file sits in one module).
pub fn patternsModule(b: *std.Build, core: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path("src/io/patterns.zig"), .target = target, .optimize = optimize });
    m.addImport("core", core);
    m.addAnonymousImport("pattern_lib", .{ .root_source_file = b.path("design/patterns/lib.zig") });
    return m;
}
