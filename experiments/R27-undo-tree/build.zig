//! R27 prototype: a project-wide operations DAG (undo tree + forks) over 3DAW's own core and the
//! collab field schema. Builds against ../../src (core, dsp, io, collab/schema.zig; no Rust).
//!
//!   zig build run -- [--out DIR] [--ckpt K] [--verify]   benchmark (ReleaseFast)
//!   zig build test                                        unit tests
//!   zig build bench-h1h2 -- [--out DIR]                   H1/H2: the product history (core.history)
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const repo = b.pathFromRoot("../..");
    const p = struct {
        fn at(bb: *std.Build, root: []const u8, rel: []const u8) std.Build.LazyPath {
            return .{ .cwd_relative = bb.pathJoin(&.{ root, rel }) };
        }
    }.at;

    const core = b.createModule(.{ .root_source_file = p(b, repo, "src/core/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const dsp = b.createModule(.{ .root_source_file = p(b, repo, "src/dsp/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    dsp.addImport("core", core);
    const patterns = b.createModule(.{ .root_source_file = p(b, repo, "src/io/patterns.zig"), .target = target, .optimize = optimize });
    patterns.addImport("core", core);
    patterns.addAnonymousImport("pattern_lib", .{ .root_source_file = p(b, repo, "design/patterns/lib.zig") });
    const io = b.createModule(.{ .root_source_file = p(b, repo, "src/io/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    io.addImport("core", core);
    io.addImport("dsp", dsp);
    io.addImport("patterns", patterns);
    // the schema lives in core since R27 H1; src/schema.zig re-exports it under the old name
    const schema = b.createModule(.{ .root_source_file = b.path("src/schema.zig"), .target = target, .optimize = optimize });
    schema.addImport("core", core);

    const hist = b.createModule(.{ .root_source_file = b.path("src/hist.zig"), .target = target, .optimize = optimize, .link_libc = true });
    hist.addImport("core", core);
    hist.addImport("schema", schema);

    const mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addImport("core", core);
    mod.addImport("io", io);
    mod.addImport("schema", schema);
    mod.addImport("hist", hist);
    for ([_][]const u8{ "AudioToolbox", "CoreFoundation", "CoreAudio", "Accelerate" }) |f| mod.linkFramework(f, .{});

    const exe = b.addExecutable(.{ .name = "r27", .root_module = mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the R27 benchmark").dependOn(&run.step);

    // H1/H2: the product history (core.history) on the same workloads
    const h12 = b.createModule(.{ .root_source_file = b.path("src/bench_h1h2.zig"), .target = target, .optimize = optimize, .link_libc = true });
    h12.addImport("core", core);
    const exe2 = b.addExecutable(.{ .name = "r27-h1h2", .root_module = h12 });
    b.installArtifact(exe2);
    const run2 = b.addRunArtifact(exe2);
    if (b.args) |args| run2.addArgs(args);
    b.step("bench-h1h2", "Benchmark core.history (H1/H2)").dependOn(&run2.step);

    const tests = b.addTest(.{ .root_module = hist });
    b.step("test", "Unit tests for the op log / DAG").dependOn(&b.addRunArtifact(tests).step);
}
