//! Build wiring for src/synth (D194): module `synth`. When src/synth/fetch-deps.sh has fetched
//! Surge XT's engine (GPL-3.0-or-later) into src/synth/deps/surge, the engine (no GUI, no JUCE,
//! no SQLite, no Lua) and our C shim are compiled into a static library and `synth.available` is
//! true. Without it, and on the web build, the module has the same API with `available = false`.
const std = @import("std");
const Ctx = @import("../../buildcfg/ctx.zig").Ctx;

const surge = "src/synth/deps/surge";
const common = surge ++ "/src/common";

fn exists(b: *std.Build, rel: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, b.pathFromRoot(rel), .{}) catch return false;
    return true;
}

/// Whether this target gets the real engine.
pub fn haveEngine(b: *std.Build, target: std.Build.ResolvedTarget) bool {
    if (target.result.os.tag != .macos and target.result.os.tag != .linux) return false;
    // the last file the fetch script writes: a half-fetched folder counts as not there
    return exists(b, "src/synth/deps/.ready");
}

/// The module without an engine: same API, `available = false` (web and cross builds).
pub fn stub(b: *std.Build, core: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return module(b, core, target, optimize, false, false);
}

fn module(b: *std.Build, core: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, have: bool, dynamic: bool) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption(bool, "available", have);
    opts.addOption([]const u8, "part", "synth"); // not byte-equal to link's options: equal files collide
    const mod = b.createModule(.{ .root_source_file = b.path("src/synth/root.zig"), .target = target, .optimize = optimize, .link_libc = if (have) true else null });
    mod.addOptions("synth_build", opts);
    mod.addImport("core", core);
    if (have) {
        const lib = library(b, target, dynamic);
        mod.linkLibrary(lib);
        if (dynamic) {
            mod.addRPathSpecial("@executable_path");
            mod.addRPathSpecial("@loader_path");
        }
    }
    return mod;
}

/// `.cpp` / `.cc` / `.c` files directly in `rel`, sorted, as paths from the repo root.
fn sources(b: *std.Build, out: *std.ArrayList([]const u8), rel: []const u8, skip: []const []const u8) void {
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, b.pathFromRoot(rel), .{ .iterate = true }) catch return;
    defer dir.close(io);
    const first = out.items.len;
    var it = dir.iterate();
    next: while (it.next(io) catch null) |e| {
        const ext = std.fs.path.extension(e.name);
        if (!std.mem.eql(u8, ext, ".cpp") and !std.mem.eql(u8, ext, ".cc") and !std.mem.eql(u8, ext, ".c")) continue;
        for (skip) |s| if (std.mem.eql(u8, s, e.name)) continue :next;
        out.append(b.allocator, b.fmt("{s}/{s}", .{ rel, e.name })) catch @panic("OOM");
    }
    std.mem.sort([]const u8, out.items[first..], {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
}

/// libtdaw_synth (.a or .dylib under D199), once per (os, arch, linkage), always optimised.
fn library(b: *std.Build, target: std.Build.ResolvedTarget, dynamic: bool) *std.Build.Step.Compile {
    const Key = struct { os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch, dynamic: bool };
    const S = struct {
        var owner: ?*std.Build = null;
        var keys: [8]Key = undefined;
        var libs: [8]*std.Build.Step.Compile = undefined;
        var n: usize = 0;
    };
    if (S.owner != b) {
        S.owner = b;
        S.n = 0;
    }
    const key: Key = .{ .os = target.result.os.tag, .arch = target.result.cpu.arch, .dynamic = dynamic };
    for (0..S.n) |i| if (std.meta.eql(S.keys[i], key)) return S.libs[i];
    const m = b.createModule(.{ .root_source_file = b.path("src/synth/resources.zig"), .target = target, .optimize = .ReleaseFast, .link_libc = true, .link_libcpp = true });
    inline for (.{ "configuration.xml", "memoryWavetable.wt", "windows.wt" }) |f|
        m.addAnonymousImport(f, .{ .root_source_file = b.path(surge ++ "/resources/surge-shared/" ++ f) });
    const x86 = target.result.cpu.arch == .x86_64;
    // rand: each engine draws from its own generator (synth_shim.cpp), never the process's, which the
    // engine would seed with the time and share between threads
    const cxx: []const []const u8 = if (x86)
        &.{ "-std=c++20", "-fno-char8_t", "-fexceptions", "-frtti", "-fno-sanitize=undefined", "-w", "-Drand=tdaw_rand", "-Dsrand=tdaw_srand", "-msse4.1" }
    else
        &.{ "-std=c++20", "-fno-char8_t", "-fexceptions", "-frtti", "-fno-sanitize=undefined", "-w", "-Drand=tdaw_rand", "-Dsrand=tdaw_srand" };
    const c: []const []const u8 = &.{ "-O3", "-w", "-fno-sanitize=undefined" };

    var cpp: std.ArrayList([]const u8) = .empty;
    const a = b.allocator;
    // the engine: everything in src/common except the patch database (SQLite) and its parser
    sources(b, &cpp, common, &.{ "PatchDB.cpp", "PatchDBQueryParser.cpp" });
    inline for (.{ "", "/oscillators", "/modulators", "/filters", "/effects", "/effects/airwindows", "/effects/chowdsp", "/effects/chowdsp/bbd_utils", "/effects/chowdsp/exciter", "/effects/chowdsp/shared", "/effects/chowdsp/spring_reverb", "/effects/chowdsp/tape", "/vembertech" }) |d|
        sources(b, &cpp, common ++ "/dsp" ++ d, &.{"chowdsp_DelayLine.cpp"}); // (included by its header)
    // Plaits / Clouds DSP (MIT) behind the Twist oscillator and the Nimbus effect
    const er = surge ++ "/libs/eurorack/eurorack";
    var euro: std.ArrayList([]const u8) = .empty;
    inline for (.{ "/plaits/dsp/speech", "/plaits/dsp/physical_modelling", "/plaits/dsp/engine", "/clouds/dsp", "/clouds/dsp/pvoc", "/stmlib/dsp" }) |d|
        sources(b, &euro, er ++ d, &.{});
    inline for (.{ "/plaits/dsp/voice.cc", "/plaits/resources.cc", "/clouds/resources.cc" }) |f| euro.append(a, er ++ f) catch @panic("OOM");
    const infra = surge ++ "/libs/sst/sst-plugininfra";
    sources(b, &cpp, infra ++ "/libs/tinyxml/src", &.{});
    inline for (.{ infra ++ "/libs/strnatcmp/strnatcmp.cpp", infra ++ "/src/cpufeatures.cpp", surge ++ "/libs/airwindows/src/AirWinBaseClass_pluginRegistry.cpp", surge ++ "/libs/fmt/src/format.cc", surge ++ "/libs/r8brain-free-src/r8bbase.cpp", surge ++ "/libs/pffft/fft_convolve.cpp", "src/synth/shim/support.cpp", "src/synth/shim/synth_shim.cpp" }) |f|
        cpp.append(a, f) catch @panic("OOM");
    var cc: std.ArrayList([]const u8) = .empty;
    inline for (.{ "common", "compress", "decompress" }) |d| sources(b, &cc, surge ++ "/libs/zstd/lib/" ++ d, &.{});
    inline for (.{ surge ++ "/libs/binn/binn.c", surge ++ "/libs/pffft/pffft.c" }) |f| cc.append(a, f) catch @panic("OOM");

    m.addCSourceFiles(.{ .files = cpp.items, .flags = cxx });
    m.addCSourceFiles(.{ .files = euro.items, .flags = std.mem.concat(a, []const u8, &.{ cxx, &.{"-DTEST=1"} }) catch @panic("OOM") });
    m.addCSourceFiles(.{ .files = cc.items, .flags = c });

    inline for (.{
        "src/synth/shim",                                    common,
        common ++ "/dsp",                                    common ++ "/dsp/effects",
        common ++ "/dsp/filters",                            common ++ "/dsp/modulators",
        common ++ "/dsp/oscillators",                        common ++ "/dsp/utilities",
        common ++ "/dsp/vembertech",                         surge ++ "/libs/airwindows/include",
        surge ++ "/libs/binn/include",                       surge ++ "/libs/binn/include/binn",
        surge ++ "/libs/eurorack/eurorack",                  surge ++ "/libs/eurorack/special_include",
        surge ++ "/libs/pffft",                              surge ++ "/libs/fmt/include",
        surge ++ "/libs/simde",                              surge ++ "/libs/tuning-library/include",
        surge ++ "/libs/r8brain-free-src",                   surge ++ "/libs/zstd/lib",
        surge ++ "/libs/sst/sst-cpputils/include",           surge ++ "/libs/sst/sst-basic-blocks/include",
        surge ++ "/libs/sst/sst-basic-blocks/libs",          surge ++ "/libs/sst/sst-filters/include",
        surge ++ "/libs/sst/sst-filters/include-extras",     surge ++ "/libs/sst/sst-waveshapers/include",
        surge ++ "/libs/sst/sst-effects/include",            infra ++ "/include",
        infra ++ "/libs/tinyxml/include",                    infra ++ "/libs/tinyxml/include/tinyxml",
        infra ++ "/libs/strnatcmp",
    }) |i| m.addIncludePath(b.path(i));
    inline for (.{
        .{ "SURGE_COMPILE_BLOCK_SIZE", "32" },   .{ "SURGE_SKIP_ODDSOUND_MTS", "1" },
        .{ "SURGE_INCLUDE_AIRWINDOWS", "0" },    .{ "AudioEffectX", "AirWinBaseClass" },
        .{ "VstPlugCategory", "long" },          .{ "HAS_LUA", "0" },
        .{ "EURORACK_CLOUDS_IS_CLOUDS", "1" }, .{ "SST_EFFECTS_EURORACK", "1" },
        .{ "SST_SIMD_OMIT_NATIVE_ALIASES", "1" }, .{ "SURGE_XT_1X_WST", "1" },
        .{ "TIXML_USE_STL", "1" },               .{ "SURGE_SKIP_JUCE_FOR_RACK", "1" },
    }) |d| m.addCMacro(d[0], d[1]);
    m.addCMacro(if (target.result.os.tag == .macos) "MAC" else "LINUX", "1");
    const lib = b.addLibrary(.{ .name = "tdaw_synth", .linkage = if (dynamic) .dynamic else .static, .root_module = m });
    if (dynamic) {
        const inst = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .bin } });
        b.getInstallStep().dependOn(&inst.step);
    }
    if (S.n < S.libs.len) {
        S.keys[S.n] = key;
        S.libs[S.n] = lib;
        S.n += 1;
    }
    return lib;
}

pub fn add(b: *std.Build, c: *Ctx) void {
    const have = haveEngine(b, c.target);
    c.synth = module(b, c.core, c.target, c.audio_optimize, have, have and c.dynamic_deps);
    c.addTests(b, "synth", c.synth);
    // the engine's parameter tables as JSON lines (input of scripts/gen_station_table.py)
    const dump = b.addExecutable(.{ .name = "synth-dump", .root_module = b.createModule(.{ .root_source_file = b.path("src/synth/dump.zig"), .target = c.target, .optimize = c.optimize }) });
    dump.root_module.addImport("synth", c.synth);
    b.step("synth-dump", "Print the synth engine's parameters (needs src/synth/fetch-deps.sh)").dependOn(&b.addRunArtifact(dump).step);
}
