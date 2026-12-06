//! Local library source: a folder the user points at (own recordings, packs such as Sonniss GDC).
//! Files are matched by name (every query word must appear in the relative path, case-insensitive).
//! A `<file>.licence.json` sidecar supplies licence/author; without one the file counts as the
//! user's own (`LicenseRef-User`). Files are never bundled or downloaded by 3DAW.
const std = @import("std");
const Io = std.Io;
const source = @import("source.zig");
const licence = @import("licence.zig");

pub const Local = struct {
    io: Io,
    gpa: std.mem.Allocator,
    dir: Io.Dir,
    /// Absolute folder path (for `file://` landing URLs).
    path: []const u8,
    max_results: usize = 200,

    pub fn asSource(l: *Local) source.Source {
        return source.Source.from(Local, l, .local);
    }

    pub fn search(l: *Local, arena: std.mem.Allocator, query: []const u8, f: source.Filters) ![]source.Result {
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, query, " \t");
        while (it.next()) |w| try words.append(arena, try std.ascii.allocLowerString(arena, w));

        var out: std.ArrayList(source.Result) = .empty;
        var w = try l.dir.walk(l.gpa);
        defer w.deinit();
        while (try w.next(l.io)) |e| {
            if (out.items.len >= l.max_results) break;
            if (e.kind != .file) continue;
            if (source.AudioFormat.fromName(e.path) == .unknown) continue;
            const lower = try std.ascii.allocLowerString(arena, e.path);
            var all = true;
            for (words.items) |word| if (std.mem.indexOf(u8, lower, word) == null) {
                all = false;
                break;
            };
            if (!all) continue;
            const rel = try arena.dupe(u8, e.path);
            const base = std.fs.path.basename(rel);
            const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
            const landing = try std.fmt.allocPrint(arena, "file://{s}/{s}", .{ l.path, rel });
            var res: source.Result = .{
                .kind = .local,
                .id = rel,
                .title = stem,
                .author = "you",
                .landing_url = landing,
                .preview_url = rel,
                .original_url = rel,
                .terms = licence.user_owned,
            };
            if (licence.Licence.readSidecar(arena, l.io, l.dir, rel) catch null) |p| {
                // Leaked into the arena on purpose (arena owns everything).
                const s = p.value;
                res.title = s.title;
                res.author = s.author;
                res.author_url = s.author_url;
                if (s.landing_url.len != 0) res.landing_url = s.landing_url;
                res.terms = s.terms();
                res.upstream = s.source;
                res.attribution = s.attribution;
            }
            if (!f.accepts(&res)) continue;
            try out.append(arena, res);
        }
        return out.toOwnedSlice(arena);
    }

    pub fn preview(l: *Local, gpa: std.mem.Allocator, r: *const source.Result) !source.PreviewAudio {
        const bytes = try l.dir.readFileAlloc(l.io, r.preview_url, gpa, .limited(512 << 20));
        errdefer gpa.free(bytes);
        const url = try std.fmt.allocPrint(gpa, "file://{s}/{s}", .{ l.path, r.preview_url });
        errdefer gpa.free(url);
        const abs = try std.fs.path.join(gpa, &.{ l.path, r.preview_url });
        return source.makePreview(gpa, url, bytes, abs);
    }

    /// Copy into `dest` with a licence sidecar (quality `.original`).
    pub fn download(l: *Local, gpa: std.mem.Allocator, r: *const source.Result, dest: Io.Dir) !source.LocalFile {
        const bytes = try l.dir.readFileAlloc(l.io, r.original_url, gpa, .limited(1 << 31));
        defer gpa.free(bytes);
        var fmt = source.AudioFormat.sniff(bytes);
        if (fmt == .unknown) fmt = source.AudioFormat.fromName(r.original_url);
        const name = try gpa.dupe(u8, std.fs.path.basename(r.original_url));
        return source.storeFile(gpa, l.io, dest, name, bytes, r.licenceRecord(.original), fmt);
    }
};
