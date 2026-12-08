//! Build wiring for src/platform (Linux / Windows OS layer, docs/ports/README.md).
//!   `c.platform`    = src/platform/root.zig (no imports; libc for dlopen)
//!   `test-platform` = its unit tests on this machine, also in `test`
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    c.platform = b.createModule(.{
        .root_source_file = b.path("src/platform/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    c.addTests(b, "platform", c.platform);
}
