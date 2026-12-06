//! Build wiring for src/collab (WS-M). Runs `cargo build --release` for libcollab (Rust, D37;
//! toolchain pinned by src/collab/rust-toolchain.toml) and links the staticlib into the `collab`
//! Zig module. Cargo's output stays in src/collab/target/ (git-ignored); a no-op cargo run takes
//! ~0.2 s, so the step always runs and cargo decides what to rebuild.
//!
//! Integrator: add `collab: *std.Build.Module = undefined,` to `buildcfg/ctx.zig` and call
//! `@import("src/collab/build_part.zig").add(b, &c);` after core. App/MCP then
//! `mod.addImport("collab", c.collab)`.
const std = @import("std");

pub fn add(b: *std.Build, c: anytype) void {
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--quiet" });
    cargo.setCwd(b.path("src/collab"));
    cargo.has_side_effects = true;
    cargo.setName("cargo build libcollab");

    const lib = b.allocator.create(std.Build.GeneratedFile) catch @panic("OOM");
    lib.* = .{ .step = &cargo.step, .path = b.pathFromRoot("src/collab/target/release/libcollab.a") };

    const mod = b.createModule(.{
        .root_source_file = b.path("src/collab/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    mod.addObjectFile(.{ .generated = .{ .file = lib } });
    if (c.target.result.os.tag == .macos) {
        for ([_][]const u8{ "SystemConfiguration", "CoreFoundation", "Foundation", "Security" }) |f| mod.linkFramework(f, .{});
        mod.linkSystemLibrary("iconv", .{});
        mod.linkSystemLibrary("objc", .{});
    } else {
        for ([_][]const u8{ "m", "dl", "pthread" }) |l| mod.linkSystemLibrary(l, .{});
    }

    if (@hasField(@TypeOf(c.*), "collab")) c.collab = mod;
    c.addTests(b, "collab", mod);

    // two-process e2e (also runs the 17 MB media transfer): `zig build test-collab-procs`
    const procs = b.addSystemCommand(&.{b.pathFromRoot("src/collab/tools/two_process.sh")});
    procs.has_side_effects = true;
    b.step("test-collab-procs", "WS-M: two OS processes co-edit over iroh and converge").dependOn(&procs.step);
}
