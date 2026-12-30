//! Build wiring for the 3DAW app executable. Integrator-owned.
//!   `app` module  = src/app/app.zig (App: project, history, media, engine, mcp.Host methods)
//!   `3daw` exe    = src/app/main.zig (headless loop + MCP server; `3daw mcp` stdio bridge)
//!   `test-app`    = tests/app/flow.zig (MCP end-to-end against the real App), also in `test`
//!   `test-app-ui` = tests/app/ui_flow.zig (real window over MCP + screenshots), opt-in
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

pub fn add(b: *std.Build, c: *Ctx) void {
    const app = b.createModule(.{
        .root_source_file = b.path("src/app/app.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "core", "dsp", "io", "engine", "mcp", "ui", "sounds", "collab", "plugins", "appcore", "platform" }, [_]*std.Build.Module{ c.core, c.dsp, c.io, c.engine, c.mcp, c.ui, c.sounds, c.collab, c.plugins, c.appcore, c.platform }) |n, m| app.addImport(n, m);
    // AudioToolbox: ExtAudioFile decodes previews / downloads (src/app/audiofile.zig).
    if (c.target.result.os.tag == .macos) {
        app.linkFramework("AudioToolbox", .{});
        app.linkFramework("CoreFoundation", .{});
    }

    // build id for the window title, status_get and the collab hello: -Dbuild_id=…, else
    // "<git short hash>-<yyyymmdd>" (or "dev" under -Ddev=true / without git, so commits and
    // day rollovers never bust the local incremental cache — D199)
    const build_id = b.option([]const u8, "build_id", "Build id shown in the title, status_get and to peers") orelse if (c.fast_dev) "dev" else blk: {
        var code: u8 = 0;
        const hash = b.runAllowFail(&.{ "git", "-C", b.build_root.path orelse ".", "rev-parse", "--short", "HEAD" }, &code, .ignore) catch break :blk "dev";
        const date = b.runAllowFail(&.{ "date", "+%Y%m%d" }, &code, .ignore) catch "";
        break :blk b.fmt("{s}-{s}", .{ std.mem.trim(u8, hash, " \n"), std.mem.trim(u8, date, " \n") });
    };
    // D112 version from git: build number = commit count of HEAD (grows with every commit on
    // main, so a newer release always has a larger one); version = <major.minor from
    // build.zig.zon>.<build number>. -Dbuild_number=… overrides (CI, reproducible packages).
    const build_number = b.option(u32, "build_number", "Build number (default: git commit count)") orelse if (c.fast_dev) @as(u32, 0) else blk: {
        var code: u8 = 0;
        const n = b.runAllowFail(&.{ "git", "-C", b.build_root.path orelse ".", "rev-list", "--count", "HEAD" }, &code, .ignore) catch break :blk 0;
        break :blk std.fmt.parseInt(u32, std.mem.trim(u8, n, " \n"), 10) catch 0;
    };
    const zon_version = @import("../../build.zig.zon").version;
    const minor_end = std.mem.lastIndexOfScalar(u8, zon_version, '.') orelse zon_version.len;
    const version = b.fmt("{s}.{d}", .{ zon_version[0..minor_end], build_number });
    // Ed25519 public key that release manifests must be signed with (docs/release.md); empty =
    // releases are checked by sha256 over https only.
    const pubkey = b.option([]const u8, "update_pubkey", "Release-signing public key (64 hex)") orelse blk: {
        const f = b.build_root.handle.readFileAlloc(b.graph.io, "buildcfg/update_pubkey.hex", b.allocator, .limited(256)) catch break :blk "";
        break :blk std.mem.trim(u8, f, " \r\n\t");
    };
    // Optional default tester ticket API key embedded at build time (fallback when <prefs>/tickets.zon
    // has no key and env 3DAW_TICKETS_KEY is unset; never committed to git).
    const ticket_key = b.option([]const u8, "ticket_key", "Optional default tester ticket API key embedded at build time") orelse "";
    const bopts = b.addOptions();
    bopts.addOption([]const u8, "build_id", build_id);
    bopts.addOption([]const u8, "version", version);
    bopts.addOption(u32, "build_number", build_number);
    bopts.addOption([]const u8, "update_pubkey", pubkey);
    bopts.addOption([]const u8, "ticket_key", ticket_key);
    app.addOptions("app_build", bopts);
    // D112 updater logic (std only): shared with tools/update_manifest.zig
    const upd = b.createModule(.{ .root_source_file = b.path("src/app/update.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    app.addImport("update", upd);
    c.addTests(b, "update", upd);

    // Windows: the app shell (log files, pids, signals, the MCP discovery file, the plugin
    // sandbox) is POSIX; its Win32 port is the next step (docs/ports/README.md). The libraries
    // and the headless engine tests build for Windows (`zig build ports`); the app does not yet.
    if (c.target.result.os.tag == .windows) return;

    const mod = b.createModule(.{
        .root_source_file = b.path("src/app/main.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    mod.addImport("app", app);
    mod.addImport("mcp", c.mcp);
    mod.addImport("plugins", c.plugins); // --no-plugin-scan default (paths.realHome)
    const exe = b.addExecutable(.{ .name = "3daw", .root_module = mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run 3DAW").dependOn(&run.step);

    // D112: zig-out/3DAW.app from this build (Info.plist with the git version, resources,
    // ad-hoc signature with the microphone entitlement). scripts/bundle.sh does the work.
    if (c.target.result.os.tag == .macos) {
        const bundle = b.addSystemCommand(&.{"/bin/sh"});
        bundle.addFileArg(b.path("scripts/bundle.sh"));
        bundle.addArgs(&.{ "--prefix", b.install_prefix, "--version", version, "--build", b.fmt("{d}", .{build_number}), "--build-id", build_id });
        if (b.option([]const u8, "minos", "Minimum macOS written into the bundle (default: as built)")) |m| bundle.addArgs(&.{ "--minos", m });
        if (b.option([]const u8, "sign_identity", "codesign identity (default \"-\": ad-hoc)")) |id| bundle.addArgs(&.{ "--identity", id });
        bundle.setCwd(b.path("."));
        bundle.step.dependOn(b.getInstallStep());
        bundle.has_side_effects = true;
        b.step("app", "Package zig-out/3DAW.app (signed ad-hoc, own microphone permission)").dependOn(&bundle.step);

        // Release tool: zip + signed update.json (docs/release.md). Never uploads anything.
        const tmod2 = b.createModule(.{ .root_source_file = b.path("tools/update_manifest.zig"), .target = b.graph.host, .optimize = .Debug, .link_libc = true });
        tmod2.addImport("update", b.createModule(.{ .root_source_file = b.path("src/app/update.zig"), .target = b.graph.host, .optimize = .Debug, .link_libc = true }));
        const tool = b.addExecutable(.{ .name = "update-manifest", .root_module = tmod2 });
        const trun2 = b.addRunArtifact(tool);
        if (b.args) |args| trun2.addArgs(args);
        b.step("update-manifest", "Write update.json for a release zip (docs/release.md)").dependOn(&trun2.step);
    }

    const tmod = b.createModule(.{
        .root_source_file = b.path("tests/app/flow.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "core", "dsp", "io", "engine", "mcp", "app", "sounds", "collab", "plugins", "appcore" }, [_]*std.Build.Module{ c.core, c.dsp, c.io, c.engine, c.mcp, app, c.sounds, c.collab, c.plugins, c.appcore }) |n, m| tmod.addImport(n, m);
    // WS-P's CLAP test plugin for the plugin flow test
    const tp_mod = b.createModule(.{ .root_source_file = b.path("src/plugins/testplug.zig"), .target = c.target, .optimize = c.optimize, .link_libc = true });
    const tp = b.addLibrary(.{ .name = "tdaw_testplug_app", .linkage = .dynamic, .root_module = tp_mod });
    const topts = b.addOptions();
    topts.addOptionPath("testplug", tp.getEmittedBin());
    tmod.addOptions("app_test", topts);
    const t = b.addTest(.{ .root_module = tmod, .name = "app-flow" });
    const trun = b.addRunArtifact(t);
    trun.has_side_effects = true; // binds a socket; never cache
    const ts = b.step("test-app", "App end-to-end: MCP flow against the real App + null test");
    ts.dependOn(&trun.step);
    c.test_all.dependOn(&trun.step);
    // unit tests inside src/app (AudioToolbox decode, palette helpers)
    const ut0 = b.addTest(.{ .root_module = app, .name = "app-unit" });
    const ut0run = b.addRunArtifact(ut0);
    ts.dependOn(&ut0run.step);
    c.test_all.dependOn(&ut0run.step);

    // Opt-in (not part of `test`): opens a real window; needs src/ui/deps and a GUI session.
    const umod = b.createModule(.{
        .root_source_file = b.path("tests/app/ui_flow.zig"),
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "core", "io", "mcp", "app" }, [_]*std.Build.Module{ c.core, c.io, c.mcp, app }) |n, m| umod.addImport(n, m);
    const ut = b.addTest(.{ .root_module = umod, .name = "app-ui" });
    const urun = b.addRunArtifact(ut);
    urun.has_side_effects = true;
    b.step("test-app-ui", "Windowed app driven over MCP; writes docs/m1/shots/*.png (opt-in)").dependOn(&urun.step);

    // Opt-in end-to-end MCP regression suite (tests/e2e, docs/testing/e2e.md): launches this
    // build of the app in a window, drives it over MCP, writes zig-out/e2e/<stamp>/report.md.
    // Extra arguments pass through: `zig build e2e -- --only palette,session`.
    const e2e = b.addSystemCommand(&.{ "python3", "-I" });
    e2e.addFileArg(b.path("tests/e2e/run.py"));
    e2e.addArg("--exe");
    e2e.addArtifactArg(exe);
    if (b.args) |args| e2e.addArgs(args);
    e2e.has_side_effects = true;
    b.step("e2e", "End-to-end MCP suite against the real app (opt-in; needs a GUI session)").dependOn(&e2e.step);
}
