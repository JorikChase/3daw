//! D111 render dialog (⌘R), the app side: the per-project settings file (`render.json` in the
//! project folder) and the Long job that renders the dialog's request offline (faster than real
//! time, on a worker): plan → one render per pass (streams to raw temp files) → per file: loop
//! fold, sample rate, mono, normalise, dither, WAV / AIFF / FLAC and/or MP3 (Encode MP3: our own
//! encoder, io/mp3.zig), optional analysis file.
//!
//! Main thread: `prepare` (graphs and plug-in instances load there), `destroy`.
//! Worker: `work`, reporting into the Long job's Progress (which also cancels it).
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const io_mod = @import("io");

const Io = std.Io;
const X = engine.export_;
const RO = core.render_opts;

pub const settings_file = "render.json";

/// The last folder rendered to (this run; render.json keeps it per project).
var last_buf: [1024]u8 = undefined;
var last_len: usize = 0;

pub fn lastFolder() []const u8 {
    return last_buf[0..last_len];
}

pub fn setLastFolder(f: []const u8) void {
    if (f.len == 0 or f.len > last_buf.len) return;
    @memcpy(last_buf[0..f.len], f);
    last_len = f.len;
}

/// This project's saved settings (defaults when there are none). `folder` is in `a`.
pub fn load(a: std.mem.Allocator, io: Io, project_folder: []const u8) RO.Settings {
    var buf: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ project_folder, settings_file }) catch return .{};
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 16)) catch return .{};
    return RO.fromJson(a, text) catch .{};
}

pub fn save(gpa: std.mem.Allocator, io: Io, project_folder: []const u8, s: RO.Settings) void {
    var buf: [1024]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ project_folder, settings_file }) catch return;
    const text = RO.toJson(gpa, s) catch return;
    defer gpa.free(text);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch |e| std.log.warn("render settings not saved: {t}", .{e});
}

/// `<dir>/<base>.<ext>` → the file name with the file type's extension.
fn mainName(a: std.mem.Allocator, path: []const u8, ext: []const u8) ![]u8 {
    const b = std.fs.path.basename(path);
    const stem = b[0 .. std.mem.lastIndexOfScalar(u8, b, '.') orelse b.len];
    return std.fmt.allocPrint(a, "{s}.{s}", .{ stem, ext });
}

const Sink = struct {
    const Out = struct { file: Io.File, buf: []u8, used: usize = 0, off: u64 = 0 };
    io: Io,
    outs: []Out,

    fn flush(s: *Sink, o: *Out) !void {
        if (o.used == 0) return;
        try o.file.writePositionalAll(s.io, o.buf[0..o.used], o.off);
        o.off += o.used;
        o.used = 0;
    }

    fn sink(s: *Sink) X.Sink {
        return .{ .ctx = s, .put = put };
    }

    fn put(ctx: *anyopaque, stream: usize, l: []const f32, r: []const f32) anyerror!void {
        const s: *Sink = @ptrCast(@alignCast(ctx));
        const o = &s.outs[stream];
        for (l, r) |a, b| {
            if (o.used + 8 > o.buf.len) try s.flush(o);
            o.buf[o.used..][0..4].* = @bitCast(a);
            o.buf[o.used + 4 ..][0..4].* = @bitCast(b);
            o.used += 8;
        }
    }
};

pub const Job = struct {
    gpa: std.mem.Allocator,
    io: Io,
    req: RO.Request,
    tracks: []core.Id,
    plan: X.Plan,
    /// One project per pass (a clone; soloed for a track rendered through the returns).
    projects: []core.Project,
    renders: []*X.Render,
    dir: []u8,
    written: std.ArrayList([]u8) = .empty,
    wall_s: f64 = 0,
    frames: usize = 0,

    /// Main thread. `path` = the file the save window returned.
    pub fn prepare(gpa: std.mem.Allocator, io: Io, project: *const core.Project, store: *const io_mod.MediaStore, loader: ?engine.graph.PluginLoader, req_in: RO.Request, path: []const u8) !*Job {
        if (!req_in.settings.encodes()) return error.BadValue; // neither PCM nor MP3
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .gpa = gpa, .io = io, .req = req_in, .tracks = try gpa.dupe(core.Id, req_in.tracks), .plan = undefined, .projects = &.{}, .renders = &.{}, .dir = try gpa.dupe(u8, std.fs.path.dirname(path) orelse ".") };
        errdefer gpa.free(j.tracks);
        errdefer gpa.free(j.dir);
        j.req.tracks = j.tracks;
        j.req.settings.folder = "";
        const s = j.req.settings;
        const main_name = try mainName(gpa, path, s.mainExt());
        defer gpa.free(main_name);
        const base = main_name[0 .. std.mem.lastIndexOfScalar(u8, main_name, '.') orelse main_name.len];
        j.plan = try X.plan(gpa, project, j.req, base, main_name);
        errdefer j.plan.deinit();
        const n = j.plan.passes.len;
        j.projects = try gpa.alloc(core.Project, n);
        var made: usize = 0;
        errdefer {
            for (j.projects[0..made]) |*p| p.deinit(gpa);
            gpa.free(j.projects);
        }
        for (j.plan.passes, 0..) |pass, i| {
            j.projects[i] = if (pass.solo != 0) try X.soloed(gpa, project, pass.solo) else try project.clone(gpa);
            made += 1;
        }
        j.renders = try gpa.alloc(*X.Render, n);
        var ready: usize = 0;
        errdefer {
            for (j.renders[0..ready]) |r| r.destroy();
            gpa.free(j.renders);
        }
        for (j.plan.passes, 0..) |pass, i| {
            j.renders[i] = try X.Render.prepare(gpa, &j.projects[i], store, loader, pass.spec);
            ready += 1;
        }
        return j;
    }

    pub fn destroy(j: *Job) void {
        const gpa = j.gpa;
        for (j.renders) |r| r.destroy();
        gpa.free(j.renders);
        for (j.projects) |*p| p.deinit(gpa);
        gpa.free(j.projects);
        j.plan.deinit();
        for (j.written.items) |w| gpa.free(w);
        j.written.deinit(gpa);
        gpa.free(j.tracks);
        gpa.free(j.dir);
        gpa.destroy(j);
    }

    /// Worker.
    pub fn work(j: *Job, progress: *engine.Progress) !void {
        const gpa = j.gpa;
        const io = j.io;
        const t0 = Io.Clock.awake.now(io);
        var total: usize = 0;
        for (j.renders) |r| total += r.totalFrames();
        progress.total.store(total, .release);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, j.dir);
        var dir = try cwd.openDir(io, j.dir, .{});
        defer dir.close(io);
        const tmp_name = ".3daw-render-tmp";
        dir.deleteTree(io, tmp_name) catch {};
        try dir.createDirPath(io, tmp_name);
        defer dir.deleteTree(io, tmp_name) catch {};
        var tmp = try dir.openDir(io, tmp_name, .{});
        defer tmp.close(io);
        var offset: usize = 0;
        for (j.plan.passes, j.renders, 0..) |pass, re, pi| {
            const ns = pass.spec.stems.len + @intFromBool(pass.spec.mix);
            var sk: Sink = .{ .io = io, .outs = try gpa.alloc(Sink.Out, ns) };
            defer gpa.free(sk.outs);
            var opened: usize = 0;
            defer for (sk.outs[0..opened]) |*o| {
                gpa.free(o.buf);
                o.file.close(io);
            };
            for (sk.outs, 0..) |*o, i| {
                var nb: [32]u8 = undefined;
                const f = try tmp.createFile(io, try std.fmt.bufPrint(&nb, "{d}.{d}.f32", .{ pi, i }), .{});
                o.* = .{ .file = f, .buf = try gpa.alloc(u8, 1 << 16) };
                opened += 1;
            }
            while (!try re.step(sk.sink(), 16 * X.block)) {
                progress.done.store(offset + re.rendered, .release);
                if (progress.cancel.load(.acquire)) return error.Canceled;
            }
            offset += re.totalFrames();
            progress.done.store(@min(offset, total), .release);
            for (sk.outs) |*o| try sk.flush(o);
            j.frames = @max(j.frames, re.frames);
            for (pass.outs) |o| {
                var nb: [32]u8 = undefined;
                const raw = try tmp.readFileAlloc(io, try std.fmt.bufPrint(&nb, "{d}.{d}.f32", .{ pi, o.stream }), gpa, .unlimited);
                defer gpa.free(raw);
                const n = @min(raw.len / 8, re.streamFrames(o.stream));
                const ch: [2][]f32 = .{ try gpa.alloc(f32, n), try gpa.alloc(f32, n) };
                defer for (ch) |c| gpa.free(c);
                const fl = std.mem.bytesAsSlice(f32, raw[0 .. n * 8]);
                for (0..n) |k| {
                    ch[0][k] = fl[2 * k];
                    ch[1][k] = fl[2 * k + 1];
                }
                const st = j.req.settings;
                if (st.pcm) {
                    const bytes = try X.finishStream(gpa, ch, re, st, 0x3DA3 +% o.track, null);
                    defer gpa.free(bytes);
                    try dir.writeFile(io, .{ .sub_path = o.name, .data = bytes });
                    try j.written.append(gpa, try gpa.dupe(u8, o.name));
                }
                if (st.mp3) {
                    const name = try X.mp3Name(gpa, o.name);
                    errdefer gpa.free(name);
                    const title = name[0 .. name.len - 4];
                    const bytes = try X.finishStreamMp3(gpa, ch, re, st, st.pcm, title, null);
                    defer gpa.free(bytes);
                    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
                    try j.written.append(gpa, name);
                }
                if (j.req.settings.analysis) {
                    const m = if (j.req.settings.loop) @min(n, re.range_frames) else n;
                    const an = try std.fmt.allocPrint(gpa, "{s}.analysis.json", .{o.name});
                    defer gpa.free(an);
                    const js = try X.analysisJson(gpa, .{ ch[0][0..m], ch[1][0..m] }, re.sampleRate(), o.name);
                    defer gpa.free(js);
                    try dir.writeFile(io, .{ .sub_path = an, .data = js });
                }
                if (progress.cancel.load(.acquire)) return error.Canceled;
            }
        }
        const ns: f64 = @floatFromInt(t0.durationTo(Io.Clock.awake.now(io)).nanoseconds);
        j.wall_s = ns / 1e9;
    }

    pub fn resultJson(j: *const Job, gpa: std.mem.Allocator) ![]u8 {
        const rate: f64 = if (j.renders.len > 0) j.renders[0].sampleRate() else 0;
        const secs = if (rate > 0) @as(f64, @floatFromInt(j.frames)) / rate else 0;
        return std.json.Stringify.valueAlloc(gpa, .{
            .ok = true,
            .dir = j.dir,
            .files = j.written.items,
            .mode = @tagName(j.req.settings.mode),
            .passes = j.plan.passes.len,
            .start = j.req.start,
            .end = j.req.end,
            .seconds_audio = secs,
            .seconds_wall = j.wall_s,
            .realtime_factor = if (j.wall_s > 0) secs / j.wall_s else 0,
        }, .{});
    }
};
