//! D180 black-box state study, the pure part: what plugspec does with the state blobs a plug-in
//! hands out through the format's normal get-state call.
//!
//! * `unwrap` splits a blob into a tree of leaves along the containers every host can see from
//!   the outside: JUCE's `copyXmlToBinary` header ("VC2!"), JUCE's "VST3PluginState" XML with
//!   the IComponent / IEditController chunks in JUCE base64, XML property lists (`<data>` in
//!   standard base64: an AU's ClassInfo), binary property lists (`bplist00`, data stored
//!   verbatim). Anything else is a leaf: binary, or text (XML / JSON / plain).
//! * `infer` takes the default blob and one blob per value a parameter was set to (through the
//!   public parameter API) and finds where and how the value is written: a binary offset with
//!   an encoding (float32/64, int, little or big endian), or a key in a text leaf; in normalised
//!   units, the plug-in's plain units, its display number, or a step index.
//! * `write` puts a value into a blob using only such a location (the round-trip check), and
//!   re-wraps the containers on the way out.
//!
//! Nothing here reads a plug-in binary: the input is only what the plug-in returns to a host.
const std = @import("std");

// ---------------------------------------------------------------- containers

pub const Embed = union(enum) {
    /// The root (the blob itself).
    root,
    /// Verbatim bytes in the parent at [off, off+len) (binary plist data): same-length writes only.
    raw: Range,
    /// Standard base64 text (whitespace allowed) in the parent at [off, off+len) (XML plist <data>).
    std_b64: Range,
    /// JUCE base64 ("<size>.<6-bit groups>") in the parent at [off, off+len).
    juce_b64: Range,
    /// The parent is "VC2!" + u32 LE length + this XML (+ NUL and anything after it).
    vc2,
};
pub const Range = struct { off: usize, len: usize };

pub const Kind = enum { binary, text };

pub const Leaf = struct {
    /// "/", "/IComponent", "/IComponent/juce-xml", "/plist:data", ...
    path: []const u8,
    kind: Kind,
    bytes: []const u8,
    parent: ?usize,
    embed: Embed,
    depth: u8,
};

pub const Tree = struct {
    leaves: []Leaf,
    /// One line per container recognised, outermost first.
    containers: []const []const u8,

    pub fn find(t: Tree, path: []const u8) ?usize {
        for (t.leaves, 0..) |l, i| if (std.mem.eql(u8, l.path, path)) return i;
        return null;
    }
};

pub fn unwrap(ar: std.mem.Allocator, blob: []const u8) !Tree {
    var leaves: std.ArrayList(Leaf) = .empty;
    var cont: std.ArrayList([]const u8) = .empty;
    try walk(ar, blob, "/", null, .root, 0, &leaves, &cont);
    return .{ .leaves = leaves.items, .containers = cont.items };
}

fn addCont(ar: std.mem.Allocator, cont: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(ar, fmt, args);
    for (cont.items) |c| if (std.mem.eql(u8, c, s)) return;
    try cont.append(ar, s);
}

fn child(ar: std.mem.Allocator, parent_path: []const u8, name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, parent_path, "/")) return std.fmt.allocPrint(ar, "/{s}", .{name});
    return std.fmt.allocPrint(ar, "{s}/{s}", .{ parent_path, name });
}

fn walk(ar: std.mem.Allocator, bytes: []const u8, path: []const u8, parent: ?usize, embed: Embed, depth: u8, leaves: *std.ArrayList(Leaf), cont: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    const kind: Kind = if (looksText(bytes)) .text else .binary;
    const me = leaves.items.len;
    try leaves.append(ar, .{ .path = path, .kind = kind, .bytes = bytes, .parent = parent, .embed = embed, .depth = depth });
    if (depth > 6 or bytes.len == 0) return;

    if (bytes.len >= 9 and std.mem.eql(u8, bytes[0..4], "VC2!")) {
        const n = std.mem.readInt(u32, bytes[4..8], .little);
        if (8 + @as(usize, n) <= bytes.len) {
            try addCont(ar, cont, "{s}: JUCE copyXmlToBinary (\"VC2!\" + u32 LE length + XML + NUL)", .{path});
            try walk(ar, bytes[8 .. 8 + n], try child(ar, path, "juce-xml"), me, .vc2, depth + 1, leaves, cont);
            return;
        }
    }
    if (std.mem.startsWith(u8, bytes, "bplist00")) {
        try addCont(ar, cont, "{s}: binary property list (bplist00)", .{path});
        try bplistData(ar, bytes, path, me, depth, leaves, cont);
        return;
    }
    if (kind == .binary) {
        if (valueTreeName(bytes)) |nm| try addCont(ar, cont, "{s}: probably a JUCE ValueTree in binary form (root type \"{s}\")", .{ path, nm });
        if (bytes.len >= 4 and isMagic(bytes[0..4])) try addCont(ar, cont, "{s}: binary, starts with the 4-byte ASCII tag \"{s}\"", .{ path, bytes[0..4] });
        if (bytes.len >= 2 and ((bytes[0] == 0x78 and (bytes[1] == 0x9c or bytes[1] == 0xda or bytes[1] == 0x01)) or (bytes[0] == 0x1f and bytes[1] == 0x8b)))
            try addCont(ar, cont, "{s}: looks zlib/gzip-compressed (not unwrapped)", .{path});
        return;
    }
    // text
    if (std.mem.indexOf(u8, bytes, "<VST3PluginState") != null) {
        try addCont(ar, cont, "{s}: JUCE VST3PluginState XML (IComponent / IEditController in JUCE base64)", .{path});
        inline for (.{ "IComponent", "IEditController" }) |tag| {
            if (tagRange(bytes, tag)) |r| {
                const inner = std.mem.trim(u8, bytes[r.off..][0..r.len], " \t\r\n");
                const off = r.off + (std.mem.indexOf(u8, bytes[r.off..][0..r.len], inner) orelse 0);
                if (juceUnbase64(ar, inner)) |dec|
                    try walk(ar, dec, try child(ar, path, tag), me, .{ .juce_b64 = .{ .off = off, .len = inner.len } }, depth + 1, leaves, cont)
                else |_| {}
            }
        }
        return;
    }
    if (std.mem.indexOf(u8, bytes, "<plist") != null) {
        try addCont(ar, cont, "{s}: XML property list", .{path});
        var pos: usize = 0;
        var n: usize = 0;
        while (std.mem.indexOfPos(u8, bytes, pos, "<data>")) |a| {
            const s = a + "<data>".len;
            const e = std.mem.indexOfPos(u8, bytes, s, "</data>") orelse break;
            pos = e;
            const key = lastKeyBefore(bytes, a) orelse "data";
            const dec = stdUnbase64(ar, bytes[s..e]) catch continue;
            n += 1;
            try walk(ar, dec, try child(ar, path, try std.fmt.allocPrint(ar, "plist:{s}", .{key})), me, .{ .std_b64 = .{ .off = s, .len = e - s } }, depth + 1, leaves, cont);
        }
        return;
    }
    const t = std.mem.trimStart(u8, bytes, " \t\r\n\xef\xbb\xbf");
    if (t.len > 0 and t[0] == '<') try addCont(ar, cont, "{s}: XML text", .{path}) else if (t.len > 0 and (t[0] == '{' or t[0] == '[')) try addCont(ar, cont, "{s}: JSON text", .{path}) else try addCont(ar, cont, "{s}: plain text", .{path});
}

fn isMagic(b: []const u8) bool {
    for (b) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// JUCE `ValueTree::writeToStream`: the type name, NUL, then a compressed-int property count
/// (a size byte 1..4 then that many bytes): a heuristic, reported as "probably".
fn valueTreeName(b: []const u8) ?[]const u8 {
    const z = std.mem.indexOfScalar(u8, b[0..@min(b.len, 64)], 0) orelse return null;
    if (z < 2 or z + 2 >= b.len) return null;
    if (!std.ascii.isAlphabetic(b[0])) return null;
    for (b[0..z]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == ':')) return null;
    if (b[z + 1] < 1 or b[z + 1] > 4) return null;
    return b[0..z];
}

pub fn looksText(b: []const u8) bool {
    if (b.len == 0) return false;
    var body = b;
    if (body.len > 0 and body[body.len - 1] == 0) body = body[0 .. body.len - 1];
    if (!std.unicode.utf8ValidateSlice(body)) return false;
    for (body) |c| if (c < 0x20 and c != '\n' and c != '\r' and c != '\t') return false;
    const t = std.mem.trimStart(u8, body, " \t\r\n\xef\xbb\xbf");
    return t.len > 0;
}

fn tagRange(s: []const u8, comptime tag: []const u8) ?Range {
    const open = "<" ++ tag ++ ">";
    const a = std.mem.indexOf(u8, s, open) orelse return null;
    const b = std.mem.indexOfPos(u8, s, a, "</" ++ tag ++ ">") orelse return null;
    return .{ .off = a + open.len, .len = b - a - open.len };
}

fn lastKeyBefore(s: []const u8, at: usize) ?[]const u8 {
    const k = std.mem.lastIndexOf(u8, s[0..at], "<key>") orelse return null;
    const e = std.mem.indexOfPos(u8, s, k, "</key>") orelse return null;
    if (e > at) return null;
    return s[k + 5 .. e];
}

fn bplistData(ar: std.mem.Allocator, bytes: []const u8, path: []const u8, me: usize, depth: u8, leaves: *std.ArrayList(Leaf), cont: *std.ArrayList([]const u8)) !void {
    // Data objects (marker 0x4N) are stored verbatim: find every one large enough to matter by
    // walking the object table (offset table at the trailer), then place it by position.
    if (bytes.len < 8 + 32) return;
    const tr = bytes[bytes.len - 32 ..];
    const osz = tr[6];
    const nobj = std.mem.readInt(u64, tr[8..16], .big);
    const otab = std.mem.readInt(u64, tr[24..32], .big);
    if (osz == 0 or osz > 8 or otab >= bytes.len or nobj > 1 << 20) return;
    var i: u64 = 0;
    var n: usize = 0;
    while (i < nobj) : (i += 1) {
        const at = otab + i * osz;
        if (at + osz > bytes.len) break;
        var off: u64 = 0;
        for (bytes[at..][0..osz]) |c| off = (off << 8) | c;
        if (off >= bytes.len) continue;
        const m = bytes[off];
        if (m >> 4 != 0x4) continue;
        var len: u64 = m & 0x0f;
        var p = off + 1;
        if (len == 0x0f) {
            if (p >= bytes.len) continue;
            const im = bytes[p];
            if (im >> 4 != 0x1) continue;
            const w = @as(u64, 1) << @intCast(im & 0x0f);
            if (p + 1 + w > bytes.len) continue;
            len = 0;
            for (bytes[p + 1 ..][0..w]) |c| len = (len << 8) | c;
            p += 1 + w;
        }
        if (p + len > bytes.len or len < 4) continue;
        n += 1;
        const name = try std.fmt.allocPrint(ar, "bplist:data{d}", .{n});
        try walk(ar, bytes[p..][0..len], try child(ar, path, name), me, .{ .raw = .{ .off = p, .len = len } }, depth + 1, leaves, cont);
    }
}

// ---------------------------------------------------------------- base64

const juce_table = ".ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+";

pub fn juceUnbase64(ar: std.mem.Allocator, s: []const u8) ![]u8 {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return error.BadState;
    const n = std.fmt.parseInt(usize, s[0..dot], 10) catch return error.BadState;
    if (n > (s.len - dot) * 6 / 8 + 8) return error.BadState;
    const out = try ar.alloc(u8, n);
    @memset(out, 0);
    for (s[dot + 1 ..], 0..) |c, i| {
        const v: u16 = @intCast(std.mem.indexOfScalar(u8, juce_table, c) orelse return error.BadState);
        const bit = i * 6;
        const byte = bit >> 3;
        const off: u4 = @intCast(bit & 7);
        const sh = v << off;
        if (byte < n) out[byte] |= @truncate(sh);
        if (byte + 1 < n) out[byte + 1] |= @truncate(sh >> 8);
    }
    return out;
}

pub fn juceBase64(ar: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(ar, "{d}.", .{data.len});
    const chars = (data.len * 8 + 5) / 6;
    for (0..chars) |i| {
        const bit = i * 6;
        const byte = bit >> 3;
        const off: u4 = @intCast(bit & 7);
        var v: u16 = data[byte];
        if (byte + 1 < data.len) v |= @as(u16, data[byte + 1]) << 8;
        try out.append(ar, juce_table[(v >> off) & 0x3f]);
    }
    return out.items;
}

fn stdUnbase64(ar: std.mem.Allocator, s: []const u8) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    for (s) |c| if (!std.ascii.isWhitespace(c)) try clean.append(ar, c);
    const dec = std.base64.standard.Decoder;
    const n = try dec.calcSizeForSlice(clean.items);
    const out = try ar.alloc(u8, n);
    try dec.decode(out, clean.items);
    return out;
}

fn stdBase64(ar: std.mem.Allocator, data: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try ar.alloc(u8, enc.calcSize(data.len));
    return @constCast(enc.encode(out, data));
}

// ---------------------------------------------------------------- text fields

/// A value in a text leaf: `key` names it (stable across blobs), `off`/`len` locate the value.
pub const Field = struct { key: []const u8, off: usize, len: usize };

/// XML attributes (`name="v"`, keyed by the element and its id-like attribute), XML element
/// text (`<tag>v</tag>`), plist `<key>K</key><real|integer|string>v</…>`, JSON `"k": v`.
pub fn fields(ar: std.mem.Allocator, s: []const u8) ![]Field {
    var out: std.ArrayList(Field) = .empty;
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '=' and i + 1 < s.len and (s[i + 1] == '"' or s[i + 1] == '\'')) {
            // XML attribute
            var a = i;
            while (a > 0 and isNameChar(s[a - 1])) a -= 1;
            if (a == i) continue;
            const q = s[i + 1];
            const vs = i + 2;
            const ve = std.mem.indexOfScalarPos(u8, s, vs, q) orelse break;
            const el = elementKey(s, a);
            const key = try std.fmt.allocPrint(ar, "{s}@{s}", .{ el, s[a..i] });
            try push(ar, &out, &seen, key, vs, ve - vs);
            i = ve;
        } else if (c == '"' and !inTag(s, i)) {
            // JSON "key": value
            const ke = std.mem.indexOfScalarPos(u8, s, i + 1, '"') orelse break;
            var j = ke + 1;
            while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
            if (j >= s.len or s[j] != ':') {
                i = ke;
                continue;
            }
            j += 1;
            while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
            if (j >= s.len) break;
            var vs = j;
            var ve = j;
            if (s[j] == '"') {
                vs = j + 1;
                ve = std.mem.indexOfScalarPos(u8, s, vs, '"') orelse break;
            } else {
                while (ve < s.len and (std.ascii.isAlphanumeric(s[ve]) or s[ve] == '.' or s[ve] == '-' or s[ve] == '+')) ve += 1;
                if (ve == vs) {
                    i = ke;
                    continue;
                }
            }
            const key = try std.fmt.allocPrint(ar, "json:{s}", .{s[i + 1 .. ke]});
            try push(ar, &out, &seen, key, vs, ve - vs);
            i = ve;
        } else if (c == '>' and i + 1 < s.len and s[i + 1] != '<') {
            // element text <tag>value</tag>
            const vs = i + 1;
            const ve = std.mem.indexOfScalarPos(u8, s, vs, '<') orelse break;
            if (ve + 1 >= s.len or s[ve + 1] != '/') continue;
            const raw = s[vs..ve];
            const t = std.mem.trim(u8, raw, " \t\r\n");
            if (t.len == 0 or t.len > 256) continue;
            var ts = i;
            while (ts > 0 and s[ts] != '<') ts -= 1;
            const tag = tagName(s, ts);
            const off = vs + (std.mem.indexOf(u8, raw, t) orelse 0);
            const key = if (std.mem.eql(u8, tag, "real") or std.mem.eql(u8, tag, "integer") or std.mem.eql(u8, tag, "string"))
                try std.fmt.allocPrint(ar, "plist:{s}", .{lastKeyBefore(s, ts) orelse tag})
            else
                try std.fmt.allocPrint(ar, "{s}#text", .{elementKey(s, ts + 1)});
            if (std.mem.eql(u8, tag, "key")) continue;
            try push(ar, &out, &seen, key, off, t.len);
        }
    }
    return out.items;
}

fn push(ar: std.mem.Allocator, out: *std.ArrayList(Field), seen: *std.StringHashMapUnmanaged(u32), key: []const u8, off: usize, len: usize) !void {
    const g = try seen.getOrPut(ar, key);
    if (!g.found_existing) g.value_ptr.* = 0;
    g.value_ptr.* += 1;
    const k = if (g.value_ptr.* == 1) key else try std.fmt.allocPrint(ar, "{s}#{d}", .{ key, g.value_ptr.* });
    try out.append(ar, .{ .key = k, .off = off, .len = len });
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == ':' or c == '.';
}

fn inTag(s: []const u8, i: usize) bool {
    const lt = std.mem.lastIndexOfScalar(u8, s[0..i], '<') orelse return false;
    const gt = std.mem.lastIndexOfScalar(u8, s[0..i], '>');
    return gt == null or gt.? < lt;
}

fn tagName(s: []const u8, lt: usize) []const u8 {
    var a = lt + 1;
    if (a < s.len and s[a] == '/') a += 1;
    var e = a;
    while (e < s.len and isNameChar(s[e])) e += 1;
    return s[a..e];
}

/// The element around position `at` as "TAG" or "TAG[attr=value]" (its first id-like attribute).
fn elementKey(s: []const u8, at: usize) []const u8 {
    const lt = std.mem.lastIndexOfScalar(u8, s[0..at], '<') orelse return "?";
    const gt = std.mem.indexOfScalarPos(u8, s, lt, '>') orelse s.len;
    const tag = tagName(s, lt);
    const body = s[lt..gt];
    const ids = [_][]const u8{ " id=\"", " name=\"", " key=\"", " paramId=\"", " paramID=\"", " ID=\"", " uid=\"", " param=\"" };
    for (ids) |w| if (std.mem.indexOf(u8, body, w)) |p| {
        const vs = p + w.len;
        const ve = std.mem.indexOfScalarPos(u8, body, vs, '"') orelse continue;
        // a slice of s: "TAG ... id="v"" would not be contiguous; return the attribute itself
        return body[p + 1 .. ve + 1];
    };
    return tag;
}

// ---------------------------------------------------------------- inference

pub const Unit = enum {
    normalized,
    plain,
    display,
    step,

    pub fn label(u: Unit) []const u8 {
        return switch (u) {
            .normalized => "normalised 0..1",
            .plain => "plain units (min + v × (max − min))",
            .display => "the display string's number",
            .step => "step index (round(v × steps))",
        };
    }
};

pub const Enc = enum {
    f32le,
    f32be,
    f64le,
    f64be,
    i32le,
    i32be,
    i16le,
    i16be,
    u8,

    pub fn size(e: Enc) usize {
        return switch (e) {
            .f32le, .f32be, .i32le, .i32be => 4,
            .f64le, .f64be => 8,
            .i16le, .i16be => 2,
            .u8 => 1,
        };
    }
    pub fn isFloat(e: Enc) bool {
        return switch (e) {
            .f32le, .f32be, .f64le, .f64be => true,
            else => false,
        };
    }
    pub fn label(e: Enc) []const u8 {
        return switch (e) {
            .f32le => "float32 little-endian",
            .f32be => "float32 big-endian",
            .f64le => "float64 little-endian",
            .f64be => "float64 big-endian",
            .i32le => "int32 little-endian",
            .i32be => "int32 big-endian",
            .i16le => "int16 little-endian",
            .i16be => "int16 big-endian",
            .u8 => "uint8",
        };
    }

    pub fn decode(e: Enc, b: []const u8) f64 {
        return switch (e) {
            .f32le => @as(f32, @bitCast(std.mem.readInt(u32, b[0..4], .little))),
            .f32be => @as(f32, @bitCast(std.mem.readInt(u32, b[0..4], .big))),
            .f64le => @bitCast(std.mem.readInt(u64, b[0..8], .little)),
            .f64be => @bitCast(std.mem.readInt(u64, b[0..8], .big)),
            .i32le => @floatFromInt(std.mem.readInt(i32, b[0..4], .little)),
            .i32be => @floatFromInt(std.mem.readInt(i32, b[0..4], .big)),
            .i16le => @floatFromInt(std.mem.readInt(i16, b[0..2], .little)),
            .i16be => @floatFromInt(std.mem.readInt(i16, b[0..2], .big)),
            .u8 => @floatFromInt(b[0]),
        };
    }

    pub fn encode(e: Enc, v: f64, out: []u8) void {
        const iv: i64 = @intFromFloat(std.math.clamp(@round(v), -2147483648, 2147483647));
        switch (e) {
            .f32le => std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, @floatCast(v))), .little),
            .f32be => std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, @floatCast(v))), .big),
            .f64le => std.mem.writeInt(u64, out[0..8], @bitCast(v), .little),
            .f64be => std.mem.writeInt(u64, out[0..8], @bitCast(v), .big),
            .i32le => std.mem.writeInt(i32, out[0..4], @intCast(iv), .little),
            .i32be => std.mem.writeInt(i32, out[0..4], @intCast(iv), .big),
            .i16le => std.mem.writeInt(i16, out[0..2], @intCast(std.math.clamp(iv, -32768, 32767)), .little),
            .i16be => std.mem.writeInt(i16, out[0..2], @intCast(std.math.clamp(iv, -32768, 32767)), .big),
            .u8 => out[0] = @intCast(std.math.clamp(iv, 0, 255)),
        }
    }
};

/// One observation: the blob after the parameter was set, and what the API reports.
pub const Sample = struct {
    /// Normalised value read back through the API after setting it.
    norm: f64,
    display: []const u8 = "",
    blob: []const u8,
};

pub const ParamMeta = struct {
    steps: u32 = 0,
    plain_min: f64 = 0,
    plain_max: f64 = 1,
};

pub const Confidence = enum { high, medium, low, none };

pub const Where = union(enum) {
    /// Binary leaf, `enc` at byte `offset` of the leaf.
    binary: struct { offset: usize, enc: Enc },
    /// Text leaf, the value of `key`; `decimals` as the default wrote it (null = integer form).
    text: struct { key: []const u8, decimals: ?u8, boolean: bool = false },
    /// Bytes changed but no encoding fitted every sample: [first, last] changed byte.
    opaque_bytes: struct { first: usize, last: usize, length_changes: bool },
    none,
};

pub const Finding = struct {
    leaf: []const u8 = "",
    where: Where = .none,
    unit: Unit = .normalized,
    confidence: Confidence = .none,
    /// Samples (default included) whose value differed; the evidence count.
    distinct: u32 = 0,
    /// Other locations that fitted as well (the same value stored twice, say).
    also: u32 = 0,
};

pub fn unitValue(u: Unit, m: ParamMeta, s: Sample) ?f64 {
    return switch (u) {
        .normalized => s.norm,
        .plain => if (m.plain_min == 0 and m.plain_max == 1) null else m.plain_min + s.norm * (m.plain_max - m.plain_min),
        .display => displayNumber(s.display),
        .step => if (m.steps == 0) null else @round(s.norm * @as(f64, @floatFromInt(m.steps))),
    };
}

/// The first number in a display string ("-6.0 dB" → -6.0, "250 ms" → 250, "1.2k" → 1.2).
pub fn displayNumber(s: []const u8) ?f64 {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isDigit(c) or ((c == '-' or c == '+' or c == '.') and i + 1 < s.len and (std.ascii.isDigit(s[i + 1]) or s[i + 1] == '.'))) {
            var e = i + 1;
            while (e < s.len and (std.ascii.isDigit(s[e]) or s[e] == '.')) e += 1;
            return std.fmt.parseFloat(f64, s[i..e]) catch null;
        }
    }
    return null;
}

fn decimalsOf(s: []const u8) u8 {
    const t = std.mem.trim(u8, s, " ");
    const d = std.mem.indexOfScalar(u8, t, '.') orelse return 0;
    var n: u8 = 0;
    for (t[d + 1 ..]) |c| {
        if (!std.ascii.isDigit(c)) break;
        n +|= 1;
    }
    return n;
}

fn close(stored: f64, want: f64, u: Unit, enc_float32: bool, text_decimals: ?u8, display_src: []const u8) bool {
    if (!std.math.isFinite(stored) or !std.math.isFinite(want)) return false;
    const mag = @max(1.0, @abs(want));
    var tol: f64 = if (enc_float32) 2e-6 * mag else 1e-9 * mag;
    if (u == .normalized) tol = @max(tol, 1e-6); // the API hands floats through f32
    if (u == .plain) tol = @max(tol, 2e-6 * mag);
    if (u == .display) tol = @max(tol, 0.5 * std.math.pow(f64, 10, -@as(f64, @floatFromInt(decimalsOf(display_src)))) + 1e-9);
    if (text_decimals) |d| tol = @max(tol, 0.5 * std.math.pow(f64, 10, -@as(f64, @floatFromInt(d))) + 1e-12);
    return @abs(stored - want) <= tol;
}

const units = [_]Unit{ .normalized, .plain, .step, .display };
const encs = [_]Enc{ .f32le, .f32be, .f64le, .f64be, .i32le, .i32be, .i16le, .i16be, .u8 };

/// `base` is the default blob; `samples` include one taken at the default value. `volatile`
/// marks leaves/bytes that differ between two reads of an unchanged plug-in (timestamps…).
pub fn infer(ar: std.mem.Allocator, base: []const u8, samples: []const Sample, m: ParamMeta, volatile_mask: ?Tree) !Finding {
    const t0 = try unwrap(ar, base);
    const trees = try ar.alloc(Tree, samples.len);
    for (samples, trees) |s, *t| t.* = try unwrap(ar, s.blob);

    var best: Finding = .{};
    var best_score: i32 = -1;
    var n_fit: u32 = 0;
    var opaque_f: Finding = .{};

    // deepest leaves first: a value inside a chunk inside a plist is reported at the chunk
    const order = try ar.alloc(usize, t0.leaves.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, t0, struct {
        fn lt(t: Tree, a: usize, b: usize) bool {
            return t.leaves[a].depth > t.leaves[b].depth;
        }
    }.lt);

    for (order) |li| {
        const L = t0.leaves[li];
        // the same leaf in every sample
        const sl = try ar.alloc([]const u8, samples.len);
        var present = true;
        var changed = false;
        for (trees, sl) |t, *x| {
            const j = t.find(L.path) orelse {
                present = false;
                break;
            };
            x.* = t.leaves[j].bytes;
            if (!std.mem.eql(u8, x.*, L.bytes)) changed = true;
        }
        if (!present or !changed) continue;
        var vol: ?[]const u8 = null;
        if (volatile_mask) |vm| if (vm.find(L.path)) |j| {
            vol = vm.leaves[j].bytes;
        };

        if (L.kind == .text) {
            const f0 = try fields(ar, L.bytes);
            const fs = try ar.alloc([]Field, samples.len);
            for (sl, fs) |b, *f| f.* = try fields(ar, b);
            for (f0) |fd| {
                const v0 = L.bytes[fd.off..][0..fd.len];
                if (vol) |vb| if (fieldValue(ar, vb, fd.key)) |vv| if (!std.mem.eql(u8, vv, v0)) continue;
                var vals = try ar.alloc([]const u8, samples.len);
                var ok = true;
                var any = false;
                for (fs, sl, 0..) |f, b, k| {
                    const hit = findField(f, fd.key) orelse {
                        ok = false;
                        break;
                    };
                    vals[k] = b[hit.off..][0..hit.len];
                    if (!std.mem.eql(u8, vals[k], v0)) any = true;
                }
                if (!ok or !any) continue;
                const isbool = std.mem.eql(u8, v0, "true") or std.mem.eql(u8, v0, "false");
                for (units) |u| {
                    var fit = true;
                    var distinct = std.AutoHashMapUnmanaged(u64, void).empty;
                    for (samples, vals) |s, vs| {
                        const want = unitValue(u, m, s) orelse {
                            fit = false;
                            break;
                        };
                        const got: f64 = if (isbool) (if (std.mem.eql(u8, vs, "true")) 1 else 0) else std.fmt.parseFloat(f64, std.mem.trim(u8, vs, " ")) catch {
                            fit = false;
                            break;
                        };
                        if (!close(got, want, u, false, decimalsOf(vs), s.display)) {
                            fit = false;
                            break;
                        }
                        try distinct.put(ar, @bitCast(got), {});
                    }
                    if (!fit or distinct.count() < 2) continue;
                    n_fit += 1;
                    const score = scoreOf(L.depth, distinct.count(), u, true);
                    if (score > best_score) {
                        best_score = score;
                        best = .{ .leaf = L.path, .where = .{ .text = .{ .key = fd.key, .decimals = if (std.mem.indexOfScalar(u8, v0, '.') != null) decimalsOf(v0) else null, .boolean = isbool } }, .unit = u, .distinct = distinct.count(), .confidence = conf(distinct.count()) };
                    }
                    break;
                }
            }
            if (opaque_f.confidence == .none) opaque_f = opaqueOf(L, sl);
            continue;
        }

        // binary
        var same_len = true;
        for (sl) |b| if (b.len != L.bytes.len) {
            same_len = false;
        };
        if (!same_len) {
            if (opaque_f.confidence == .none) opaque_f = opaqueOf(L, sl);
            continue;
        }
        var cand: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
        for (sl) |b| for (b, L.bytes, 0..) |x, y, p| if (x != y) {
            if (vol) |vb| if (vb.len == L.bytes.len and vb[p] != y) continue;
            var o: usize = p -| 7;
            while (o <= p) : (o += 1) try cand.put(ar, o, {});
        };
        for (cand.keys()) |off| for (encs) |e| {
            if (off + e.size() > L.bytes.len) continue;
            for (units) |u| {
                if (!e.isFloat() and u != .step and u != .display) continue;
                var fit = true;
                var distinct = std.AutoHashMapUnmanaged(u64, void).empty;
                for (samples, sl) |s, b| {
                    const want = unitValue(u, m, s) orelse {
                        fit = false;
                        break;
                    };
                    if (!e.isFloat() and @abs(want - @round(want)) > 1e-9) {
                        fit = false;
                        break;
                    }
                    const got = e.decode(b[off..][0..e.size()]);
                    if (!close(got, want, u, e == .f32le or e == .f32be, null, s.display)) {
                        fit = false;
                        break;
                    }
                    try distinct.put(ar, @bitCast(got), {});
                }
                if (!fit or distinct.count() < 2) continue;
                n_fit += 1;
                const score = scoreOf(L.depth, distinct.count(), u, false) + @as(i32, @intCast(e.size()));
                if (score > best_score) {
                    best_score = score;
                    best = .{ .leaf = L.path, .where = .{ .binary = .{ .offset = off, .enc = e } }, .unit = u, .distinct = distinct.count(), .confidence = conf(distinct.count()) };
                }
                break;
            }
        };
        if (opaque_f.confidence == .none) opaque_f = opaqueOf(L, sl);
    }
    if (best_score < 0) return opaque_f;
    best.also = n_fit -| 1;
    return best;
}

fn scoreOf(depth: u8, distinct: u32, u: Unit, text: bool) i32 {
    _ = text;
    const ur: i32 = switch (u) {
        .normalized => 4,
        .plain => 3,
        .step => 2,
        .display => 1,
    };
    return @as(i32, depth) * 1000 + @as(i32, @intCast(@min(distinct, 50))) * 20 + ur;
}

fn conf(distinct: u32) Confidence {
    return if (distinct >= 3) .high else .medium;
}

fn opaqueOf(L: Leaf, sl: []const []const u8) Finding {
    var first: usize = std.math.maxInt(usize);
    var last: usize = 0;
    var lc = false;
    for (sl) |b| {
        if (b.len != L.bytes.len) lc = true;
        const n = @min(b.len, L.bytes.len);
        var a: usize = 0;
        while (a < n and b[a] == L.bytes[a]) a += 1;
        var z: usize = 0;
        while (z < n - a and b[b.len - 1 - z] == L.bytes[L.bytes.len - 1 - z]) z += 1;
        if (a < first) first = a;
        const e = L.bytes.len -| (z + 1);
        if (e > last) last = e;
    }
    if (first == std.math.maxInt(usize)) return .{};
    return .{ .leaf = L.path, .where = .{ .opaque_bytes = .{ .first = first, .last = @max(first, last), .length_changes = lc } }, .confidence = .low };
}

fn findField(fs: []const Field, key: []const u8) ?Field {
    for (fs) |f| if (std.mem.eql(u8, f.key, key)) return f;
    return null;
}

fn fieldValue(ar: std.mem.Allocator, text: []const u8, key: []const u8) ?[]const u8 {
    const fs = fields(ar, text) catch return null;
    const f = findField(fs, key) orelse return null;
    return text[f.off..][0..f.len];
}

// ---------------------------------------------------------------- write (round trip)

/// A copy of `base` with `value` (already in the finding's unit) written at the finding's
/// location, containers re-wrapped. Uses nothing but `f` and the blob.
pub fn write(ar: std.mem.Allocator, base: []const u8, f: Finding, value: f64) ![]u8 {
    const t = try unwrap(ar, base);
    const li = t.find(f.leaf) orelse return error.NoSuchLeaf;
    const L = t.leaves[li];
    var nb: []u8 = undefined;
    switch (f.where) {
        .binary => |w| {
            nb = try ar.dupe(u8, L.bytes);
            if (w.offset + w.enc.size() > nb.len) return error.OutOfRange;
            w.enc.encode(value, nb[w.offset..][0..w.enc.size()]);
        },
        .text => |w| {
            const fs = try fields(ar, L.bytes);
            const fd = findField(fs, w.key) orelse return error.NoSuchKey;
            var txt: std.ArrayList(u8) = .empty;
            if (w.boolean) {
                try txt.appendSlice(ar, if (value >= 0.5) "true" else "false");
            } else if (w.decimals) |d| {
                try txt.print(ar, "{d:.[1]}", .{ value, d });
            } else try txt.print(ar, "{d}", .{@as(i64, @intFromFloat(@round(value)))});
            nb = try std.mem.concat(ar, u8, &.{ L.bytes[0..fd.off], txt.items, L.bytes[fd.off + fd.len ..] });
        },
        else => return error.NotLocated,
    }
    // re-wrap up to the root
    var cur = li;
    var bytes: []const u8 = nb;
    while (t.leaves[cur].parent) |pi| {
        const P = t.leaves[pi];
        const e = t.leaves[cur].embed;
        bytes = switch (e) {
            .root => unreachable,
            .raw => |r| blk: {
                if (bytes.len != r.len) return error.LengthChanged;
                const o = try ar.dupe(u8, P.bytes);
                @memcpy(o[r.off..][0..r.len], bytes);
                break :blk o;
            },
            .std_b64 => |r| try std.mem.concat(ar, u8, &.{ P.bytes[0..r.off], try stdBase64(ar, bytes), P.bytes[r.off + r.len ..] }),
            .juce_b64 => |r| try std.mem.concat(ar, u8, &.{ P.bytes[0..r.off], try juceBase64(ar, bytes), P.bytes[r.off + r.len ..] }),
            .vc2 => blk: {
                const old_n = std.mem.readInt(u32, P.bytes[4..8], .little);
                var hdr: [8]u8 = undefined;
                @memcpy(hdr[0..4], "VC2!");
                std.mem.writeInt(u32, hdr[4..8], @intCast(bytes.len), .little);
                break :blk try std.mem.concat(ar, u8, &.{ &hdr, bytes, P.bytes[8 + old_n ..] });
            },
        };
        cur = pi;
    }
    return @constCast(bytes);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn le64(ar: std.mem.Allocator, v: f64) ![]u8 {
    const b = try ar.alloc(u8, 12);
    @memcpy(b[0..4], "TDTP");
    std.mem.writeInt(u64, b[4..12], @bitCast(v), .little);
    return b;
}

test "binary: float64 LE in plain units after a 4-byte tag (the CLAP test plug-in's layout)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const m: ParamMeta = .{ .plain_min = 0, .plain_max = 2 };
    const base = try le64(ar, 1.0);
    var ss: [4]Sample = undefined;
    for (&ss, [_]f64{ 0.5, 0, 0.25, 1 }) |*s, v| s.* = .{ .norm = v, .blob = try le64(ar, v * 2) };
    const f = try infer(ar, base, &ss, m, null);
    try testing.expectEqual(Confidence.high, f.confidence);
    try testing.expectEqual(Unit.plain, f.unit);
    try testing.expectEqual(@as(usize, 4), f.where.binary.offset);
    try testing.expectEqual(Enc.f64le, f.where.binary.enc);
    const t = try unwrap(ar, base);
    try testing.expect(t.containers[0].len > 0); // "TDTP" tag reported
    const w = try write(ar, base, f, 0.6);
    try testing.expectEqual(@as(f64, 0.6), @as(f64, @bitCast(std.mem.readInt(u64, w[4..12], .little))));
}

fn auPlist(ar: std.mem.Allocator, v: f32) ![]u8 {
    // ClassInfo-like: global scope, two params (id, f32 BE)
    var data: [20]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], 0, .big);
    std.mem.writeInt(u32, data[4..8], 2, .big);
    std.mem.writeInt(u32, data[8..12], 7, .big);
    std.mem.writeInt(u32, data[12..16], @bitCast(v), .big);
    std.mem.writeInt(u32, data[16..20], 0x12345678, .big);
    return std.fmt.allocPrint(ar, "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>data</key><data>\n\t{s}\n\t</data><key>version</key><integer>0</integer></dict></plist>", .{try stdBase64(ar, &data)});
}

test "XML plist <data>: float32 BE in plain units, written back through base64" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const m: ParamMeta = .{ .plain_min = 0, .plain_max = 10 };
    const base = try auPlist(ar, 5);
    var ss: [3]Sample = undefined;
    for (&ss, [_]f64{ 0.5, 0.1, 0.9 }) |*s, v| s.* = .{ .norm = v, .blob = try auPlist(ar, @floatCast(v * 10)) };
    const f = try infer(ar, base, &ss, m, null);
    try testing.expectEqualStrings("/plist:data", f.leaf);
    try testing.expectEqual(Enc.f32be, f.where.binary.enc);
    try testing.expectEqual(@as(usize, 12), f.where.binary.offset);
    try testing.expectEqual(Unit.plain, f.unit);
    const w = try write(ar, base, f, 3);
    const t = try unwrap(ar, w);
    const d = t.leaves[t.find("/plist:data").?].bytes;
    try testing.expectEqual(@as(f32, 3), @as(f32, @bitCast(std.mem.readInt(u32, d[12..16], .big))));
}

fn juceXml(ar: std.mem.Allocator, gain: []const u8, mode: []const u8) ![]u8 {
    const xml = try std.fmt.allocPrint(ar, "<?xml version=\"1.0\"?>\n<STATE><PARAM id=\"gain\" value=\"{s}\"/><PARAM id=\"mode\" value=\"{s}\"/></STATE>", .{ gain, mode });
    var hdr: [8]u8 = undefined;
    @memcpy(hdr[0..4], "VC2!");
    std.mem.writeInt(u32, hdr[4..8], @intCast(xml.len), .little);
    const comp = try std.mem.concat(ar, u8, &.{ &hdr, xml, "\x00JUCEPrivateData" });
    // inside JUCE's VST3PluginState, as our host returns a VST3's state
    const inner = try std.fmt.allocPrint(ar, "<?xml version=\"1.0\" encoding=\"UTF-8\"?> <VST3PluginState><IComponent>{s}</IComponent></VST3PluginState>", .{try juceBase64(ar, comp)});
    std.mem.writeInt(u32, hdr[4..8], @intCast(inner.len), .little);
    return std.mem.concat(ar, u8, &.{ &hdr, inner, "\x00" });
}

test "VST3 via JUCE: VC2! → VST3PluginState → IComponent → VC2! → XML attribute" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const m: ParamMeta = .{ .steps = 3 };
    const base = try juceXml(ar, "0.5", "0");
    var ss: [3]Sample = undefined;
    for (&ss, [_][]const u8{ "1", "2", "3" }) |*s, mv| s.* = .{ .norm = (std.fmt.parseFloat(f64, mv) catch 0) / 3, .display = mv, .blob = try juceXml(ar, "0.5", mv) };
    const f = try infer(ar, base, &ss, m, null);
    try testing.expectEqualStrings("/juce-xml/IComponent/juce-xml", f.leaf);
    try testing.expectEqualStrings("id=\"mode\"@value", f.where.text.key);
    try testing.expectEqual(Unit.step, f.unit);
    const t0 = try unwrap(ar, base);
    try testing.expect(t0.containers.len >= 3);
    const w = try write(ar, base, f, 2);
    const t = try unwrap(ar, w);
    const x = t.leaves[t.find("/juce-xml/IComponent/juce-xml").?].bytes;
    try testing.expect(std.mem.indexOf(u8, x, "id=\"mode\" value=\"2\"") != null);
    // the trailing JUCEPrivateData survives the re-wrap
    try testing.expect(std.mem.indexOf(u8, t.leaves[t.find("/juce-xml/IComponent").?].bytes, "JUCEPrivateData") != null);
}

test "JSON text in normalised units, and the display number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const fs = try fields(ar, "{\"cutoff\": 0.250, \"name\": \"x\", \"cutoff\": 3}");
    try testing.expectEqual(@as(usize, 3), fs.len);
    try testing.expectEqualStrings("json:cutoff#2", fs[2].key);
    try testing.expectEqual(@as(?f64, -6.5), displayNumber("-6.5 dB"));
    try testing.expectEqual(@as(?f64, 250), displayNumber("250 ms"));
    try testing.expectEqual(@as(?f64, null), displayNumber("Off"));
}

test "a parameter that changes nothing in the blob is reported as such" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const base = try le64(ar, 1);
    const ss = [_]Sample{ .{ .norm = 0, .blob = base }, .{ .norm = 1, .blob = base } };
    const f = try infer(ar, base, &ss, .{}, null);
    try testing.expectEqual(Confidence.none, f.confidence);
}
