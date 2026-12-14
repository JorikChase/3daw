//! Plug-in check for Ableton Live sets (docs/plugcheck.md): which third-party plug-ins a set
//! uses, which of them are installed, and what is wrong with the rest. Read-only throughout.
//!
//! Clean-room (D2, D25): only the XML Live writes and the metadata files a plug-in bundle ships
//! (`Info.plist`, VST3 `moduleinfo.json`) are read. Nothing is instantiated.
//!
//! This file is the pure part (no file system): scanning one set's XML (`scanSet`), reading
//! property lists (XML and binary, `parsePlist`) and `moduleinfo.json` (`bundleEntries`), and
//! classifying each use against an inventory (`classify`). `plugcheck_cli.zig` walks folders and
//! writes the report.
const std = @import("std");
const als = @import("als.zig");
const plug = als.plug;
const Xml = als.Xml;

pub const Format = enum {
    au,
    vst2,
    vst3,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .au => "AU",
            .vst2 => "VST2",
            .vst3 => "VST3",
        };
    }
};

/// One plug-in device in a set. Strings point into the set's XML or the scan arena.
pub const Use = struct {
    /// 0-based index among the set's tracks in document order (returns and main included).
    track_index: u32 = 0,
    /// `AudioTrack`, `MidiTrack`, `GroupTrack`, `ReturnTrack`, `MainTrack` (`MasterTrack`), ...
    track_kind: []const u8 = "",
    track: []const u8 = "",
    /// Chain position: "3" = third device of the track; racks add "› <rack> › chain N › <i>".
    pos: []const u8 = "",
    format: Format = .vst3,
    name: []const u8 = "",
    /// The device's own title in Live (`UserName`), when renamed.
    user_name: []const u8 = "",
    manufacturer: []const u8 = "",
    /// AU type/subtype/manufacturer.
    au: [3]u32 = .{ 0, 0, 0 },
    vst2_id: u32 = 0,
    vst3: [16]u8 = @splat(0),
    has_id: bool = false,
    /// VST2: the bundle path Live loaded it from.
    path: []const u8 = "",
    /// Live's browser location (`view:X-Plugins#<Vendor>:<Name>`), decoded.
    browser: []const u8 = "",
    /// `BranchDeviceId` (`device:vst3:audiofx:<uuid>`), when stored.
    device_id: []const u8 = "",
    on: bool = true,
    /// Live saved the set while this plug-in was already missing (a placeholder device).
    placeholder: bool = false,
    instrument: bool = false,
    /// AU: the component version from the saved ClassInfo (0 = not stored).
    au_version: u32 = 0,
    /// Saved state, decoded (Live's `#zip#` inflated). VST3: processor + controller; AU: the
    /// ClassInfo property list; VST2: the chunk or the parameter floats.
    state_main: []const u8 = "",
    state_ctrl: []const u8 = "",
    /// VST2: `state_main` is only the parameter values (no chunk).
    vst2_params_only: bool = false,
    state_error: bool = false,
    /// The device element as Live wrote it (from `<` to its end tag).
    raw: []const u8 = "",

    pub fn stateBytes(u: *const Use) usize {
        return u.state_main.len + u.state_ctrl.len;
    }

    /// The plug-in's own id as text: AU `aufx:Fpq3:FabF`, VST2 decimal (+ four-char code),
    /// VST3 32 upper-case hex digits.
    pub fn idText(u: *const Use, buf: *[64]u8) []const u8 {
        if (!u.has_id) return "";
        return switch (u.format) {
            .au => fourcc3(u.au, buf),
            .vst2 => blk: {
                var cc: [4]u8 = undefined;
                if (fourcc(u.vst2_id, &cc)) break :blk std.fmt.bufPrint(buf, "{d} '{s}'", .{ u.vst2_id, &cc }) catch "";
                break :blk std.fmt.bufPrint(buf, "{d}", .{u.vst2_id}) catch "";
            },
            .vst3 => hex16(&u.vst3, buf),
        };
    }

    /// VST3 class ids of the form "VST" + VST2 unique id + name bytes are the VST2-compatible
    /// ids (a VST3 built to load the VST2's sets): the VST2 id, or null.
    pub fn vst3CompatId(u: *const Use) ?u32 {
        if (u.format != .vst3 or !u.has_id) return null;
        return compatOf(u.vst3);
    }
};

pub fn compatOf(cid: [16]u8) ?u32 {
    if (!std.mem.eql(u8, cid[0..3], "VST")) return null;
    return std.mem.readInt(u32, cid[3..7], .big);
}

pub fn hex16(b: *const [16]u8, buf: *[64]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{X}", .{b}) catch "";
}

fn fourcc(code: u32, out: *[4]u8) bool {
    for (0..4) |j| {
        const c: u8 = @truncate(code >> @intCast(24 - 8 * j));
        if (c < 0x20 or c >= 0x7f) return false;
        out[j] = c;
    }
    return true;
}

fn fourcc3(codes: [3]u32, buf: *[64]u8) []const u8 {
    var d: plug.DevX = .{ .tag = "", .format = .au, .au = codes };
    return plug.uid(&d, buf);
}

pub fn auVersionText(v: u32, buf: []u8) []const u8 {
    if (v == 0) return "";
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ v >> 16, (v >> 8) & 0xff, v & 0xff }) catch "";
}

// ---------------------------------------------------------------- set scanning

const track_tags = [_][]const u8{ "AudioTrack", "MidiTrack", "GroupTrack", "ReturnTrack", "MainTrack", "MasterTrack", "PreHearTrack" };

fn isTrackTag(n: []const u8) bool {
    for (track_tags) |t| if (eq(n, t)) return true;
    return false;
}

const Frame = struct {
    kind: enum { devices, device, branches, branch },
    depth: usize,
    count: u32 = 0,
    tag: []const u8 = "",
    label: []const u8 = "",
};

pub const SetScan = struct {
    uses: []Use,
    tracks: u32,
    creator: []const u8,
};

/// Every VST2/VST3/AU device in a set's XML (the decompressed `.als`), in document order:
/// tracks, returns, main; nested racks and drum pads included.
pub fn scanSet(ar: std.mem.Allocator, xml: []const u8) !SetScan {
    var x: Xml = .{ .src = xml };
    var stack: std.ArrayList([]const u8) = .empty;
    var frames: std.ArrayList(Frame) = .empty;
    var uses: std.ArrayList(Use) = .empty;
    var creator: []const u8 = "";

    var track_depth: usize = 0;
    var track_n: u32 = 0;
    var track_kind: []const u8 = "";
    var track_name: []const u8 = "";

    var cur: ?struct { d: plug.DevX, depth: usize, start: usize, use: Use } = null;

    while (true) {
        const ev = try x.next();
        switch (ev) {
            .eof => break,
            .open => |t| {
                try stack.append(ar, t.name);
                const depth = stack.items.len;
                const parent: []const u8 = if (depth >= 2) stack.items[depth - 2] else "";
                const value = t.attr("Value");
                if (depth == 1 and eq(t.name, "Ableton")) creator = try als.decode(ar, t.attr("Creator") orelse "");

                if (cur) |*c| {
                    const rel = stack.items[c.depth..];
                    plug.field(&c.d, rel, value, x.text());
                    try extraField(ar, &c.use, rel, value);
                    continue;
                }
                if (track_depth == 0 and isTrackTag(t.name) and (eq(parent, "Tracks") or eq(parent, "LiveSet"))) {
                    track_depth = depth;
                    track_kind = t.name;
                    track_name = "";
                    continue;
                }
                if (track_depth == 0) continue;
                if (depth == track_depth + 2 and eq(parent, "Name") and eq(t.name, "EffectiveName") and track_name.len == 0) {
                    track_name = try als.decode(ar, value orelse "");
                    continue;
                }
                const top: ?*Frame = if (frames.items.len > 0) &frames.items[frames.items.len - 1] else null;
                if (top) |f| if (f.depth == depth - 1) switch (f.kind) {
                    .devices => {
                        f.count += 1;
                        try frames.append(ar, .{ .kind = .device, .depth = depth, .count = f.count, .tag = t.name });
                        if (eq(t.name, "PluginDevice") or eq(t.name, "AuPluginDevice")) {
                            cur = .{ .d = .{ .tag = t.name }, .depth = depth, .start = tagStart(xml, t), .use = .{} };
                        }
                        continue;
                    },
                    .branches => {
                        f.count += 1;
                        try frames.append(ar, .{ .kind = .branch, .depth = depth, .count = f.count });
                        continue;
                    },
                    else => {},
                };
                if (eq(t.name, "Devices")) {
                    try frames.append(ar, .{ .kind = .devices, .depth = depth });
                } else if (eq(t.name, "Branches") and top != null and top.?.kind == .device) {
                    try frames.append(ar, .{ .kind = .branches, .depth = depth });
                } else if (top != null and eq(parent, "Name") and eq(t.name, "EffectiveName") and depth == top.?.depth + 2 and top.?.kind == .branch) {
                    top.?.label = try als.decode(ar, value orelse "");
                } else if (top != null and eq(t.name, "UserName") and depth == top.?.depth + 1 and top.?.kind == .device) {
                    const un = value orelse "";
                    if (un.len > 0) top.?.label = try als.decode(ar, un);
                } else if (top != null and eq(t.name, "Name") and depth == top.?.depth + 1 and top.?.kind == .branch and value != null) {
                    top.?.label = try als.decode(ar, value.?); // older sets: <Name Value="..."/>
                }
            },
            .close => |n| {
                const depth = stack.items.len;
                if (depth == 0) return error.BadXml;
                _ = n;
                if (cur) |*c| if (c.depth == depth) {
                    c.use.raw = xml[c.start..x.pos];
                    try finishUse(ar, c, &frames, track_n, track_kind, track_name);
                    try uses.append(ar, c.use);
                    cur = null;
                };
                while (frames.items.len > 0 and frames.items[frames.items.len - 1].depth >= depth) _ = frames.pop();
                if (track_depth == depth) {
                    track_depth = 0;
                    track_n += 1;
                }
                _ = stack.pop();
            },
        }
    }
    return .{ .uses = uses.items, .tracks = track_n, .creator = creator };
}

fn tagStart(xml: []const u8, t: Xml.Tag) usize {
    return @intFromPtr(t.name.ptr) - @intFromPtr(xml.ptr) - 1;
}

/// Fields `plug.field` does not keep: VST2 id and path, AU manufacturer, placeholder flag,
/// Live's browser location and device id.
fn extraField(ar: std.mem.Allocator, u: *Use, rel: []const []const u8, value: ?[]const u8) !void {
    const v = value orelse return;
    const R = rel.len;
    if (R == 3 and eq(rel[0], "PluginDesc")) {
        const f = rel[2];
        if (eq(f, "UniqueId")) {
            u.vst2_id = int32(v);
            u.has_id = true;
        } else if (eq(f, "Path")) {
            u.path = try als.decode(ar, v);
        } else if (eq(f, "Manufacturer")) {
            u.manufacturer = try als.decode(ar, v);
        } else if (eq(f, "IsPlaceholderDevice")) {
            u.placeholder = eq(v, "true");
        }
    } else if (R == 4 and eq(rel[0], "SourceContext") and eq(rel[3], "BrowserContentPath")) {
        u.browser = try percentDecode(ar, try als.decode(ar, v));
    } else if (R == 4 and eq(rel[0], "SourceContext") and eq(rel[3], "BranchDeviceId")) {
        u.device_id = try als.decode(ar, v);
    }
}

fn finishUse(ar: std.mem.Allocator, c: anytype, frames: *std.ArrayList(Frame), track_n: u32, track_kind: []const u8, track_name: []const u8) !void {
    const d = &c.d;
    const u = &c.use;
    u.track_index = track_n;
    u.track_kind = track_kind;
    u.track = track_name;
    u.on = d.on;
    u.name = try als.decode(ar, d.name);
    u.user_name = try als.decode(ar, d.user_name);
    u.instrument = d.isInstrument();
    switch (d.format) {
        .au => {
            u.format = .au;
            u.au = d.au;
            u.has_id = d.hasId();
        },
        .vst3 => {
            u.format = .vst3;
            for (d.vst3, 0..) |f, i| std.mem.writeInt(u32, u.vst3[i * 4 ..][0..4], f, .big);
            u.has_id = d.hasId();
        },
        .vst2 => {
            u.format = .vst2;
            if (u.name.len == 0 and u.path.len > 0) u.name = stem(u.path);
        },
        .none => {
            u.format = if (eq(d.tag, "AuPluginDevice")) .au else .vst3;
        },
    }
    if (u.manufacturer.len == 0) u.manufacturer = browserVendor(u.browser);
    if (u.name.len == 0) u.name = browserName(u.browser);
    // state
    switch (d.format) {
        .vst3 => {
            u.state_main = plug.liveBlob(ar, d.proc_hex) catch blk: {
                u.state_error = true;
                break :blk "";
            };
            u.state_ctrl = plug.liveBlob(ar, d.ctrl_hex) catch blk: {
                u.state_error = true;
                break :blk "";
            };
        },
        .au, .vst2 => {
            u.state_main = plug.liveBlob(ar, d.buffer_hex) catch blk: {
                u.state_error = true;
                break :blk "";
            };
            if (d.format == .vst2 and d.param_count > 0 and u.state_main.len == 4 * @as(usize, d.param_count)) u.vst2_params_only = true;
            if (d.format == .au and u.state_main.len > 0) {
                if (parsePlist(ar, u.state_main)) |pl| {
                    if (pl.get("version")) |vv| if (vv == .int) {
                        u.au_version = @truncate(@as(u64, @bitCast(vv.int)));
                    };
                } else |_| {}
            }
        },
        .none => {},
    }
    // position: device indices from the outermost chain in
    var pos: std.ArrayList(u8) = .empty;
    var first = true;
    for (frames.items) |f| switch (f.kind) {
        .device => {
            if (!first) try pos.appendSlice(ar, " › ");
            if (f.depth == c.depth) {
                try pos.print(ar, "{d}", .{f.count});
            } else {
                try pos.print(ar, "{d} {s}", .{ f.count, rackLabel(f.tag) });
                if (f.label.len > 0) try pos.print(ar, " \"{s}\"", .{f.label});
            }
            first = false;
        },
        .branch => {
            try pos.print(ar, " › chain {d}", .{f.count});
            if (f.label.len > 0) try pos.print(ar, " \"{s}\"", .{f.label});
        },
        else => {},
    };
    u.pos = pos.items;
}

fn rackLabel(tag: []const u8) []const u8 {
    const names = .{
        .{ "AudioEffectGroupDevice", "Audio Effect Rack" },
        .{ "InstrumentGroupDevice", "Instrument Rack" },
        .{ "DrumGroupDevice", "Drum Rack" },
        .{ "MidiEffectGroupDevice", "MIDI Effect Rack" },
    };
    inline for (names) |p| if (eq(tag, p[0])) return p[1];
    return tag;
}

/// `view:X-Plugins#Vendor:Name` → "Vendor".
pub fn browserVendor(b: []const u8) []const u8 {
    const h = std.mem.indexOfScalar(u8, b, '#') orelse return "";
    const rest = b[h + 1 ..];
    const c = std.mem.indexOfScalar(u8, rest, ':') orelse return "";
    const v = rest[0..c];
    // plug-ins Live lists by format, not by vendor
    for ([_][]const u8{ "VST3", "VST", "VST2", "AU", "Audio Units", "AUv3" }) |f| if (std.ascii.eqlIgnoreCase(v, f)) return "";
    return v;
}

pub fn browserName(b: []const u8) []const u8 {
    const h = std.mem.indexOfScalar(u8, b, '#') orelse return "";
    const rest = b[h + 1 ..];
    const c = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return "";
    return rest[c + 1 ..];
}

fn percentDecode(ar: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len + 0 and i + 2 <= s.len - 1) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                try out.append(ar, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(ar, s[i]);
    }
    return out.items;
}

fn stem(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return base;
    return base[0..dot];
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn int32(v: ?[]const u8) u32 {
    const s = v orelse return 0;
    if (std.fmt.parseInt(i64, s, 10)) |n| return @truncate(@as(u64, @bitCast(n))) else |_| return 0;
}

// ---------------------------------------------------------------- identity

/// What ties the formats and versions of one plug-in together: the name without its vendor
/// and version ("FabFilter Pro-Q 3" → base "proq", major "3").
pub const Ident = struct {
    base: []const u8,
    major: []const u8,
    vendor: []const u8,

    pub fn same(a: Ident, b: Ident) bool {
        return eq(a.major, b.major) and a.sameBase(b);
    }

    /// Equal bases, or one is the other behind a vendor word we do not know
    /// ("syntheticlabswidener" / "widener").
    pub fn sameBase(a: Ident, b: Ident) bool {
        if (eq(a.base, b.base)) return true;
        const short, const long = if (a.base.len < b.base.len) .{ a.base, b.base } else .{ b.base, a.base };
        return short.len >= 4 and std.mem.endsWith(u8, long, short);
    }
};

/// Vendor words a plug-in name may start with (VST2 names often carry them, AU/VST3 do not).
const vendor_words = [_][]const u8{ "fabfilter", "izotope", "tbtech", "polyverse", "xfer", "soundtoys", "valhalla", "waves", "arturia", "splice", "antares", "brainworx", "bx", "kilohearts", "cableguys", "uhe", "spectrasonics", "goodhertz", "xln", "oeksound", "sonnox", "softube", "eventide", "celemony", "dmg" };

pub fn ident(ar: std.mem.Allocator, name: []const u8, vendor: []const u8) !Ident {
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, name, " \t_");
    while (it.next()) |w| try words.append(ar, w);
    const vnorm = try normWord(ar, vendor);
    // drop the vendor's own words ("Plugin Alliance …"), then known vendor words; keep one word
    if (vnorm.len > 0) {
        var acc: std.ArrayList(u8) = .empty;
        var k: usize = 0;
        while (k + 1 < words.items.len) : (k += 1) {
            try acc.appendSlice(ar, try normWord(ar, words.items[k]));
            if (!std.mem.startsWith(u8, vnorm, acc.items)) break;
            if (acc.items.len == vnorm.len) {
                words.items = words.items[k + 1 ..];
                break;
            }
        }
    }
    while (words.items.len > 1) {
        const w0 = try normWord(ar, words.items[0]);
        var is_vendor = false;
        for (vendor_words) |vw| if (eq(w0, vw)) {
            is_vendor = true;
        };
        if (!is_vendor) break;
        words.items = words.items[1..];
    }
    var base: std.ArrayList(u8) = .empty;
    var major: []const u8 = "";
    for (words.items) |w| {
        if (isVersionWord(w)) {
            if (major.len == 0) {
                var v = w;
                if (v[0] == 'v' or v[0] == 'V') v = v[1..];
                const dot = std.mem.indexOfScalar(u8, v, '.') orelse v.len;
                major = v[0..dot];
            }
            continue;
        }
        try base.appendSlice(ar, try normWord(ar, w));
    }
    if (base.items.len == 0) try base.appendSlice(ar, try normWord(ar, name));
    return .{ .base = base.items, .major = major, .vendor = vendor };
}

fn isVersionWord(w: []const u8) bool {
    var s = w;
    if (s.len > 1 and (s[0] == 'v' or s[0] == 'V') and std.ascii.isDigit(s[1])) s = s[1..];
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return false;
    return true;
}

fn normWord(ar: std.mem.Allocator, w: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (w) |ch| if (std.ascii.isAlphanumeric(ch)) try out.append(ar, std.ascii.toLower(ch));
    return out.items;
}

// ---------------------------------------------------------------- property lists

pub const PVal = union(enum) {
    str: []const u8,
    int: i64,
    real: f64,
    boolean: bool,
    data: []const u8,
    array: []PVal,
    dict: []KV,
    none,

    pub const KV = struct { key: []const u8, val: PVal };

    pub fn get(v: PVal, key: []const u8) ?PVal {
        if (v != .dict) return null;
        for (v.dict) |kv| if (eq(kv.key, key)) return kv.val;
        return null;
    }

    pub fn string(v: PVal, key: []const u8) []const u8 {
        const x = v.get(key) orelse return "";
        return if (x == .str) x.str else "";
    }
};

pub const PlistError = error{ BadPlist, BadXml } || std.mem.Allocator.Error;

/// An XML or binary (`bplist00`) property list.
pub fn parsePlist(ar: std.mem.Allocator, bytes: []const u8) PlistError!PVal {
    if (std.mem.startsWith(u8, bytes, "bplist00")) return binPlist(ar, bytes);
    var x: Xml = .{ .src = bytes };
    while (true) switch (try x.next()) {
        .open => |t| if (eq(t.name, "plist")) break,
        .eof => return error.BadPlist,
        else => {},
    };
    return switch (try x.next()) {
        .open => |t| xmlVal(ar, &x, t),
        else => error.BadPlist,
    };
}

fn xmlVal(ar: std.mem.Allocator, x: *Xml, t: Xml.Tag) PlistError!PVal {
    if (eq(t.name, "dict")) {
        var kvs: std.ArrayList(PVal.KV) = .empty;
        while (true) switch (try x.next()) {
            .close => break,
            .eof => return error.BadPlist,
            .open => |k| {
                if (!eq(k.name, "key")) return error.BadPlist;
                const key = als.decode(ar, x.text()) catch return error.OutOfMemory;
                if (try x.next() != .close) return error.BadPlist;
                const vt = switch (try x.next()) {
                    .open => |o| o,
                    else => return error.BadPlist,
                };
                try kvs.append(ar, .{ .key = key, .val = try xmlVal(ar, x, vt) });
            },
        };
        return .{ .dict = kvs.items };
    }
    if (eq(t.name, "array")) {
        var vs: std.ArrayList(PVal) = .empty;
        while (true) switch (try x.next()) {
            .close => break,
            .eof => return error.BadPlist,
            .open => |o| try vs.append(ar, try xmlVal(ar, x, o)),
        };
        return .{ .array = vs.items };
    }
    const txt = x.text();
    if (try x.next() != .close) return error.BadPlist;
    if (eq(t.name, "string")) return .{ .str = als.decode(ar, txt) catch return error.OutOfMemory };
    if (eq(t.name, "integer")) return .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, txt, " \t\r\n"), 0) catch 0 };
    if (eq(t.name, "real")) return .{ .real = std.fmt.parseFloat(f64, std.mem.trim(u8, txt, " \t\r\n")) catch 0 };
    if (eq(t.name, "true")) return .{ .boolean = true };
    if (eq(t.name, "false")) return .{ .boolean = false };
    if (eq(t.name, "data")) return .{ .data = txt }; // base64 text, kept raw
    return .none;
}

fn binPlist(ar: std.mem.Allocator, b: []const u8) PlistError!PVal {
    if (b.len < 8 + 32) return error.BadPlist;
    const tr = b[b.len - 32 ..];
    const off_size = tr[6];
    const ref_size = tr[7];
    const n_obj = std.mem.readInt(u64, tr[8..16], .big);
    const top = std.mem.readInt(u64, tr[16..24], .big);
    const table = std.mem.readInt(u64, tr[24..32], .big);
    if (off_size == 0 or off_size > 8 or ref_size == 0 or ref_size > 8) return error.BadPlist;
    if (n_obj > b.len or table > b.len or table + n_obj * off_size > b.len) return error.BadPlist;
    const P = struct {
        b: []const u8,
        off_size: u8,
        ref_size: u8,
        n: u64,
        table: u64,
        ar: std.mem.Allocator,

        fn uint(bytes: []const u8) u64 {
            var v: u64 = 0;
            for (bytes) |c| v = v << 8 | c;
            return v;
        }
        fn offset(p: *const @This(), i: u64) PlistError!usize {
            if (i >= p.n) return error.BadPlist;
            const at = p.table + i * p.off_size;
            const o = uint(p.b[at..][0..p.off_size]);
            if (o >= p.b.len) return error.BadPlist;
            return @intCast(o);
        }
        fn count(p: *const @This(), at: *usize, nib: u8) PlistError!usize {
            if (nib != 0xf) return nib;
            if (at.* >= p.b.len) return error.BadPlist;
            const m = p.b[at.*];
            if (m >> 4 != 1) return error.BadPlist;
            const len = @as(usize, 1) << @intCast(m & 0xf);
            if (at.* + 1 + len > p.b.len) return error.BadPlist;
            const v = uint(p.b[at.* + 1 ..][0..len]);
            at.* += 1 + len;
            if (v > p.b.len) return error.BadPlist;
            return @intCast(v);
        }
        fn obj(p: *const @This(), i: u64, depth: u32) PlistError!PVal {
            if (depth > 32) return error.BadPlist;
            var at = try p.offset(i);
            const m = p.b[at];
            at += 1;
            const hi = m >> 4;
            const lo = m & 0xf;
            switch (hi) {
                0x0 => return if (m == 0x08) .{ .boolean = false } else if (m == 0x09) .{ .boolean = true } else .none,
                0x1 => {
                    const len = @as(usize, 1) << @intCast(lo);
                    if (at + len > p.b.len or len > 8) return error.BadPlist;
                    return .{ .int = @bitCast(uint(p.b[at..][0..len])) };
                },
                0x2 => {
                    if (lo == 2 and at + 4 <= p.b.len) return .{ .real = @as(f32, @bitCast(@as(u32, @truncate(uint(p.b[at..][0..4]))))) };
                    if (lo == 3 and at + 8 <= p.b.len) return .{ .real = @bitCast(uint(p.b[at..][0..8])) };
                    return error.BadPlist;
                },
                0x4, 0x5 => {
                    const n = try p.count(&at, lo);
                    if (at + n > p.b.len) return error.BadPlist;
                    return if (hi == 0x4) .{ .data = p.b[at..][0..n] } else .{ .str = p.b[at..][0..n] };
                },
                0x6 => {
                    const n = try p.count(&at, lo);
                    if (at + 2 * n > p.b.len) return error.BadPlist;
                    var out: std.ArrayList(u8) = .empty;
                    var k: usize = 0;
                    while (k < n) : (k += 1) {
                        const cu = std.mem.readInt(u16, p.b[at + 2 * k ..][0..2], .big);
                        var tmp: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cu, &tmp) catch 1;
                        if (len == 1 and cu > 0x7f) tmp[0] = '?';
                        try out.appendSlice(p.ar, tmp[0..len]);
                    }
                    return .{ .str = out.items };
                },
                0xA => {
                    const n = try p.count(&at, lo);
                    if (at + n * p.ref_size > p.b.len) return error.BadPlist;
                    const vs = try p.ar.alloc(PVal, n);
                    for (vs, 0..) |*v, k| v.* = try p.obj(uint(p.b[at + k * p.ref_size ..][0..p.ref_size]), depth + 1);
                    return .{ .array = vs };
                },
                0xD => {
                    const n = try p.count(&at, lo);
                    if (at + 2 * n * p.ref_size > p.b.len) return error.BadPlist;
                    const kvs = try p.ar.alloc(PVal.KV, n);
                    for (kvs, 0..) |*kv, k| {
                        const kref = uint(p.b[at + k * p.ref_size ..][0..p.ref_size]);
                        const vref = uint(p.b[at + (n + k) * p.ref_size ..][0..p.ref_size]);
                        const key = try p.obj(kref, depth + 1);
                        kv.* = .{ .key = if (key == .str) key.str else "", .val = try p.obj(vref, depth + 1) };
                    }
                    return .{ .dict = kvs };
                },
                else => return .none,
            }
        }
    };
    const p: P = .{ .b = b, .off_size = off_size, .ref_size = ref_size, .n = n_obj, .table = table, .ar = ar };
    return p.obj(top, 0);
}

// ---------------------------------------------------------------- installed plug-ins

/// One installed plug-in class (a bundle can hold several: AU components, VST3 classes).
pub const Installed = struct {
    format: Format,
    /// The bundle on disk.
    bundle: []const u8,
    name: []const u8,
    vendor: []const u8 = "",
    version: []const u8 = "",
    bundle_id: []const u8 = "",
    au: [3]u32 = .{ 0, 0, 0 },
    vst3: [16]u8 = @splat(0),
    /// AU: the codes, VST3: the class id from moduleinfo.json. VST2 never (the id is in the
    /// binary) and VST3 without moduleinfo.json neither: those match by name.
    has_id: bool = false,
    /// Where the entry came from: "Info.plist AudioComponents", "moduleinfo.json", "Info.plist".
    source: []const u8 = "",
};

fn code4(s: []const u8) u32 {
    if (s.len != 4) return 0;
    return std.mem.readInt(u32, s[0..4], .big);
}

/// The entries of one bundle from its metadata files (contents given; empty = file missing).
/// `bundle` is the path, `format` from the folder / extension.
pub fn bundleEntries(ar: std.mem.Allocator, format: Format, bundle: []const u8, info_plist: []const u8, moduleinfo: []const u8, out: *std.ArrayList(Installed)) !void {
    const pl: PVal = if (info_plist.len > 0) parsePlist(ar, info_plist) catch .none else .none;
    const bname = pl.string("CFBundleName");
    const bver = blk: {
        const s = pl.string("CFBundleShortVersionString");
        break :blk if (s.len > 0) s else pl.string("CFBundleVersion");
    };
    const bid = pl.string("CFBundleIdentifier");
    const fallback_name = if (bname.len > 0) bname else stem(bundle);
    switch (format) {
        .au => {
            var any = false;
            if (pl.get("AudioComponents")) |acs| if (acs == .array) for (acs.array) |ac| {
                const full = ac.string("name");
                var vendor: []const u8 = "";
                var name = full;
                if (std.mem.indexOf(u8, full, ": ")) |c| {
                    vendor = full[0..c];
                    name = full[c + 2 ..];
                }
                var ver: []const u8 = bver;
                if (ac.get("version")) |vv| if (vv == .int) {
                    var vb: [32]u8 = undefined;
                    ver = try ar.dupe(u8, auVersionText(@truncate(@as(u64, @bitCast(vv.int))), &vb));
                };
                try out.append(ar, .{
                    .format = .au,
                    .bundle = bundle,
                    .name = if (name.len > 0) name else fallback_name,
                    .vendor = vendor,
                    .version = ver,
                    .bundle_id = bid,
                    .au = .{ code4(ac.string("type")), code4(ac.string("subtype")), code4(ac.string("manufacturer")) },
                    .has_id = ac.string("type").len == 4 and ac.string("subtype").len == 4,
                    .source = "Info.plist AudioComponents",
                });
                any = true;
            };
            if (!any) try out.append(ar, .{ .format = .au, .bundle = bundle, .name = fallback_name, .version = bver, .bundle_id = bid, .source = "Info.plist (no AudioComponents)" });
        },
        .vst3 => {
            if (moduleinfo.len > 0) if (vst3Classes(ar, bundle, moduleinfo, bver, bid, out)) |n| {
                if (n > 0) return;
            } else |_| {};
            try out.append(ar, .{ .format = .vst3, .bundle = bundle, .name = fallback_name, .version = bver, .bundle_id = bid, .source = "Info.plist" });
        },
        .vst2 => try out.append(ar, .{ .format = .vst2, .bundle = bundle, .name = fallback_name, .version = bver, .bundle_id = bid, .source = "Info.plist" }),
    }
}

fn vst3Classes(ar: std.mem.Allocator, bundle: []const u8, src: []const u8, bver: []const u8, bid: []const u8, out: *std.ArrayList(Installed)) !usize {
    const json = try json5ToJson(ar, src);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, ar, json, .{});
    if (v != .object) return 0;
    const fac_vendor: []const u8 = blk: {
        const fi = v.object.get("Factory Info") orelse break :blk "";
        if (fi != .object) break :blk "";
        const vv = fi.object.get("Vendor") orelse break :blk "";
        break :blk if (vv == .string) vv.string else "";
    };
    const classes = v.object.get("Classes") orelse return 0;
    if (classes != .array) return 0;
    var n: usize = 0;
    for (classes.array.items) |c| {
        if (c != .object) continue;
        const cat = jstr(c, "Category");
        if (!eq(cat, "Audio Module Class")) continue;
        const cid = jstr(c, "CID");
        var bytes: [16]u8 = undefined;
        const ok = cid.len == 32 and (std.fmt.hexToBytes(&bytes, cid) catch null) != null;
        const ver = jstr(c, "Version");
        const vendor = jstr(c, "Vendor");
        try out.append(ar, .{
            .format = .vst3,
            .bundle = bundle,
            .name = jstr(c, "Name"),
            .vendor = if (vendor.len > 0) vendor else fac_vendor,
            .version = if (ver.len > 0) ver else bver,
            .bundle_id = bid,
            .vst3 = if (ok) bytes else @splat(0),
            .has_id = ok,
            .source = "moduleinfo.json",
        });
        n += 1;
    }
    return n;
}

fn jstr(v: std.json.Value, key: []const u8) []const u8 {
    const x = v.object.get(key) orelse return "";
    return if (x == .string) x.string else "";
}

/// JSON5 as moduleinfo.json uses it → JSON: drops comments and trailing commas.
fn json5ToJson(ar: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_str = false;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (in_str) {
            try out.append(ar, c);
            if (c == '\\' and i + 1 < src.len) {
                i += 1;
                try out.append(ar, src[i]);
            } else if (c == '"') in_str = false;
            continue;
        }
        if (c == '"') {
            in_str = true;
            try out.append(ar, c);
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i = (std.mem.indexOfPos(u8, src, i + 2, "*/") orelse src.len - 2) + 1;
        } else if (c == ']' or c == '}') {
            // drop a trailing comma before the closer
            var j = out.items.len;
            while (j > 0 and std.ascii.isWhitespace(out.items[j - 1])) j -= 1;
            if (j > 0 and out.items[j - 1] == ',') out.items[j - 1] = ' ';
            try out.append(ar, c);
        } else try out.append(ar, c);
    }
    return out.items;
}

// ---------------------------------------------------------------- classification

pub const Status = enum {
    ok,
    wrong_format,
    other_version,
    missing,

    pub fn label(s: Status) []const u8 {
        return switch (s) {
            .ok => "OK",
            .wrong_format => "wrong format",
            .other_version => "different major version",
            .missing => "missing",
        };
    }
};

pub const Verdict = struct {
    status: Status,
    /// The installed entry that decided it (OK / wrong format / other version).
    match: ?*const Installed = null,
    /// Matched by name, not by id (VST2 always; VST3 without moduleinfo.json).
    by_name: bool = false,
    /// A VST2 use whose installed VST3 carries the VST2-compatible class id: Live loads the
    /// VST3 in its place with the saved state.
    vst3_loads_vst2: bool = false,
    /// Part of macOS (Apple's AUs).
    builtin: bool = false,
};

pub const Inventory = struct {
    items: []const Installed,
    idents: []const Ident,

    pub fn init(ar: std.mem.Allocator, items: []const Installed) !Inventory {
        const ids = try ar.alloc(Ident, items.len);
        for (items, ids) |it, *id| id.* = try ident(ar, it.name, it.vendor);
        return .{ .items = items, .idents = ids };
    }
};

/// Apple's own AUs ship with macOS (not in a Plug-Ins folder).
pub const apple_au: u32 = 0x6170706c; // 'appl'

pub fn classify(ar: std.mem.Allocator, inv: *const Inventory, u: *const Use) !Verdict {
    if (u.format == .au and u.au[2] == apple_au) return .{ .status = .ok, .builtin = true };
    const uid = try ident(ar, u.name, u.manufacturer);
    // 1. exact: same format, same id (or same name where ids cannot be read)
    for (inv.items, inv.idents) |*it, iid| {
        if (it.format != u.format) continue;
        switch (u.format) {
            .au => if (it.has_id and u.has_id and std.mem.eql(u32, &it.au, &u.au)) return .{ .status = .ok, .match = it },
            .vst3 => if (it.has_id and u.has_id) {
                if (std.mem.eql(u8, &it.vst3, &u.vst3)) return .{ .status = .ok, .match = it };
            } else if (uid.same(iid)) return .{ .status = .ok, .match = it, .by_name = true },
            .vst2 => if (uid.same(iid)) return .{ .status = .ok, .match = it, .by_name = true },
        }
    }
    // 2. a VST3 built to load this VST2's state
    if (u.format == .vst2 and u.has_id) for (inv.items) |*it| {
        if (it.format == .vst3 and it.has_id) if (compatOf(it.vst3)) |v2| if (v2 == u.vst2_id)
            return .{ .status = .wrong_format, .match = it, .vst3_loads_vst2 = true };
    };
    // 3. same plug-in, same major version, another format
    for (inv.items, inv.idents) |*it, iid| {
        if (it.format == u.format) continue;
        if (uid.same(iid)) return .{ .status = .wrong_format, .match = it, .by_name = true, .vst3_loads_vst2 = u.format == .vst2 and it.format == .vst3 and it.has_id and compatOf(it.vst3) != null };
    }
    // 4. same plug-in, another major version (separate ids: Ozone 11 vs 12, Pro-Q 3 vs 4)
    for (inv.items, inv.idents) |*it, iid| {
        if (uid.sameBase(iid) and !eq(uid.major, iid.major)) return .{ .status = .other_version, .match = it, .by_name = true };
    }
    return .{ .status = .missing };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A synthetic set: a VST3 and a VST2 on an audio track, an AU inside an Audio Effect Rack on a
/// return, a placeholder VST2 on the main track. Ids and states are made up.
pub const test_set =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<Ableton MajorVersion="5" Creator="Ableton Live 12.1"><LiveSet><Tracks>
    \\<AudioTrack Id="1"><Name><EffectiveName Value="Lead &amp; Vox"/></Name><DeviceChain><DeviceChain><Devices>
    \\ <Eq8 Id="0"><On><Manual Value="true"/></On></Eq8>
    \\ <PluginDevice Id="1"><On><Manual Value="true"/></On><UserName Value=""/>
    \\  <SourceContext><Value><BranchSourceContext Id="0"><BrowserContentPath Value="view:X-Plugins#Synthetic%20Labs:Widener%202"/><BranchDeviceId Value="device:vst3:audiofx:56535457-4944-5277-6964-656e65720000"/></BranchSourceContext></Value></SourceContext>
    \\  <PluginDesc><Vst3PluginInfo Id="0"><IsPlaceholderDevice Value="false"/><Preset><Vst3Preset Id="0">
    \\   <Uid><Fields.0 Value="1448301655"/><Fields.1 Value="1229214327"/><Fields.2 Value="1768187246"/><Fields.3 Value="1701969920"/></Uid>
    \\   <DeviceType Value="2"/><ProcessorState>0102030405</ProcessorState><ControllerState>AABB</ControllerState></Vst3Preset></Preset>
    \\   <Name Value="Widener 2"/></Vst3PluginInfo></PluginDesc></PluginDevice>
    \\ <PluginDevice Id="2"><On><Manual Value="false"/></On>
    \\  <PluginDesc><VstPluginInfo Id="0"><IsPlaceholderDevice Value="false"/><Path Value="/Library/Audio/Plug-Ins/VST/Synthetic Labs Widener 2.vst"/>
    \\   <PlugName Value="Synthetic Labs Widener 2"/><UniqueId Value="1464419410"/><Preset><VstPreset Id="1"><ParameterCount Value="2"/><Buffer>0000803F0000003F</Buffer></VstPreset></Preset></VstPluginInfo></PluginDesc></PluginDevice>
    \\</Devices></DeviceChain></DeviceChain></AudioTrack>
    \\<ReturnTrack Id="2"><Name><EffectiveName Value="A-Reverb"/></Name><DeviceChain><DeviceChain><Devices>
    \\ <AudioEffectGroupDevice Id="0"><UserName Value="Space"/><Branches>
    \\  <AudioEffectBranch Id="0"><Name><EffectiveName Value="Wet"/></Name><DeviceChain><AudioToAudioDeviceChain><Devices>
    \\   <AuPluginDevice Id="0"><On><Manual Value="true"/></On><PluginDesc><AuPluginInfo Id="0"><IsPlaceholderDevice Value="false"/>
    \\    <ComponentType Value="1635083896"/><ComponentSubType Value="1382904370"/><ComponentManufacturer Value="1400458348"/>
    \\    <Name Value="Room 2"/><Manufacturer Value="Synthetic Labs"/><Preset><AuPreset Id="2"><Buffer>3C706C6973743E3C646963743E3C6B65793E76657273696F6E3C2F6B65793E3C696E74656765723E3133313332393C2F696E74656765723E3C2F646963743E3C2F706C6973743E</Buffer></AuPreset></Preset></AuPluginInfo></PluginDesc></AuPluginDevice>
    \\  </Devices></AudioToAudioDeviceChain></DeviceChain></AudioEffectBranch>
    \\ </Branches></AudioEffectGroupDevice>
    \\</Devices></DeviceChain></DeviceChain></ReturnTrack>
    \\</Tracks>
    \\<MainTrack><Name><EffectiveName Value="Main"/></Name><DeviceChain><DeviceChain><Devices>
    \\ <PluginDevice Id="0"><On><Manual Value="true"/></On><PluginDesc><VstPluginInfo Id="0"><IsPlaceholderDevice Value="true"/>
    \\  <PlugName Value="Gone Limiter"/><UniqueId Value="-1"/></VstPluginInfo></PluginDesc></PluginDevice>
    \\</Devices></DeviceChain></DeviceChain></MainTrack>
    \\</LiveSet></Ableton>
;

test "scanSet: formats, ids, tracks, positions, state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const s = try scanSet(ar, test_set);
    try testing.expectEqual(@as(usize, 4), s.uses.len);
    try testing.expectEqual(@as(u32, 3), s.tracks);
    try testing.expectEqualStrings("Ableton Live 12.1", s.creator);

    const v3 = s.uses[0];
    try testing.expectEqual(Format.vst3, v3.format);
    try testing.expectEqualStrings("Lead & Vox", v3.track);
    try testing.expectEqualStrings("2", v3.pos);
    try testing.expectEqualStrings("Widener 2", v3.name);
    try testing.expectEqualStrings("Synthetic Labs", v3.manufacturer);
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("56535457494452776964656E65720000", v3.idText(&b));
    try testing.expectEqual(@as(?u32, 0x57494452), v3.vst3CompatId());
    try testing.expectEqual(@as(usize, 5 + 2), v3.stateBytes());
    try testing.expect(std.mem.startsWith(u8, v3.raw, "<PluginDevice Id=\"1\">"));
    try testing.expect(std.mem.endsWith(u8, v3.raw, "</PluginDevice>"));

    const v2 = s.uses[1];
    try testing.expectEqual(Format.vst2, v2.format);
    try testing.expect(!v2.on);
    try testing.expectEqual(@as(u32, 1464419410), v2.vst2_id);
    try testing.expectEqualStrings("1464419410 'WIDR'", v2.idText(&b));
    try testing.expect(v2.vst2_params_only);
    try testing.expectEqual(@as(usize, 8), v2.stateBytes());
    try testing.expectEqualStrings("3", v2.pos);

    const au = s.uses[2];
    try testing.expectEqual(Format.au, au.format);
    try testing.expectEqualStrings("A-Reverb", au.track);
    try testing.expectEqualStrings("ReturnTrack", au.track_kind);
    try testing.expectEqualStrings("1 Audio Effect Rack \"Space\" › chain 1 \"Wet\" › 1", au.pos);
    try testing.expectEqualStrings("aufx:Rmr2:SyLl", au.idText(&b));
    try testing.expectEqualStrings("Synthetic Labs", au.manufacturer);
    try testing.expectEqual(@as(u32, 131329), au.au_version);
    var vb: [32]u8 = undefined;
    try testing.expectEqualStrings("2.1.1", auVersionText(au.au_version, &vb));

    const ph = s.uses[3];
    try testing.expect(ph.placeholder);
    try testing.expectEqualStrings("MainTrack", ph.track_kind);
    try testing.expectEqual(@as(u32, 2), ph.track_index);
    try testing.expectEqual(@as(usize, 0), ph.stateBytes());
}

test "ident: vendor prefixes and major versions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const a = try ident(ar, "FabFilter Pro-Q 3", "");
    try testing.expectEqualStrings("proq", a.base);
    try testing.expectEqualStrings("3", a.major);
    const b = try ident(ar, "Pro-Q 4", "FabFilter");
    try testing.expect(!a.same(b));
    try testing.expectEqualStrings(a.base, b.base);
    const c = try ident(ar, "Synthetic Labs Widener 2", "");
    const d = try ident(ar, "Widener 2", "Synthetic Labs");
    try testing.expect(c.same(d));
    const e = try ident(ar, "Ozone 12 Equalizer", "iZotope");
    try testing.expectEqualStrings("ozoneequalizer", e.base);
    try testing.expectEqualStrings("12", e.major);
    const f = try ident(ar, "Surge XT", "");
    try testing.expectEqualStrings("surgext", f.base);
    try testing.expectEqualStrings("", f.major);
    try testing.expect(f.same(try ident(ar, "Surge XT", "Surge Synth Team")));
    try testing.expect((try ident(ar, "TBTECH Kirchhoff-EQ", "Plugin Alliance")).same(try ident(ar, "Kirchhoff-EQ", "TBTECH")));
    try testing.expectEqualStrings("wider", (try ident(ar, "Polyverse Music Wider", "Polyverse Music")).base);
    try testing.expectEqualStrings("", browserVendor("view:X-Plugins#VST3:Graillon%202"));
}

const test_au_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0"><dict>
    \\ <key>CFBundleIdentifier</key><string>com.synthetic.room2</string>
    \\ <key>CFBundleName</key><string>Room 2</string>
    \\ <key>CFBundleShortVersionString</key><string>2.1.1</string>
    \\ <key>AudioComponents</key><array>
    \\  <dict><key>name</key><string>Synthetic Labs: Room 2</string><key>type</key><string>aufx</string>
    \\   <key>subtype</key><string>Rmr2</string><key>manufacturer</key><string>SyLl</string><key>version</key><integer>131329</integer>
    \\   <key>sandboxSafe</key><true/><key>tags</key><array><string>Effects</string></array></dict>
    \\ </array></dict></plist>
;

// `plutil -convert binary1` of {"CFBundleName":"Widener","CFBundleShortVersionString":"2.0.3","n":[1,true]}
const test_bplist = "bplist00\xd3\x01\x02\x03\x04\x07\x08Qn_\x10\x1aCFBundleShortVersionString\x5cCFBundleName\xa2\x05\x06\x10\x01\x09U2.0.3WWidener\x08\x0f\x11.;>@AG\x00\x00\x00\x00\x00\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x09\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00O";

test "property lists: XML and binary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const p = try parsePlist(ar, test_au_plist);
    try testing.expectEqualStrings("Room 2", p.string("CFBundleName"));
    const acs = p.get("AudioComponents").?;
    try testing.expectEqual(@as(usize, 1), acs.array.len);
    try testing.expectEqual(@as(i64, 131329), acs.array[0].get("version").?.int);

    const q = try parsePlist(ar, test_bplist);
    try testing.expectEqualStrings("Widener", q.string("CFBundleName"));
    try testing.expectEqualStrings("2.0.3", q.string("CFBundleShortVersionString"));
    const n = q.get("n").?;
    try testing.expectEqual(@as(i64, 1), n.array[0].int);
    try testing.expect(n.array[1].boolean);
    try testing.expectError(error.BadPlist, parsePlist(ar, "bplist00 truncated"));
}

const test_moduleinfo =
    \\{
    \\  // comment
    \\  "Name": "Widener 2",
    \\  "Version": "2.0.3",
    \\  "Factory Info": { "Vendor": "Synthetic Labs", },
    \\  "Classes": [
    \\    { "CID": "56535457494452776964656E65720000", "Category": "Audio Module Class", "Name": "Widener 2", "Version": "2.0.3", },
    \\    { "CID": "00000000000000000000000000000001", "Category": "Component Controller Class", "Name": "Widener 2 Ctl" },
    \\  ],
    \\}
;

test "bundleEntries + classify" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var items: std.ArrayList(Installed) = .empty;
    try bundleEntries(ar, .au, "/x/Room 2.component", test_au_plist, "", &items);
    try bundleEntries(ar, .vst3, "/x/Widener 2.vst3", "", test_moduleinfo, &items);
    try testing.expectEqual(@as(usize, 2), items.items.len);
    try testing.expectEqualStrings("Synthetic Labs", items.items[0].vendor);
    try testing.expectEqualStrings("2.1.1", items.items[0].version);
    try testing.expect(items.items[1].has_id);
    try testing.expectEqualStrings("Synthetic Labs", items.items[1].vendor);

    const s = try scanSet(ar, test_set);
    const inv = try Inventory.init(ar, items.items);
    // VST3 Widener: exact
    try testing.expectEqual(Status.ok, (try classify(ar, &inv, &s.uses[0])).status);
    // VST2 Widener: the VST3 has its compatible id
    const v2 = try classify(ar, &inv, &s.uses[1]);
    try testing.expectEqual(Status.wrong_format, v2.status);
    try testing.expect(v2.vst3_loads_vst2);
    // AU Room 2: exact
    try testing.expectEqual(Status.ok, (try classify(ar, &inv, &s.uses[2])).status);
    // Gone Limiter: missing
    try testing.expectEqual(Status.missing, (try classify(ar, &inv, &s.uses[3])).status);
    // Apple's AUs come with macOS
    var apple = s.uses[2];
    apple.au[2] = apple_au;
    try testing.expect((try classify(ar, &inv, &apple)).builtin);

    // another major version
    var u = s.uses[2];
    u.name = "Room 3";
    u.au = .{ 1, 2, 3 };
    try testing.expectEqual(Status.other_version, (try classify(ar, &inv, &u)).status);
    // same plug-in, other format, matched by name
    var only_au = try Inventory.init(ar, items.items[0..1]);
    var w = s.uses[2];
    w.format = .vst3;
    const vw = try classify(ar, &only_au, &w);
    try testing.expectEqual(Status.wrong_format, vw.status);
    try testing.expect(vw.by_name);
    _ = &only_au;
}
