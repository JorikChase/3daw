//! Plug-in check, file-system half (docs/plugcheck.md): finds `.als` sets, reads them read-only,
//! lists the installed plug-ins from their bundle metadata, classifies every plug-in use and
//! writes `report.md`, `report.json` and `state-backup/` into the output folder.
//!
//! Never written to: the sets (opened read-only, mtimes checked before and after) and the
//! plug-in folders (only `Info.plist` / `moduleinfo.json` are read; Celemony bundles are not
//! opened at all). Nothing is instantiated and no scan is triggered.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const als = @import("als.zig");
const pc = @import("plugcheck.zig");

pub const Options = struct {
    /// Folders searched for `.als` sets (recursively, symlinks followed, `Backup/` skipped).
    roots: []const []const u8,
    /// Plug-in folders: `Components` → AU, `VST` → VST2, `VST3` → VST3 (by the last part).
    plugin_dirs: []const []const u8,
    /// Output folder (created).
    out: []const u8,
    /// Write `state-backup/`.
    backup: bool = true,
    /// Progress lines on stderr.
    verbose: bool = false,
};

/// A use kept after its set's XML is freed (state and raw element dropped, sizes kept).
pub const Rec = struct {
    use: pc.Use,
    state_bytes: usize,
    verdict: pc.Verdict,
    /// `state-backup/` folder of this use, relative to the output folder ("" = no backup).
    backup_dir: []const u8 = "",
    product: usize = 0,
};

pub const SetRes = struct {
    path: []const u8,
    /// Shown name: the path below its root.
    rel: []const u8,
    size: u64 = 0,
    creator: []const u8 = "",
    tracks: u32 = 0,
    recs: []Rec = &.{},
    err: []const u8 = "",
    mtime_ok: bool = true,
    /// A byte-identical copy of this earlier set (not counted, not backed up).
    copy_of: []const u8 = "",
};

pub const Product = struct {
    name: []const u8,
    vendor: []const u8,
    ident: pc.Ident,
    /// The name came from a VST2 use (those often carry the vendor: replaced by an AU/VST3 one).
    name_from_vst2: bool = false,
    uses: [3]u32 = .{ 0, 0, 0 },
    broken: [3]u32 = .{ 0, 0, 0 },
    status: [4]u32 = .{ 0, 0, 0, 0 },
    sets: u32 = 0,
    sets_broken: u32 = 0,
    /// A VST3 use of it carries the VST2-compatible class id of a VST2 use of it.
    vst3_compat: bool = false,
    ids: std.ArrayList([]const u8) = .empty,
    /// Rank in the reinstall list (0 = not in it).
    rank: u32 = 0,
    fixes_total: u32 = 0,
};

pub const Result = struct {
    sets: []SetRes,
    products: []Product,
    installed: []const pc.Installed,
    skipped_bundles: []const []const u8,
    backups: []const Backup,
    dataless: []const []const u8,
    reinstall: []const usize,
    out: []const u8,
    counts: Counts,

    pub const Backup = struct { dir: []const u8, files: u32 };
};

pub const Counts = struct {
    sets: u32 = 0,
    sets_read: u32 = 0,
    sets_with_plugins: u32 = 0,
    sets_all_ok: u32 = 0,
    sets_unreadable: u32 = 0,
    uses: u32 = 0,
    status: [4]u32 = .{ 0, 0, 0, 0 },
    placeholders: u32 = 0,
    state_bytes: u64 = 0,
    backed_up: u32 = 0,
    backup_bytes: u64 = 0,
    mtime_changed: u32 = 0,
    copies: u32 = 0,
};

// ---------------------------------------------------------------- finding sets

const Found = struct { path: []const u8, rel: []const u8 };

const Walk = struct {
    ar: std.mem.Allocator,
    io: Io,
    seen_dirs: std.StringHashMapUnmanaged(void) = .empty,
    seen_files: std.StringHashMapUnmanaged(void) = .empty,
    sets: std.ArrayList(Found) = .empty,
    backups: std.ArrayList(Result.Backup) = .empty,
    dataless: std.ArrayList([]const u8) = .empty,

    fn dir(w: *Walk, path: []const u8, rel: []const u8, depth: u32) !void {
        if (depth > 16) return;
        const real = Io.Dir.cwd().realPathFileAlloc(w.io, path, w.ar) catch return;
        if ((try w.seen_dirs.getOrPut(w.ar, real)).found_existing) return;
        var d = Io.Dir.cwd().openDir(w.io, path, .{ .iterate = true }) catch return;
        defer d.close(w.io);
        var names: std.ArrayList([]const u8) = .empty;
        var kinds: std.ArrayList(Io.File.Kind) = .empty;
        var it = d.iterate();
        while (it.next(w.io) catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            var kind = e.kind;
            if (kind == .sym_link) kind = (d.statFile(w.io, e.name, .{}) catch continue).kind;
            try names.append(w.ar, try w.ar.dupe(u8, e.name));
            try kinds.append(w.ar, kind);
        }
        // stable order: by name
        const idx = try w.ar.alloc(usize, names.items.len);
        for (idx, 0..) |*x, i| x.* = i;
        std.mem.sort(usize, idx, names.items, struct {
            fn lt(n: [][]const u8, a: usize, b: usize) bool {
                return std.mem.order(u8, n[a], n[b]) == .lt;
            }
        }.lt);
        for (idx) |i| {
            const name = names.items[i];
            const sub = try std.fs.path.join(w.ar, &.{ path, name });
            const sub_rel = if (rel.len == 0) name else try std.fs.path.join(w.ar, &.{ rel, name });
            switch (kinds.items[i]) {
                .directory => {
                    if (std.mem.eql(u8, name, "Backup")) {
                        try w.backups.append(w.ar, .{ .dir = sub_rel, .files = countAls(w.io, sub) });
                        continue;
                    }
                    try w.dir(sub, sub_rel, depth + 1);
                },
                .file => if (isAls(name)) {
                    const r = Io.Dir.cwd().realPathFileAlloc(w.io, sub, w.ar) catch continue;
                    if ((try w.seen_files.getOrPut(w.ar, r)).found_existing) continue;
                    if (isDataless(r)) {
                        try w.dataless.append(w.ar, sub_rel);
                        continue;
                    }
                    try w.sets.append(w.ar, .{ .path = r, .rel = sub_rel });
                },
                else => {},
            }
        }
    }
};

fn isAls(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".als") and !std.mem.startsWith(u8, name, "._");
}

fn countAls(io: Io, path: []const u8) u32 {
    var d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var n: u32 = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |e| if (isAls(e.name)) {
        n += 1;
    };
    return n;
}

extern "c" fn stat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

/// File Provider placeholders whose bytes are not on disk: reading one would download it.
fn isDataless(path: []const u8) bool {
    if (builtin.os.tag != .macos) return false;
    var zb: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= zb.len) return false;
    @memcpy(zb[0..path.len], path);
    zb[path.len] = 0;
    var st: std.c.Stat = undefined;
    if (stat(zb[0..path.len :0], &st) != 0) return false;
    return st.flags & 0x40000000 != 0; // SF_DATALESS
}

// ---------------------------------------------------------------- installed plug-ins

fn formatOfDir(path: []const u8) ?pc.Format {
    const base = std.fs.path.basename(path);
    if (std.ascii.eqlIgnoreCase(base, "Components")) return .au;
    if (std.ascii.eqlIgnoreCase(base, "VST")) return .vst2;
    if (std.ascii.eqlIgnoreCase(base, "VST3")) return .vst3;
    return null;
}

fn bundleExt(f: pc.Format) []const u8 {
    return switch (f) {
        .au => ".component",
        .vst2 => ".vst",
        .vst3 => ".vst3",
    };
}

/// Celemony / ARA bundles are never opened (not even their Info.plist).
fn untouchable(path: []const u8) bool {
    const words = [_][]const u8{ "celemony", "melodyne" };
    for (words) |w| if (std.ascii.indexOfIgnoreCase(path, w) != null) return true;
    return false;
}

pub fn inventory(ar: std.mem.Allocator, io: Io, dirs: []const []const u8, out: *std.ArrayList(pc.Installed), skipped: *std.ArrayList([]const u8)) !void {
    for (dirs) |root| {
        const f = formatOfDir(root) orelse continue;
        try invDir(ar, io, f, root, 0, out, skipped);
    }
}

fn invDir(ar: std.mem.Allocator, io: Io, f: pc.Format, path: []const u8, depth: u32, out: *std.ArrayList(pc.Installed), skipped: *std.ArrayList([]const u8)) !void {
    if (depth > 3) return;
    var d = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    var subs: std.ArrayList([]const u8) = .empty;
    while (it.next(io) catch null) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        try subs.append(ar, try ar.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, subs.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    for (subs.items) |name| {
        const sub = try std.fs.path.join(ar, &.{ path, name });
        if (std.ascii.endsWithIgnoreCase(name, bundleExt(f))) {
            if (untouchable(sub)) {
                try skipped.append(ar, sub);
                continue;
            }
            const plist_path = try std.fs.path.join(ar, &.{ sub, "Contents", "Info.plist" });
            const info = Io.Dir.cwd().readFileAlloc(io, plist_path, ar, .limited(8 << 20)) catch "";
            const mi: []const u8 = if (f == .vst3) blk: {
                const p = try std.fs.path.join(ar, &.{ sub, "Contents", "Resources", "moduleinfo.json" });
                break :blk Io.Dir.cwd().readFileAlloc(io, p, ar, .limited(8 << 20)) catch "";
            } else "";
            try pc.bundleEntries(ar, f, sub, info, mi, out);
        } else {
            const st = Io.Dir.cwd().statFile(io, sub, .{}) catch continue;
            if (st.kind == .directory) try invDir(ar, io, f, sub, depth + 1, out, skipped);
        }
    }
}

// ---------------------------------------------------------------- the run

pub fn run(gpa: std.mem.Allocator, ar: std.mem.Allocator, io: Io, o: Options) !Result {
    var w: Walk = .{ .ar = ar, .io = io };
    for (o.roots) |r| try w.dir(r, "", 0);

    var inst: std.ArrayList(pc.Installed) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    try inventory(ar, io, o.plugin_dirs, &inst, &skipped);
    const inv = try pc.Inventory.init(ar, inst.items);

    try Io.Dir.cwd().createDirPath(io, o.out);
    const backup_root = try std.fs.path.join(ar, &.{ o.out, "state-backup" });
    if (o.backup) try freshBackupDir(io, backup_root);

    var used_dirs: std.StringHashMapUnmanaged(void) = .empty;
    var index: std.ArrayList(IndexRow) = .empty;
    var counts: Counts = .{};
    var products: std.ArrayList(Product) = .empty;
    var contents: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    const sets = try ar.alloc(SetRes, w.sets.items.len);

    for (w.sets.items, sets, 0..) |f, *sr, si| {
        sr.* = .{ .path = f.path, .rel = f.rel };
        counts.sets += 1;
        if (o.verbose) std.debug.print("[{d}/{d}] {s}\n", .{ si + 1, sets.len, f.rel });
        const before = Io.Dir.cwd().statFile(io, f.path, .{}) catch |e| {
            sr.err = @errorName(e);
            counts.sets_unreadable += 1;
            continue;
        };
        sr.size = before.size;
        var set_arena = std.heap.ArenaAllocator.init(gpa);
        defer set_arena.deinit();
        const sa = set_arena.allocator();
        // readFileAlloc opens the file read-only
        const gz = Io.Dir.cwd().readFileAlloc(io, f.path, sa, .limited(2 << 30)) catch |e| {
            sr.err = @errorName(e);
            counts.sets_unreadable += 1;
            continue;
        };
        const h = try contents.getOrPut(ar, std.hash.Wyhash.hash(0, gz));
        if (h.found_existing) {
            sr.copy_of = h.value_ptr.*;
            counts.sets -= 1;
            counts.copies += 1;
            continue;
        }
        h.value_ptr.* = f.rel;
        const scan = readSet(sa, gz) catch |e| {
            sr.err = @errorName(e);
            counts.sets_unreadable += 1;
            continue;
        };
        if (Io.Dir.cwd().statFile(io, f.path, .{})) |after| {
            sr.mtime_ok = after.mtime.nanoseconds == before.mtime.nanoseconds and after.size == before.size;
        } else |_| {}
        if (!sr.mtime_ok) counts.mtime_changed += 1;
        counts.sets_read += 1;
        sr.creator = try ar.dupe(u8, scan.creator);
        sr.tracks = scan.tracks;
        sr.recs = try ar.alloc(Rec, scan.uses.len);
        if (scan.uses.len > 0) counts.sets_with_plugins += 1;
        var all_ok = true;
        const set_dir = if (o.backup and scan.uses.len > 0) try uniqueDir(ar, &used_dirs, f.rel) else "";
        for (scan.uses, sr.recs, 0..) |*u, *rec, ui| {
            const v = try pc.classify(sa, &inv, u);
            if (v.status != .ok) all_ok = false;
            counts.uses += 1;
            counts.status[@intFromEnum(v.status)] += 1;
            if (u.placeholder) counts.placeholders += 1;
            counts.state_bytes += u.stateBytes();
            rec.* = .{ .use = try keep(ar, u), .state_bytes = u.stateBytes(), .verdict = v };
            if (o.backup) {
                const sub = try useDirName(ar, ui, u);
                rec.backup_dir = try std.fs.path.join(ar, &.{ "state-backup", set_dir, sub });
                const n = try writeBackup(sa, io, o.out, rec.backup_dir, f, u, v);
                counts.backed_up += 1;
                counts.backup_bytes += n;
                try index.append(ar, .{ .set = f.rel, .rec = rec });
            }
        }
        if (all_ok and scan.uses.len > 0) counts.sets_all_ok += 1;
        // products
        for (sr.recs) |*rec| {
            const id = try pc.ident(ar, rec.use.name, rec.use.manufacturer);
            var pi: ?usize = null;
            for (products.items, 0..) |*p, k| if (p.ident.same(id)) {
                pi = k;
                break;
            };
            if (pi == null) {
                try products.append(ar, .{ .name = rec.use.name, .vendor = rec.use.manufacturer, .ident = id, .name_from_vst2 = rec.use.format == .vst2 });
                pi = products.items.len - 1;
            }
            rec.product = pi.?;
            const p = &products.items[pi.?];
            if (p.name_from_vst2 and rec.use.format != .vst2) {
                p.name = rec.use.name;
                p.name_from_vst2 = false;
            }
            if (p.vendor.len == 0) p.vendor = rec.use.manufacturer;
            const fi = @intFromEnum(rec.use.format);
            p.uses[fi] += 1;
            p.status[@intFromEnum(rec.verdict.status)] += 1;
            if (rec.verdict.status != .ok) p.broken[fi] += 1;
            var ib: [64]u8 = undefined;
            const idt = rec.use.idText(&ib);
            if (idt.len > 0) {
                const full = try std.fmt.allocPrint(ar, "{s} {s}", .{ rec.use.format.label(), idt });
                var have = false;
                for (p.ids.items) |x| if (std.mem.eql(u8, x, full)) {
                    have = true;
                };
                if (!have) try p.ids.append(ar, full);
            }
        }
        // per-set product counts
        for (products.items, 0..) |*p, k| {
            var in = false;
            var br = false;
            for (sr.recs) |rec| if (rec.product == k) {
                in = true;
                if (rec.verdict.status != .ok) br = true;
            };
            if (in) p.sets += 1;
            if (br) p.sets_broken += 1;
        }
    }
    // VST2-compatible VST3 ids seen in the sets
    for (sets) |sr| for (sr.recs) |a| {
        const v2 = a.use.vst3CompatId() orelse continue;
        for (sets) |sr2| for (sr2.recs) |b| {
            if (b.use.format == .vst2 and b.use.has_id and b.use.vst2_id == v2 and b.product == a.product) products.items[a.product].vst3_compat = true;
        };
    };

    const reinstall = try rankReinstall(ar, sets, products.items);
    const res: Result = .{
        .sets = sets,
        .products = products.items,
        .installed = inst.items,
        .skipped_bundles = skipped.items,
        .backups = w.backups.items,
        .dataless = w.dataless.items,
        .reinstall = reinstall,
        .out = o.out,
        .counts = counts,
    };
    if (o.backup) try writeIndex(ar, io, backup_root, index.items);
    try writeReport(ar, io, &res, o);
    return res;
}

fn readSet(ar: std.mem.Allocator, gz: []const u8) !pc.SetScan {
    const xml = try als.gunzip(ar, gz);
    return pc.scanSet(ar, xml);
}

/// The use without what points into the set's XML (state, raw element), strings copied.
fn keep(ar: std.mem.Allocator, u: *const pc.Use) !pc.Use {
    var k = u.*;
    inline for (.{ "track", "track_kind", "pos", "name", "user_name", "manufacturer", "path", "browser", "device_id" }) |f| @field(k, f) = try ar.dupe(u8, @field(u, f));
    k.state_main = "";
    k.state_ctrl = "";
    k.raw = "";
    return k;
}

/// Products with broken uses, most affected sets first; `fixes_total` = sets with every
/// plug-in working once this and all products above it are installed.
fn rankReinstall(ar: std.mem.Allocator, sets: []const SetRes, products: []Product) ![]usize {
    var list: std.ArrayList(usize) = .empty;
    for (products, 0..) |p, i| if (p.sets_broken > 0) try list.append(ar, i);
    std.mem.sort(usize, list.items, products, struct {
        fn lt(ps: []Product, a: usize, b: usize) bool {
            if (ps[a].sets_broken != ps[b].sets_broken) return ps[a].sets_broken > ps[b].sets_broken;
            const ua = ps[a].broken[0] + ps[a].broken[1] + ps[a].broken[2];
            const ub = ps[b].broken[0] + ps[b].broken[1] + ps[b].broken[2];
            if (ua != ub) return ua > ub;
            return std.mem.order(u8, ps[a].name, ps[b].name) == .lt;
        }
    }.lt);
    const done = try ar.alloc(bool, products.len);
    @memset(done, false);
    for (list.items, 1..) |pi, rank| {
        done[pi] = true;
        products[pi].rank = @intCast(rank);
        var n: u32 = 0;
        for (sets) |sr| {
            var any_broken = false;
            var all = true;
            for (sr.recs) |rec| if (rec.verdict.status != .ok) {
                any_broken = true;
                if (!done[rec.product]) all = false;
            };
            if (any_broken and all) n += 1;
        }
        products[pi].fixes_total = n;
    }
    return list.items;
}

// ---------------------------------------------------------------- state backup

fn freshBackupDir(io: Io, path: []const u8) !void {
    // only a folder this tool wrote (it has our index) is replaced
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    const marker = try std.fmt.bufPrint(&mb, "{s}/index.tsv", .{path});
    if (Io.Dir.cwd().statFile(io, marker, .{})) |_| {
        try Io.Dir.cwd().deleteTree(io, path);
    } else |_| {}
    try Io.Dir.cwd().createDirPath(io, path);
}

/// A file-system-safe name: no slashes, no control characters, no leading dots, ≤ 80 bytes.
pub fn safeName(ar: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        const c: u8 = switch (ch) {
            '/', '\\', ':', '*', '?', '"', '<', '>', '|' => '_',
            0...0x1f, 0x7f => '_',
            else => ch,
        };
        if (out.items.len == 0 and (c == '.' or c == ' ')) continue;
        try out.append(ar, c);
    }
    // cut at 80 bytes on a UTF-8 boundary
    var n = @min(out.items.len, 80);
    while (n > 0 and n < out.items.len and (out.items[n] & 0xc0) == 0x80) n -= 1;
    const r = std.mem.trimEnd(u8, out.items[0..n], " .");
    return if (r.len == 0) "_" else r;
}

fn uniqueDir(ar: std.mem.Allocator, used: *std.StringHashMapUnmanaged(void), rel: []const u8) ![]const u8 {
    // "Song Project/Song.als" → "Song Project__Song"
    var parts: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |p| {
        if (parts.items.len > 0) try parts.appendSlice(ar, "__");
        try parts.appendSlice(ar, p);
    }
    var base = parts.items;
    if (std.ascii.endsWithIgnoreCase(base, ".als")) base = base[0 .. base.len - 4];
    const name = try safeName(ar, if (base.len > 120) base[base.len - 120 ..] else base);
    var cand = name;
    var k: u32 = 2;
    while (used.contains(cand)) : (k += 1) cand = try std.fmt.allocPrint(ar, "{s} ({d})", .{ name, k });
    try used.put(ar, cand, {});
    return cand;
}

fn useDirName(ar: std.mem.Allocator, i: usize, u: *const pc.Use) ![]const u8 {
    const s = try std.fmt.allocPrint(ar, "{d:0>3} {s} - {s} - {s} {s}", .{ i + 1, u.track, u.pos, u.format.label(), u.name });
    return safeName(ar, s);
}

const IndexRow = struct { set: []const u8, rec: *const Rec };

/// device.xml (the element as Live wrote it: restorable as is), the decoded state, and
/// descriptor.json. Returns the bytes written.
fn writeBackup(ar: std.mem.Allocator, io: Io, out: []const u8, rel_dir: []const u8, f: Found, u: *const pc.Use, v: pc.Verdict) !u64 {
    const d = try std.fs.path.join(ar, &.{ out, rel_dir });
    try Io.Dir.cwd().createDirPath(io, d);
    var total: u64 = 0;
    const files = [_]struct { name: []const u8, data: []const u8 }{
        .{ .name = "device.xml", .data = u.raw },
        .{ .name = switch (u.format) {
            .vst3 => "vst3-processor-state.bin",
            .au => "au-classinfo.plist",
            .vst2 => if (u.vst2_params_only) "vst2-parameters.f32" else "vst2-chunk.bin",
        }, .data = u.state_main },
        .{ .name = "vst3-controller-state.bin", .data = u.state_ctrl },
    };
    for (files) |x| {
        if (x.data.len == 0) continue;
        const p = try std.fs.path.join(ar, &.{ d, x.name });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = x.data });
        total += x.data.len;
    }
    var ib: [64]u8 = undefined;
    var vb: [32]u8 = undefined;
    const desc = .{
        .set = f.path,
        .track = u.track,
        .track_kind = u.track_kind,
        .track_index = u.track_index,
        .chain_position = u.pos,
        .format = u.format.label(),
        .name = u.name,
        .user_name = u.user_name,
        .manufacturer = u.manufacturer,
        .id = u.idText(&ib),
        .au_version = pc.auVersionText(u.au_version, &vb),
        .vst2_path = u.path,
        .live_browser_path = u.browser,
        .live_device_id = u.device_id,
        .on = u.on,
        .placeholder = u.placeholder,
        .instrument = u.instrument,
        .state_bytes = u.stateBytes(),
        .state_hash = std.fmt.allocPrint(ar, "{x:0>16}", .{std.hash.Wyhash.hash(0, u.state_main) ^ std.hash.Wyhash.hash(1, u.state_ctrl)}) catch "",
        .state_unreadable = u.state_error,
        .status = v.status.label(),
    };
    const js = try std.json.Stringify.valueAlloc(ar, desc, .{ .whitespace = .indent_2 });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ d, "descriptor.json" }), .data = js });
    return total + js.len;
}

fn writeIndex(ar: std.mem.Allocator, io: Io, root: []const u8, rows: []const IndexRow) !void {
    var aw: Io.Writer.Allocating = .init(ar);
    const wr = &aw.writer;
    try wr.writeAll("set\ttrack\tposition\tformat\tplug-in\tmanufacturer\tid\tstate_bytes\tstatus\tfolder\n");
    for (rows) |r| {
        const u = &r.rec.use;
        var ib: [64]u8 = undefined;
        try wr.print("{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{d}\t{s}\t{s}\n", .{ tsv(r.set), tsv(u.track), tsv(u.pos), u.format.label(), tsv(u.name), tsv(u.manufacturer), u.idText(&ib), r.rec.state_bytes, r.rec.verdict.status.label(), tsv(r.rec.backup_dir) });
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ root, "index.tsv" }), .data = aw.written() });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ root, "RESTORE.md" }), .data = restore_note });
}

fn tsv(s: []const u8) []const u8 {
    // tabs and newlines do not occur in Live names in practice; shown as is otherwise
    return s;
}

pub const restore_note =
    \\# Restoring a backed-up plug-in state
    \\
    \\Each folder holds one plug-in device from one set, named `<n> <track> - <chain position> - <format> <plug-in>`:
    \\
    \\- `device.xml`: the device element exactly as Live saved it (descriptor and state, hex-encoded).
    \\- `vst3-processor-state.bin` / `vst3-controller-state.bin`: a VST3's component and controller state
    \\  (Live's `#zip#` wrapper already inflated).
    \\- `au-classinfo.plist`: an AU's ClassInfo property list (`kAudioUnitProperty_ClassInfo`).
    \\- `vst2-chunk.bin` (the plug-in's own chunk) or `vst2-parameters.f32` (only the parameter values).
    \\- `descriptor.json`: where it was, what it is, its id, and the state's hash.
    \\
    \\Ways back, once the plug-in is installed again:
    \\
    \\1. **Live, same format and id.** Nothing to do: the set still holds the state; it loads when the
    \\   plug-in is found. Use the backup only if the set was re-saved after the plug-in came up dead
    \\   (Live then keeps the state only if the device was left in place, untouched).
    \\2. **Live, set lost its state.** Copy the set (never edit the original), decompress it (`gunzip -c`),
    \\   replace the device element with `device.xml`, recompress (`gzip`), open the copy.
    \\3. **3DAW.** Importing a `.als` (D130) restores VST3 and AU state through the plug-in's own
    \\   `setStateInformation` (JUCE shim): VST3 = processor + controller state, AU = the ClassInfo plist.
    \\   A later tool can do the same from this folder: load the plug-in by its id, then hand it
    \\   `vst3-*.bin` or `au-classinfo.plist`. VST2 is not hosted by 3DAW; its chunk works only in a
    \\   VST2 host, or through a VST3 whose class id is VST2-compatible (Live migrates those itself).
    \\4. **Other format.** A state does not move between AU and VST3 in general. Some vendors read each
    \\   other's (same chunk inside); try it on a copy and compare by ear.
    \\
;

// ---------------------------------------------------------------- report

fn pct(n: u32, total: u32) f64 {
    return if (total == 0) 0 else 100.0 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(total));
}

fn md(s: []const u8, ar: std.mem.Allocator) []const u8 {
    if (std.mem.indexOfAny(u8, s, "|\n") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| switch (c) {
        '|' => out.appendSlice(ar, "\\|") catch return s,
        '\n' => out.append(ar, ' ') catch return s,
        else => out.append(ar, c) catch return s,
    };
    return out.items;
}

fn fmtBytes(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1 << 20) std.fmt.bufPrint(buf, "{d:.1} MB", .{f / (1 << 20)}) else if (n >= 1 << 10) std.fmt.bufPrint(buf, "{d:.1} KB", .{f / (1 << 10)}) else std.fmt.bufPrint(buf, "{d} B", .{n})) catch "";
}

fn formatsText(ar: std.mem.Allocator, counts: [3]u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // VST3 first (Live prefers it), then AU, then VST2
    const order = [_]pc.Format{ .vst3, .au, .vst2 };
    for (order) |f| {
        const n = counts[@intFromEnum(f)];
        if (n == 0) continue;
        if (out.items.len > 0) try out.appendSlice(ar, " + ");
        try out.print(ar, "{s} ({d})", .{ f.label(), n });
    }
    return out.items;
}

fn writeReport(ar: std.mem.Allocator, io: Io, r: *const Result, o: Options) !void {
    var aw: Io.Writer.Allocating = .init(ar);
    const w = &aw.writer;
    const c = r.counts;
    var bb: [32]u8 = undefined;
    var bb2: [32]u8 = undefined;
    try w.writeAll("# Plug-in check of Live sets\n\n");
    try w.writeAll("Private: this report names your sets. It is written outside the 3DAW repository and must not go into it.\n\n");
    try w.writeAll("Searched: ");
    for (o.roots, 0..) |x, i| try w.print("{s}`{s}`", .{ if (i > 0) ", " else "", x });
    try w.writeAll("  \nPlug-in folders: ");
    for (o.plugin_dirs, 0..) |x, i| try w.print("{s}`{s}`", .{ if (i > 0) ", " else "", x });
    try w.writeAll("\n\n## Summary\n\n");
    try w.print("- **{d} sets** read ({d} unreadable), {d} with third-party plug-ins: **{d} with every plug-in working, {d} with at least one problem**.\n", .{ c.sets_read, c.sets_unreadable, c.sets_with_plugins, c.sets_all_ok, c.sets_with_plugins - c.sets_all_ok });
    try w.print("- **{d} plug-in uses** ({d} distinct plug-ins):\n", .{ c.uses, r.products.len });
    const sts = [_]pc.Status{ .ok, .wrong_format, .other_version, .missing };
    for (sts) |s| try w.print("  - {s}: **{d}** ({d:.1}%)\n", .{ s.label(), c.status[@intFromEnum(s)], pct(c.status[@intFromEnum(s)], c.uses) });
    try w.print("- {d} uses were already placeholders when the set was last saved (the plug-in was missing then too).\n", .{c.placeholders});
    try w.print("- Installed plug-ins found: {d} classes in {d} bundle folders", .{ r.installed.len, o.plugin_dirs.len });
    if (r.skipped_bundles.len > 0) try w.print(" ({d} Celemony/ARA bundles not opened)", .{r.skipped_bundles.len});
    try w.writeAll(".\n");
    var backups: u32 = 0;
    for (r.backups) |b| backups += b.files;
    try w.print("- Live `Backup/` folders: {d} ({d} older set versions), not scanned.\n", .{ r.backups.len, backups });
    if (c.copies > 0) try w.print("- {d} byte-identical copies of other sets skipped (listed at the end).\n", .{c.copies});
    if (r.dataless.len > 0) try w.print("- {d} sets are cloud placeholders (not on disk): not read, so nothing gets downloaded.\n", .{r.dataless.len});
    try w.print("- Saved plug-in state: {s} in total; backed up {d} devices to `state-backup/` ({s}).\n", .{ fmtBytes(&bb, c.state_bytes), c.backed_up, fmtBytes(&bb2, c.backup_bytes) });
    try w.print("- Read-only check: {d} of {d} sets had the same size and modification time after reading.\n\n", .{ c.sets_read - c.mtime_changed, c.sets_read });

    try w.writeAll("How to read it: **OK** = this exact format and id is installed (Apple's own AUs count as installed: they come with macOS). **wrong format** = the plug-in is installed, but as another format (AU vs VST3 vs VST2). **different major version** = another major version is installed (Ozone 11 vs 12, Pro-Q 3 vs 4 have separate ids). **missing** = no format of it installed. ");
    try w.writeAll("VST2 plug-ins keep their unique id inside the binary, so installed VST2s are matched by name; so are VST3s without `moduleinfo.json`. Live does not store a plug-in's version in the set (AU ClassInfo does: shown where stored).\n\n");

    // reinstall list
    try w.writeAll("## Reinstall list (ranked by impact)\n\n");
    if (r.reinstall.len == 0) try w.writeAll("Nothing to reinstall.\n\n") else {
        try w.writeAll("\"Fixes\" = sets that use it in a broken way; \"all working after\" = sets with every plug-in working once this and every row above it are installed.\n\n");
        try w.writeAll("| # | Install | Formats your sets use (broken uses) | Fixes sets | All working after | Note |\n|---|---|---|---|---|---|\n");
        for (r.reinstall, 1..) |pi, i| {
            const p = &r.products[pi];
            var note: std.ArrayList(u8) = .empty;
            if (p.vst3_compat and p.broken[@intFromEnum(pc.Format.vst2)] > 0) try note.appendSlice(ar, "its VST3 loads the VST2 uses' state (VST2-compatible id; Live migrates) ");
            if (p.status[@intFromEnum(pc.Status.wrong_format)] > 0) try note.print(ar, "{d} uses: another format installed ", .{p.status[@intFromEnum(pc.Status.wrong_format)]});
            if (p.status[@intFromEnum(pc.Status.other_version)] > 0) try note.print(ar, "{d} uses: another major version installed ", .{p.status[@intFromEnum(pc.Status.other_version)]});
            try w.print("| {d} | **{s}**{s}{s} | {s} | {d} | {d} | {s} |\n", .{ i, md(p.name, ar), if (p.vendor.len > 0) " — " else "", md(p.vendor, ar), try formatsText(ar, p.broken), p.sets_broken, p.fixes_total, note.items });
        }
        try w.writeAll("\n");
    }

    // per plug-in
    try w.writeAll("## Per plug-in\n\n| Plug-in | Vendor | Uses by format | Sets | OK | Wrong format | Other version | Missing | Ids in the sets |\n|---|---|---|---|---|---|---|---|---|\n");
    const order = try ar.alloc(usize, r.products.len);
    for (order, 0..) |*x, i| x.* = i;
    std.mem.sort(usize, order, r.products, struct {
        fn lt(ps: []const Product, a: usize, b: usize) bool {
            if (ps[a].sets != ps[b].sets) return ps[a].sets > ps[b].sets;
            return std.mem.order(u8, ps[a].name, ps[b].name) == .lt;
        }
    }.lt);
    for (order) |pi| {
        const p = &r.products[pi];
        var ids: std.ArrayList(u8) = .empty;
        for (p.ids.items, 0..) |x, k| {
            if (k > 0) try ids.appendSlice(ar, "; ");
            try ids.print(ar, "`{s}`", .{x});
        }
        try w.print("| {s} | {s} | {s} | {d} | {d} | {d} | {d} | {d} | {s} |\n", .{ md(p.name, ar), md(p.vendor, ar), try formatsText(ar, p.uses), p.sets, p.status[0], p.status[1], p.status[2], p.status[3], ids.items });
    }

    // installed
    try w.writeAll("\n## Installed (from bundle metadata)\n\n");
    if (r.installed.len == 0) try w.writeAll("None found.\n") else {
        try w.writeAll("| Format | Name | Vendor | Version | Id | Read from | Bundle |\n|---|---|---|---|---|---|---|\n");
        for (r.installed) |it| {
            var ib: [64]u8 = undefined;
            const id: []const u8 = if (!it.has_id) "(by name)" else switch (it.format) {
                .au => blk: {
                    const u: pc.Use = .{ .format = .au, .au = it.au, .has_id = true };
                    break :blk try ar.dupe(u8, u.idText(&ib));
                },
                .vst3 => try ar.dupe(u8, pc.hex16(&it.vst3, &ib)),
                .vst2 => "(in the binary)",
            };
            try w.print("| {s} | {s} | {s} | {s} | `{s}` | {s} | `{s}` |\n", .{ it.format.label(), md(it.name, ar), md(it.vendor, ar), it.version, id, it.source, it.bundle });
        }
    }
    for (r.skipped_bundles) |s| try w.print("- not opened (Celemony/ARA): `{s}`\n", .{s});

    // per set
    try w.writeAll("\n## Per set\n\n");
    for (r.sets) |sr| {
        if (sr.err.len > 0) {
            try w.print("### {s}\n\nUnreadable: {s}\n\n", .{ md(sr.rel, ar), sr.err });
            continue;
        }
        if (sr.recs.len == 0) continue;
        var bad: u32 = 0;
        for (sr.recs) |rec| if (rec.verdict.status != .ok) {
            bad += 1;
        };
        try w.print("### {s}\n\n{d} plug-ins, {d} not OK. {s}\n\n", .{ md(sr.rel, ar), sr.recs.len, bad, sr.creator });
        try w.writeAll("| Track | Position | Format | Plug-in | Vendor | Id | State | Status |\n|---|---|---|---|---|---|---|---|\n");
        for (sr.recs) |rec| {
            const u = &rec.use;
            var ib: [64]u8 = undefined;
            var vb: [32]u8 = undefined;
            var sb: [32]u8 = undefined;
            var st: std.ArrayList(u8) = .empty;
            try st.appendSlice(ar, rec.verdict.status.label());
            if (rec.verdict.match) |m| try st.print(ar, " ({s} {s}{s}{s})", .{ m.format.label(), m.name, if (m.version.len > 0) " " else "", m.version });
            if (rec.verdict.vst3_loads_vst2) try st.appendSlice(ar, ", VST3 loads its state");
            if (rec.verdict.by_name and rec.verdict.status == .ok) try st.appendSlice(ar, ", matched by name");
            if (rec.verdict.builtin) try st.appendSlice(ar, " (part of macOS)");
            if (u.placeholder) try st.appendSlice(ar, ", already a placeholder");
            if (!u.on) try st.appendSlice(ar, ", off");
            const ver = pc.auVersionText(u.au_version, &vb);
            try w.print("| {s} | {s} | {s} | {s}{s}{s} | {s} | `{s}` | {s} | {s} |\n", .{ md(u.track, ar), md(u.pos, ar), u.format.label(), md(u.name, ar), if (ver.len > 0) " " else "", ver, md(u.manufacturer, ar), u.idText(&ib), fmtBytes(&sb, rec.state_bytes), st.items });
        }
        try w.writeAll("\n");
    }
    if (r.backups.len > 0) {
        try w.writeAll("## Live Backup folders (not scanned)\n\n");
        for (r.backups) |b| try w.print("- {s}: {d} sets\n", .{ md(b.dir, ar), b.files });
        try w.writeAll("\n");
    }
    if (c.copies > 0) {
        try w.writeAll("## Byte-identical copies (not counted)\n\n");
        for (r.sets) |sr| if (sr.copy_of.len > 0) try w.print("- {s} = {s}\n", .{ md(sr.rel, ar), md(sr.copy_of, ar) });
        try w.writeAll("\n");
    }
    if (r.dataless.len > 0) {
        try w.writeAll("## Not on disk (cloud placeholders, not read)\n\n");
        for (r.dataless) |d| try w.print("- {s}\n", .{md(d, ar)});
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ r.out, "report.md" }), .data = aw.written() });
    try writeJson(ar, io, r);
}

fn writeJson(ar: std.mem.Allocator, io: Io, r: *const Result) !void {
    const JUse = struct { track: []const u8, track_kind: []const u8, position: []const u8, format: []const u8, name: []const u8, manufacturer: []const u8, id: []const u8, au_version: []const u8, vst2_path: []const u8, on: bool, placeholder: bool, state_bytes: usize, status: []const u8, matched: []const u8, matched_by_name: bool, vst3_loads_vst2_state: bool, product: []const u8, backup: []const u8 };
    const JSet = struct { path: []const u8, rel: []const u8, copy_of: []const u8, error_name: []const u8, creator: []const u8, tracks: u32, unchanged_after_read: bool, plugins: []JUse };
    const JProd = struct { name: []const u8, vendor: []const u8, major: []const u8, uses: [3]u32, broken: [3]u32, ok: u32, wrong_format: u32, other_version: u32, missing: u32, sets: u32, sets_broken: u32, rank: u32, all_working_after: u32, vst3_loads_vst2: bool, ids: []const []const u8 };
    const JInst = struct { format: []const u8, name: []const u8, vendor: []const u8, version: []const u8, id: []const u8, source: []const u8, bundle: []const u8 };
    const sets = try ar.alloc(JSet, r.sets.len);
    for (r.sets, sets) |sr, *js| {
        const us = try ar.alloc(JUse, sr.recs.len);
        for (sr.recs, us) |rec, *ju| {
            const u = &rec.use;
            var ib: [64]u8 = undefined;
            var vb: [32]u8 = undefined;
            ju.* = .{
                .track = u.track,
                .track_kind = u.track_kind,
                .position = u.pos,
                .format = u.format.label(),
                .name = u.name,
                .manufacturer = u.manufacturer,
                .id = try ar.dupe(u8, u.idText(&ib)),
                .au_version = try ar.dupe(u8, pc.auVersionText(u.au_version, &vb)),
                .vst2_path = u.path,
                .on = u.on,
                .placeholder = u.placeholder,
                .state_bytes = rec.state_bytes,
                .status = rec.verdict.status.label(),
                .matched = if (rec.verdict.match) |m| m.bundle else "",
                .matched_by_name = rec.verdict.by_name,
                .vst3_loads_vst2_state = rec.verdict.vst3_loads_vst2,
                .product = r.products[rec.product].name,
                .backup = rec.backup_dir,
            };
        }
        js.* = .{ .path = sr.path, .rel = sr.rel, .copy_of = sr.copy_of, .error_name = sr.err, .creator = sr.creator, .tracks = sr.tracks, .unchanged_after_read = sr.mtime_ok, .plugins = us };
    }
    const prods = try ar.alloc(JProd, r.products.len);
    for (r.products, prods) |p, *jp| jp.* = .{ .name = p.name, .vendor = p.vendor, .major = p.ident.major, .uses = p.uses, .broken = p.broken, .ok = p.status[0], .wrong_format = p.status[1], .other_version = p.status[2], .missing = p.status[3], .sets = p.sets, .sets_broken = p.sets_broken, .rank = p.rank, .all_working_after = p.fixes_total, .vst3_loads_vst2 = p.vst3_compat, .ids = p.ids.items };
    const inst = try ar.alloc(JInst, r.installed.len);
    for (r.installed, inst) |it, *ji| {
        var ib: [64]u8 = undefined;
        const id: []const u8 = if (!it.has_id) "" else if (it.format == .vst3) try ar.dupe(u8, pc.hex16(&it.vst3, &ib)) else blk: {
            const u: pc.Use = .{ .format = .au, .au = it.au, .has_id = true };
            break :blk try ar.dupe(u8, u.idText(&ib));
        };
        ji.* = .{ .format = it.format.label(), .name = it.name, .vendor = it.vendor, .version = it.version, .id = id, .source = it.source, .bundle = it.bundle };
    }
    const doc = .{
        .format_order = [_][]const u8{ "AU", "VST2", "VST3" },
        .counts = r.counts,
        .reinstall = r.reinstall,
        .products = prods,
        .installed = inst,
        .not_opened = r.skipped_bundles,
        .backups = r.backups,
        .not_on_disk = r.dataless,
        .sets = sets,
    };
    const js = try std.json.Stringify.valueAlloc(ar, doc, .{ .whitespace = .indent_1 });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ r.out, "report.json" }), .data = js });
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn gzip(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var aw = try Io.Writer.Allocating.initCapacity(gpa, 256);
    errdefer aw.deinit();
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var c = try std.compress.flate.Compress.init(&aw.writer, &buf, .gzip, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

test "plugcheck run: synthetic sets and bundles, read-only, report + backup" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const base = try ar.dupe(u8, pb[0..try tmp.dir.realPath(io, &pb)]);
    const d = tmp.dir;

    // sets: one gzip'd, one in a Backup folder, one duplicate through a symlinked folder
    try d.createDirPath(io, "sound/Song Project/Backup");
    try d.writeFile(io, .{ .sub_path = "sound/Song Project/Song.als", .data = try gzip(ar, pc.test_set) });
    try d.writeFile(io, .{ .sub_path = "sound/Song Project/Backup/Song [2026-01-01].als", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "sound/Empty.als", .data = try gzip(ar, "<Ableton><LiveSet><Tracks/></LiveSet></Ableton>") });
    try d.writeFile(io, .{ .sub_path = "sound/Song copy.als", .data = try d.readFileAlloc(io, "sound/Song Project/Song.als", ar, .limited(1 << 20)) });
    try d.writeFile(io, .{ .sub_path = "sound/Broken.als", .data = "\x1f\x8bnot gzip" });
    try d.symLink(io, "Song Project", "sound/link", .{ .is_directory = true });
    // plug-ins: the AU Room 2 and the VST3 Widener 2 (moduleinfo.json), a Celemony bundle
    try d.createDirPath(io, "plug/Components/Room 2.component/Contents");
    try d.writeFile(io, .{ .sub_path = "plug/Components/Room 2.component/Contents/Info.plist", .data = test_au_plist });
    try d.createDirPath(io, "plug/VST3/Vendor/Widener 2.vst3/Contents/Resources");
    try d.writeFile(io, .{ .sub_path = "plug/VST3/Vendor/Widener 2.vst3/Contents/Resources/moduleinfo.json", .data = test_moduleinfo });
    try d.createDirPath(io, "plug/VST3/Melodyne.vst3/Contents");
    try d.createDirPath(io, "plug/VST");

    const set_path = try std.fs.path.join(ar, &.{ base, "sound/Song Project/Song.als" });
    const before = try Io.Dir.cwd().statFile(io, set_path, .{});

    const out = try std.fs.path.join(ar, &.{ base, "out" });
    const r = try run(testing.allocator, ar, io, .{
        .roots = &.{try std.fs.path.join(ar, &.{ base, "sound" })},
        .plugin_dirs = &.{ try std.fs.path.join(ar, &.{ base, "plug/Components" }), try std.fs.path.join(ar, &.{ base, "plug/VST" }), try std.fs.path.join(ar, &.{ base, "plug/VST3" }) },
        .out = out,
    });
    const c = r.counts;
    try testing.expectEqual(@as(u32, 3), c.sets); // Song (once), Empty, Broken
    try testing.expectEqual(@as(u32, 1), c.sets_unreadable);
    try testing.expectEqual(@as(u32, 1), c.copies);
    try testing.expectEqual(@as(u32, 1), c.sets_with_plugins);
    try testing.expectEqual(@as(u32, 4), c.uses);
    try testing.expectEqual(@as(u32, 2), c.status[@intFromEnum(pc.Status.ok)]);
    try testing.expectEqual(@as(u32, 1), c.status[@intFromEnum(pc.Status.wrong_format)]);
    try testing.expectEqual(@as(u32, 1), c.status[@intFromEnum(pc.Status.missing)]);
    try testing.expectEqual(@as(u32, 1), c.placeholders);
    try testing.expectEqual(@as(u32, 0), c.mtime_changed);
    try testing.expectEqual(@as(usize, 1), r.backups.len);
    try testing.expectEqual(@as(u32, 1), r.backups[0].files);
    try testing.expectEqual(@as(usize, 1), r.skipped_bundles.len);
    try testing.expectEqual(@as(usize, 2), r.installed.len);
    // the set is untouched
    const after = try Io.Dir.cwd().statFile(io, set_path, .{});
    try testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
    // reinstall list: Widener (VST2 use; its VST3 loads it) and Gone Limiter
    try testing.expectEqual(@as(usize, 2), r.reinstall.len);
    var saw_compat = false;
    for (r.products) |p| if (p.vst3_compat) {
        saw_compat = true;
    };
    try testing.expect(saw_compat);
    // files
    const rep = try d.readFileAlloc(io, "out/report.md", ar, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, rep, "## Reinstall list") != null);
    try testing.expect(std.mem.indexOf(u8, rep, "Song Project/Song.als") != null);
    const js = try d.readFileAlloc(io, "out/report.json", ar, .limited(1 << 20));
    _ = try std.json.parseFromSliceLeaky(std.json.Value, ar, js, .{});
    const idx = try d.readFileAlloc(io, "out/state-backup/index.tsv", ar, .limited(1 << 20));
    try testing.expectEqual(@as(usize, 1 + 4), std.mem.count(u8, idx, "\n"));
    const proc = try d.readFileAlloc(io, "out/state-backup/Song Project__Song/001 Lead & Vox - 2 - VST3 Widener 2/vst3-processor-state.bin", ar, .limited(1 << 20));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, proc);
    const dev = try d.readFileAlloc(io, "out/state-backup/Song Project__Song/001 Lead & Vox - 2 - VST3 Widener 2/device.xml", ar, .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, dev, "<PluginDevice Id=\"1\">"));
    _ = try d.readFileAlloc(io, "out/state-backup/Song Project__Song/003 A-Reverb - 1 Audio Effect Rack _Space_ › chain 1 _Wet_ › 1 - AU Room 2/au-classinfo.plist", ar, .limited(1 << 20));
    // a second run replaces state-backup (its own folder) and writes the same
    _ = try run(testing.allocator, ar, io, .{ .roots = &.{try std.fs.path.join(ar, &.{ base, "sound" })}, .plugin_dirs = &.{}, .out = out });
    const idx2 = try d.readFileAlloc(io, "out/state-backup/index.tsv", ar, .limited(1 << 20));
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, idx2, "\n"));
}

const test_au_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<plist version="1.0"><dict><key>CFBundleName</key><string>Room 2</string><key>AudioComponents</key><array>
    \\<dict><key>name</key><string>Synthetic Labs: Room 2</string><key>type</key><string>aufx</string><key>subtype</key><string>Rmr2</string>
    \\<key>manufacturer</key><string>SyLl</string><key>version</key><integer>131329</integer></dict></array></dict></plist>
;

const test_moduleinfo =
    \\{ "Name": "Widener 2", "Factory Info": { "Vendor": "Synthetic Labs" },
    \\  "Classes": [ { "CID": "56535457494452776964656E65720000", "Category": "Audio Module Class", "Name": "Widener 2", "Version": "2.0.3" } ] }
;

test "safeName" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    try testing.expectEqualStrings("a_b_c", try safeName(ar, "a/b:c"));
    try testing.expectEqualStrings("hidden", try safeName(ar, "..hidden"));
    try testing.expectEqualStrings("_", try safeName(ar, ""));
}
