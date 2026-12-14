//! `zig build plugcheck -- [dirs…] [--out <dir>] [--plugins <dir>]… [--no-backup] [-v]`
//! Read-only plug-in check of Ableton Live sets (docs/plugcheck.md).
const std = @import("std");
const io_mod = @import("io");
const cli = io_mod.plugcheck_cli;

fn usage() void {
    std.debug.print(
        \\usage: plugcheck [<folder with .als sets>…] [--out <dir>] [--plugins <plug-in folder>]… [--no-backup] [-v]
        \\  folders  default: ~/Desktop/sound, plus /Volumes/IORI/Desktop/sound when mounted
        \\  --out    default: ~/Documents/3DAW plugin check (private: the report names your sets)
        \\  --plugins default: /Library/Audio/Plug-Ins/{{Components,VST,VST3}} and the same under ~/Library
        \\Reads sets read-only and plug-in bundle metadata only; never loads a plug-in.
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const ar = init.arena.allocator();
    const args = try init.minimal.args.toSlice(ar);
    const home = init.environ_map.get("HOME") orelse return error.NoHome;

    var roots: std.ArrayList([]const u8) = .empty;
    var plugin_dirs: std.ArrayList([]const u8) = .empty;
    var out: ?[]const u8 = null;
    var backup = true;
    var verbose = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            out = args[i];
        } else if (std.mem.eql(u8, a, "--plugins") and i + 1 < args.len) {
            i += 1;
            try plugin_dirs.append(ar, args[i]);
        } else if (std.mem.eql(u8, a, "--no-backup")) {
            backup = false;
        } else if (std.mem.eql(u8, a, "-v")) {
            verbose = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return usage();
        } else if (a.len > 0 and a[0] == '-') {
            usage();
            return error.BadArgument;
        } else try roots.append(ar, a);
    }
    if (roots.items.len == 0) {
        try roots.append(ar, try std.fs.path.join(ar, &.{ home, "Desktop", "sound" }));
        const vol = "/Volumes/IORI/Desktop/sound";
        if (std.Io.Dir.cwd().statFile(io, vol, .{})) |_| try roots.append(ar, vol) else |_| {}
    }
    if (plugin_dirs.items.len == 0) {
        for ([_][]const u8{ "/", home }) |base| for ([_][]const u8{ "Components", "VST", "VST3" }) |f| {
            try plugin_dirs.append(ar, try std.fs.path.join(ar, &.{ base, "Library", "Audio", "Plug-Ins", f }));
        };
    }
    const out_dir = out orelse try std.fs.path.join(ar, &.{ home, "Documents", "3DAW plugin check" });

    const r = try cli.run(init.gpa, ar, io, .{ .roots = roots.items, .plugin_dirs = plugin_dirs.items, .out = out_dir, .backup = backup, .verbose = verbose });
    const c = r.counts;
    std.debug.print("{d} sets read ({d} unreadable, {d} Backup folders skipped), {d} with plug-ins; {d} plug-in uses: {d} OK, {d} wrong format, {d} other version, {d} missing\n", .{ c.sets_read, c.sets_unreadable, r.backups.len, c.sets_with_plugins, c.uses, c.status[0], c.status[1], c.status[2], c.status[3] });
    std.debug.print("{d} sets changed while reading (must be 0)\nreport: {s}/report.md\n", .{ c.mtime_changed, out_dir });
}
