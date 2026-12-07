//! R16 autotune experiment: compares 3DAW's M5 Tune (realtime pYIN + TD-PSOLA) with
//! alternatives on a synthetic singer with exact ground truth and on local TTS voices.
//!   ./gen_fixtures.sh                       (optional: macOS `say` voices → fixtures/)
//!   zig build run -Doptimize=ReleaseFast    (writes results.md and zig-out/listen/*.wav)
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core = b.createModule(.{ .root_source_file = b.path("../../src/core/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const dsp = b.createModule(.{ .root_source_file = b.path("../../src/dsp/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    dsp.addImport("core", core);
    const wav = b.createModule(.{ .root_source_file = b.path("../../src/io/wav.zig"), .target = target, .optimize = optimize });
    const opts = b.addOptions();
    opts.addOption([]const u8, "root", b.pathFromRoot("."));
    const t = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "dsp", .module = dsp },
            .{ .name = "wav", .module = wav },
            .{ .name = "opts", .module = opts.createModule() },
        },
    }) });
    const run = b.addRunArtifact(t);
    b.step("run", "Run the R16 autotune experiment").dependOn(&run.step);
}
