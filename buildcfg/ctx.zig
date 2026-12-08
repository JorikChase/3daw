//! Shared build context. Each module's `src/<mod>/build_part.zig` fills in its module and tests.
const std = @import("std");

pub const Ctx = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_all: *std.Build.Step,
    core: *std.Build.Module = undefined,
    platform: *std.Build.Module = undefined,
    dsp: *std.Build.Module = undefined,
    io: *std.Build.Module = undefined,
    sounds: *std.Build.Module = undefined,
    collab: *std.Build.Module = undefined,
    plugins: *std.Build.Module = undefined,
    engine: *std.Build.Module = undefined,
    mcp: *std.Build.Module = undefined,
    ui: *std.Build.Module = undefined,
    appcore: *std.Build.Module = undefined,

    /// Registers `test-<name>` for a module and adds it to `zig build test`.
    pub fn addTests(c: *Ctx, b: *std.Build, name: []const u8, mod: *std.Build.Module) void {
        const t = b.addTest(.{ .root_module = mod, .name = name });
        const run = b.addRunArtifact(t);
        b.step(b.fmt("test-{s}", .{name}), b.fmt("Unit tests for src/{s}", .{name})).dependOn(&run.step);
        c.test_all.dependOn(&run.step);
    }
};
