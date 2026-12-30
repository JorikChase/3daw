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
    const mod = b.createModule(.{
        .root_source_file = b.path("src/collab/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    // libcollab is built by cargo for the host. Other targets (Linux / Windows cross-compiles)
    // would need that target's Rust std, a download not approved yet (docs/ports/README.md):
    // they link `unavailable.zig`, the same C ABI where opening a session fails cleanly.
    const native = c.target.query.isNativeOs() and c.target.query.isNativeCpu();
    const dynamic = if (@hasField(@TypeOf(c.*), "dynamic_deps")) c.dynamic_deps else false;
    if (native and c.target.result.os.tag == .macos) {
        const cargo = b.addSystemCommand(&.{ "/bin/sh", "build-lib.sh", if (dynamic) "dylib" else "a" });
        cargo.setCwd(b.path("src/collab"));
        cargo.has_side_effects = true;
        cargo.setName("cargo build libcollab");
        const lib = b.allocator.create(std.Build.GeneratedFile) catch @panic("OOM");
        if (dynamic) {
            lib.* = .{ .step = &cargo.step, .path = b.pathFromRoot("src/collab/target/release/libcollab.dylib") };
            mod.addObjectFile(.{ .generated = .{ .file = lib } });
            mod.addRPathSpecial("@executable_path");
            mod.addRPathSpecial("@loader_path");
            mod.addRPath(b.path("src/collab/target/release"));
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(.{ .generated = .{ .file = lib } }, .bin, "libcollab.dylib").step);
        } else {
            lib.* = .{ .step = &cargo.step, .path = b.pathFromRoot("src/collab/target/release/libcollab.a") };
            mod.addObjectFile(.{ .generated = .{ .file = lib } });
            for ([_][]const u8{ "SystemConfiguration", "CoreFoundation", "Foundation", "Security" }) |f| mod.linkFramework(f, .{});
            mod.linkSystemLibrary("iconv", .{});
            mod.linkSystemLibrary("objc", .{});
        }
    } else {
        const stub = b.addObject(.{ .name = "collab_unavailable", .root_module = b.createModule(.{
            .root_source_file = b.path("src/collab/unavailable.zig"),
            .target = c.target,
            .optimize = c.optimize,
            .link_libc = true,
        }) });
        mod.addObject(stub);
    }

    if (@hasField(@TypeOf(c.*), "collab")) c.collab = mod;
    c.addTests(b, "collab", mod);

    // two-process e2e (also runs the 17 MB media transfer): `zig build test-collab-procs`
    const procs = b.addSystemCommand(&.{b.pathFromRoot("src/collab/tools/two_process.sh")});
    procs.has_side_effects = true;
    b.step("test-collab-procs", "WS-M: two OS processes co-edit over iroh and converge").dependOn(&procs.step);

    // R32: an older and a newer build co-edit over iroh (tools/compat-test.sh): the pre-handshake
    // commit vs this tree, and this tree vs a simulated newer build. Part of `zig build test`
    // on macOS (`-Dcompat=false` leaves it out).
    if (native and c.target.result.os.tag == .macos) {
        const compat = b.addSystemCommand(&.{b.pathFromRoot("tools/compat-test.sh")});
        compat.has_side_effects = true;
        compat.setName("R32 two-build compat test");
        const step = b.step("test-compat", "R32: older and newer builds share a session without losing data");
        step.dependOn(&compat.step);
        if (b.option(bool, "compat", "Run the R32 two-build test in `zig build test` (default on)") orelse true)
            if (@hasField(@TypeOf(c.*), "test_all")) c.test_all.dependOn(&compat.step);
    }
}
