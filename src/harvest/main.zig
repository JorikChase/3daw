//! `zig build plugharvest -- …` and `zig build plugspec -- …` (docs/m3-harvest.md). One binary,
//! the tool picked by the executable's name.
const std = @import("std");
const hv = @import("harvest");
const plugins = @import("plugins");
const T = plugins.types;

fn usage(spec: bool) void {
    if (spec) std.debug.print(
        \\usage: plugspec [--out <dir>] [--plugins <dir>]… [--only <text>] [--au type:subtype:manu]…
        \\                [--vst3 <bundle>[#classid]]… [--clap <file>#<id>]… [--apple] [--used <index.tsv>]
        \\                [--values N] [--max-params N] [--budget-min N] [--force] [--allow-licence-prompting]
        \\                [--process] [--dry-run] [-v]
        \\  Per installed plug-in (no user data): how each parameter is written in its saved state.
        \\  Writes <out>/specs/<vendor>-<plugin>-<format>.md + .json. Default out: ~/Documents/3DAW plugin check
        \\
    , .{}) else std.debug.print(
        \\usage: plugharvest [--backup <state-backup dir>] [--out <dir>] [--plugins <dir>]… [--only <text>]
        \\                   [--limit N] [--force] [--allow-licence-prompting] [--dry-run] [-v]
        \\  For every state plugcheck backed up: load the installed plug-in (sandboxed), apply the state,
        \\  read every parameter. Writes <out>/harvest/. Default out: ~/Documents/3DAW plugin check
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const ar = init.arena.allocator();
    const args = try init.minimal.args.toSlice(ar);
    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const is_spec = std.mem.indexOf(u8, std.fs.path.basename(args[0]), "plugspec") != null;

    var out: []const u8 = try std.fs.path.join(ar, &.{ home, "Documents", "3DAW plugin check" });
    var backup: ?[]const u8 = null;
    var dirs: std.ArrayList([]const u8) = .empty;
    var explicit: std.ArrayList(T.Info) = .empty;
    var used: ?[]const u8 = null;
    var ho: hv.harvest.Options = .{ .backup = "", .out = "", .plugin_dirs = &.{} };
    var so: hv.spec.Options = .{ .out = "" };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const val = struct {
            fn f(as: []const []const u8, j: *usize) ![]const u8 {
                if (j.* + 1 >= as.len) return error.MissingValue;
                j.* += 1;
                return as[j.*];
            }
        }.f;
        if (std.mem.eql(u8, a, "--out")) out = try val(args, &i) else if (std.mem.eql(u8, a, "--backup")) backup = try val(args, &i) else if (std.mem.eql(u8, a, "--plugins")) try dirs.append(ar, try val(args, &i)) else if (std.mem.eql(u8, a, "--only")) {
            ho.only = try val(args, &i);
            so.only = ho.only;
        } else if (std.mem.eql(u8, a, "--limit")) ho.limit = try std.fmt.parseInt(usize, try val(args, &i), 10) else if (std.mem.eql(u8, a, "--force")) {
            ho.force = true;
            so.force = true;
        } else if (std.mem.eql(u8, a, "--allow-licence-prompting")) {
            ho.allow_licence = true;
            so.allow_licence = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            ho.dry_run = true;
            so.dry_run = true;
        } else if (std.mem.eql(u8, a, "-v")) {
            ho.verbose = true;
            so.verbose = true;
        } else if (std.mem.eql(u8, a, "--apple")) so.apple = true else if (std.mem.eql(u8, a, "--process")) so.process_all = true else if (std.mem.eql(u8, a, "--used")) used = try val(args, &i) else if (std.mem.eql(u8, a, "--values")) so.values = try std.fmt.parseInt(u32, try val(args, &i), 10) else if (std.mem.eql(u8, a, "--max-params")) so.max_params = try std.fmt.parseInt(u32, try val(args, &i), 10) else if (std.mem.eql(u8, a, "--budget-min")) so.budget_s = 60 * try std.fmt.parseInt(u32, try val(args, &i), 10) else if (std.mem.eql(u8, a, "--au")) {
            const id = try val(args, &i);
            var it = std.mem.splitScalar(u8, id, ':');
            const t = it.next() orelse "";
            const st = it.next() orelse "";
            const m = it.next() orelse "";
            try explicit.append(ar, .{ .format = .au, .uid = id, .name = id, .vendor = m, .path = "" }); // "" = found by its codes if not in the registry
            _ = t;
            _ = st;
        } else if (std.mem.eql(u8, a, "--vst3") or std.mem.eql(u8, a, "--clap")) {
            const v = try val(args, &i);
            const hash = std.mem.indexOfScalar(u8, v, '#');
            const path = if (hash) |h| v[0..h] else v;
            const id = if (hash) |h| v[h + 1 ..] else "";
            const clap = std.mem.eql(u8, a, "--clap");
            if (clap and id.len == 0) return error.ClapNeedsPluginId;
            try explicit.append(ar, .{ .format = if (clap) .clap else .vst3, .uid = if (id.len > 0) id else try std.fmt.allocPrint(ar, "bundle:{s}", .{path}), .name = std.fs.path.stem(path), .vendor = "", .path = path });
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) return usage(is_spec) else {
            usage(is_spec);
            return error.BadArgument;
        }
    }
    const plugin_dirs = if (dirs.items.len > 0) dirs.items else try hv.common.defaultPluginDirs(ar, home);
    // AU explicit ids: the registry identifier JUCE wants ("AudioUnit:Effects/aufx,…")
    for (explicit.items) |*e| if (e.format == .au) {
        var l: std.ArrayList(T.Info) = .empty;
        try plugins.meta.listAu(ar, &l);
        for (l.items) |x| if (std.mem.eql(u8, x.uid, e.uid)) {
            e.* = x;
        };
    };

    if (is_spec) {
        so.out = out;
        so.plugin_dirs = plugin_dirs;
        so.explicit = explicit.items;
        const def_index = try std.fs.path.join(ar, &.{ out, "state-backup", "index.tsv" });
        so.used_index = used orelse def_index;
        const s = try hv.spec.run(init.gpa, ar, io, so);
        hv.common.stopSandbox();
        std.debug.print("\nplugspec: {d} plug-ins: {d} studied, {d} already done, {d} skipped, {d} failed; {d} parameters, {d} located; round trip {d} pass / {d} fail\nspecs: {s}/specs/\n", .{ s.plugins, s.studied, s.already, s.skipped, s.failed, s.params, s.located, s.round_trip_pass, s.round_trip_fail, out });
    } else {
        ho.out = out;
        ho.backup = backup orelse try std.fs.path.join(ar, &.{ out, "state-backup" });
        ho.plugin_dirs = plugin_dirs;
        const s = try hv.harvest.run(init.gpa, ar, io, ho);
        hv.common.stopSandbox();
        std.debug.print("\nplugharvest: {d} devices: {d} harvested now, {d} already done, {d} not installed, {d} skipped, {d} need activation, {d} failed ({d} plug-ins loaded)\nresults: {s}/harvest/\n", .{ s.devices, s.ok, s.already, s.not_installed, s.skipped, s.needs_activation, s.failed, s.plugins_loaded, out });
    }
}
