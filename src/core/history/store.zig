//! R27 history, the object store: content-addressed (BLAKE3-128) op batches and checkpoint
//! buckets, kept in tiers (D129: every step is kept; the further back, the harder it is packed):
//!
//!   hot   the newest steps: one record per object, deflated at the fastest level (or raw when
//!         that is not smaller), so recording, undo and nearby jumps cost microseconds. The hot
//!         records are byte for byte the `hot.pack` file (`Rec` below).
//!   warm  older steps, sealed in segments of `Policy.warm_nodes` nodes: their objects
//!         concatenated and deflated as one stream at the best level (objects of neighbouring
//!         steps share most of their bytes). Reading one inflates the segment once (cached).
//!   cold  the oldest steps: warm segments merged `Policy.cold_merge` at a time, keeping only the
//!         first checkpoint of the merged range (the others are derivable from the ops), so a
//!         jump there replays more ops.
//!
//! Sealing and merging build a `SealJob` (raw bytes) on the owner's thread; `SealJob.compress`
//! may run on a worker; `install` swaps the result in.
const std = @import("std");
const doc = @import("doc.zig");
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;
const Buf = doc.Buf;

pub const Hash = [16]u8;
pub const zero: Hash = @splat(0);

pub fn hashOf(b: []const u8) Hash {
    var h: Hash = undefined;
    Blake3.hash(b, &h, .{});
    return h;
}

pub const Codec = enum(u8) { raw = 0, deflate = 1 };

/// One hot object, as stored in RAM and in `hot.pack`:
/// magic "HO", hash[16], raw len u32, stored len u32, codec u8, crc32 u32 (of the 27 bytes
/// before it and the body), body.
pub const Rec = struct {
    pub const magic = "HO";
    pub const header = 2 + 16 + 4 + 4 + 1 + 4;

    /// Parse the record at `b[off..]`; null = torn or corrupt (stop reading there).
    pub fn parse(b: []const u8, off: usize) ?struct { hash: Hash, raw: u32, len: u32, codec: Codec, next: usize } {
        if (off > b.len or b.len - off < header) return null;
        const h = b[off..][0..header];
        if (!std.mem.eql(u8, h[0..2], magic)) return null;
        const raw = std.mem.readInt(u32, h[18..22], .little);
        const len = std.mem.readInt(u32, h[22..26], .little);
        const codec = std.enums.fromInt(Codec, h[26]) orelse return null;
        if (b.len - off - header < len) return null;
        var c = Crc32.init();
        c.update(h[0..27]);
        c.update(b[off + header ..][0..len]);
        if (c.final() != std.mem.readInt(u32, h[27..31], .little)) return null;
        return .{ .hash = h[2..18].*, .raw = raw, .len = len, .codec = codec, .next = off + header + len };
    }

    fn write(gpa: Allocator, out: *Buf, h: Hash, raw: u32, codec: Codec, body: []const u8) !void {
        var hd: [header]u8 = undefined;
        @memcpy(hd[0..2], magic);
        @memcpy(hd[2..18], &h);
        std.mem.writeInt(u32, hd[18..22], raw, .little);
        std.mem.writeInt(u32, hd[22..26], @intCast(body.len), .little);
        hd[26] = @intFromEnum(codec);
        var c = Crc32.init();
        c.update(hd[0..27]);
        c.update(body);
        std.mem.writeInt(u32, hd[27..31], c.final(), .little);
        try out.appendSlice(gpa, &hd);
        try out.appendSlice(gpa, body);
    }
};

pub const Tier = enum(u8) { hot = 0, warm = 1, cold = 2 };

/// One sealed segment: objects of the nodes `[first, last)`, deflated as one stream.
pub const Segment = struct {
    /// Unique, increasing: the file is `seg-<id>.seg`.
    id: u32,
    tier: Tier,
    first: u32,
    last: u32,
    raw_len: u32,
    entries: []Entry,
    blob: []u8,
    /// The inflated blob while cached.
    cache: ?[]u8 = null,
    cache_tick: u64 = 0,

    pub const Entry = extern struct { hash: Hash, off: u32, len: u32 };

    pub fn deinit(s: *Segment, gpa: Allocator) void {
        gpa.free(s.entries);
        gpa.free(s.blob);
        if (s.cache) |c| gpa.free(c);
    }

    /// The segment file: header, entries, crc32 of both, blob, crc32 of the blob.
    pub const magic = "R27S";
    pub const version: u32 = 1;
    const head_len = 4 + 4 + 1 + 4 * 6;

    pub fn encode(s: *const Segment, gpa: Allocator, out: *Buf) !void {
        const start = out.items.len;
        try out.appendSlice(gpa, magic);
        try doc.putU32(gpa, out, version);
        try out.append(gpa, @intFromEnum(s.tier));
        try doc.putU32(gpa, out, s.id);
        try doc.putU32(gpa, out, s.first);
        try doc.putU32(gpa, out, s.last);
        try doc.putU32(gpa, out, s.raw_len);
        try doc.putU32(gpa, out, @intCast(s.entries.len));
        try doc.putU32(gpa, out, @intCast(s.blob.len));
        for (s.entries) |e| {
            try out.appendSlice(gpa, &e.hash);
            try doc.putU32(gpa, out, e.off);
            try doc.putU32(gpa, out, e.len);
        }
        try doc.putU32(gpa, out, Crc32.hash(out.items[start..]));
        try out.appendSlice(gpa, s.blob);
        try doc.putU32(gpa, out, Crc32.hash(s.blob));
    }

    /// Parse a segment file (copies). Corrupt = error.
    pub fn decode(gpa: Allocator, b: []const u8) !Segment {
        if (b.len < head_len + 8 or !std.mem.eql(u8, b[0..4], magic)) return error.Corrupt;
        if (std.mem.readInt(u32, b[4..8], .little) != version) return error.Corrupt;
        const tier = std.enums.fromInt(Tier, b[8]) orelse return error.Corrupt;
        const rd = struct {
            fn u(x: []const u8, at: usize) u32 {
                return std.mem.readInt(u32, x[at..][0..4], .little);
            }
        }.u;
        const n = rd(b, 25);
        const blob_len = rd(b, 29);
        const ent_end = head_len + @as(usize, n) * 24;
        if (b.len < ent_end + 4 + blob_len + 4) return error.Corrupt;
        if (Crc32.hash(b[0..ent_end]) != rd(b, ent_end)) return error.Corrupt;
        const blob = b[ent_end + 4 ..][0..blob_len];
        if (Crc32.hash(blob) != rd(b, ent_end + 4 + blob_len)) return error.Corrupt;
        const entries = try gpa.alloc(Entry, n);
        errdefer gpa.free(entries);
        for (entries, 0..) |*e, i| {
            const at = head_len + i * 24;
            e.* = .{ .hash = b[at..][0..16].*, .off = rd(b, at + 16), .len = rd(b, at + 20) };
        }
        return .{ .id = rd(b, 9), .tier = tier, .first = rd(b, 13), .last = rd(b, 17), .raw_len = rd(b, 21), .entries = entries, .blob = try gpa.dupe(u8, blob) };
    }
};

pub const Loc = union(enum) {
    /// Offset of the record in `Store.hot`.
    hot: u32,
    /// Segment id and entry index.
    seg: struct { id: u32, entry: u32 },
};

pub const Store = struct {
    gpa: Allocator,
    index: std.AutoHashMapUnmanaged(Hash, Loc) = .empty,
    /// The hot records (= `hot.pack`).
    hot: Buf = .empty,
    /// Bumped when `hot` was rewritten (not only appended): the file is rewritten too.
    hot_gen: u32 = 0,
    segs: std.ArrayList(Segment) = .empty,
    next_seg: u32 = 1,
    /// Deflate the hot records (false = raw; the D129 "light" tier can be either).
    compress: bool = true,
    /// Inflated segments kept (a checkpoint's buckets may span a few).
    max_cached: usize = 4,
    tick: u64 = 0,
    // stats
    raw_bytes: u64 = 0,
    puts: u64 = 0,
    dedup_hits: u64 = 0,
    inflates: u64 = 0,

    pub fn deinit(s: *Store) void {
        s.index.deinit(s.gpa);
        s.hot.deinit(s.gpa);
        for (s.segs.items) |*g| g.deinit(s.gpa);
        s.segs.deinit(s.gpa);
    }

    pub fn has(s: *const Store, h: Hash) bool {
        return s.index.contains(h);
    }

    pub fn put(s: *Store, data: []const u8) !Hash {
        const h = hashOf(data);
        s.puts += 1;
        if (s.index.contains(h)) {
            s.dedup_hits += 1;
            return h;
        }
        try s.putHot(h, data);
        return h;
    }

    fn putHot(s: *Store, h: Hash, data: []const u8) !void {
        const z = if (s.compress and data.len > 64) try deflate(s.gpa, data, .fastest) else null;
        defer if (z) |x| s.gpa.free(x);
        const use_z = z != null and z.?.len < data.len;
        const off: u32 = @intCast(s.hot.items.len);
        try Rec.write(s.gpa, &s.hot, h, @intCast(data.len), if (use_z) .deflate else .raw, if (use_z) z.? else data);
        try s.index.put(s.gpa, h, .{ .hot = off });
        s.raw_bytes += data.len;
    }

    /// Add a record read from `hot.pack` (loading).
    pub fn addHotRecord(s: *Store, rec: []const u8) !void {
        const r = Rec.parse(rec, 0) orelse return error.Corrupt;
        if (s.index.contains(r.hash)) return;
        const off: u32 = @intCast(s.hot.items.len);
        try s.hot.appendSlice(s.gpa, rec[0..r.next]);
        try s.index.put(s.gpa, r.hash, .{ .hot = off });
        s.raw_bytes += r.raw;
    }

    pub fn segIndex(s: *const Store, id: u32) ?usize {
        for (s.segs.items, 0..) |g, i| if (g.id == id) return i;
        return null;
    }

    /// Add a segment (loading); its objects are indexed unless already present.
    pub fn addSegment(s: *Store, g: Segment) !void {
        try s.segs.append(s.gpa, g);
        if (g.id >= s.next_seg) s.next_seg = g.id + 1;
        for (g.entries, 0..) |e, i| {
            const gop = try s.index.getOrPut(s.gpa, e.hash);
            if (!gop.found_existing) gop.value_ptr.* = .{ .seg = .{ .id = g.id, .entry = @intCast(i) } };
        }
    }

    fn segData(s: *Store, gi: usize) ![]const u8 {
        const g = &s.segs.items[gi];
        s.tick += 1;
        g.cache_tick = s.tick;
        if (g.cache) |c| return c;
        // evict the least recently used caches beyond the budget
        var cached: usize = 0;
        for (s.segs.items) |x| cached += @intFromBool(x.cache != null);
        while (cached >= s.max_cached) : (cached -= 1) {
            var oldest: ?usize = null;
            for (s.segs.items, 0..) |x, i| if (x.cache != null and (oldest == null or x.cache_tick < s.segs.items[oldest.?].cache_tick)) {
                oldest = i;
            };
            const o = oldest orelse break;
            s.gpa.free(s.segs.items[o].cache.?);
            s.segs.items[o].cache = null;
        }
        s.inflates += 1;
        g.cache = try inflate(s.gpa, g.blob, g.raw_len);
        return g.cache.?;
    }

    /// Caller frees.
    pub fn get(s: *Store, gpa: Allocator, h: Hash) ![]u8 {
        const l = s.index.get(h) orelse return error.MissingObject;
        switch (l) {
            .hot => |off| {
                const r = Rec.parse(s.hot.items, off) orelse return error.Corrupt;
                const body = s.hot.items[off + Rec.header ..][0..r.len];
                return switch (r.codec) {
                    .raw => gpa.dupe(u8, body),
                    .deflate => inflate(gpa, body, r.raw),
                };
            },
            .seg => |x| {
                const gi = s.segIndex(x.id) orelse return error.MissingObject;
                const e = s.segs.items[gi].entries[x.entry];
                const data = try s.segData(gi);
                return gpa.dupe(u8, data[e.off..][0..e.len]);
            },
        }
    }

    pub fn tierOf(s: *const Store, h: Hash) ?Tier {
        const l = s.index.get(h) orelse return null;
        return switch (l) {
            .hot => .hot,
            .seg => |x| if (s.segIndex(x.id)) |i| s.segs.items[i].tier else null,
        };
    }

    pub fn diskBytes(s: *const Store) usize {
        var n = s.hot.items.len;
        for (s.segs.items) |g| n += g.blob.len + g.entries.len * 24 + 48;
        return n;
    }

    /// Bytes per tier (hot records; segment files by tier).
    pub fn tierBytes(s: *const Store) [3]usize {
        var t: [3]usize = .{ s.hot.items.len, 0, 0 };
        for (s.segs.items) |g| t[@intFromEnum(g.tier)] += g.blob.len + g.entries.len * 24 + 48;
        return t;
    }

    // ---- sealing

    /// Gather `objects` (raw) into a job for the nodes `[first, last)`; `replaces` = segment ids
    /// the new one supersedes (a cold merge).
    pub fn buildSeal(s: *Store, objects: []const Hash, first: u32, last: u32, tier: Tier, replaces: []const u32) !SealJob {
        var j: SealJob = .{ .gpa = s.gpa, .first = first, .last = last, .tier = tier };
        errdefer j.deinit();
        j.replaces = try s.gpa.dupe(u32, replaces);
        j.entries = try s.gpa.alloc(Segment.Entry, objects.len);
        for (objects, j.entries) |h, *e| {
            const data = try s.get(s.gpa, h);
            defer s.gpa.free(data);
            e.* = .{ .hash = h, .off = @intCast(j.raw.items.len), .len = @intCast(data.len) };
            try j.raw.appendSlice(s.gpa, data);
        }
        return j;
    }

    /// Swap a compressed job in: a new segment; its objects leave the hot records; the segments
    /// it replaces go. `keep_hot` = objects still referenced only... (all others leave hot).
    pub fn install(s: *Store, j: *SealJob, live: *const std.AutoHashMapUnmanaged(Hash, void)) !u32 {
        const id = s.next_seg;
        s.next_seg += 1;
        const g: Segment = .{ .id = id, .tier = j.tier, .first = j.first, .last = j.last, .raw_len = @intCast(j.raw.items.len), .entries = j.entries, .blob = j.blob.? };
        j.entries = &.{};
        j.blob = null;
        // drop superseded segments (their objects are re-pointed below or dropped)
        for (j.replaces) |rid| if (s.segIndex(rid)) |i| {
            var old = s.segs.orderedRemove(i);
            old.deinit(s.gpa);
        };
        try s.segs.append(s.gpa, g);
        const gs = &s.segs.items[s.segs.items.len - 1];
        for (gs.entries, 0..) |e, i| try s.index.put(s.gpa, e.hash, .{ .seg = .{ .id = id, .entry = @intCast(i) } });
        // rebuild the index from scratch for objects whose segment went away, and the hot
        // records without the sealed (or no longer live) objects
        var nh: Buf = .empty;
        errdefer nh.deinit(s.gpa);
        var off: usize = 0;
        while (Rec.parse(s.hot.items, off)) |r| : (off = r.next) {
            const loc = s.index.get(r.hash) orelse continue;
            if (loc == .seg) continue; // sealed
            if (!live.contains(r.hash)) {
                _ = s.index.remove(r.hash);
                continue;
            }
            try s.index.put(s.gpa, r.hash, .{ .hot = @intCast(nh.items.len) });
            try nh.appendSlice(s.gpa, s.hot.items[off..r.next]);
        }
        s.hot.deinit(s.gpa);
        s.hot = nh;
        s.hot_gen +%= 1;
        // index entries pointing at removed segments: drop (or re-point if another has them)
        var dead: std.ArrayList(Hash) = .empty;
        defer dead.deinit(s.gpa);
        var it = s.index.iterator();
        while (it.next()) |e| if (e.value_ptr.* == .seg and s.segIndex(e.value_ptr.seg.id) == null) try dead.append(s.gpa, e.key_ptr.*);
        for (dead.items) |h| _ = s.index.remove(h);
        for (s.segs.items) |*sg| for (sg.entries, 0..) |e, i| {
            const gop = try s.index.getOrPut(s.gpa, e.hash);
            if (!gop.found_existing) gop.value_ptr.* = .{ .seg = .{ .id = sg.id, .entry = @intCast(i) } };
        };
        return id;
    }
};

pub const SealJob = struct {
    gpa: Allocator,
    first: u32,
    last: u32,
    tier: Tier,
    replaces: []u32 = &.{},
    entries: []Segment.Entry = &.{},
    raw: Buf = .empty,
    /// Set by `compress`.
    blob: ?[]u8 = null,
    compress_ns: u64 = 0,

    pub fn deinit(j: *SealJob) void {
        j.gpa.free(j.replaces);
        j.gpa.free(j.entries);
        j.raw.deinit(j.gpa);
        if (j.blob) |b| j.gpa.free(b);
        j.* = undefined;
    }

    /// Deflate the raw bytes at the best level (thread-safe: touches only the job).
    pub fn compress(j: *SealJob) !void {
        j.blob = try deflate(j.gpa, j.raw.items, .best);
    }
};

pub fn deflate(gpa: Allocator, data: []const u8, opts: flate.Compress.Options) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 + data.len / 2);
    errdefer aw.deinit();
    const win = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(win);
    var c = try flate.Compress.init(&aw.writer, win, .raw, opts);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

pub fn inflate(gpa: Allocator, data: []const u8, raw: usize) ![]u8 {
    var r: std.Io.Reader = .fixed(data);
    const win = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(win);
    var dz: flate.Decompress = .init(&r, .raw, win);
    const out = try gpa.alloc(u8, raw);
    errdefer gpa.free(out);
    try dz.reader.readSliceAll(out);
    return out;
}

const testing = std.testing;

test "store: put/get, dedup, hot record parse, seal into a segment and read back" {
    const gpa = testing.allocator;
    var s: Store = .{ .gpa = gpa };
    defer s.deinit();
    var hs: [20]Hash = undefined;
    for (&hs, 0..) |*h, i| {
        var b: [200]u8 = undefined;
        for (&b, 0..) |*x, k| x.* = @intCast((k * 7 + i) % 251);
        h.* = try s.put(&b);
    }
    _ = try s.put("short");
    try testing.expectEqual(hs[3], try s.put(blk: {
        var b: [200]u8 = undefined;
        for (&b, 0..) |*x, k| x.* = @intCast((k * 7 + 3) % 251);
        break :blk &b;
    }));
    try testing.expectEqual(@as(u64, 1), s.dedup_hits);
    // every hot record parses back from the bytes
    var off: usize = 0;
    var n: usize = 0;
    while (Rec.parse(s.hot.items, off)) |r| : (off = r.next) n += 1;
    try testing.expectEqual(@as(usize, 21), n);
    // a torn tail stops parsing
    var last: usize = 0;
    var o2: usize = 0;
    while (Rec.parse(s.hot.items, o2)) |r| : (o2 = r.next) last = o2;
    try testing.expect(Rec.parse(s.hot.items[0 .. s.hot.items.len - 3], last) == null);

    var live: std.AutoHashMapUnmanaged(Hash, void) = .empty;
    defer live.deinit(gpa);
    for (hs) |h| try live.put(gpa, h, {});
    var j = try s.buildSeal(hs[0..10], 0, 10, .warm, &.{});
    defer j.deinit();
    try j.compress();
    _ = try s.install(&j, &live);
    try testing.expectEqual(Tier.warm, s.tierOf(hs[2]).?);
    try testing.expectEqual(Tier.hot, s.tierOf(hs[12]).?);
    try testing.expect(!s.has(hashOf("short"))); // not live: dropped
    for (hs, 0..) |h, i| {
        const got = try s.get(gpa, h);
        defer gpa.free(got);
        try testing.expectEqual(@as(u8, @intCast((7 + i) % 251)), got[1]);
    }
    // segment file round trip
    var fb: Buf = .empty;
    defer fb.deinit(gpa);
    try s.segs.items[0].encode(gpa, &fb);
    var g2 = try Segment.decode(gpa, fb.items);
    defer g2.deinit(gpa);
    try testing.expectEqual(@as(usize, 10), g2.entries.len);
    fb.items[fb.items.len - 10] ^= 0xff;
    try testing.expectError(error.Corrupt, Segment.decode(gpa, fb.items));
}
