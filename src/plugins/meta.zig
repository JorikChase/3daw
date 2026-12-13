//! Plugin metadata without instantiating anything (quiet scan):
//!   * VST3 `Contents/Resources/moduleinfo.json` (VST 3.7+; JSON5: trailing commas allowed);
//!   * bundle `Contents/Info.plist` (CoreFoundation, XML or binary plists);
//!   * AU components from the system registry (AudioComponentFindNext / CopyName / GetVersion:
//!     no instance is made, no plugin code runs);
//!   * the bundle key (mtime + size) the machine-wide cache is keyed by;
//!   * which on-screen windows a process owns (a scan child stuck in a modal dialog);
//!   * the built-in "don't instantiate during scan" list.
const std = @import("std");
const is_mac = @import("builtin").os.tag == .macos;
const T = @import("types.zig");
const sys = @import("sys.zig");

// ------------------------------------------------------------------ CoreFoundation / AudioToolbox
const CF = ?*const anyopaque;
const utf8: u32 = 0x08000100;
extern "c" fn CFDataCreate(alloc: ?*anyopaque, bytes: [*]const u8, len: isize) CF;
extern "c" fn CFPropertyListCreateWithData(alloc: ?*anyopaque, data: CF, options: usize, format: ?*isize, err: ?*CF) CF;
extern "c" fn CFRelease(x: *const anyopaque) void;
extern "c" fn CFGetTypeID(x: *const anyopaque) usize;
extern "c" fn CFStringGetTypeID() usize;
extern "c" fn CFDictionaryGetTypeID() usize;
extern "c" fn CFDictionaryGetValue(d: *const anyopaque, key: *const anyopaque) CF;
extern "c" fn CFStringCreateWithCString(alloc: ?*anyopaque, s: [*:0]const u8, enc: u32) CF;
extern "c" fn CFStringGetCString(s: *const anyopaque, buf: [*]u8, size: isize, enc: u32) bool;
extern "c" fn CFArrayGetCount(a: *const anyopaque) isize;
extern "c" fn CFArrayGetValueAtIndex(a: *const anyopaque, i: isize) CF;
extern "c" fn CFNumberGetValue(n: *const anyopaque, kind: isize, out: *anyopaque) bool;
extern "c" fn CGWindowListCopyWindowInfo(option: u32, relative_to: u32) CF;
extern "c" const kCGWindowOwnerPID: CF;
extern "c" const kCGWindowLayer: CF;

pub const AudioComponentDescription = extern struct { type: u32 = 0, subtype: u32 = 0, manufacturer: u32 = 0, flags: u32 = 0, mask: u32 = 0 };
extern "c" fn AudioComponentFindNext(after: ?*anyopaque, desc: *const AudioComponentDescription) ?*anyopaque;
extern "c" fn AudioComponentGetDescription(comp: *anyopaque, out: *AudioComponentDescription) i32;
extern "c" fn AudioComponentCopyName(comp: *anyopaque, out: *CF) i32;
extern "c" fn AudioComponentGetVersion(comp: *anyopaque, out: *u32) i32;

fn cfString(a: std.mem.Allocator, s: CF) ?[]const u8 {
    const x = s orelse return null;
    if (CFGetTypeID(x) != CFStringGetTypeID()) return null;
    var b: [1024]u8 = undefined;
    if (!CFStringGetCString(x, &b, b.len, utf8)) return null;
    return a.dupe(u8, std.mem.sliceTo(&b, 0)) catch null;
}

// ------------------------------------------------------------------ Info.plist

pub const Plist = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    executable: []const u8 = "",
    copyright: []const u8 = "",
};

/// `<bundle>/Contents/Info.plist`, or null if missing / not a dictionary.
pub fn plist(a: std.mem.Allocator, bundle: []const u8) ?Plist {
    if (comptime !is_mac) return null; // macOS bundles only (CoreFoundation)
    var pb: [2048]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/Contents/Info.plist", .{bundle}) catch return null;
    const bytes = sys.readFile(a, p) orelse return null;
    const data = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return null;
    defer CFRelease(data);
    const root = CFPropertyListCreateWithData(null, data, 0, null, null) orelse return null;
    defer CFRelease(root);
    if (CFGetTypeID(root) != CFDictionaryGetTypeID()) return null;
    const get = struct {
        fn f(al: std.mem.Allocator, d: *const anyopaque, key: [*:0]const u8) []const u8 {
            const k = CFStringCreateWithCString(null, key, utf8) orelse return "";
            defer CFRelease(k);
            return cfString(al, CFDictionaryGetValue(d, k)) orelse "";
        }
    }.f;
    var o: Plist = .{
        .id = get(a, root, "CFBundleIdentifier"),
        .name = get(a, root, "CFBundleName"),
        .version = get(a, root, "CFBundleShortVersionString"),
        .executable = get(a, root, "CFBundleExecutable"),
        .copyright = get(a, root, "NSHumanReadableCopyright"),
    };
    if (o.version.len == 0) o.version = get(a, root, "CFBundleVersion");
    return o;
}

// ------------------------------------------------------------------ VST3 moduleinfo.json

const ModuleClass = struct {
    CID: []const u8 = "",
    Category: []const u8 = "",
    Name: []const u8 = "",
    Vendor: []const u8 = "",
    Version: []const u8 = "",
    @"Sub Categories": []const []const u8 = &.{},
};
const ModuleInfo = struct {
    Name: []const u8 = "",
    Version: []const u8 = "",
    @"Factory Info": struct { Vendor: []const u8 = "" } = .{},
    Classes: []const ModuleClass = &.{},
};

/// JSON5 → JSON for what moduleinfo.json uses: drops `//` and `/* */` comments and trailing
/// commas before `}` / `]` (outside strings).
pub fn json5ToJson(a: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_str = false;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (in_str) {
            try out.append(a, ch);
            if (ch == '\\' and i + 1 < src.len) {
                i += 1;
                try out.append(a, src[i]);
            } else if (ch == '"') in_str = false;
            continue;
        }
        if (ch == '"') {
            in_str = true;
            try out.append(a, ch);
        } else if (ch == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
        } else if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) i += 1;
            i += 1;
        } else if (ch == ',') {
            var j = i + 1;
            while (j < src.len) { // whitespace and comments up to the next token
                if (std.ascii.isWhitespace(src[j])) {
                    j += 1;
                } else if (src[j] == '/' and j + 1 < src.len and src[j + 1] == '/') {
                    while (j < src.len and src[j] != '\n') j += 1;
                } else if (src[j] == '/' and j + 1 < src.len and src[j + 1] == '*') {
                    j += 2;
                    while (j + 1 < src.len and !(src[j] == '*' and src[j + 1] == '/')) j += 1;
                    j += 2;
                } else break;
            }
            if (j < src.len and (src[j] == '}' or src[j] == ']')) continue; // trailing comma
            try out.append(a, ch);
        } else try out.append(a, ch);
    }
    return out.items;
}

/// The audio classes of a VST3 bundle from its moduleinfo.json (no instantiation). Null when the
/// file is missing or unreadable (the caller falls back to probing).
pub fn vst3ModuleInfo(a: std.mem.Allocator, bundle: []const u8, key: Key) ?[]T.Info {
    var pb: [2048]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/Contents/Resources/moduleinfo.json", .{bundle}) catch return null;
    const raw = sys.readFile(a, p) orelse return null;
    const js = json5ToJson(a, raw) catch return null;
    const mi = std.json.parseFromSliceLeaky(ModuleInfo, a, js, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    var out: std.ArrayList(T.Info) = .empty;
    for (mi.Classes) |c| {
        if (!std.mem.eql(u8, c.Category, "Audio Module Class") or c.CID.len != 32) continue;
        var inst = false;
        for (c.@"Sub Categories") |s| inst = inst or std.ascii.eqlIgnoreCase(s, "Instrument");
        const cat = std.mem.join(a, "|", c.@"Sub Categories") catch return null; // D156
        const uid = a.dupe(u8, c.CID) catch return null;
        for (uid) |*ch| ch.* = std.ascii.toUpper(ch.*); // JUCE's format_uid is upper-case hex
        out.append(a, .{
            .format = .vst3,
            .uid = uid,
            .name = c.Name,
            .vendor = if (c.Vendor.len > 0) c.Vendor else mi.@"Factory Info".Vendor,
            .version = if (c.Version.len > 0) c.Version else mi.Version,
            .is_instrument = inst,
            .category = cat,
            .n_in = if (inst) 0 else 2,
            .path = bundle,
            .mtime = key.mtime,
            .size = key.size,
            .probed = false,
        }) catch return null;
    }
    if (out.items.len == 0) return null;
    return out.items;
}

// ------------------------------------------------------------------ bundle key

/// What the cache is keyed by (with the path): the newest mtime of the bundle, its Info.plist and
/// its binaries, and the total size of `Contents/MacOS` + Info.plist (a plain file: its own).
pub const Key = struct { mtime: i64 = 0, size: u64 = 0 };

fn statOf(path: []const u8) ?sys.Stat {
    var b: [2048]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return null;
    var st: sys.Stat = undefined;
    if (sys.statPath(z.ptr, &st) != 0) return null;
    return st;
}

pub fn bundleKey(path: []const u8) Key {
    const st = statOf(path) orelse return .{};
    var k: Key = .{ .mtime = st.mtime[0] };
    if (st.mode & 0o170000 != 0o040000) return .{ .mtime = st.mtime[0], .size = @intCast(@max(0, st.size)) };
    var b: [2048]u8 = undefined;
    if (statOf(std.fmt.bufPrint(&b, "{s}/Contents/Info.plist", .{path}) catch return k)) |p| {
        k.mtime = @max(k.mtime, p.mtime[0]);
        k.size += @intCast(@max(0, p.size));
    }
    const dir = std.fmt.bufPrintZ(&b, "{s}/Contents/MacOS", .{path}) catch return k;
    const d = sys.opendir(dir.ptr) orelse return k;
    defer _ = sys.closedir(d);
    while (sys.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.d_name, 0);
        if (name.len == 0 or name[0] == '.') continue;
        var fb: [2048]u8 = undefined;
        const f = std.fmt.bufPrint(&fb, "{s}/{s}", .{ dir, name }) catch continue;
        if (statOf(f)) |s| {
            k.mtime = @max(k.mtime, s.mtime[0]);
            k.size += @intCast(@max(0, s.size));
        }
    }
    return k;
}

// ------------------------------------------------------------------ don't instantiate during scan

/// Plugins that must not be instantiated by the scanner. Matched against the bundle's
/// CFBundleIdentifier (prefix) or, failing that, the bundle file name (prefix). They are
/// listed from their metadata only (moduleinfo.json, else Info.plist) and instantiated only when
/// the user adds them. Add an entry when a plugin shows UI or needs a special host on load.
pub const NoInstantiate = struct { bundle_id: []const u8, file: []const u8, vendor: []const u8, why: []const u8 };
pub const no_instantiate = [_]NoInstantiate{
    // Melodyne 5.4.2 pops a modal "Installation Error … (0)" when a non-ARA host creates it
    // (seen 2026-12-08: one dialog per scan child after a fresh-cache test run).
    .{ .bundle_id = "com.celemony.", .file = "Melodyne", .vendor = "Celemony", .why = "ARA plug-in; shows a modal installation/licence dialog when instantiated outside an ARA host" },
    // ARA-only editors from other vendors behave the same way.
    .{ .bundle_id = "com.synchroarts.", .file = "RePitch", .vendor = "Synchro Arts", .why = "ARA plug-in (RePitch / VocAlign); licence UI on load" },
    .{ .bundle_id = "com.sonicacademy.", .file = "Sonic Academy", .vendor = "Sonic Academy", .why = "ARA plug-in; licence UI on load" },
    // Licence managers that open their own windows on first instantiation.
    .{ .bundle_id = "com.antares.", .file = "Auto-Tune", .vendor = "Antares", .why = "licence (iLok/Antares Central) prompt on load when unlicensed" },
};

pub fn noInstantiate(bundle_id: []const u8, bundle_path: []const u8) ?*const NoInstantiate {
    const file = std.fs.path.basename(bundle_path);
    for (&no_instantiate) |*r| {
        if (bundle_id.len > 0 and std.ascii.startsWithIgnoreCase(bundle_id, r.bundle_id)) return r;
        if (std.ascii.startsWithIgnoreCase(file, r.file)) return r;
    }
    return null;
}

/// uid of a VST3 listed from Info.plist only (its class id is unknown until it is instantiated):
/// "bundle:<CFBundleIdentifier>" (or the path). The loader takes the bundle's first audio class.
pub const bundle_uid_prefix = "bundle:";

/// A catalog entry from Info.plist alone (no-instantiate plugins without moduleinfo.json).
pub fn plistInfo(a: std.mem.Allocator, format: T.Format, bundle: []const u8, key: Key, vendor_hint: []const u8) T.Info {
    const pl = plist(a, bundle) orelse Plist{};
    const stem = std.fs.path.stem(bundle);
    const uid = std.fmt.allocPrint(a, "{s}{s}", .{ bundle_uid_prefix, if (pl.id.len > 0) pl.id else bundle }) catch bundle;
    return .{
        .format = format,
        .uid = uid,
        .name = if (pl.name.len > 0) pl.name else stem,
        .vendor = vendor_hint,
        .version = pl.version,
        .path = bundle,
        .mtime = key.mtime,
        .size = key.size,
        .probed = false,
    };
}

// ------------------------------------------------------------------ AU registry (no instances)

const au_types = [_]*const [4]u8{ "aufx", "aumu", "aumf", "aumi", "augn", "aupn", "aumx" };

fn fourcc(x: u32) [4]u8 {
    var o: [4]u8 = undefined;
    std.mem.writeInt(u32, &o, x, .big);
    return o;
}

/// JUCE's AU identifier ("AudioUnit:Effects/aufx,dely,appl") for a description.
pub fn auIdentifier(a: std.mem.Allocator, d: AudioComponentDescription) ![]const u8 {
    const t = fourcc(d.type);
    const cat: []const u8 = if (std.mem.eql(u8, &t, "aumu")) "Synths/" else if (std.mem.eql(u8, &t, "aufx") or std.mem.eql(u8, &t, "aumf")) "Effects/" else if (std.mem.eql(u8, &t, "augn")) "Generators/" else if (std.mem.eql(u8, &t, "aupn")) "Panners/" else if (std.mem.eql(u8, &t, "aumx")) "Mixers/" else if (std.mem.eql(u8, &t, "aumi")) "MidiEffects/" else "";
    return std.fmt.allocPrint(a, "AudioUnit:{s}{s},{s},{s}", .{ cat, t, fourcc(d.subtype), fourcc(d.manufacturer) });
}

/// Every registered AU, from the registry only (name, vendor, version, codes). Never instantiates.
pub fn listAu(a: std.mem.Allocator, out: *std.ArrayList(T.Info)) !void {
    if (comptime !is_mac) return; // Audio Units are macOS-only
    for (au_types) |ty| {
        const want: AudioComponentDescription = .{ .type = std.mem.readInt(u32, ty, .big) };
        var comp: ?*anyopaque = null;
        while (true) {
            comp = AudioComponentFindNext(comp, &want);
            const c = comp orelse break;
            var d: AudioComponentDescription = .{};
            if (AudioComponentGetDescription(c, &d) != 0) continue;
            var name_cf: CF = null;
            var full: []const u8 = "";
            if (AudioComponentCopyName(c, &name_cf) == 0) if (name_cf) |n| {
                full = cfString(a, n) orelse "";
                CFRelease(n);
            };
            // "Manufacturer: Name"
            var vendor: []const u8 = "";
            var name = full;
            if (std.mem.indexOf(u8, full, ": ")) |i| {
                vendor = full[0..i];
                name = full[i + 2 ..];
            }
            var ver: u32 = 0;
            _ = AudioComponentGetVersion(c, &ver);
            const t = fourcc(d.type);
            try out.append(a, .{
                .format = .au,
                .uid = try std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ t, fourcc(d.subtype), fourcc(d.manufacturer) }),
                .name = name,
                .vendor = vendor,
                .version = try std.fmt.allocPrint(a, "{d}.{d}.{d}", .{ ver >> 16, (ver >> 8) & 0xff, ver & 0xff }),
                .is_instrument = std.mem.eql(u8, &t, "aumu"),
                .category = try a.dupe(u8, &t), // D156: the AU type is its only category
                .n_in = if (std.mem.eql(u8, &t, "aumu") or std.mem.eql(u8, &t, "augn")) 0 else 2,
                .path = try auIdentifier(a, d),
                .probed = false,
            });
        }
    }
}

// ------------------------------------------------------------------ windows of a process

/// Does process `pid` own an on-screen window (normal level or above)? A scan child should never
/// have one: when it does, a plugin opened a dialog (usually modal, so the child is stuck).
/// Window owner pids are readable without screen-recording permission.
pub fn hasWindow(pid: c_int) bool {
    if (comptime !is_mac) return false; // TODO(ports): X11 _NET_WM_PID / no check on Wayland
    const list = CGWindowListCopyWindowInfo(1 << 0, 0) orelse return false; // on-screen only
    defer CFRelease(list);
    const n = CFArrayGetCount(list);
    var i: isize = 0;
    while (i < n) : (i += 1) {
        const w = CFArrayGetValueAtIndex(list, i) orelse continue;
        const pv = CFDictionaryGetValue(w, kCGWindowOwnerPID.?) orelse continue;
        var owner: i64 = 0;
        if (!CFNumberGetValue(pv, 4, &owner)) continue; // kCFNumberSInt64Type
        if (owner == pid) return true;
    }
    return false;
}

const testing = std.testing;

test "json5: trailing commas and comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const j = try json5ToJson(arena.allocator(), "{ \"a\": [1, 2, ], // c\n \"b\": \"x,]\", /* d */ }");
    const v = try std.json.parseFromSliceLeaky(struct { a: []const u32, b: []const u8 }, arena.allocator(), j, .{});
    try testing.expectEqual(@as(usize, 2), v.a.len);
    try testing.expectEqualStrings("x,]", v.b);
}

test "no-instantiate list matches Melodyne by bundle id and by file name" {
    try testing.expect(noInstantiate("com.celemony.melodyne.vst3", "/x/Melodyne.vst3") != null);
    try testing.expect(noInstantiate("", "/Library/Audio/Plug-Ins/VST3/Melodyne.vst3") != null);
    try testing.expect(noInstantiate("com.surge-synth-team.surge-xt-fx", "/x/Surge XT Effects.vst3") == null);
}

test "AU registry listing needs no instances (Apple's AUDelay is always there)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var l: std.ArrayList(T.Info) = .empty;
    try listAu(arena.allocator(), &l);
    var found = false;
    for (l.items) |x| if (std.mem.eql(u8, x.uid, "aufx:dely:appl")) {
        found = true;
        try testing.expectEqualStrings("AudioUnit:Effects/aufx,dely,appl", x.path);
        try testing.expectEqualStrings("Apple", x.vendor);
    };
    try testing.expect(found);
    try testing.expect(!hasWindow(std.c.getpid()));
}
