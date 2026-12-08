//! AAF stored format: an object graph ⇄ a Compound File (`cfb.zig`).
//!
//! From the AMWA AAF Stored Format Specification v1.0.1 and the AAF Object Specification v1.1
//! (property local ids, stored forms), checked against the behaviour of pyaaf2 (MIT) as a
//! reference only; no code taken from it (A55, D2/D25).
//!
//! Every AAF object is a CFB storage whose CLSID is the object's class AUID and which holds a
//! `properties` stream:
//!
//!   u8 byte order ('L' = 0x4C little-endian), u8 format version (0x20), u16 entry count,
//!   entries × { u16 pid, u16 stored form, u16 length }, then the values in entry order.
//!
//! Values by stored form:
//!   data            the property's bytes (little-endian)
//!   strong ref      UTF-16LE name of the child storage, NUL-terminated
//!   strong vector   UTF-16LE collection name; elements are storages "<name>{<hex key>}", the
//!                   order is in the stream "<name> index":
//!                   u32 count, u32 first free key, u32 last free key, count × u32 local key
//!   strong set      as a vector, the index carries the key of each element:
//!                   u32 count, u32 first free key, u32 last free key, u16 key pid, u8 key size,
//!                   count × { u32 local key, u32 reference count, key bytes }
//!   weak ref        u16 tag (index into the file's referenced-property paths), u16 key pid,
//!                   u8 key size, key bytes
//!   data stream     u8 byte order (0x55 = unspecified), then the UTF-16LE name of a stream in
//!                   the same storage
//!   weak vector/set u16LE-name of an index stream: u32 count, u16 tag, u16 key pid, u8 key size,
//!                   count × key bytes
//!
//! The root storage holds the Root object (MetaDictionary pid 1, Header pid 2) and the stream
//! `referenced properties`: u8 byte order, u16 path count, u32 total pid count, then the paths,
//! each a run of u16 pids ending in 0. A weak ref's tag picks the path of the set it points into
//! (e.g. Header→Dictionary→DataDefinitions), its key selects the element.
const std = @import("std");
const cfb = @import("cfb.zig");

pub const Error = error{ NotAaf, BadAaf, OutOfMemory, NameTooLong, DuplicateName, Corrupt, NotCompoundFile };

// ------------------------------------------------------------------------------- identifiers

/// An AUID as stored: Data1 (u32), Data2 (u16), Data3 (u16) little-endian, then Data4 bytes.
pub const Auid = [16]u8;

pub fn auid(d1: u32, d2: u16, d3: u16, d4: [8]u8) Auid {
    var a: Auid = undefined;
    std.mem.writeInt(u32, a[0..4], d1, .little);
    std.mem.writeInt(u16, a[4..6], d2, .little);
    std.mem.writeInt(u16, a[6..8], d3, .little);
    @memcpy(a[8..16], &d4);
    return a;
}

/// "urn:uuid"-style text for dumps: 8-4-4-4-12 hex of the logical value.
pub fn fmtAuid(a: Auid, buf: *[36]u8) []const u8 {
    const d1 = std.mem.readInt(u32, a[0..4], .little);
    const d2 = std.mem.readInt(u16, a[4..6], .little);
    const d3 = std.mem.readInt(u16, a[6..8], .little);
    return std.fmt.bufPrint(buf, "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ d1, d2, d3, a[8], a[9], a[10], a[11], a[12], a[13], a[14], a[15] }) catch unreachable;
}

/// AAF class ids of the baseline classes are SMPTE labels 06.0E.2B.34.02.06.01.01.0D.01.01.01.
/// 01.01.<n>.00 stored as AUID {0x0D010101, 0x0101, n << 8, 06 0E 2B 34 02 06 01 01}.
pub fn classId(n: u8) Auid {
    return auid(0x0D010101, 0x0101, @as(u16, n) << 8, .{ 0x06, 0x0E, 0x2B, 0x34, 0x02, 0x06, 0x01, 0x01 });
}

pub const SF = struct {
    pub const data: u16 = 0x82;
    pub const data_stream: u16 = 0x42;
    pub const strong: u16 = 0x22;
    pub const strong_vector: u16 = 0x32;
    pub const strong_set: u16 = 0x3A;
    pub const weak: u16 = 0x02;
    pub const weak_vector: u16 = 0x12;
    pub const weak_set: u16 = 0x1A;
};

// ------------------------------------------------------------------------------- object graph

pub const Weak = struct {
    /// Path of the target set, e.g. &.{ 0x0002, 0x3B04, 0x2605 } (Header → Dictionary →
    /// DataDefinitions). The writer turns it into a tag, the reader back into the path.
    path: []const u16,
    key_pid: u16,
    key: []const u8,
};

pub const Value = union(enum) {
    data: []const u8,
    strong: *Obj,
    vector: []const *Obj,
    /// Elements keyed by the data property `key_pid` (`key_size` bytes) of each element.
    set: struct {
        key_pid: u16,
        key_size: u8,
        items: []const *Obj,
        /// Data property of each element that holds its key; 0 = `key_pid`. (OperationGroup
        /// Parameters are a set keyed as 0x1B01 by the element's Definition 0x4C01, as files from
        /// Avid tools store them; pyaaf2 does the same.)
        key_src: u16 = 0,
    },
    weak: Weak,
    weak_vector: []const Weak,
    stream: []const u8,
    /// A stored form this layer does not interpret (kept so a dump can show it).
    other: struct { form: u16, bytes: []const u8 },
};

pub const Prop = struct { pid: u16, value: Value };

pub const Obj = struct {
    class: Auid,
    props: std.ArrayList(Prop) = .empty,

    pub fn get(o: *const Obj, pid: u16) ?Value {
        for (o.props.items) |p| if (p.pid == pid) return p.value;
        return null;
    }
    pub fn data(o: *const Obj, pid: u16) ?[]const u8 {
        const v = o.get(pid) orelse return null;
        return if (v == .data) v.data else null;
    }
    pub fn strong(o: *const Obj, pid: u16) ?*Obj {
        const v = o.get(pid) orelse return null;
        return if (v == .strong) v.strong else null;
    }
    pub fn items(o: *const Obj, pid: u16) []const *Obj {
        const v = o.get(pid) orelse return &.{};
        return switch (v) {
            .vector => |x| x,
            .set => |s| s.items,
            else => &.{},
        };
    }
    pub fn weak(o: *const Obj, pid: u16) ?Weak {
        const v = o.get(pid) orelse return null;
        return if (v == .weak) v.weak else null;
    }
    pub fn isA(o: *const Obj, c: Auid) bool {
        return std.mem.eql(u8, &o.class, &c);
    }
};

/// Builds objects in an arena (`Graph.arena`); everything is freed together.
pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    root: *Obj,

    pub fn init(gpa: std.mem.Allocator, root_class: Auid) Error!Graph {
        var g: Graph = .{ .arena = std.heap.ArenaAllocator.init(gpa), .root = undefined };
        errdefer g.arena.deinit();
        g.root = try g.new(root_class);
        return g;
    }
    pub fn deinit(g: *Graph) void {
        g.arena.deinit();
    }
    pub fn alloc(g: *Graph) std.mem.Allocator {
        return g.arena.allocator();
    }
    pub fn new(g: *Graph, class: Auid) Error!*Obj {
        const o = try g.alloc().create(Obj);
        o.* = .{ .class = class };
        return o;
    }
    pub fn set(g: *Graph, o: *Obj, pid: u16, v: Value) Error!void {
        for (o.props.items) |*p| if (p.pid == pid) {
            p.value = v;
            return;
        };
        try o.props.append(g.alloc(), .{ .pid = pid, .value = v });
    }
    // typed setters (little-endian data)
    pub fn setBytes(g: *Graph, o: *Obj, pid: u16, b: []const u8) Error!void {
        try g.set(o, pid, .{ .data = try g.alloc().dupe(u8, b) });
    }
    pub fn setInt(g: *Graph, o: *Obj, pid: u16, comptime T: type, v: T) Error!void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try g.setBytes(o, pid, &b);
    }
    pub fn setRational(g: *Graph, o: *Obj, pid: u16, num: i32, den: i32) Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(i32, b[0..4], num, .little);
        std.mem.writeInt(i32, b[4..8], den, .little);
        try g.setBytes(o, pid, &b);
    }
    /// AAF String: UTF-16LE, NUL-terminated.
    pub fn setString(g: *Graph, o: *Obj, pid: u16, s: []const u8) Error!void {
        try g.set(o, pid, .{ .data = try utf16z(g.alloc(), s) });
    }
};

pub fn utf16z(a: std.mem.Allocator, s: []const u8) Error![]u8 {
    var units: std.ArrayList(u16) = .empty;
    var it = (std.unicode.Utf8View.init(s) catch std.unicode.Utf8View.initUnchecked("?")).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            try units.append(a, @intCast(0xD800 + (v >> 10)));
            try units.append(a, @intCast(0xDC00 + (v & 0x3FF)));
        } else try units.append(a, @intCast(cp));
    }
    try units.append(a, 0);
    const out = try a.alloc(u8, units.items.len * 2);
    for (units.items, 0..) |u, k| std.mem.writeInt(u16, out[k * 2 ..][0..2], u, .little);
    return out;
}

/// UTF-16LE (optionally NUL-terminated) → UTF-8.
pub fn fromUtf16(a: std.mem.Allocator, b: []const u8) Error![]u8 {
    var n = b.len / 2;
    const units = try a.alloc(u16, n);
    for (units, 0..) |*u, k| u.* = std.mem.readInt(u16, b[k * 2 ..][0..2], .little);
    while (n > 0 and units[n - 1] == 0) n -= 1;
    for (units[0..n], 0..) |u, k| if (u == 0) {
        n = k;
        break;
    };
    var out: std.ArrayList(u8) = .empty;
    var it = std.unicode.Utf16LeIterator.init(units[0..n]);
    while (true) {
        const cp = it.nextCodepoint() catch 0xFFFD orelse break;
        var buf: [4]u8 = undefined;
        const l = std.unicode.utf8Encode(cp, &buf) catch 3;
        try out.appendSlice(a, if (l == 3 and cp == 0xFFFD) "\xEF\xBF\xBD" else buf[0..l]);
    }
    return out.toOwnedSlice(a);
}

// ------------------------------------------------------------------------------- writer

pub const WriteOptions = struct {
    /// CFB major version: 4 (4096-byte sectors, the usual AAF "4K" file) or 3 (512).
    version: u16 = 4,
    /// CLSID of the CFB root entry = the Root object's class.
    root_clsid: Auid,
    /// CLSID in the CFB header: the AAF file-kind signature (4K or 512-byte binary).
    header_clsid: Auid = @splat(0),
    /// Property names for storage names (pid → name); unknown pids get "p<hex>".
    names: *const fn (pid: u16) []const u8,
};

const Writer = struct {
    gpa: std.mem.Allocator,
    b: cfb.Builder,
    opts: WriteOptions,
    paths: std.ArrayList([]const u16) = .empty,
    scratch: std.heap.ArenaAllocator,

    fn tagOf(w: *Writer, path: []const u16) Error!u16 {
        for (w.paths.items, 0..) |p, k| if (std.mem.eql(u16, p, path)) return @intCast(k);
        try w.paths.append(w.scratch.allocator(), path);
        return @intCast(w.paths.items.len - 1);
    }

    /// "<Name>-<pid hex>" in at most `size - 1` characters (31 for a child storage or stream,
    /// 21 for a collection, leaving room for "{key}" and " index"); a long name keeps its head
    /// and tail around a '-' (the scheme pyaaf2 uses, so names match files it writes).
    fn mangle(w: *Writer, pid: u16, size: usize) Error![]const u8 {
        const a = w.scratch.allocator();
        var hex_buf: [8]u8 = undefined;
        const hex = std.fmt.bufPrint(&hex_buf, "{x}", .{pid}) catch unreachable;
        var nb: [8]u8 = undefined;
        var name = w.opts.names(pid);
        if (name.len == 0) name = std.fmt.bufPrint(&nb, "p{x}", .{pid}) catch unreachable;
        const max = size - hex.len - 2;
        var sq: [32]u8 = undefined;
        if (name.len > max) {
            const half = max / 2;
            for (0..max) |i| sq[i] = if (i < half) name[i] else if (i == half) '-' else name[name.len - (max - i)];
            name = sq[0..max];
        }
        return std.fmt.allocPrint(a, "{s}-{s}", .{ name, hex });
    }

    fn writeObj(w: *Writer, storage: u32, o: *const Obj) Error!void {
        const a = w.scratch.allocator();
        var head: std.ArrayList(u8) = .empty;
        var vals: std.ArrayList(u8) = .empty;
        try head.appendSlice(a, &.{ 0x4C, 0x20 });
        try appendInt(a, &head, u16, @intCast(o.props.items.len));
        for (o.props.items) |p| {
            const start = vals.items.len;
            var form: u16 = SF.data;
            switch (p.value) {
                .data => |d| try vals.appendSlice(a, d),
                .other => |x| {
                    form = x.form;
                    try vals.appendSlice(a, x.bytes);
                },
                .strong => |child| {
                    form = SF.strong;
                    const nm = try w.mangle(p.pid, 32);
                    try vals.appendSlice(a, try utf16z(a, nm));
                    const st = try w.b.addStorage(storage, nm, child.class);
                    try w.writeObj(st, child);
                },
                .vector => |list| {
                    form = SF.strong_vector;
                    const nm = try w.mangle(p.pid, 22);
                    try vals.appendSlice(a, try utf16z(a, nm));
                    var idx: std.ArrayList(u8) = .empty;
                    try appendInt(a, &idx, u32, @intCast(list.len));
                    try appendInt(a, &idx, u32, @intCast(list.len));
                    try appendInt(a, &idx, u32, 0xFFFF_FFFF);
                    for (list, 0..) |child, k| {
                        try appendInt(a, &idx, u32, @intCast(k));
                        const en = try std.fmt.allocPrint(a, "{s}{{{x}}}", .{ nm, k });
                        const st = try w.b.addStorage(storage, en, child.class);
                        try w.writeObj(st, child);
                    }
                    _ = try w.b.addStream(storage, try std.fmt.allocPrint(a, "{s} index", .{nm}), idx.items);
                },
                .set => |s| {
                    form = SF.strong_set;
                    const nm = try w.mangle(p.pid, 22);
                    try vals.appendSlice(a, try utf16z(a, nm));
                    var idx: std.ArrayList(u8) = .empty;
                    try appendInt(a, &idx, u32, @intCast(s.items.len));
                    try appendInt(a, &idx, u32, @intCast(s.items.len));
                    try appendInt(a, &idx, u32, 0xFFFF_FFFF);
                    try appendInt(a, &idx, u16, s.key_pid);
                    try idx.append(a, s.key_size);
                    for (s.items, 0..) |child, k| {
                        const key = child.data(if (s.key_src != 0) s.key_src else s.key_pid) orelse return error.BadAaf;
                        if (key.len != s.key_size) return error.BadAaf;
                        try appendInt(a, &idx, u32, @intCast(k));
                        try appendInt(a, &idx, u32, 1);
                        try idx.appendSlice(a, key);
                        const en = try std.fmt.allocPrint(a, "{s}{{{x}}}", .{ nm, k });
                        const st = try w.b.addStorage(storage, en, child.class);
                        try w.writeObj(st, child);
                    }
                    _ = try w.b.addStream(storage, try std.fmt.allocPrint(a, "{s} index", .{nm}), idx.items);
                },
                .weak => |r| {
                    form = SF.weak;
                    try w.appendWeak(&vals, r);
                },
                .weak_vector => |list| {
                    form = SF.weak_vector;
                    const nm = try w.mangle(p.pid, 22);
                    try vals.appendSlice(a, try utf16z(a, nm));
                    var idx: std.ArrayList(u8) = .empty;
                    try appendInt(a, &idx, u32, @intCast(list.len));
                    const first: Weak = if (list.len > 0) list[0] else .{ .path = &.{}, .key_pid = 0, .key = &.{} };
                    try appendInt(a, &idx, u16, if (list.len > 0) try w.tagOf(first.path) else 0);
                    try appendInt(a, &idx, u16, first.key_pid);
                    try idx.append(a, @intCast(first.key.len));
                    for (list) |r| {
                        if (r.key.len != first.key.len or r.key_pid != first.key_pid) return error.BadAaf;
                        try idx.appendSlice(a, r.key);
                    }
                    _ = try w.b.addStream(storage, try std.fmt.allocPrint(a, "{s} index", .{nm}), idx.items);
                },
                .stream => |bytes| {
                    form = SF.data_stream;
                    const nm = try w.mangle(p.pid, 32);
                    try vals.append(a, 0x55); // byte order "unspecified" (raw essence)
                    try vals.appendSlice(a, try utf16z(a, nm));
                    _ = try w.b.addStream(storage, nm, bytes);
                },
            }
            const len = vals.items.len - start;
            if (len > 0xFFFF) return error.BadAaf;
            try appendInt(a, &head, u16, p.pid);
            try appendInt(a, &head, u16, form);
            try appendInt(a, &head, u16, @intCast(len));
        }
        try head.appendSlice(a, vals.items);
        _ = try w.b.addStream(storage, "properties", head.items);
    }

    fn appendWeak(w: *Writer, out: *std.ArrayList(u8), r: Weak) Error!void {
        const a = w.scratch.allocator();
        try appendInt(a, out, u16, try w.tagOf(r.path));
        try appendInt(a, out, u16, r.key_pid);
        try out.append(a, @intCast(r.key.len));
        try out.appendSlice(a, r.key);
    }
};

fn appendInt(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) Error!void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    try out.appendSlice(a, &b);
}

/// Serialise the graph rooted at `g.root` (the Root object) into a compound file.
pub fn write(gpa: std.mem.Allocator, g: *const Graph, opts: WriteOptions) Error![]u8 {
    var w: Writer = .{ .gpa = gpa, .b = try cfb.Builder.initKind(gpa, opts.root_clsid, opts.header_clsid), .opts = opts, .scratch = std.heap.ArenaAllocator.init(gpa) };
    defer w.b.deinit();
    defer w.scratch.deinit();
    try w.writeObj(cfb.Builder.root, g.root);
    // referenced properties
    const a = w.scratch.allocator();
    var rp: std.ArrayList(u8) = .empty;
    var total: u32 = 0;
    for (w.paths.items) |p| total += @intCast(p.len + 1);
    try rp.append(a, 0x4C);
    try appendInt(a, &rp, u16, @intCast(w.paths.items.len));
    try appendInt(a, &rp, u32, total);
    for (w.paths.items) |p| {
        for (p) |pid| try appendInt(a, &rp, u16, pid);
        try appendInt(a, &rp, u16, 0);
    }
    _ = try w.b.addStream(cfb.Builder.root, "referenced properties", rp.items);
    return w.b.finish(gpa, opts.version);
}

// ------------------------------------------------------------------------------- reader

pub const ReadOptions = struct {
    /// Read SF_DATA_STREAM contents (embedded media). Off → `.stream` holds an empty slice.
    streams: bool = true,
    max_objects: usize = 2_000_000,
};

pub const Read = struct {
    graph: Graph,
    root_clsid: Auid,
    header_clsid: Auid,
    sector_size: u32,
    /// Problems that did not stop the read (one line each).
    warnings: std.ArrayList([]const u8) = .empty,
};

const Reader = struct {
    r: *const cfb.Reader,
    g: *Graph,
    paths: [][]const u16,
    opts: ReadOptions,
    count: usize = 0,
    warnings: *std.ArrayList([]const u8),

    fn warn(rd: *Reader, comptime f: []const u8, args: anytype) void {
        if (rd.warnings.items.len > 200) return;
        const s = std.fmt.allocPrint(rd.g.alloc(), f, args) catch return;
        rd.warnings.append(rd.g.alloc(), s) catch {};
    }

    fn readObj(rd: *Reader, storage: u32, depth: u32) Error!*Obj {
        rd.count += 1;
        if (rd.count > rd.opts.max_objects or depth > 200) return error.BadAaf;
        const a = rd.g.alloc();
        const o = try rd.g.new(rd.r.entries[storage].clsid);
        const ps = rd.r.find(storage, "properties") orelse return o;
        const bytes = try rd.r.streamData(a, ps);
        if (bytes.len < 4) return error.BadAaf;
        if (bytes[0] != 0x4C) return error.BadAaf; // big-endian files ('B') are not supported
        const n = std.mem.readInt(u16, bytes[2..4], .little);
        if (4 + @as(usize, n) * 6 > bytes.len) return error.BadAaf;
        var off: usize = 4 + @as(usize, n) * 6;
        try o.props.ensureTotalCapacity(a, n);
        for (0..n) |k| {
            const e = bytes[4 + k * 6 ..][0..6];
            const pid = std.mem.readInt(u16, e[0..2], .little);
            const form = std.mem.readInt(u16, e[2..4], .little);
            const len = std.mem.readInt(u16, e[4..6], .little);
            if (off + len > bytes.len) return error.BadAaf;
            const v = bytes[off..][0..len];
            off += len;
            const value: Value = switch (form) {
                SF.data => .{ .data = v },
                SF.strong => blk: {
                    const nm = try fromUtf16(a, v);
                    const child = rd.r.find(storage, nm) orelse {
                        rd.warn("missing storage {s}", .{nm});
                        continue;
                    };
                    break :blk .{ .strong = try rd.readObj(child, depth + 1) };
                },
                SF.strong_vector, SF.strong_set => blk: {
                    const nm = try fromUtf16(a, v);
                    const ix_name = try std.fmt.allocPrint(a, "{s} index", .{nm});
                    const ixs = rd.r.find(storage, ix_name) orelse {
                        rd.warn("missing index {s}", .{ix_name});
                        continue;
                    };
                    const ix = try rd.r.streamData(a, ixs);
                    if (ix.len < 12) return error.BadAaf;
                    const cnt = std.mem.readInt(u32, ix[0..4], .little);
                    var list: std.ArrayList(*Obj) = .empty;
                    var pos: usize = 12;
                    var key_pid: u16 = 0;
                    var key_size: u8 = 0;
                    if (form == SF.strong_set) {
                        if (ix.len < 15) return error.BadAaf;
                        key_pid = std.mem.readInt(u16, ix[12..14], .little);
                        key_size = ix[14];
                        pos = 15;
                    }
                    const stride: usize = if (form == SF.strong_set) 8 + @as(usize, key_size) else 4;
                    if (pos + @as(usize, cnt) * stride > ix.len) return error.BadAaf;
                    for (0..cnt) |i| {
                        const key = std.mem.readInt(u32, ix[pos + i * stride ..][0..4], .little);
                        const en = try std.fmt.allocPrint(a, "{s}{{{x}}}", .{ nm, key });
                        const child = rd.r.find(storage, en) orelse {
                            rd.warn("missing element {s}", .{en});
                            continue;
                        };
                        try list.append(a, try rd.readObj(child, depth + 1));
                    }
                    // OperationGroup Parameters: a set keyed as 0x1B01 by each Parameter's
                    // Definition (0x4C01), as Avid tools and pyaaf2 store it
                    var key_src: u16 = 0;
                    if (list.items.len > 0 and list.items[0].data(key_pid) == null and list.items[0].data(0x4C01) != null) key_src = 0x4C01;
                    break :blk if (form == SF.strong_set)
                        .{ .set = .{ .key_pid = key_pid, .key_size = key_size, .items = list.items, .key_src = key_src } }
                    else
                        .{ .vector = list.items };
                },
                SF.weak => blk: {
                    const r = rd.parseWeak(v) orelse {
                        rd.warn("bad weak reference pid {x}", .{pid});
                        continue;
                    };
                    break :blk .{ .weak = r };
                },
                SF.weak_vector, SF.weak_set => blk: {
                    const nm = try fromUtf16(a, v);
                    const ixs = rd.r.find(storage, try std.fmt.allocPrint(a, "{s} index", .{nm})) orelse {
                        rd.warn("missing weak index {s}", .{nm});
                        continue;
                    };
                    const ix = try rd.r.streamData(a, ixs);
                    if (ix.len < 9) return error.BadAaf;
                    const cnt = std.mem.readInt(u32, ix[0..4], .little);
                    const tag = std.mem.readInt(u16, ix[4..6], .little);
                    const kp = std.mem.readInt(u16, ix[6..8], .little);
                    const ks: usize = ix[8];
                    if (9 + @as(usize, cnt) * ks > ix.len) return error.BadAaf;
                    const list = try a.alloc(Weak, cnt);
                    const path: []const u16 = if (tag < rd.paths.len) rd.paths[tag] else &.{};
                    for (list, 0..) |*r, i| r.* = .{ .path = path, .key_pid = kp, .key = ix[9 + i * ks ..][0..ks] };
                    break :blk .{ .weak_vector = list };
                },
                SF.data_stream => blk: {
                    if (v.len < 3) return error.BadAaf;
                    const nm = try fromUtf16(a, v[1..]);
                    if (!rd.opts.streams) break :blk .{ .stream = &.{} };
                    const s = rd.r.find(storage, nm) orelse {
                        rd.warn("missing stream {s}", .{nm});
                        continue;
                    };
                    break :blk .{ .stream = try rd.r.streamData(a, s) };
                },
                else => .{ .other = .{ .form = form, .bytes = v } },
            };
            o.props.appendAssumeCapacity(.{ .pid = pid, .value = value });
        }
        return o;
    }

    fn parseWeak(rd: *Reader, v: []const u8) ?Weak {
        if (v.len < 5) return null;
        const tag = std.mem.readInt(u16, v[0..2], .little);
        const key_pid = std.mem.readInt(u16, v[2..4], .little);
        const ks = v[4];
        if (5 + @as(usize, ks) > v.len) return null;
        const path: []const u16 = if (tag < rd.paths.len) rd.paths[tag] else &.{};
        return .{ .path = path, .key_pid = key_pid, .key = v[5..][0..ks] };
    }
};

/// Parse an AAF file held in memory. `Read.graph.root` is the Root object.
pub fn read(gpa: std.mem.Allocator, bytes: []const u8, opts: ReadOptions) Error!Read {
    var r = cfb.Reader.init(gpa, bytes) catch |e| return if (e == error.NotCompoundFile) error.NotAaf else e;
    defer r.deinit();
    var out: Read = .{ .graph = try Graph.init(gpa, r.entries[0].clsid), 
        .root_clsid = r.entries[0].clsid,
        .header_clsid = r.header_clsid,
        .sector_size = r.sector_size };
    errdefer out.graph.deinit();
    const a = out.graph.alloc();
    // referenced property paths
    var paths: std.ArrayList([]const u16) = .empty;
    if (r.find(0, "referenced properties")) |rpi| {
        const rp = try r.streamData(a, rpi);
        if (rp.len >= 7) {
            const np = std.mem.readInt(u16, rp[1..3], .little);
            var pos: usize = 7;
            var cur: std.ArrayList(u16) = .empty;
            while (pos + 2 <= rp.len and paths.items.len < np) : (pos += 2) {
                const pid = std.mem.readInt(u16, rp[pos..][0..2], .little);
                if (pid == 0) {
                    try paths.append(a, try cur.toOwnedSlice(a));
                } else try cur.append(a, pid);
            }
        }
    }
    var rd: Reader = .{ .r = &r, .g = &out.graph, .paths = paths.items, .opts = opts, .warnings = &out.warnings };
    const root = try rd.readObj(0, 0);
    out.graph.root = root;
    if (root.strong(0x0002) == null) return error.NotAaf;
    return out;
}

// ------------------------------------------------------------------------------- tests

const testing = std.testing;

fn testNames(pid: u16) []const u8 {
    return switch (pid) {
        0x0001 => "MetaDictionary",
        0x0002 => "Header",
        0x1901 => "Mobs",
        0x2702 => "Data",
        else => "",
    };
}

test "aaf_store: graph round trip (data, strong, vector, set, weak, stream)" {
    const gpa = testing.allocator;
    var g = try Graph.init(gpa, auid(1, 2, 3, .{ 4, 5, 6, 7, 8, 9, 10, 11 }));
    defer g.deinit();
    const header = try g.new(classId(0x2F));
    try g.set(g.root, 0x0002, .{ .strong = header });
    try g.setInt(header, 0x3B01, i16, 0x4949);
    try g.setString(header, 0x4402, "Gäste ✓ 🎵");
    var mobs: [3]*Obj = undefined;
    for (&mobs, 0..) |*m, k| {
        m.* = try g.new(classId(0x36));
        var id: [32]u8 = @splat(@intCast(k + 1));
        try g.setBytes(m.*, 0x4401, &id);
        try g.set(m.*, 0x0201, .{ .weak = .{ .path = &.{ 0x0002, 0x3B04, 0x2605 }, .key_pid = 0x1B01, .key = &classId(0x1B) } });
    }
    try g.set(header, 0x1901, .{ .set = .{ .key_pid = 0x4401, .key_size = 32, .items = &mobs } });
    const seq = try g.new(classId(0x0F));
    try g.set(header, 0x1001, .{ .vector = mobs[0..2] });
    try g.set(header, 0x3B03, .{ .strong = seq });
    const big = try gpa.alloc(u8, 10_000);
    defer gpa.free(big);
    for (big, 0..) |*x, k| x.* = @truncate(k);
    try g.set(seq, 0x2702, .{ .stream = big });

    for ([_]u16{ 3, 4 }) |ver| {
        const bytes = try write(gpa, &g, .{ .version = ver, .root_clsid = @splat(7), .names = testNames });
        defer gpa.free(bytes);
        var rd = try read(gpa, bytes, .{});
        defer rd.graph.deinit();
        try testing.expectEqual(@as(usize, 0), rd.warnings.items.len);
        const h = rd.graph.root.strong(0x0002).?;
        try testing.expect(h.isA(classId(0x2F)));
        try testing.expectEqual(@as(i16, 0x4949), std.mem.readInt(i16, h.data(0x3B01).?[0..2], .little));
        const s = try fromUtf16(rd.graph.alloc(), h.data(0x4402).?);
        try testing.expectEqualStrings("Gäste ✓ 🎵", s);
        const ms = h.items(0x1901);
        try testing.expectEqual(@as(usize, 3), ms.len);
        try testing.expectEqual(@as(u8, 3), ms[2].data(0x4401).?[0]);
        const wr = ms[1].weak(0x0201).?;
        try testing.expectEqualSlices(u16, &.{ 0x0002, 0x3B04, 0x2605 }, wr.path);
        try testing.expectEqualSlices(u8, &classId(0x1B), wr.key);
        try testing.expectEqual(@as(usize, 2), h.items(0x1001).len);
        try testing.expectEqualSlices(u8, big, h.strong(0x3B03).?.get(0x2702).?.stream);
    }
}
