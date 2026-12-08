//! Quiet scan, with fake bundles in a temp folder (no real plugin is touched):
//!   * metadata first: a VST3 with moduleinfo.json and a Melodyne-like bundle on the
//!     no-instantiate list are listed WITHOUT a scan child (both carry the crash hook's token: if
//!     anything instantiated them, the child would segfault and they would be blocklisted);
//!   * a probe that hangs (a modal dialog never returns) is killed at the timeout and blocklisted
//!     permanently: `retry_blocked` does not reopen it, a changed bundle (size) does;
//!   * the cache is machine-wide: HOME overrides do not move it, TDAW_PLUGIN_CACHE does.
const std = @import("std");
const T = @import("types.zig");
const sys = @import("sys.zig");
const paths = @import("paths.zig");
const scanner = @import("scanner.zig");

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn write(path: []const u8, data: []const u8) !void {
    try sys.writeFileAtomic(path, data);
}

fn plistXml(a: std.mem.Allocator, id: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0"><dict>
        \\<key>CFBundleIdentifier</key><string>{s}</string>
        \\<key>CFBundleName</key><string>{s}</string>
        \\<key>CFBundleShortVersionString</key><string>5.4.2</string>
        \\<key>CFBundleExecutable</key><string>{s}</string>
        \\<key>CFBundlePackageType</key><string>BNDL</string>
        \\</dict></plist>
    , .{ id, name, name });
}

/// A fake .vst3 bundle: Info.plist, a dummy binary, optional moduleinfo.json.
fn bundle(a: std.mem.Allocator, dir: []const u8, file: []const u8, id: []const u8, module_info: ?[]const u8) ![]const u8 {
    const b = try std.fmt.allocPrint(a, "{s}/{s}.vst3", .{ dir, file });
    try write(try std.fmt.allocPrint(a, "{s}/Contents/Info.plist", .{b}), try plistXml(a, id, file));
    try write(try std.fmt.allocPrint(a, "{s}/Contents/MacOS/{s}", .{ b, file }), "not a real binary");
    if (module_info) |m| try write(try std.fmt.allocPrint(a, "{s}/Contents/Resources/moduleinfo.json", .{b}), m);
    return b;
}

// JSON5 as Steinberg writes it (trailing commas), lower-case CID on purpose
const moduleinfo =
    \\{
    \\  "Name": "Meta Synth",
    \\  "Version": "2.1.0",
    \\  "Factory Info": { "Vendor": "Fake Audio", "URL": "", },
    \\  "Classes": [
    \\    { "CID": "abcdef019182faeb476c7a6d47537472", "Category": "Audio Module Class", "Name": "Meta Synth",
    \\      "Vendor": "Fake Audio", "Version": "2.1.0", "Sub Categories": [ "Instrument", "Synth", ], },
    \\    { "CID": "ABCDEF011234ABCD476C7A6D47537472", "Category": "Component Controller Class", "Name": "Meta Synth", },
    \\  ],
    \\}
;

fn find(cat: *const scanner.Catalog, needle: []const u8) ?T.Info {
    for (cat.plugins.items) |p| if (std.mem.indexOf(u8, p.path, needle) != null) return p;
    return null;
}
fn blocked(cat: *const scanner.Catalog, needle: []const u8) ?scanner.Blocked {
    for (cat.blocked.items) |b| if (std.mem.indexOf(u8, b.path, needle) != null) return b;
    return null;
}

test "quiet scan: metadata first, no-instantiate list, hung probe blocklisted until the bundle changes" {
    const gpa = testing.allocator;
    var arena_s = std.heap.ArenaAllocator.init(gpa);
    defer arena_s.deinit();
    const a = arena_s.allocator();
    const root = try std.fmt.allocPrint(a, "/tmp/3daw-quiet-scan-{d}", .{sys.getpid()});
    const vdir = try std.fmt.allocPrint(a, "{s}/VST3", .{root});
    const cache = try std.fmt.allocPrint(a, "{s}/cache/catalog.json", .{root});

    _ = try bundle(a, vdir, "Meta Synth never-probe", "com.fake.metasynth", moduleinfo);
    _ = try bundle(a, vdir, "Melodyne never-probe", "com.celemony.melodyne.vst3", null);
    const hangs = try bundle(a, vdir, "Hangs", "com.fake.hangs", null);
    _ = try bundle(a, vdir, "Plain", "com.fake.plain", null);

    _ = setenv("TDAW_TEST_SCAN_CRASH", "never-probe", 1);
    defer _ = unsetenv("TDAW_TEST_SCAN_CRASH");
    _ = setenv("TDAW_TEST_SCAN_HANG", "Hangs", 1);
    const dirs: []const []const u8 = &.{vdir};
    const none: []const []const u8 = &.{};
    const opts: scanner.Options = .{ .cache_path = cache, .vst3_dirs = dirs, .clap_dirs = none, .au = false, .timeout_ms = 1200 };

    // ---- pass 1
    {
        var cat = try scanner.Scanner.scan(gpa, opts);
        defer cat.deinit();
        const m = find(&cat, "Meta Synth") orelse return error.MissingMetaSynth;
        try testing.expectEqualStrings("ABCDEF019182FAEB476C7A6D47537472", m.uid); // JUCE's form
        try testing.expectEqualStrings("Fake Audio", m.vendor);
        try testing.expect(m.is_instrument and !m.probed);
        try testing.expectEqual(@as(usize, 1), blk: { // the controller class is not a plugin
            var n: usize = 0;
            for (cat.plugins.items) |p| n += @intFromBool(std.mem.indexOf(u8, p.path, "Meta Synth") != null);
            break :blk n;
        });
        const mel = find(&cat, "Melodyne") orelse return error.MissingMelodyne;
        try testing.expectEqualStrings("bundle:com.celemony.melodyne.vst3", mel.uid);
        try testing.expectEqualStrings("Celemony", mel.vendor);
        try testing.expectEqualStrings("5.4.2", mel.version);
        try testing.expect(!mel.probed);
        try testing.expect(blocked(&cat, "never-probe") == null); // never reached a scan child

        const h = blocked(&cat, "Hangs") orelse return error.HangNotBlocked;
        try testing.expect(h.permanent);
        try testing.expect(std.mem.indexOf(u8, h.reason, "hung") != null);
        const p = blocked(&cat, "Plain") orelse return error.PlainNotBlocked; // probed, not loadable
        try testing.expect(!p.permanent);
    }

    // ---- pass 2: retry blocklisted items, hook off. The hung one stays blocked without a child.
    _ = unsetenv("TDAW_TEST_SCAN_HANG");
    {
        var o2 = opts;
        o2.retry_blocked = true;
        const t0 = sys.nowNs();
        var cat = try scanner.Scanner.scan(gpa, o2);
        defer cat.deinit();
        const h = blocked(&cat, "Hangs") orelse return error.HangRetried;
        try testing.expect(h.permanent);
        try testing.expect(find(&cat, "Meta Synth") != null and find(&cat, "Melodyne") != null);
        // nothing waited for a timeout this time
        try testing.expect(sys.nowNs() - t0 < 1_000_000_000);
    }

    // ---- pass 3: the hung bundle changes (size) → probed again (no hang now: not loadable)
    try write(try std.fmt.allocPrint(a, "{s}/Contents/MacOS/Hangs", .{hangs}), "a different, longer dummy binary");
    {
        var cat = try scanner.Scanner.scan(gpa, opts);
        defer cat.deinit();
        const h = blocked(&cat, "Hangs") orelse return error.HangsGone;
        try testing.expect(!h.permanent);
        try testing.expect(std.mem.indexOf(u8, h.reason, "hung") == null);
    }
}

test "scan cache is machine-wide: HOME overrides don't move it, TDAW_PLUGIN_CACHE does" {
    const old_home = sys.getenv("HOME");
    var hb: [1024]u8 = undefined;
    const saved = if (old_home) |h| try std.fmt.bufPrintZ(&hb, "{s}", .{std.mem.span(h)}) else null;
    defer if (saved) |h| {
        _ = setenv("HOME", h.ptr, 1);
    };
    _ = unsetenv("TDAW_PLUGIN_CACHE");
    _ = setenv("HOME", "/tmp/3daw-scratch-home", 1);
    var b: [2048]u8 = undefined;
    const p = paths.defaultCachePath(&b).?;
    try testing.expect(std.mem.endsWith(u8, p, "/Library/Caches/3DAW/plugins/catalog.json"));
    try testing.expect(std.mem.indexOf(u8, p, "3daw-scratch-home") == null);
    _ = setenv("TDAW_PLUGIN_CACHE", "/tmp/3daw-e2e/plugins.json", 1);
    defer _ = unsetenv("TDAW_PLUGIN_CACHE");
    try testing.expectEqualStrings("/tmp/3daw-e2e/plugins.json", paths.defaultCachePath(&b).?);
}
