//! plugharvest (R29 §4.4, D180): for every plug-in state plugcheck backed up, load the installed
//! plug-in with the same format and id in a sandboxed child, apply the state through the
//! format's normal set-state call, and read every parameter back through the public parameter
//! API (id, name, normalised value, display string, units). One JSON per device in
//! `<out>/harvest/`, keyed like `state-backup/index.tsv`. Never writes a set, never opens Live.
const std = @import("std");
const Io = std.Io;
const plugins = @import("plugins");
const io_mod = @import("io");
const common = @import("common.zig");
const T = plugins.types;

pub const Options = struct {
    /// `state-backup/` written by plugcheck (index.tsv inside).
    backup: []const u8,
    /// Results root: writes `<out>/harvest/`.
    out: []const u8,
    plugin_dirs: []const []const u8,
    only: []const u8 = "",
    force: bool = false,
    allow_licence: bool = false,
    dry_run: bool = false,
    /// Stop after this many plug-ins (0 = all).
    limit: usize = 0,
    verbose: bool = false,
};

pub const Row = struct {
    set: []const u8,
    track: []const u8,
    position: []const u8,
    format: []const u8,
    plugin: []const u8,
    manufacturer: []const u8,
    id: []const u8,
    state_bytes: []const u8,
    check_status: []const u8,
    /// "state-backup/<set>/<device>", relative to the backup's parent: the key.
    folder: []const u8,
};

pub fn readIndex(ar: std.mem.Allocator, io: Io, backup: []const u8) ![]Row {
    const p = try std.fs.path.join(ar, &.{ backup, "index.tsv" });
    const data = try Io.Dir.cwd().readFileAlloc(io, p, ar, .limited(256 << 20));
    var rows: std.ArrayList(Row) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    _ = lines.next(); // header
    while (lines.next()) |ln| {
        if (ln.len == 0) continue;
        var f: [10][]const u8 = @splat("");
        var it = std.mem.splitScalar(u8, ln, '\t');
        var n: usize = 0;
        while (it.next()) |x| : (n += 1) if (n < 10) {
            f[n] = x;
        };
        if (n < 10) continue;
        try rows.append(ar, .{ .set = f[0], .track = f[1], .position = f[2], .format = f[3], .plugin = f[4], .manufacturer = f[5], .id = f[6], .state_bytes = f[7], .check_status = f[8], .folder = f[9] });
    }
    return rows.items;
}

/// `<out>/harvest/<set>/<device>.json` for a row.
pub fn outPath(ar: std.mem.Allocator, out: []const u8, folder: []const u8) ![]const u8 {
    const rel = if (std.mem.startsWith(u8, folder, "state-backup/")) folder["state-backup/".len..] else folder;
    return std.fmt.allocPrint(ar, "{s}/harvest/{s}.json", .{ out, rel });
}

pub const ParamOut = struct {
    id: u32,
    name: []const u8,
    value: f64,
    display: []const u8,
    units: []const u8,
    default: f64,
    steps: u32,
    automatable: bool,
};

pub const DeviceOut = struct {
    key: []const u8,
    set: []const u8,
    track: []const u8,
    position: []const u8,
    format: []const u8,
    plugin: []const u8,
    manufacturer: []const u8,
    id: []const u8,
    status: []const u8,
    installed: ?struct { name: []const u8, vendor: []const u8, version: []const u8, path: []const u8 } = null,
    state_bytes_applied: usize = 0,
    params: []const ParamOut = &.{},
    tool: []const u8 = "3DAW plugharvest (sandboxed host, public parameter API; D180)",
};

pub const Summary = struct {
    devices: usize = 0,
    ok: usize = 0,
    already: usize = 0,
    not_installed: usize = 0,
    skipped: usize = 0,
    needs_activation: usize = 0,
    failed: usize = 0,
    plugins_loaded: usize = 0,
};

const Group = struct { format: []const u8, id: []const u8, rows: std.ArrayList(usize) = .empty };

fn statusOf(ar: std.mem.Allocator, io: Io, path: []const u8) ?[]const u8 {
    const d = Io.Dir.cwd().readFileAlloc(io, path, ar, .limited(64 << 20)) catch return null;
    const v = std.json.parseFromSliceLeaky(struct { status: []const u8 }, ar, d, .{ .ignore_unknown_fields = true }) catch return null;
    return v.status;
}

fn readState(ar: std.mem.Allocator, io: Io, dir: []const u8, format: []const u8) ![]const u8 {
    const rd = struct {
        fn f(a: std.mem.Allocator, i: Io, d: []const u8, name: []const u8) []const u8 {
            const p = std.fs.path.join(a, &.{ d, name }) catch return "";
            return Io.Dir.cwd().readFileAlloc(i, p, a, .limited(512 << 20)) catch "";
        }
    }.f;
    if (std.mem.eql(u8, format, "AU")) return rd(ar, io, dir, "au-classinfo.plist");
    const comp = rd(ar, io, dir, "vst3-processor-state.bin");
    const ctrl = rd(ar, io, dir, "vst3-controller-state.bin");
    if (comp.len == 0 and ctrl.len == 0) return "";
    return io_mod.als.plug.juceVst3State(ar, comp, ctrl);
}

fn write(ar: std.mem.Allocator, io: Io, path: []const u8, d: DeviceOut) !void {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const js = try std.json.Stringify.valueAlloc(ar, d, .{ .whitespace = .indent_2 });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = js });
}

fn base(r: Row, status: []const u8) DeviceOut {
    return .{ .key = r.folder, .set = r.set, .track = r.track, .position = r.position, .format = r.format, .plugin = r.plugin, .manufacturer = r.manufacturer, .id = r.id, .status = status };
}

fn bump(s: *Summary, status: []const u8) void {
    if (std.mem.eql(u8, status, "ok") or std.mem.startsWith(u8, status, "ok ")) s.ok += 1 else if (std.mem.eql(u8, status, "not installed")) s.not_installed += 1 else if (std.mem.startsWith(u8, status, "skipped")) s.skipped += 1 else if (std.mem.indexOf(u8, status, "activation") != null) s.needs_activation += 1 else s.failed += 1;
}

pub fn run(gpa: std.mem.Allocator, ar: std.mem.Allocator, io: Io, o: Options) !Summary {
    try common.checkOutDir(ar, io, o.out);
    const rows = try readIndex(ar, io, o.backup);
    const backup_parent = std.fs.path.dirname(o.backup) orelse ".";
    const inst = try common.Installed.read(ar, io, o.plugin_dirs);

    var groups: std.ArrayList(Group) = .empty;
    var gix: std.StringHashMapUnmanaged(usize) = .empty;
    for (rows, 0..) |r, i| {
        if (o.only.len > 0 and std.ascii.indexOfIgnoreCase(r.plugin, o.only) == null and std.ascii.indexOfIgnoreCase(r.manufacturer, o.only) == null and std.ascii.indexOfIgnoreCase(r.id, o.only) == null) continue;
        const k = try std.fmt.allocPrint(ar, "{s} {s}", .{ r.format, if (r.id.len > 0) r.id else r.plugin });
        const g = try gix.getOrPut(ar, k);
        if (!g.found_existing) {
            g.value_ptr.* = groups.items.len;
            try groups.append(ar, .{ .format = r.format, .id = r.id });
        }
        try groups.items[g.value_ptr.*].rows.append(ar, i);
    }

    var sum: Summary = .{};
    var tsv: std.ArrayList(u8) = .empty;
    try tsv.appendSlice(ar, "folder\tformat\tplug-in\tid\tstatus\tparams\n");
    var prog: common.Progress = .{ .total = groups.items.len };
    if (!o.dry_run) common.startSandbox();
    var loaded: usize = 0;

    for (groups.items) |*g| {
        const r0 = rows[g.rows.items[0]];
        sum.devices += g.rows.items.len;
        // resume: rows already harvested
        var pending: std.ArrayList(usize) = .empty;
        for (g.rows.items) |ri| {
            const p = try outPath(ar, o.out, rows[ri].folder);
            if (!o.force) if (statusOf(ar, io, p)) |st| if (std.mem.startsWith(u8, st, "ok")) {
                sum.already += 1;
                try tsv.print(ar, "{s}\t{s}\t{s}\t{s}\t{s}\t\n", .{ rows[ri].folder, r0.format, r0.plugin, r0.id, st });
                continue;
            };
            try pending.append(ar, ri);
        }
        const what = try std.fmt.allocPrint(ar, "{s} {s} ({d} states)", .{ r0.format, r0.plugin, g.rows.items.len });
        prog.begin(what);
        if (pending.items.len == 0) {
            common.say("    already harvested\n", .{});
            prog.end(false);
            continue;
        }
        var group_status: ?[]const u8 = null;
        var cands: []T.Info = &.{};
        if (std.mem.eql(u8, g.format, "VST2")) {
            group_status = "skipped: VST2 is not hosted by 3DAW";
        } else {
            const sk = common.skipFor(r0.plugin, r0.manufacturer, "", "", o.allow_licence);
            cands = try inst.candidates(ar, g.format, g.id, r0.plugin, r0.manufacturer);
            if (sk != .none) group_status = sk.label() else if (cands.len > 0) {
                const c = cands[0];
                const sk2 = common.skipFor(c.name, c.vendor, c.path, "", o.allow_licence);
                if (sk2 != .none) group_status = sk2.label();
            } else group_status = "not installed";
        }
        if (group_status == null and o.limit > 0 and loaded >= o.limit) group_status = "not run (--limit)";
        if (group_status) |st| {
            common.say("    {s}\n", .{st});
            for (pending.items) |ri| {
                bump(&sum, st);
                if (o.dry_run) continue;
                try write(ar, io, try outPath(ar, o.out, rows[ri].folder), base(rows[ri], st));
                try tsv.print(ar, "{s}\t{s}\t{s}\t{s}\t{s}\t\n", .{ rows[ri].folder, r0.format, r0.plugin, r0.id, st });
            }
            prog.end(false);
            continue;
        }
        if (o.dry_run) {
            loaded += 1;
            common.say("    would load {s} ({s}) for {d} states\n", .{ cands[0].name, cands[0].path, pending.items.len });
            prog.end(false);
            continue;
        }
        loaded += 1;
        try harvestGroup(gpa, ar, io, o, rows, pending.items, cands, backup_parent, &sum, &tsv);
        prog.end(true);
    }
    if (!o.dry_run) {
        try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(ar, &.{ o.out, "harvest" }));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ o.out, "harvest", "index.tsv" }), .data = tsv.items });
    }
    sum.plugins_loaded = loaded;
    return sum;
}

fn harvestGroup(gpa: std.mem.Allocator, ar: std.mem.Allocator, io: Io, o: Options, rows: []const Row, pending: []const usize, cands: []const T.Info, backup_parent: []const u8, sum: *Summary, tsv: *std.ArrayList(u8)) !void {
    var cur: ?*plugins.Instance = null;
    var info: T.Info = undefined;
    defer if (cur) |x| x.deinit();
    var dead: ?[]const u8 = null; // the plug-in cannot be used any more (activation)
    for (pending) |ri| {
        const r = rows[ri];
        const outp = try outPath(ar, o.out, r.folder);
        var d = base(r, "ok");
        if (dead == null and cur == null) switch (common.loadFirst(gpa, ar, cands)) {
            .ok => |x| {
                cur = x.inst;
                info = x.info;
            },
            .failed => |why| dead = why,
        };
        if (dead) |why| {
            d.status = why;
        } else {
            const in = cur.?;
            d.installed = .{ .name = info.name, .vendor = info.vendor, .version = info.version, .path = info.path };
            const k0 = common.windowKills();
            const dir = try std.fs.path.join(ar, &.{ backup_parent, r.folder });
            const state = readState(ar, io, dir, r.format) catch "";
            var ok = true;
            if (state.len > 0) {
                in.setState(state) catch |e| {
                    ok = false;
                    const why = common.deathReason(in, k0);
                    d.status = if (why.len > 0) try std.fmt.allocPrint(ar, "{s} (on this state)", .{why}) else try std.fmt.allocPrint(ar, "state rejected: {s}", .{@errorName(e)});
                };
                d.state_bytes_applied = state.len;
            } else d.status = "ok (no saved state: the plug-in's defaults)";
            if (ok) {
                if (readParams(ar, in)) |ps| {
                    d.params = ps;
                } else |e| {
                    const why = common.deathReason(in, k0);
                    d.status = if (why.len > 0) why else try std.fmt.allocPrint(ar, "parameters unreadable: {s}", .{@errorName(e)});
                }
            }
            if (std.mem.indexOf(u8, d.status, "activation") != null) dead = d.status;
            // a crashed / hung child: a fresh instance for the next state
            if (in.crashed()) {
                in.deinit();
                cur = null;
            }
        }
        try write(ar, io, outp, d);
        bump(sum, d.status);
        try tsv.print(ar, "{s}\t{s}\t{s}\t{s}\t{s}\t{d}\n", .{ r.folder, r.format, r.plugin, r.id, d.status, d.params.len });
        if (o.verbose) common.say("    {s}: {s}, {d} parameters\n", .{ std.fs.path.basename(r.folder), d.status, d.params.len });
    }
}

fn readParams(ar: std.mem.Allocator, in: *plugins.Instance) ![]ParamOut {
    const ps = try in.params(ar);
    const out = try ar.alloc(ParamOut, ps.len);
    for (ps, out) |p, *q| {
        var buf: [256]u8 = undefined;
        const txt = in.valueToText(p.id, p.value, &buf) orelse "";
        if (in.crashed()) return error.Crashed;
        q.* = .{ .id = p.id, .name = p.name, .value = p.value, .display = try ar.dupe(u8, txt), .units = p.units, .default = p.default, .steps = p.steps, .automatable = p.automatable };
    }
    return out;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn scratch(ar: std.mem.Allocator, io: Io, name: []const u8) ![]const u8 {
    var tb: [256]u8 = undefined;
    const tmp = if (plugins.sys.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    const p = try std.fmt.allocPrint(ar, "{s}/3daw-harvest-test-{s}-{d}", .{ std.mem.trimEnd(u8, tmp, "/"), name, plugins.sys.getpid() });
    _ = &tb;
    Io.Dir.cwd().deleteTree(io, p) catch {};
    try Io.Dir.cwd().createDirPath(io, p);
    return p;
}

test "harvest round trip on synthetic backups (Apple AUDelay), skips, resume" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const io = testing.io;
    if (plugins.juce.api() == null) return error.SkipZigTest; // no JUCE shim built here
    common.startSandbox();

    // a real AUDelay state with a non-default parameter, made through the public API
    const info: T.Info = .{ .format = .au, .uid = "aufx:dely:appl", .name = "AUDelay", .path = "AudioUnit:Effects/aufx,dely,appl" };
    const in = try plugins.loadInfo(gpa, info, 48000, 64, .{ .sandbox = true, .offline = true });
    const ps = try in.params(ar);
    try testing.expect(ps.len >= 2);
    const pid = ps[1].id;
    const target: f64 = 0.123;
    try testing.expect(in.setParamNow(pid, target));
    const state = try in.getState(ar);
    in.deinit();

    const root = try scratch(ar, io, "h");
    const dev = "state-backup/Song__Song/001 Audio - 1 - AU AUDelay";
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(ar, &.{ root, dev }));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ root, dev, "au-classinfo.plist" }), .data = state });
    const idx =
        "set\ttrack\tposition\tformat\tplug-in\tmanufacturer\tid\tstate_bytes\tstatus\tfolder\n" ++
        "Song.als\tAudio\t1\tAU\tAUDelay\tApple\taufx:dely:appl\t1\tOK\tstate-backup/Song__Song/001 Audio - 1 - AU AUDelay\n" ++
        "Song.als\tVox\t1\tAU\tMelodyne\tCelemony\taumf:MLDY:Celm\t1\tmissing\tstate-backup/Song__Song/002 Vox - 1 - AU Melodyne\n" ++
        "Song.als\tVox\t2\tVST2\tOldThing\tNobody\t1234\t1\tmissing\tstate-backup/Song__Song/003 Vox - 2 - VST2 OldThing\n" ++
        "Song.als\tVox\t3\tVST3\tNot Here 9\tNobody\t00112233445566778899AABBCCDDEEFF\t1\tmissing\tstate-backup/Song__Song/004 Vox - 3 - VST3 Not Here 9\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(ar, &.{ root, "state-backup", "index.tsv" }), .data = idx });

    const o: Options = .{ .backup = try std.fs.path.join(ar, &.{ root, "state-backup" }), .out = root, .plugin_dirs = &.{} };
    const s = try run(gpa, ar, io, o);
    try testing.expectEqual(@as(usize, 4), s.devices);
    try testing.expectEqual(@as(usize, 1), s.ok);
    try testing.expectEqual(@as(usize, 2), s.skipped); // ARA + VST2
    try testing.expectEqual(@as(usize, 1), s.not_installed);

    const js = try Io.Dir.cwd().readFileAlloc(io, try outPath(ar, root, dev), ar, .limited(1 << 20));
    const v = try std.json.parseFromSliceLeaky(DeviceOut, ar, js, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("ok", v.status);
    var found = false;
    for (v.params) |p| if (p.id == pid) {
        found = true;
        try testing.expectApproxEqAbs(target, p.value, 1e-4);
        try testing.expect(p.display.len > 0);
    };
    try testing.expect(found);
    const mel = try std.json.parseFromSliceLeaky(DeviceOut, ar, try Io.Dir.cwd().readFileAlloc(io, try outPath(ar, root, "state-backup/Song__Song/002 Vox - 1 - AU Melodyne"), ar, .limited(1 << 20)), .{ .ignore_unknown_fields = true });
    try testing.expect(std.mem.indexOf(u8, mel.status, "ARA") != null);

    // resume: the harvested device is not loaded again
    const s2 = try run(gpa, ar, io, o);
    try testing.expectEqual(@as(usize, 1), s2.already);
    try testing.expectEqual(@as(usize, 0), s2.plugins_loaded);
    Io.Dir.cwd().deleteTree(io, root) catch {};
}

test "results never go inside a git checkout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const io = testing.io;
    const ar = arena.allocator();
    const root = try scratch(ar, io, "git");
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(ar, &.{ root, ".git" }));
    try testing.expectError(error.OutDirInsideRepository, common.checkOutDir(ar, io, try std.fs.path.join(ar, &.{ root, "x", "y" })));
    try testing.expectError(error.OutDirMustBeAbsolute, common.checkOutDir(ar, io, "relative/out"));
    Io.Dir.cwd().deleteTree(io, root) catch {};
}
