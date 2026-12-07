//! R21 pitch-ML experiment: hand-written Zig SwiftF0 inference, fixed-lag pYIN smoothing,
//! predictive pitch continuation and isotonic voicing calibration, compared with 3DAW's M5
//! realtime pYIN on R16's synthetic singer (exact ground truth) and local TTS voices.
//!   uv run --with onnx --with onnxruntime --with numpy python -I tools/export_swiftf0.py \
//!       models/dl_swiftf0/x/swift_f0/model.onnx models/dl_swiftf0      (see README)
//!   ./gen_fixtures.sh                       (optional: macOS `say` voices → fixtures/)
//!   zig build run -Doptimize=ReleaseFast    (writes results.md)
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
    b.step("run", "Run the R21 pitch-ML experiment").dependOn(&run.step);
}
