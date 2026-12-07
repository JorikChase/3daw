//! Build wiring for src/sounds (WS-K, docs/M2_PLAN.md). Needs `sounds: *std.Build.Module` in
//! buildcfg/ctx.zig and `@import("src/sounds/build_part.zig").add(b, &c)` after io in build.zig.
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/sounds/root.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("core", c.core);
    mod.addImport("io", c.io);
    // Ogg Vorbis previews (vorbis.zig): vendored stb_vorbis, memory input only
    mod.addCSourceFile(.{ .file = b.path("src/sounds/vendor/stb_vorbis.c"), .flags = &.{ "-O2", "-DSTB_VORBIS_NO_STDIO", "-w" } });
    c.sounds = mod;
    c.addTests(b, "sounds", mod);
}
