//! D120 missing media: find a project's audio files again (clean-room, after the behaviour
//! Live's manual describes for its File Manager: search folders, match by name and by size /
//! length, report several candidates, the user locates or replaces the rest).
//!
//!  - `fingerprintFile`: a file's size and a quick hash (size + its first and last 256 KiB),
//!    stored per media in project.json (`bytes`, `hash`) when the project is saved.
//!  - `search`: walk folders (recursively, bounded), and for each missing media collect the
//!    files that match by name (the file name, or the name before 3DAW's "0001-" prefix), and
//!    files of another name whose size and hash match (a renamed file). Candidates are scored:
//!    hash 8, size 4, length (WAV frames, channels, rate) 2, name 1; best first.
//!  - `autoPick`: the candidate to relink without asking (a hash match, or a single best
//!    candidate whose size or length also matches); null when the user must choose.
const std = @import("std");
const core = @import("core");
const wav = @import("wav.zig");

const Io = std.Io;

pub const Fingerprint = struct { bytes: u64 = 0, hash: u64 = 0 };

const edge: usize = 256 * 1024;

fn readAt(fd: c_int, buf: []u8, off: u64) usize {
    var got: usize = 0;
    while (got < buf.len) {
        const n = std.c.pread(fd, buf[got..].ptr, buf.len - got, @intCast(off + got));
        if (n <= 0) break;
        got += @intCast(n);
    }
    return got;
}

fn openRead(path: []const u8) !c_int {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&b, "{s}", .{path}) catch return error.NameTooLong;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    return fd;
}

fn sizeOf(fd: c_int) !u64 {
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end < 0) return error.Unreadable;
    return @intCast(end);
}

/// Size + quick hash of the file at `path` (absolute or cwd-relative).
pub fn fingerprintFile(path: []const u8) !Fingerprint {
    const fd = try openRead(path);
    defer _ = std.c.close(fd);
    return fingerprintFd(fd);
}

fn fingerprintFd(fd: c_int) !Fingerprint {
    const size = try sizeOf(fd);
    var h = std.hash.Wyhash.init(0x3d120);
    h.update(std.mem.asBytes(&size));
    var buf: [edge]u8 = undefined;
    const n0 = readAt(fd, &buf, 0);
    h.update(buf[0..n0]);
    if (size > edge) {
        const tail_off = @max(edge, size - edge);
        const n1 = readAt(fd, buf[0..@intCast(size - tail_off)], tail_off);
        h.update(buf[0..n1]);
    }
    const v = h.final();
    return .{ .bytes = size, .hash = if (v == 0) 1 else v };
}

/// The same fingerprint from bytes in memory (the web build's in-memory files).
pub fn fingerprintBytes(data: []const u8) Fingerprint {
    const size: u64 = data.len;
    var h = std.hash.Wyhash.init(0x3d120);
    h.update(std.mem.asBytes(&size));
    h.update(data[0..@min(data.len, edge)]);
    if (data.len > edge) h.update(data[@max(edge, data.len - edge)..]);
    const v = h.final();
    return .{ .bytes = size, .hash = if (v == 0) 1 else v };
}

/// Fill in the fingerprint of every media of `p` that has none and whose file is in `folder`.
pub fn fingerprintAll(folder: []const u8, p: *core.Project) void {
    for (p.media.items) |*m| {
        if (m.hash != 0) continue;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&b, "{s}/{s}", .{ folder, m.path.slice() }) catch continue;
        const fp = fingerprintFile(path) catch continue;
        m.bytes = fp.bytes;
        m.hash = fp.hash;
    }
}

/// WAV length from the header (the first 64 KiB); null for other files.
pub const Length = struct { frames: u64, channels: u16, rate: u32 };

pub fn wavLength(fd: c_int, size: u64) ?Length {
    var buf: [64 * 1024]u8 = undefined;
    const n = readAt(fd, &buf, 0);
    if (n < 12 or !std.mem.eql(u8, buf[0..4], "RIFF") or !std.mem.eql(u8, buf[8..12], "WAVE")) return null;
    var pos: usize = 12;
    var ch: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    while (pos + 8 <= n) {
        const id = buf[pos .. pos + 4];
        const len = std.mem.readInt(u32, buf[pos + 4 ..][0..4], .little);
        if (std.mem.eql(u8, id, "fmt ") and pos + 24 <= n) {
            ch = std.mem.readInt(u16, buf[pos + 10 ..][0..2], .little);
            rate = std.mem.readInt(u32, buf[pos + 12 ..][0..4], .little);
            bits = std.mem.readInt(u16, buf[pos + 22 ..][0..2], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            if (ch == 0 or bits < 8) return null;
            const avail = @min(@as(u64, len), size -| (pos + 8));
            return .{ .frames = avail / (@as(u64, ch) * (bits / 8)), .channels = ch, .rate = rate };
        }
        pos += 8 + len + (len & 1);
    }
    return null;
}

/// "media/0003-Take 1.wav" → "0003-Take 1.wav"; `orig` = "Take 1.wav" (3DAW's NNNN- prefix off).
pub fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

pub fn origName(path: []const u8) []const u8 {
    const b = baseName(path);
    if (b.len > 5 and b[4] == '-' and std.ascii.isDigit(b[0]) and std.ascii.isDigit(b[1]) and std.ascii.isDigit(b[2]) and std.ascii.isDigit(b[3])) return b[5..];
    return b;
}

/// One missing media to look for.
pub const Want = struct {
    id: core.MediaId,
    /// Project-relative path ("media/0003-Take 1.wav").
    path: []const u8,
    frames: u64 = 0,
    channels: u8 = 0,
    sample_rate: f64 = 0,
    fp: Fingerprint = .{},

    pub fn of(m: *const core.project.Media) Want {
        return .{ .id = m.id, .path = m.path.slice(), .frames = m.frames, .channels = m.channels, .sample_rate = m.sample_rate, .fp = .{ .bytes = m.bytes, .hash = m.hash } };
    }
};

pub const Match = enum { hash, size, length, name };

pub const Candidate = struct {
    /// Absolute path (owned by the Results arena).
    path: []const u8,
    score: u8,
    by: Match,
};

pub const Results = struct {
    arena: std.heap.ArenaAllocator,
    /// Per `wants[i]`, best first.
    per: []std.ArrayList(Candidate),
    files_seen: u64 = 0,
    folders_seen: u64 = 0,
    /// The walk stopped at `Options.max_files` or was canceled.
    truncated: bool = false,

    pub fn deinit(r: *Results) void {
        r.arena.deinit();
    }
};

pub const Options = struct {
    max_depth: u8 = 16,
    max_files: u64 = 500_000,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Counts files seen (progress), any thread.
    progress: ?*std.atomic.Value(u64) = null,
};

fn nameEq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn skipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true; // hidden, .Trash, .git
    const skip = [_][]const u8{ "node_modules", "zig-cache", ".zig-cache", "Caches", "DerivedData" };
    for (skip) |s| if (std.mem.eql(u8, name, s)) return true;
    return std.mem.endsWith(u8, name, ".app"); // bundles hold no user audio
}

fn isAudioName(name: []const u8) bool {
    const exts = [_][]const u8{ ".wav", ".wave", ".aif", ".aiff", ".flac", ".mp3", ".m4a", ".caf", ".ogg" };
    for (exts) |e| if (std.ascii.endsWithIgnoreCase(name, e)) return true;
    return false;
}

/// Score file `path` (name already known to match, or `renamed`: size must match) against `w`.
fn score(w: *const Want, path: []const u8, name_hit: bool) ?Candidate {
    const fd = openRead(path) catch return null;
    defer _ = std.c.close(fd);
    const size = sizeOf(fd) catch return null;
    var s: u8 = if (name_hit) 1 else 0;
    var by: Match = .name;
    if (w.fp.bytes != 0 and size == w.fp.bytes) {
        s += 4;
        by = .size;
        if (w.fp.hash != 0) {
            const fp = fingerprintFd(fd) catch Fingerprint{};
            if (fp.hash == w.fp.hash) {
                s += 8;
                by = .hash;
            }
        }
    }
    if (wavLength(fd, size)) |l| if (w.frames > 0 and l.frames == w.frames and l.channels == w.channels and @as(f64, @floatFromInt(l.rate)) == w.sample_rate) {
        s += 2;
        if (by == .name) by = .length;
    };
    if (!name_hit and by != .hash) return null; // another name: only an exact hash match counts
    return .{ .path = path, .score = s, .by = by };
}

fn addCandidate(a: std.mem.Allocator, list: *std.ArrayList(Candidate), c: Candidate) !void {
    for (list.items) |x| if (std.mem.eql(u8, x.path, c.path)) return;
    try list.append(a, .{ .path = try a.dupe(u8, c.path), .score = c.score, .by = c.by });
}

/// A folder to search and how deep below it.
pub const Root = struct { path: []const u8, depth: u8 = 16 };

/// Walk `roots` (absolute folders) for the `wants`. Missing roots are skipped.
pub fn search(gpa: std.mem.Allocator, io: Io, roots: []const Root, wants: []const Want, opt: Options) !Results {
    var r: Results = .{ .arena = .init(gpa), .per = &.{} };
    errdefer r.arena.deinit();
    const a = r.arena.allocator();
    r.per = try a.alloc(std.ArrayList(Candidate), wants.len);
    for (r.per) |*l| l.* = .empty;
    var sizes: std.AutoHashMapUnmanaged(u64, void) = .empty; // fingerprint sizes, for renamed files
    defer sizes.deinit(gpa);
    for (wants) |w| if (w.fp.bytes != 0 and w.fp.hash != 0) try sizes.put(gpa, w.fp.bytes, {});

    const Item = struct { path: []const u8, depth: u8 };
    var stack: std.ArrayList(Item) = .empty;
    defer stack.deinit(gpa);
    var seen_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_dirs.deinit(gpa);
    // deepest-reaching roots first, so a folder reached twice is walked with the larger depth
    // (`depth` counts down: how many more levels may be entered)
    for (roots) |root| try stack.append(gpa, .{ .path = try a.dupe(u8, std.mem.trimEnd(u8, root.path, "/")), .depth = @min(root.depth, opt.max_depth) });
    std.mem.sort(Item, stack.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return x.depth < y.depth; // popped from the end: largest depth first
        }
    }.lt);
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    while (stack.pop()) |it| {
        if (opt.cancel) |c| if (c.load(.acquire)) {
            r.truncated = true;
            break;
        };
        // a folder reached twice (overlapping roots) is walked once
        if (seen_dirs.contains(it.path)) continue;
        try seen_dirs.put(gpa, it.path, {});
        var d = Io.Dir.cwd().openDir(io, if (it.path.len == 0) "/" else it.path, .{ .iterate = true }) catch continue;
        defer d.close(io);
        r.folders_seen += 1;
        var iter = d.iterate();
        while (iter.next(io) catch null) |e| {
            switch (e.kind) {
                .directory => {
                    if (it.depth == 0 or skipDir(e.name)) continue;
                    try stack.append(gpa, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ it.path, e.name }), .depth = it.depth - 1 });
                },
                .file => {
                    r.files_seen += 1;
                    if (opt.progress) |p| _ = p.fetchAdd(1, .monotonic);
                    if (r.files_seen > opt.max_files) {
                        r.truncated = true;
                        return r;
                    }
                    if (!isAudioName(e.name)) continue;
                    const full = std.fmt.bufPrint(&pb, "{s}/{s}", .{ it.path, e.name }) catch continue;
                    var size_known: ?bool = null;
                    for (wants, r.per) |*w, *list| {
                        const hit = nameEq(e.name, baseName(w.path)) or nameEq(e.name, origName(w.path)) or nameEq(origName(e.name), origName(w.path));
                        if (!hit) {
                            if (w.fp.hash == 0) continue;
                            // a renamed copy: only worth opening when some wanted size matches
                            if (size_known == null) size_known = blk: {
                                const fd = openRead(full) catch break :blk false;
                                defer _ = std.c.close(fd);
                                break :blk sizes.contains(sizeOf(fd) catch break :blk false);
                            };
                            if (!size_known.?) continue;
                        }
                        if (score(w, full, hit)) |c| try addCandidate(a, list, c);
                    }
                },
                else => {},
            }
        }
    }
    for (r.per) |*l| std.mem.sort(Candidate, l.items, {}, struct {
        fn gt(_: void, x: Candidate, y: Candidate) bool {
            if (x.score != y.score) return x.score > y.score;
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.gt);
    return r;
}

/// The candidate to use without asking, or null when the user must choose.
pub fn autoPick(list: []const Candidate) ?usize {
    if (list.len == 0) return null;
    const best = list[0];
    if (best.by == .hash) {
        // two identical copies: either is right
        return 0;
    }
    if (best.score < 3) return null; // a name alone is not enough
    if (list.len > 1 and list[1].score == best.score) return null; // a tie: ask
    return 0;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn writeWav(dir: Io.Dir, name: []const u8, frames: usize, v: f32) !void {
    const gpa = testing.allocator;
    const ch = try gpa.alloc(f32, frames);
    defer gpa.free(ch);
    for (ch, 0..) |*x, i| x.* = v * @as(f32, @floatFromInt(i % 7)) / 7;
    const chans = [_][]const f32{ch};
    try wav.writeFile(gpa, testing.io, dir, name, &chans, 48000, .f32);
}

test "media search: name, size, hash and length matches, renamed files, ties, depth" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root = pb[0..try tmp.dir.realPath(testing.io, &pb)];
    try tmp.dir.createDirPath(testing.io, "proj/media");
    try tmp.dir.createDirPath(testing.io, "lib/a/b/c");
    try tmp.dir.createDirPath(testing.io, "other");
    try tmp.dir.createDirPath(testing.io, ".hidden");

    // the originals, fingerprinted as a save would
    try writeWav(tmp.dir, "proj/media/0001-Kick.wav", 1000, 0.5);
    try writeWav(tmp.dir, "proj/media/0002-Vox.wav", 2000, 0.3);
    try writeWav(tmp.dir, "proj/media/0003-Pad.wav", 3000, 0.2);
    var p: core.Project = .{};
    defer p.deinit(gpa);
    for ([_][]const u8{ "media/0001-Kick.wav", "media/0002-Vox.wav", "media/0003-Pad.wav" }, [_]u64{ 1000, 2000, 3000 }) |path, fr|
        _ = try p.addMedia(gpa, path, 48000, 1, fr);
    const folder = try std.fmt.allocPrint(gpa, "{s}/proj", .{root});
    defer gpa.free(folder);
    fingerprintAll(folder, &p);
    for (p.media.items) |m| try testing.expect(m.hash != 0 and m.bytes > 0);

    // they go missing; copies turn up elsewhere
    try tmp.dir.rename("proj/media/0001-Kick.wav", tmp.dir, "lib/a/b/c/0001-Kick.wav", testing.io); // same name, deep
    try tmp.dir.rename("proj/media/0002-Vox.wav", tmp.dir, "other/vocal take final.wav", testing.io); // renamed
    try tmp.dir.deleteFile(testing.io, "proj/media/0003-Pad.wav");
    try writeWav(tmp.dir, "lib/Pad.wav", 3000, 0.9); // same name + length, other content
    try writeWav(tmp.dir, "other/PAD.wav", 1234, 0.9); // name only
    try writeWav(tmp.dir, ".hidden/0003-Pad.wav", 3000, 0.2); // hidden folders are skipped
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/Kick.txt", .data = "not audio" });

    var wants: [3]Want = undefined;
    for (p.media.items, &wants) |*m, *w| w.* = Want.of(m);
    var r = try search(gpa, testing.io, &.{.{ .path = root }}, &wants, .{});
    defer r.deinit();

    try testing.expectEqual(@as(usize, 1), r.per[0].items.len);
    try testing.expectEqual(Match.hash, r.per[0].items[0].by);
    try testing.expect(std.mem.endsWith(u8, r.per[0].items[0].path, "lib/a/b/c/0001-Kick.wav"));
    try testing.expectEqual(@as(?usize, 0), autoPick(r.per[0].items));

    try testing.expectEqual(@as(usize, 1), r.per[1].items.len); // found by hash under another name
    try testing.expectEqual(Match.hash, r.per[1].items[0].by);
    try testing.expectEqual(@as(?usize, 0), autoPick(r.per[1].items));

    // Pad: a size + length match beats a name-only match; one clear best → auto
    try testing.expectEqual(@as(usize, 2), r.per[2].items.len);
    try testing.expectEqual(Match.size, r.per[2].items[0].by); // same size and length, other content
    try testing.expect(std.mem.endsWith(u8, r.per[2].items[0].path, "lib/Pad.wav"));
    try testing.expectEqual(@as(?usize, 0), autoPick(r.per[2].items));
    try testing.expect(r.files_seen >= 5);

    // depth limit: the deep Kick is out of reach at depth 1
    var r2 = try search(gpa, testing.io, &.{.{ .path = try std.fmt.allocPrint(r.arena.allocator(), "{s}/lib", .{root}), .depth = 1 }}, wants[0..1], .{});
    defer r2.deinit();
    try testing.expectEqual(@as(usize, 0), r2.per[0].items.len);
}

test "media search: ties and name-only matches are left to the user" {
    const c = [_]Candidate{ .{ .path = "/a", .score = 3, .by = .length }, .{ .path = "/b", .score = 3, .by = .length } };
    try testing.expectEqual(@as(?usize, null), autoPick(&c));
    const n = [_]Candidate{.{ .path = "/a", .score = 1, .by = .name }};
    try testing.expectEqual(@as(?usize, null), autoPick(&n));
    try testing.expectEqualStrings("Take 1.wav", origName("media/0003-Take 1.wav"));
    try testing.expectEqualStrings("12-x.wav", origName("media/12-x.wav"));
}

test "fingerprintBytes matches fingerprintFile (small and over two edges)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = testing.allocator;
    for ([_]usize{ 1000, edge + 17, 3 * edge + 5 }) |n| {
        const data = try gpa.alloc(u8, n);
        defer gpa.free(data);
        for (data, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 9));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.bin", .data = data });
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPathFile(testing.io, "f.bin", &pb);
        const a = try fingerprintFile(pb[0..len]);
        const b = fingerprintBytes(data);
        try testing.expectEqual(a.bytes, b.bytes);
        try testing.expectEqual(a.hash, b.hash);
    }
}
