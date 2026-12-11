//! D111 / D115 render dialog (⇧⌘R) in the browser: the same plan, passes and file encoders as
//! the desktop's job (src/app/render_ctl.zig), rendered on the page's thread a few blocks per
//! frame into memory instead of temp files, then handed to the page as a download: one file
//! as itself, several (all tracks, individual tracks, PCM + MP3, analysis files) as one zip.
//! The desktop asks where to save; a browser downloads, so the name is the project's.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");
const io_mod = @import("io");

const X = engine.export_;
const RO = core.render_opts;

pub const File = struct { name: []u8, data: []u8 };

pub const Job = struct {
    gpa: std.mem.Allocator,
    req: RO.Request,
    tracks: []core.Id,
    plan: X.Plan,
    projects: []core.Project,
    renders: []*X.Render,
    pass: usize = 0,
    sink: ?X.MemSink = null,
    files: std.ArrayList(File) = .empty,
    total: usize = 0,
    offset: usize = 0,

    /// `song` names the files (`<song>.<ext>`, `<song> <Track>.<ext>`).
    pub fn prepare(gpa: std.mem.Allocator, project: *const core.Project, store: *const io_mod.MediaStore, req_in: RO.Request, song: []const u8) !*Job {
        if (!req_in.settings.encodes()) return error.BadValue; // neither PCM nor MP3
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .gpa = gpa, .req = req_in, .tracks = try gpa.dupe(core.Id, req_in.tracks), .plan = undefined, .projects = &.{}, .renders = &.{} };
        errdefer gpa.free(j.tracks);
        j.req.tracks = j.tracks;
        j.req.settings.folder = "";
        j.req.path = "";
        const s = j.req.settings;
        const main_name = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ song, s.mainExt() });
        defer gpa.free(main_name);
        j.plan = try X.plan(gpa, project, j.req, song, main_name);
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
            var sp = pass.spec;
            sp.workers = 0; // the page's thread renders (no worker pool in the browser)
            j.renders[i] = try X.Render.prepare(gpa, &j.projects[i], store, null, sp);
            ready += 1;
        }
        for (j.renders) |r| j.total += r.totalFrames();
        return j;
    }

    pub fn destroy(j: *Job) void {
        const gpa = j.gpa;
        if (j.sink) |*sk| sk.deinit();
        for (j.renders) |r| r.destroy();
        gpa.free(j.renders);
        for (j.projects) |*p| p.deinit(gpa);
        gpa.free(j.projects);
        j.plan.deinit();
        for (j.files.items) |f| {
            gpa.free(f.name);
            gpa.free(f.data);
        }
        j.files.deinit(gpa);
        gpa.free(j.tracks);
        gpa.destroy(j);
    }

    pub fn progress(j: *const Job) f32 {
        if (j.total == 0) return 0;
        const cur: usize = if (j.pass < j.renders.len) j.renders[j.pass].rendered else 0;
        return @floatCast(@min(1.0, @as(f64, @floatFromInt(j.offset + cur)) / @as(f64, @floatFromInt(j.total))));
    }

    /// Render up to `frames` more; true when every file is encoded (`files`).
    pub fn step(j: *Job, frames: usize) !bool {
        if (j.pass >= j.renders.len) return true;
        const re = j.renders[j.pass];
        if (j.sink == null) j.sink = try X.MemSink.init(j.gpa, re.n_streams);
        if (!try re.step(j.sink.?.sink(), frames)) return false;
        try j.finishPass();
        j.offset += re.totalFrames();
        j.sink.?.deinit();
        j.sink = null;
        j.pass += 1;
        return j.pass >= j.renders.len;
    }

    fn add(j: *Job, name: []const u8, data: []u8) !void {
        errdefer j.gpa.free(data);
        const n = try j.gpa.dupe(u8, name);
        errdefer j.gpa.free(n);
        try j.files.append(j.gpa, .{ .name = n, .data = data });
    }

    /// As render_ctl.Job.work does per pass: each output stream → PCM and/or MP3 (+ analysis).
    fn finishPass(j: *Job) !void {
        const gpa = j.gpa;
        const re = j.renders[j.pass];
        const st = j.req.settings;
        for (j.plan.passes[j.pass].outs) |o| {
            const got = j.sink.?.get(o.stream, re.streamFrames(o.stream));
            const n = got[0].len;
            const ch: [2][]f32 = .{ try gpa.dupe(f32, got[0][0..n]), try gpa.dupe(f32, got[1][0..n]) };
            defer for (ch) |c| gpa.free(c);
            if (st.pcm) try j.add(o.name, try X.finishStream(gpa, ch, re, st, 0x3DA3 +% o.track, null));
            if (st.mp3) {
                const name = try X.mp3Name(gpa, o.name);
                defer gpa.free(name);
                try j.add(name, try X.finishStreamMp3(gpa, ch, re, st, st.pcm, name[0 .. name.len - 4], null));
            }
            if (st.analysis) {
                const m = if (st.loop) @min(n, re.range_frames) else n;
                const an = try std.fmt.allocPrint(gpa, "{s}.analysis.json", .{o.name});
                defer gpa.free(an);
                try j.add(an, try X.analysisJson(gpa, .{ ch[0][0..m], ch[1][0..m] }, re.sampleRate(), o.name));
            }
        }
    }
};

/// The download's media type by file name.
pub fn mimeOf(name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    const table = [_]struct { []const u8, []const u8 }{
        .{ ".wav", "audio/wav" },  .{ ".aif", "audio/aiff" },        .{ ".aiff", "audio/aiff" },
        .{ ".flac", "audio/flac" }, .{ ".mp3", "audio/mpeg" },       .{ ".json", "application/json" },
        .{ ".zip", "application/zip" },
    };
    for (table) |e| if (std.ascii.eqlIgnoreCase(ext, e[0])) return e[1];
    return "application/octet-stream";
}
