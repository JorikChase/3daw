//! Compound File Binary ("structured storage") reader and writer, the container of AAF files.
//!
//! Written from the published specification [MS-CFB] (Microsoft Open Specifications, "Compound
//! File Binary File Format") and the AAF Low-Level Container Specification (AMWA), which uses
//! it unchanged. No code from other implementations.
//!
//! Model: a tree of storages (directories) and streams (byte strings). Every storage, the root
//! included, carries a 16-byte CLSID; AAF stores each object's class id there.
//!
//! Reader: the whole file in memory (`Reader.init(bytes)`), sector chains followed through the
//! FAT/DIFAT/mini FAT with cycle and range checks; corrupt files give `error.Corrupt`, never a
//! crash. Writer: `Builder` collects the tree, `finish` lays it out (v3 = 512-byte sectors or
//! v4 = 4096-byte sectors) with the mini stream for small streams, sibling trees built as valid
//! red-black trees ordered the way [MS-CFB] §2.6.4 requires.
//!
//! Not for the audio thread.
const std = @import("std");

pub const Error = error{ Corrupt, NotCompoundFile, OutOfMemory, NameTooLong, DuplicateName };

const signature = [8]u8{ 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1 };
pub const free_sect: u32 = 0xFFFF_FFFF;
pub const end_of_chain: u32 = 0xFFFF_FFFE;
pub const fat_sect: u32 = 0xFFFF_FFFD;
pub const dif_sect: u32 = 0xFFFF_FFFC;
pub const max_reg_sect: u32 = 0xFFFF_FFFA;
pub const no_stream: u32 = 0xFFFF_FFFF;
const mini_cutoff: u32 = 4096;
const mini_size: u32 = 64;
const dir_entry_size = 128;

pub const Kind = enum(u8) { unknown = 0, storage = 1, stream = 2, root = 5 };

/// One directory entry as stored. Names are converted to UTF-8 (at most 31 UTF-16 units).
pub const DirEntry = struct {
    name: []const u8,
    kind: Kind,
    red: bool,
    left: u32,
    right: u32,
    child: u32,
    clsid: [16]u8,
    start: u32,
    size: u64,
};

// ------------------------------------------------------------------------------------- names

/// [MS-CFB] 2.6.4: shorter names sort first; equal lengths compare code unit by code unit after
/// upper-casing. We upper-case ASCII and Latin-1 letters (the simple case mapping of the
/// characters AAF storage names use); other code units compare as they are.
fn upper(c: u16) u16 {
    if (c >= 'a' and c <= 'z') return c - 32;
    if (c >= 0xE0 and c <= 0xFE and c != 0xF7) return c - 32;
    return c;
}

pub fn compareNames(a: []const u16, b: []const u16) std.math.Order {
    if (a.len != b.len) return std.math.order(a.len, b.len);
    for (a, b) |x, y| {
        const o = std.math.order(upper(x), upper(y));
        if (o != .eq) return o;
    }
    return .eq;
}

/// UTF-8 → UTF-16 code units (native order), at most 31 units ([MS-CFB] 2.6.1).
fn toUtf16(gpa: std.mem.Allocator, s: []const u8) Error![]u16 {
    var buf: [128]u16 = undefined;
    if (s.len > 124) return error.NameTooLong;
    const n = std.unicode.utf8ToUtf16Le(&buf, s) catch return error.NameTooLong;
    if (n > 31) return error.NameTooLong;
    for (buf[0..n]) |*c| c.* = std.mem.littleToNative(u16, c.*);
    return gpa.dupe(u16, buf[0..n]);
}

fn utf16Of(buf: *[64]u16, s: []const u8) ?[]const u16 {
    if (s.len > 124) return null;
    var tmp: [128]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&tmp, s) catch return null;
    if (n > 64) return null;
    for (tmp[0..n], 0..) |c, k| buf[k] = std.mem.littleToNative(u16, c);
    return buf[0..n];
}

fn rd16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
fn w16(o: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, o[off..][0..2], v, .little);
}
fn w32(o: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, o[off..][0..4], v, .little);
}

// ------------------------------------------------------------------------------------- reader

pub const Reader = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    sector_size: u32,
    major: u16,
    fat: []u32,
    minifat: []u32,
    ministream: []u8,
    entries: []DirEntry,
    names: std.heap.ArenaAllocator,
    /// CLSID field of the header (AAF puts its file-kind signature there).
    header_clsid: [16]u8 = @splat(0),

    pub fn init(gpa: std.mem.Allocator, bytes: []const u8) Error!Reader {
        if (bytes.len < 512 or !std.mem.eql(u8, bytes[0..8], &signature)) return error.NotCompoundFile;
        const major = rd16(bytes, 0x1A);
        if (rd16(bytes, 0x1C) != 0xFFFE) return error.Corrupt;
        const shift = rd16(bytes, 0x1E);
        if (!((major == 3 and shift == 9) or (major == 4 and shift == 12))) return error.Corrupt;
        if (rd16(bytes, 0x20) != 6) return error.Corrupt;
        const ss: u32 = @as(u32, 1) << @intCast(shift);
        var r: Reader = .{
            .gpa = gpa,
            .bytes = bytes,
            .sector_size = ss,
            .major = major,
            .fat = &.{},
            .minifat = &.{},
            .ministream = &.{},
            .entries = &.{},
            .names = std.heap.ArenaAllocator.init(gpa),
        };
        errdefer r.deinit();
        r.header_clsid = bytes[8..24].*;
        const n_fat = rd32(bytes, 0x2C);
        const dir_start = rd32(bytes, 0x30);
        const minifat_start = rd32(bytes, 0x3C);
        const n_minifat = rd32(bytes, 0x40);
        var difat_sect = rd32(bytes, 0x44);
        const n_difat = rd32(bytes, 0x48);
        const n_sectors: u64 = (bytes.len + ss - 1) / ss;
        if (n_fat > n_sectors) return error.Corrupt;

        // DIFAT → the list of FAT sectors
        var fat_secs: std.ArrayList(u32) = .empty;
        defer fat_secs.deinit(gpa);
        var i: usize = 0;
        while (i < 109 and fat_secs.items.len < n_fat) : (i += 1) try fat_secs.append(gpa, rd32(bytes, 0x4C + i * 4));
        var guard: u32 = 0;
        while (fat_secs.items.len < n_fat) {
            if (difat_sect > max_reg_sect or guard > n_difat) return error.Corrupt;
            guard += 1;
            const sec = try r.sector(difat_sect);
            var k: usize = 0;
            while (k < ss / 4 - 1 and fat_secs.items.len < n_fat) : (k += 1) try fat_secs.append(gpa, rd32(sec, k * 4));
            difat_sect = rd32(sec, ss - 4);
        }
        r.fat = try gpa.alloc(u32, fat_secs.items.len * (ss / 4));
        for (fat_secs.items, 0..) |fs, n| {
            const sec = try r.sector(fs);
            for (0..ss / 4) |k| r.fat[n * (ss / 4) + k] = rd32(sec, k * 4);
        }
        // directory
        const dir = try r.chain(gpa, dir_start, null);
        defer gpa.free(dir);
        const n_entries = dir.len / dir_entry_size;
        if (n_entries == 0) return error.Corrupt;
        r.entries = try gpa.alloc(DirEntry, n_entries);
        const na = r.names.allocator();
        for (r.entries, 0..) |*e, n| {
            const d = dir[n * dir_entry_size ..][0..dir_entry_size];
            const nlen = rd16(d, 0x40);
            var units: [32]u16 = undefined;
            const cnt: usize = if (nlen >= 2 and nlen <= 64) nlen / 2 - 1 else 0;
            for (0..cnt) |k| units[k] = std.mem.nativeToLittle(u16, rd16(d, k * 2));
            e.* = .{
                .name = std.unicode.utf16LeToUtf8Alloc(na, units[0..cnt]) catch "",
                .kind = std.enums.fromInt(Kind, d[0x42]) orelse .unknown,
                .red = d[0x43] == 0,
                .left = rd32(d, 0x44),
                .right = rd32(d, 0x48),
                .child = rd32(d, 0x4C),
                .clsid = d[0x50..0x60].*,
                .start = rd32(d, 0x74),
                .size = std.mem.readInt(u64, d[0x78..0x80], .little),
            };
            if (major == 3) e.size &= 0xFFFF_FFFF; // v3: the high dword may hold garbage (2.6.3)
        }
        if (r.entries[0].kind != .root) return error.Corrupt;
        if (n_minifat > 0 and minifat_start <= max_reg_sect) {
            const mf = try r.chain(gpa, minifat_start, null);
            defer gpa.free(mf);
            r.minifat = try gpa.alloc(u32, mf.len / 4);
            for (r.minifat, 0..) |*v, k| v.* = rd32(mf, k * 4);
        }
        if (r.entries[0].start <= max_reg_sect and r.entries[0].size > 0)
            r.ministream = try r.chain(gpa, r.entries[0].start, r.entries[0].size);
        return r;
    }

    pub fn deinit(r: *Reader) void {
        r.gpa.free(r.fat);
        r.gpa.free(r.minifat);
        r.gpa.free(r.ministream);
        r.gpa.free(r.entries);
        r.names.deinit();
    }

    fn sector(r: *const Reader, n: u32) Error![]const u8 {
        if (n > max_reg_sect) return error.Corrupt;
        const off = (@as(u64, n) + 1) * r.sector_size;
        if (off >= r.bytes.len) return error.Corrupt;
        const end = @min(off + r.sector_size, r.bytes.len); // a short last sector is tolerated
        return r.bytes[@intCast(off)..@intCast(end)];
    }

    /// Concatenate a FAT chain (`limit` bytes, or the whole chain).
    fn chain(r: *const Reader, gpa: std.mem.Allocator, start: u32, limit: ?u64) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        if (limit) |l| if (l > r.bytes.len) return error.Corrupt;
        var s = start;
        var steps: usize = 0;
        while (s != end_of_chain) {
            if (s >= r.fat.len or steps > r.fat.len) return error.Corrupt;
            steps += 1;
            const sec = try r.sector(s);
            try out.appendSlice(gpa, sec);
            if (sec.len < r.sector_size) try out.appendNTimes(gpa, 0, r.sector_size - sec.len);
            if (limit) |l| if (out.items.len >= l) break;
            s = r.fat[s];
        }
        if (limit) |l| {
            if (out.items.len < l) return error.Corrupt;
            out.shrinkRetainingCapacity(@intCast(l));
        }
        return out.toOwnedSlice(gpa);
    }

    /// Contents of a stream entry (allocated with `gpa`).
    pub fn streamData(r: *const Reader, gpa: std.mem.Allocator, idx: u32) Error![]u8 {
        if (idx >= r.entries.len) return error.Corrupt;
        const e = r.entries[idx];
        if (e.kind != .stream) return error.Corrupt;
        if (e.size == 0) return gpa.alloc(u8, 0);
        if (e.size < mini_cutoff) {
            const out = try gpa.alloc(u8, @intCast(e.size));
            errdefer gpa.free(out);
            var s = e.start;
            var pos: usize = 0;
            var steps: usize = 0;
            while (pos < out.len) {
                if (s >= r.minifat.len or steps > r.minifat.len) return error.Corrupt;
                steps += 1;
                const off = @as(usize, s) * mini_size;
                if (off + mini_size > r.ministream.len) return error.Corrupt;
                const n = @min(mini_size, out.len - pos);
                @memcpy(out[pos..][0..n], r.ministream[off..][0..n]);
                pos += n;
                s = r.minifat[s];
            }
            return out;
        }
        return r.chain(gpa, e.start, e.size);
    }

    /// Children of a storage (in-order walk of its sibling tree). Caller frees.
    pub fn children(r: *const Reader, gpa: std.mem.Allocator, idx: u32) Error![]u32 {
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(gpa);
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(gpa);
        if (idx >= r.entries.len) return error.Corrupt;
        var cur = r.entries[idx].child;
        var steps: usize = 0;
        while (cur != no_stream or stack.items.len > 0) {
            while (cur != no_stream) {
                steps += 1;
                if (cur >= r.entries.len or steps > r.entries.len) return error.Corrupt;
                try stack.append(gpa, cur);
                cur = r.entries[cur].left;
            }
            const n = stack.pop().?;
            try out.append(gpa, n);
            cur = r.entries[n].right;
        }
        return out.toOwnedSlice(gpa);
    }

    /// Child of `idx` named `name` (compared the way [MS-CFB] orders names), if any.
    pub fn find(r: *const Reader, idx: u32, name: []const u8) ?u32 {
        if (idx >= r.entries.len) return null;
        var kb: [64]u16 = undefined;
        const key = utf16Of(&kb, name) orelse return null;
        var cur = r.entries[idx].child;
        var steps: usize = 0;
        while (cur != no_stream and cur < r.entries.len and steps <= r.entries.len) : (steps += 1) {
            var cb: [64]u16 = undefined;
            const cn = utf16Of(&cb, r.entries[cur].name) orelse break;
            switch (compareNames(key, cn)) {
                .eq => return cur,
                .lt => cur = r.entries[cur].left,
                .gt => cur = r.entries[cur].right,
            }
        }
        // writers that ignore the ordering rule: fall back to a linear scan
        const kids = r.children(r.gpa, idx) catch return null;
        defer r.gpa.free(kids);
        for (kids) |k| {
            var cb: [64]u16 = undefined;
            const cn = utf16Of(&cb, r.entries[k].name) orelse continue;
            if (compareNames(key, cn) == .eq) return k;
        }
        return null;
    }
};

// ------------------------------------------------------------------------------------- writer

pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    header_clsid: [16]u8 = @splat(0),

    const Node = struct {
        name: []u16,
        kind: Kind,
        clsid: [16]u8 = @splat(0),
        data: []const u8 = &.{},
        kids: std.ArrayList(u32) = .empty,
    };

    pub const root: u32 = 0;

    pub fn init(gpa: std.mem.Allocator, root_clsid: [16]u8) Error!Builder {
        var b: Builder = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer b.arena.deinit();
        const a = b.arena.allocator();
        try b.nodes.append(a, .{ .name = try toUtf16(a, "Root Entry"), .kind = .root, .clsid = root_clsid });
        return b;
    }

    /// With a header CLSID ([MS-CFB] says zero; AAF stores its file-kind signature there).
    pub fn initKind(gpa: std.mem.Allocator, root_clsid: [16]u8, header_clsid: [16]u8) Error!Builder {
        var b = try init(gpa, root_clsid);
        b.header_clsid = header_clsid;
        return b;
    }

    pub fn deinit(b: *Builder) void {
        b.arena.deinit();
    }

    fn add(b: *Builder, parent: u32, name: []const u8, node: Node) Error!u32 {
        const a = b.arena.allocator();
        var n = node;
        n.name = try toUtf16(a, name);
        for (b.nodes.items[parent].kids.items) |k| if (compareNames(b.nodes.items[k].name, n.name) == .eq) return error.DuplicateName;
        const id: u32 = @intCast(b.nodes.items.len);
        try b.nodes.append(a, n);
        try b.nodes.items[parent].kids.append(a, id);
        return id;
    }

    pub fn addStorage(b: *Builder, parent: u32, name: []const u8, clsid: [16]u8) Error!u32 {
        return b.add(parent, name, .{ .name = &.{}, .kind = .storage, .clsid = clsid });
    }

    /// The bytes are copied.
    pub fn addStream(b: *Builder, parent: u32, name: []const u8, data: []const u8) Error!u32 {
        return b.add(parent, name, .{ .name = &.{}, .kind = .stream, .data = try b.arena.allocator().dupe(u8, data) });
    }

    /// Lay the file out. `version` 3 → 512-byte sectors, 4 → 4096-byte sectors.
    pub fn finish(b: *Builder, gpa: std.mem.Allocator, version: u16) Error![]u8 {
        const ss: u32 = if (version == 4) 4096 else 512;
        const per: u32 = ss / 4;
        const nodes = b.nodes.items;
        const a = b.arena.allocator();

        // Sibling trees: per storage a balanced BST over the sorted children. The nodes on the
        // deepest level of an incomplete tree are red, all others black: every path then has
        // the same number of black nodes, and no red node has a red child.
        const left = try a.alloc(u32, nodes.len);
        const right = try a.alloc(u32, nodes.len);
        const child = try a.alloc(u32, nodes.len);
        const red = try a.alloc(bool, nodes.len);
        @memset(left, no_stream);
        @memset(right, no_stream);
        @memset(child, no_stream);
        @memset(red, false);
        for (nodes, 0..) |*n, ni| {
            if (n.kids.items.len == 0) continue;
            const kids = n.kids.items;
            std.mem.sort(u32, kids, nodes, struct {
                fn lt(ns: []Node, x: u32, y: u32) bool {
                    return compareNames(ns[x].name, ns[y].name) == .lt;
                }
            }.lt);
            const depth = try a.alloc(u32, kids.len);
            const Rec = struct {
                fn build(ks: []const u32, d: u32, dep: []u32, l: []u32, r_: []u32) u32 {
                    if (ks.len == 0) return no_stream;
                    const mid = ks.len / 2;
                    dep[mid] = d;
                    l[ks[mid]] = build(ks[0..mid], d + 1, dep[0..mid], l, r_);
                    r_[ks[mid]] = build(ks[mid + 1 ..], d + 1, dep[mid + 1 ..], l, r_);
                    return ks[mid];
                }
            };
            child[ni] = Rec.build(kids, 0, depth, left, right);
            var maxd: u32 = 0;
            for (depth) |d| maxd = @max(maxd, d);
            const full = kids.len + 1 == (@as(usize, 1) << @intCast(maxd + 1));
            if (maxd > 0 and !full) {
                for (kids, depth) |k, d| {
                    if (d == maxd) red[k] = true;
                }
            }
        }

        // mini stream: streams below the cutoff (the root entry's own stream holds it)
        var mini: std.ArrayList(u8) = .empty;
        var minifat: std.ArrayList(u32) = .empty;
        const start = try a.alloc(u32, nodes.len);
        @memset(start, end_of_chain);
        for (nodes, 0..) |n, ni| {
            if (n.kind != .stream or n.data.len == 0 or n.data.len >= mini_cutoff) continue;
            const first: u32 = @intCast(minifat.items.len);
            const cnt = (n.data.len + mini_size - 1) / mini_size;
            for (0..cnt) |k| try minifat.append(a, if (k + 1 == cnt) end_of_chain else first + @as(u32, @intCast(k)) + 1);
            try mini.appendSlice(a, n.data);
            try mini.appendNTimes(a, 0, cnt * mini_size - n.data.len);
            start[ni] = first;
        }
        const dir_secs = secsOf(nodes.len * dir_entry_size, ss);
        const minifat_secs = secsOf(minifat.items.len * 4, ss);
        const mini_secs = secsOf(mini.items.len, ss);
        var big_secs: u32 = 0;
        for (nodes) |n| {
            if (n.kind == .stream and n.data.len >= mini_cutoff) big_secs += secsOf(n.data.len, ss);
        }
        const n_data = dir_secs + minifat_secs + mini_secs + big_secs;
        var n_fat: u32 = 1;
        var n_difat: u32 = 0;
        while (true) {
            n_difat = if (n_fat > 109) secsOf((n_fat - 109) * 4, ss - 4) else 0;
            if (@as(u64, n_fat) * per >= @as(u64, n_data) + n_fat + n_difat) break;
            n_fat += 1;
        }
        const total = n_data + n_fat + n_difat;
        const fat = try a.alloc(u32, @as(usize, n_fat) * per);
        @memset(fat, free_sect);
        var next: u32 = 0;
        const dir_start = allocChain(fat, &next, dir_secs);
        const minifat_start = allocChain(fat, &next, minifat_secs);
        const mini_start = allocChain(fat, &next, mini_secs);
        for (nodes, 0..) |n, ni| {
            if (n.kind == .stream and n.data.len >= mini_cutoff) start[ni] = allocChain(fat, &next, secsOf(n.data.len, ss));
        }
        const fat_first = next;
        for (0..n_fat) |k| fat[fat_first + k] = fat_sect;
        next += n_fat;
        const difat_first = next;
        for (0..n_difat) |k| fat[difat_first + k] = dif_sect;
        next += n_difat;
        std.debug.assert(next == total);

        const out = try gpa.alloc(u8, (@as(usize, total) + 1) * ss);
        errdefer gpa.free(out);
        @memset(out, 0);
        // header ([MS-CFB] 2.2)
        @memcpy(out[0..8], &signature);
        @memcpy(out[8..24], &b.header_clsid);
        w16(out, 0x18, 0x003E);
        w16(out, 0x1A, version);
        w16(out, 0x1C, 0xFFFE);
        w16(out, 0x1E, if (version == 4) 12 else 9);
        w16(out, 0x20, 6);
        w32(out, 0x28, if (version == 4) dir_secs else 0);
        w32(out, 0x2C, n_fat);
        w32(out, 0x30, dir_start);
        w32(out, 0x38, mini_cutoff);
        w32(out, 0x3C, if (minifat_secs > 0) minifat_start else end_of_chain);
        w32(out, 0x40, minifat_secs);
        w32(out, 0x44, if (n_difat > 0) difat_first else end_of_chain);
        w32(out, 0x48, n_difat);
        for (0..109) |k| w32(out, 0x4C + k * 4, if (k < n_fat) fat_first + @as(u32, @intCast(k)) else free_sect);
        // DIFAT sectors
        for (0..n_difat) |d| {
            const off = secOff(difat_first + @as(u32, @intCast(d)), ss);
            for (0..per - 1) |k| {
                const fi = 109 + d * (per - 1) + k;
                w32(out, off + k * 4, if (fi < n_fat) fat_first + @as(u32, @intCast(fi)) else free_sect);
            }
            w32(out, off + (per - 1) * 4, if (d + 1 < n_difat) difat_first + @as(u32, @intCast(d)) + 1 else end_of_chain);
        }
        // FAT
        for (0..n_fat) |k| {
            const off = secOff(fat_first + @as(u32, @intCast(k)), ss);
            for (0..per) |e| w32(out, off + e * 4, fat[k * per + e]);
        }
        // directory (padded with empty entries to a whole sector)
        const dirbuf = try a.alloc(u8, @as(usize, dir_secs) * ss);
        @memset(dirbuf, 0);
        for (0..dirbuf.len / dir_entry_size) |e| {
            const d = dirbuf[e * dir_entry_size ..][0..dir_entry_size];
            w32(d, 0x44, no_stream);
            w32(d, 0x48, no_stream);
            w32(d, 0x4C, no_stream);
            if (e >= nodes.len) continue;
            const n = nodes[e];
            for (n.name, 0..) |c, k| w16(d, k * 2, c);
            w16(d, 0x40, @intCast((n.name.len + 1) * 2));
            d[0x42] = @intFromEnum(n.kind);
            d[0x43] = if (red[e]) 0 else 1;
            w32(d, 0x44, left[e]);
            w32(d, 0x48, right[e]);
            w32(d, 0x4C, child[e]);
            @memcpy(d[0x50..0x60], &n.clsid);
            switch (n.kind) {
                .root => {
                    w32(d, 0x74, if (mini.items.len > 0) mini_start else end_of_chain);
                    std.mem.writeInt(u64, d[0x78..0x80], mini.items.len, .little);
                },
                .stream => {
                    w32(d, 0x74, if (n.data.len == 0) end_of_chain else start[e]);
                    std.mem.writeInt(u64, d[0x78..0x80], n.data.len, .little);
                },
                else => {},
            }
        }
        putRun(out, dir_start, ss, dirbuf);
        if (minifat_secs > 0) {
            const mfb = try a.alloc(u8, @as(usize, minifat_secs) * ss);
            for (0..mfb.len / 4) |k| w32(mfb, k * 4, if (k < minifat.items.len) minifat.items[k] else free_sect);
            putRun(out, minifat_start, ss, mfb);
        }
        putRun(out, mini_start, ss, mini.items);
        for (nodes, 0..) |n, ni| {
            if (n.kind == .stream and n.data.len >= mini_cutoff) putRun(out, start[ni], ss, n.data);
        }
        return out;
    }

    fn secsOf(len: usize, s: u32) u32 {
        return @intCast((len + s - 1) / s);
    }
    fn secOff(n: u32, s: u32) usize {
        return (@as(usize, n) + 1) * s;
    }
    fn allocChain(ft: []u32, nx: *u32, count: u32) u32 {
        if (count == 0) return end_of_chain;
        const s0 = nx.*;
        for (0..count) |k| ft[s0 + k] = if (k + 1 == count) end_of_chain else s0 + @as(u32, @intCast(k)) + 1;
        nx.* += count;
        return s0;
    }
    fn putRun(o: []u8, s0: u32, s: u32, data: []const u8) void {
        if (data.len == 0) return;
        @memcpy(o[secOff(s0, s)..][0..data.len], data);
    }
};

// ------------------------------------------------------------------------------------- tests

const testing = std.testing;

/// Red-black check of one sibling tree: root black, no red-red edge, equal black heights, BST
/// order. Returns the black height.
fn checkRb(r: *const Reader, idx: u32, parent_red: bool) !u32 {
    if (idx == no_stream) return 1;
    const e = r.entries[idx];
    if (e.red and parent_red) return error.RedRed;
    var nb: [64]u16 = undefined;
    const me = utf16Of(&nb, e.name).?;
    if (e.left != no_stream) {
        var lb: [64]u16 = undefined;
        try testing.expect(compareNames(utf16Of(&lb, r.entries[e.left].name).?, me) == .lt);
    }
    if (e.right != no_stream) {
        var rb: [64]u16 = undefined;
        try testing.expect(compareNames(utf16Of(&rb, r.entries[e.right].name).?, me) == .gt);
    }
    const lh = try checkRb(r, e.left, e.red);
    const rh = try checkRb(r, e.right, e.red);
    if (lh != rh) return error.BlackHeight;
    return lh + @intFromBool(!e.red);
}

test "cfb: round trip, mini + regular streams, nested storages, valid red-black trees" {
    const gpa = testing.allocator;
    for ([_]u16{ 3, 4 }) |ver| {
        for ([_]usize{ 0, 1, 2, 3, 5, 7, 8, 40 }) |nkids| {
            var b = try Builder.init(gpa, @splat(0xAB));
            defer b.deinit();
            const s1 = try b.addStorage(Builder.root, "Header-2", @splat(1));
            _ = try b.addStream(s1, "properties", "small");
            const big = try gpa.alloc(u8, 70_000);
            defer gpa.free(big);
            for (big, 0..) |*x, k| x.* = @truncate(k *% 31);
            _ = try b.addStream(s1, "Data-2702", big);
            for (0..nkids) |k| {
                var nb: [32]u8 = undefined;
                const st = try b.addStorage(s1, try std.fmt.bufPrint(&nb, "Mobs-1901{{{x}}}", .{k}), @splat(@intCast(k)));
                var pb: [100]u8 = undefined;
                @memset(&pb, @intCast(k));
                _ = try b.addStream(st, "properties", pb[0 .. 1 + k]);
            }
            _ = try b.addStream(Builder.root, "empty", "");
            try testing.expectError(error.DuplicateName, b.addStream(Builder.root, "EMPTY", "x"));
            const bytes = try b.finish(gpa, ver);
            defer gpa.free(bytes);

            var r = try Reader.init(gpa, bytes);
            defer r.deinit();
            try testing.expectEqual(@as(u8, 0xAB), r.entries[0].clsid[0]);
            const h = r.find(0, "header-2").?;
            const kids = try r.children(gpa, h);
            defer gpa.free(kids);
            try testing.expectEqual(nkids + 2, kids.len);
            try testing.expect(!r.entries[r.entries[h].child].red);
            _ = try checkRb(&r, r.entries[h].child, false);
            _ = try checkRb(&r, r.entries[0].child, false);
            const d = try r.streamData(gpa, r.find(h, "Data-2702").?);
            defer gpa.free(d);
            try testing.expectEqualSlices(u8, big, d);
            if (nkids > 7) {
                const m7 = r.find(h, "Mobs-1901{7}").?;
                try testing.expectEqual(@as(u8, 7), r.entries[m7].clsid[0]);
                const p7 = try r.streamData(gpa, r.find(m7, "properties").?);
                defer gpa.free(p7);
                try testing.expectEqual(@as(usize, 8), p7.len);
            }
            const em = try r.streamData(gpa, r.find(0, "empty").?);
            defer gpa.free(em);
            try testing.expectEqual(@as(usize, 0), em.len);
        }
    }
}

test "cfb: many FAT sectors need DIFAT sectors" {
    const gpa = testing.allocator;
    var b = try Builder.init(gpa, @splat(0));
    defer b.deinit();
    // v3: 128 entries per FAT sector; 109 FAT sectors cover ~7 MB, so 8 MB needs a DIFAT sector
    const big = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(big);
    for (big, 0..) |*x, k| x.* = @truncate(k >> 9);
    _ = try b.addStream(Builder.root, "big", big);
    const bytes = try b.finish(gpa, 3);
    defer gpa.free(bytes);
    try testing.expect(rd32(bytes, 0x48) >= 1);
    var r = try Reader.init(gpa, bytes);
    defer r.deinit();
    const d = try r.streamData(gpa, r.find(0, "big").?);
    defer gpa.free(d);
    try testing.expectEqualSlices(u8, big, d);
}

test "cfb: rejects garbage, survives corruption" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotCompoundFile, Reader.init(gpa, "hello"));
    var b = try Builder.init(gpa, @splat(0));
    defer b.deinit();
    for (0..20) |k| {
        var nb: [8]u8 = undefined;
        _ = try b.addStream(Builder.root, try std.fmt.bufPrint(&nb, "s{d}", .{k}), "y" ** 5000);
    }
    const bytes = try b.finish(gpa, 3);
    defer gpa.free(bytes);
    if (Reader.init(gpa, bytes[0 .. bytes.len / 2])) |r0| {
        var r = r0;
        defer r.deinit();
        if (r.find(0, "s19")) |i| if (r.streamData(gpa, i)) |s| gpa.free(s) else |_| {};
    } else |_| {}
    var seed: u32 = 1;
    for (0..50) |_| {
        const bad = try gpa.dupe(u8, bytes);
        defer gpa.free(bad);
        for (0..30) |_| {
            seed = seed *% 1103515245 +% 12345;
            bad[512 + (seed >> 8) % (bad.len - 512)] ^= @truncate(seed >> 3);
        }
        var r = Reader.init(gpa, bad) catch continue;
        defer r.deinit();
        for (0..r.entries.len) |i| {
            if (r.entries[i].kind == .stream) if (r.streamData(gpa, @intCast(i))) |s| gpa.free(s) else |_| {};
            if (r.children(gpa, @intCast(i))) |c| gpa.free(c) else |_| {}
            _ = r.find(@intCast(i), "s3");
        }
    }
}
