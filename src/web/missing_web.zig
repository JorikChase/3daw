//! D120 / D133 missing media in the browser. The desktop's dialog (ui/missing_ui.zig) runs
//! unchanged; this is its app side for a page that cannot walk the disk:
//!
//!  - after an open, every media the store could not load is a row and its clips draw offline;
//!  - Automatic Search looks through every file this page was given (the opened folder or zip,
//!    earlier picks and drops: all of the MemFs outside the project folder);
//!  - Search Folder… is a folder picker: its files come into the MemFs and are searched;
//!  - Locate… / Replace… are a file picker for one row;
//!  - matching is the desktop's (io/media_search.zig): same name (or the name before "0001-"),
//!    same size + quick hash, same WAV length; one sure candidate relinks at once, several are
//!    offered in turn. Relinking copies the file into the project's media/ (a project never
//!    points outside its folder), so the autosave keeps it.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const MemFs = @import("memfs.zig").MemFs;

const MS = io_mod.media_search;

pub const How = enum { locate, replace };

pub const Row = struct {
    id: core.MediaId,
    state: enum { missing, choose, found } = .missing,
    cands: std.ArrayList(MS.Candidate) = .empty,
    sel: u16 = 0,
    found: []const u8 = "",
};

/// What the page must do next for the dialog (a picker needs a user gesture on the page).
pub const Pick = enum(u32) { none = 0, file = 4, folder = 5 };

pub const State = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(Row) = .empty,
    offline: std.ArrayList(core.MediaId) = .empty,
    show_pending: bool = false,
    files_seen: u64 = 0,
    /// The row a file picker answers, and how.
    want: ?struct { id: core.MediaId, how: How } = null,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn reset(s: *State) void {
        s.rows.clearRetainingCapacity();
        s.offline.clearRetainingCapacity();
        _ = s.arena.reset(.retain_capacity);
        s.show_pending = false;
        s.want = null;
        s.files_seen = 0;
    }

    pub fn findRow(s: *State, id: core.MediaId) ?*Row {
        for (s.rows.items) |*r| if (r.id == id) return r;
        return null;
    }

    pub fn count(s: *const State, st: @FieldType(Row, "state")) usize {
        var n: usize = 0;
        for (s.rows.items) |r| n += @intFromBool(r.state == st);
        return n;
    }

    pub fn syncOffline(s: *State) void {
        s.offline.clearRetainingCapacity();
        for (s.rows.items) |r| if (r.state != .found) s.offline.append(s.gpa, r.id) catch {};
    }

    /// After an open: the rows (media not loaded). True when the dialog should show.
    pub fn afterOpen(s: *State, p: *const core.Project, store: *const io_mod.MediaStore) bool {
        s.reset();
        for (p.media.items) |m| {
            if (store.get(m.id) != null) continue;
            s.rows.append(s.gpa, .{ .id = m.id }) catch break;
        }
        s.syncOffline();
        s.show_pending = s.rows.items.len > 0;
        return s.show_pending;
    }

    /// Search the MemFs files under `prefix` ("" = everything but `project_folder`) for the
    /// rows still missing. Returns the number of files looked at.
    pub fn search(s: *State, fs: *const MemFs, p: *const core.Project, prefix: []const u8, project_folder: []const u8) u64 {
        const a = s.arena.allocator();
        const proj = std.mem.trim(u8, project_folder, "/");
        const pre = std.mem.trim(u8, prefix, "/");
        // a new search replaces what an earlier one offered (missing_ctl.finishSearch)
        for (s.rows.items) |*r| if (r.state != .found) {
            r.cands = .empty;
            r.sel = 0;
            r.state = .missing;
        };
        var seen: u64 = 0;
        var it = fs.files.iterator();
        while (it.next()) |e| {
            const path = e.key_ptr.*;
            const data = e.value_ptr.items;
            if (pre.len > 0 and !under(path, pre)) continue;
            if (pre.len == 0 and proj.len > 0 and under(path, proj)) continue;
            if (!isAudio(path)) continue;
            seen += 1;
            const base = std.fs.path.basename(path);
            var fp: ?MS.Fingerprint = null;
            var len: ?Len = null;
            var len_done = false;
            for (s.rows.items) |*r| {
                if (r.state == .found) continue;
                const m = p.findMedia(r.id) orelse continue;
                const name_hit = std.ascii.eqlIgnoreCase(MS.origName(m.path.slice()), MS.origName(base)) or
                    std.ascii.eqlIgnoreCase(stemOf(MS.origName(m.path.slice())), stemOf(MS.origName(base)));
                var sc: u8 = if (name_hit) 1 else 0;
                var by: MS.Match = .name;
                if (m.bytes != 0 and m.bytes == data.len) {
                    sc += 4;
                    by = .size;
                    if (m.hash != 0) {
                        if (fp == null) fp = MS.fingerprintBytes(data);
                        if (fp.?.hash == m.hash) {
                            sc += 8;
                            by = .hash;
                        }
                    }
                }
                if (!name_hit and by != .hash) continue; // another name: only an exact hash counts
                if (!len_done) {
                    len = wavLen(data);
                    len_done = true;
                }
                if (len) |l| if (m.frames > 0 and l.frames == m.frames and l.channels == m.channels and l.rate == m.sample_rate) {
                    sc += 2;
                    if (by == .name) by = .length;
                };
                var dup = false;
                for (r.cands.items) |c| dup = dup or std.mem.eql(u8, c.path, path);
                if (dup) continue;
                const owned = a.dupe(u8, path) catch continue;
                r.cands.append(a, .{ .path = owned, .score = sc, .by = by }) catch continue;
            }
        }
        for (s.rows.items) |*r| std.mem.sort(MS.Candidate, r.cands.items, {}, struct {
            fn gt(_: void, x: MS.Candidate, y: MS.Candidate) bool {
                return x.score > y.score;
            }
        }.gt);
        s.files_seen = seen;
        return seen;
    }

    /// Fill the dialog's rows (as missing_ctl.fillView); `mv` is a `*ui.types.MissingView`
    /// (kept generic so this file builds in the native tests without the ui module).
    pub fn fillView(s: *State, p: *const core.Project, mv: anytype) void {
        mv.n = @min(s.rows.items.len, mv.rows.len);
        mv.total = s.rows.items.len;
        mv.found = s.count(.found);
        mv.plugins = pluginCount(p);
        mv.searching = false;
        mv.files_seen = s.files_seen;
        for (s.rows.items[0..mv.n], mv.rows[0..mv.n]) |*r, *o| {
            o.* = .{ .media = r.id, .n = @intCast(@min(r.cands.items.len, std.math.maxInt(u16))), .sel = r.sel };
            o.state = switch (r.state) {
                .missing => .missing,
                .choose => .choose,
                .found => .found,
            };
            const m = p.findMedia(r.id);
            setBuf(&o.name_buf, &o.name_len, if (m) |mm| MS.origName(mm.path.slice()) else "?");
            const detail = switch (r.state) {
                .found => r.found,
                .choose => if (r.sel < r.cands.items.len) r.cands.items[r.sel].path else "",
                .missing => if (m) |mm| mm.path.slice() else "",
            };
            setBuf(&o.detail_buf, &o.detail_len, detail);
        }
    }
};

/// Plug-in devices on the web are never instances: count them as "not installed" (D130: their
/// saved state is kept and goes back out with Save).
fn pluginCount(p: *const core.Project) usize {
    var n: usize = 0;
    for (p.tracks.items) |t| for (t.devices.items) |d| {
        if (d.kind != .plugin or d.plugin.uid.len == 0 or d.plugin.format == .live) continue;
        n += 1;
    };
    return n;
}

fn under(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
}

/// Size + quick hash of each media file in `folder` that has none yet (as the desktop's save
/// does with media_search.fingerprintAll), so a renamed or duplicated file is recognised later.
pub fn fingerprintAll(fs: *const MemFs, folder: []const u8, p: *core.Project) void {
    for (p.media.items) |*m| {
        if (m.hash != 0) continue;
        var b: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&b, "{s}/{s}", .{ folder, m.path.slice() }) catch continue;
        const d = fs.get(path) orelse continue;
        const fp = MS.fingerprintBytes(d);
        m.bytes = fp.bytes;
        m.hash = fp.hash;
    }
}

fn stemOf(name: []const u8) []const u8 {
    return name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
}

fn isAudio(name: []const u8) bool {
    const exts = [_][]const u8{ ".wav", ".wave", ".aif", ".aiff", ".flac", ".mp3", ".m4a", ".ogg" };
    for (exts) |e| if (std.ascii.endsWithIgnoreCase(name, e)) return true;
    return false;
}

const Len = struct { frames: u64, channels: u16, rate: f64 };

/// WAV length from the header (fmt + data chunks); null for other files.
fn wavLen(d: []const u8) ?Len {
    if (d.len < 12 or !std.mem.eql(u8, d[0..4], "RIFF") or !std.mem.eql(u8, d[8..12], "WAVE")) return null;
    var off: usize = 12;
    var ch: u16 = 0;
    var rate: u32 = 0;
    var block: u16 = 0;
    while (off + 8 <= d.len) {
        const id = d[off..][0..4];
        const size = std.mem.readInt(u32, d[off + 4 ..][0..4], .little);
        const body = off + 8;
        if (std.mem.eql(u8, id, "fmt ") and body + 16 <= d.len) {
            ch = std.mem.readInt(u16, d[body + 2 ..][0..2], .little);
            rate = std.mem.readInt(u32, d[body + 4 ..][0..4], .little);
            block = std.mem.readInt(u16, d[body + 12 ..][0..2], .little);
        } else if (std.mem.eql(u8, id, "data")) {
            if (block == 0) return null;
            const n = @min(size, d.len - body);
            return .{ .frames = n / block, .channels = ch, .rate = @floatFromInt(rate) };
        }
        off = body + size + (size & 1);
    }
    return null;
}

fn setBuf(buf: []u8, len: *u8, s: []const u8) void {
    const n = @min(s.len, buf.len);
    var start = s.len - n;
    while (start < s.len and (s[start] & 0xc0) == 0x80) start += 1;
    const t = s[start..];
    @memcpy(buf[0..t.len], t);
    len.* = @intCast(t.len);
}

test "wavLen reads the header" {
    const gpa = std.testing.allocator;
    const l = [_]f32{ 0.1, 0.2, 0.3 };
    const bytes = try io_mod.wav.write(gpa, &.{ &l, &l }, 44100, .f32);
    defer gpa.free(bytes);
    const w = wavLen(bytes).?;
    try std.testing.expectEqual(@as(u64, 3), w.frames);
    try std.testing.expectEqual(@as(u16, 2), w.channels);
    try std.testing.expectEqual(@as(f64, 44100), w.rate);
}
