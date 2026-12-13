//! D173 ⌘J with audio (Live's Consolidate): each audio track's clips over the range are rendered
//! offline before the devices (clip gain, fades, warp, the gaps as silence) on a background
//! thread, then saved as project media (`<Track> consolidated.wav`, shared with peers when
//! co-editing) and joined with the MIDI tracks' notes as ONE undo step
//! (`appcore.Core.consolidateApply` → `core.arrange.consolidate`).
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const engine = @import("engine");
const App = @import("app.zig").App;

const X = engine.export_;
const Id = core.Id;

const Job = struct {
    project: core.Project,
    tracks: []Id,
    /// The audio tracks rendered, one stream each (same order as the render's stems).
    audio: []Id,
    range: core.arrange.Range,
    re: *X.Render,
    sink: X.MemSink,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
};

pub const Consolidate = struct {
    gpa: std.mem.Allocator,
    job: ?*Job = null,

    pub fn deinit(c: *Consolidate) void {
        if (c.job) |j| {
            if (j.thread) |t| t.join();
            free(c.gpa, j);
            c.job = null;
        }
    }

    fn free(gpa: std.mem.Allocator, j: *Job) void {
        j.re.destroy();
        j.sink.deinit();
        j.project.deinit(gpa);
        gpa.free(j.tracks);
        gpa.free(j.audio);
        gpa.destroy(j);
    }

    /// Start: render the audio tracks of `tracks` that have clips in `range`.
    pub fn start(c: *Consolidate, app: *App, tracks: []const Id, range: core.arrange.Range) !void {
        if (c.job != null) return app.say("Consolidate: still rendering the last one", .{});
        var audio: std.ArrayList(Id) = .empty;
        defer audio.deinit(c.gpa);
        var stems: std.ArrayList(X.Stem) = .empty;
        defer stems.deinit(c.gpa);
        for (tracks) |tid| if (app.project.trackIndex(tid)) |ti| {
            const t = &app.project.tracks.items[ti];
            if (t.kind == .midi or t.role != .normal) continue;
            var any = false;
            for (t.clips.items) |cl| any = any or (cl.lane == core.project.none and cl.start < range.end and cl.start + cl.length > range.start);
            if (!any) continue;
            try audio.append(c.gpa, tid);
            try stems.append(c.gpa, .{ .track = tid, .point = .pre_fx, .lead = false });
        };
        const j = try c.gpa.create(Job);
        errdefer c.gpa.destroy(j);
        j.project = try app.project.clone(c.gpa);
        errdefer j.project.deinit(c.gpa);
        j.tracks = try c.gpa.dupe(Id, tracks);
        errdefer c.gpa.free(j.tracks);
        j.audio = try audio.toOwnedSlice(c.gpa);
        errdefer c.gpa.free(j.audio);
        j.range = range;
        j.err = null;
        j.done = .init(false);
        j.thread = null;
        j.re = try X.Render.prepare(c.gpa, &j.project, app.media, app.off_loader.loader(), .{ .start = range.start, .end = range.end, .render_from = range.start, .tail = .none, .mix = false, .stems = stems.items });
        errdefer j.re.destroy();
        j.sink = try X.MemSink.init(c.gpa, stems.items.len);
        c.job = j;
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        app.say("Consolidating…", .{});
    }

    fn run(j: *Job) void {
        defer j.done.store(true, .release);
        j.re.run(j.sink.sink(), null) catch |e| {
            j.err = e;
        };
    }

    /// UI thread, every frame: a finished render becomes media and the join is applied.
    pub fn poll(c: *Consolidate, app: *App) void {
        const j = c.job orelse return;
        if (!j.done.load(.acquire)) return;
        if (j.thread) |t| t.join();
        j.thread = null;
        c.job = null;
        defer free(c.gpa, j);
        finish(app, j) catch |e| app.say("Consolidate: {s}", .{@errorName(e)});
    }

    /// Wait for a running render and apply it (tests, MCP).
    pub fn wait(c: *Consolidate, app: *App) void {
        if (c.job) |j| if (j.thread) |t| {
            t.join();
            j.thread = null;
        };
        c.poll(app);
    }

    fn finish(app: *App, j: *Job) !void {
        if (j.err) |e| return e;
        var out: std.ArrayList(core.arrange.Rendered) = .empty;
        defer out.deinit(app.gpa);
        for (j.audio, 0..) |tid, i| {
            const frames = j.re.streamFrames(i);
            const ch = j.sink.get(i, frames);
            const bytes = try io_mod.wav.write(app.gpa, &.{ ch[0], ch[1] }, @intFromFloat(j.re.sampleRate()), .f32);
            defer app.gpa.free(bytes);
            const t = app.project.findTrack(tid) orelse continue;
            var nb: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&nb, "{s} consolidated.wav", .{t.name.slice()[0..@min(t.name.slice().len, 24)]});
            var id = try io_mod.project_file.addMediaWav(app.gpa, app.io, std.Io.Dir.cwd(), app.folder, &app.project, app.media, name, bytes);
            if (app.session != null) id = try app.shareMediaPub(id);
            try out.append(app.gpa, .{ .track = tid, .media = id, .frames = ch[0].len });
        }
        const n = try app.core.consolidateApply(j.tracks, j.range, out.items);
        app.say("Consolidated {d} clip(s)", .{n});
    }
};
