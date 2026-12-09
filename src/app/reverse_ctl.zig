//! R (reverse, docs/live-workflow.md): a reversed copy of each clip's sample is rendered on a
//! background thread (the UI keeps running), then added as project media (`<name>-R.wav`, shared
//! with peers when co-editing) and swapped into the clips as one undo step per clip
//! (core.arrange.reverseClip). Reversing a clip twice reuses the original sample (the pair is
//! remembered for the session), as Live does.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const App = @import("app.zig").App;

const Id = core.Id;
const MediaId = core.MediaId;

const Job = struct {
    src: MediaId,
    clips: std.ArrayList(Id) = .empty,
    name: []u8,
    /// Written by the thread: the reversed WAV (f32) or an error.
    bytes: ?[]u8 = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
};

pub const Reverse = struct {
    gpa: std.mem.Allocator,
    jobs: std.ArrayList(*Job) = .empty,
    /// source media ⇄ its reversed media (both directions).
    pairs: std.AutoHashMapUnmanaged(MediaId, MediaId) = .empty,

    pub fn deinit(r: *Reverse) void {
        for (r.jobs.items) |j| {
            if (j.thread) |t| t.join();
            free(r.gpa, j);
        }
        r.jobs.deinit(r.gpa);
        r.pairs.deinit(r.gpa);
    }

    fn free(gpa: std.mem.Allocator, j: *Job) void {
        j.clips.deinit(gpa);
        gpa.free(j.name);
        if (j.bytes) |b| gpa.free(b);
        gpa.destroy(j);
    }

    /// Start reversing `clips` (audio clips; others are skipped). Clips whose sample was already
    /// reversed once swap at once.
    pub fn start(r: *Reverse, app: *App, clips: []const Id) !usize {
        var n: usize = 0;
        for (clips) |id| {
            const loc = app.project.findClip(id) orelse continue;
            const c = app.project.tracks.items[loc.track].clips.items[loc.clip];
            if (r.pairs.get(c.media)) |dst| { // known pair: no render
                try swap(app, id, dst);
                n += 1;
                continue;
            }
            // a job for that media already running: queue the clip on it
            var job: ?*Job = null;
            for (r.jobs.items) |j| if (j.src == c.media) {
                job = j;
            };
            if (job == null) {
                const m = app.project.findMedia(c.media) orelse continue;
                const buf = app.media.get(c.media) orelse continue; // not loaded (missing file)
                const j = try r.gpa.create(Job);
                j.* = .{ .src = c.media, .name = try reversedName(r.gpa, m.path.slice()) };
                try r.jobs.append(r.gpa, j);
                j.thread = try std.Thread.spawn(.{}, render, .{ r.gpa, j, buf.channels, buf.sample_rate });
                job = j;
            }
            try job.?.clips.append(r.gpa, id);
            n += 1;
        }
        if (n > 0) app.say("Reversing {d} clip(s)…", .{n});
        return n;
    }

    /// UI thread, every frame: finished renders become media and are swapped in.
    pub fn poll(r: *Reverse, app: *App) void {
        var i: usize = 0;
        while (i < r.jobs.items.len) {
            const j = r.jobs.items[i];
            if (!j.done.load(.acquire)) {
                i += 1;
                continue;
            }
            if (j.thread) |t| t.join();
            j.thread = null;
            _ = r.jobs.orderedRemove(i);
            defer free(r.gpa, j);
            finish(r, app, j) catch |e| app.say("Reverse: {s}", .{@errorName(e)});
        }
    }

    /// Wait for every running render and swap it in (tests, MCP `clip_reverse` with wait).
    pub fn wait(r: *Reverse, app: *App) void {
        for (r.jobs.items) |j| if (j.thread) |t| {
            t.join();
            j.thread = null;
        };
        r.poll(app);
    }

    fn finish(r: *Reverse, app: *App, j: *Job) !void {
        if (j.err) |e| return e;
        const bytes = j.bytes orelse return error.Unexpected;
        const cwd = std.Io.Dir.cwd();
        var dst = try io_mod.project_file.addMediaWav(app.gpa, app.io, cwd, app.folder, &app.project, app.media, j.name, bytes);
        if (app.session != null) dst = try app.shareMediaPub(dst);
        try r.pairs.put(r.gpa, j.src, dst);
        try r.pairs.put(r.gpa, dst, j.src);
        for (j.clips.items) |id| swap(app, id, dst) catch |e| app.say("Reverse: {s}", .{@errorName(e)});
        app.say("Reversed {d} clip(s)", .{j.clips.items.len});
    }

    fn swap(app: *App, id: Id, dst: MediaId) !void {
        const m = app.project.findMedia(dst) orelse return error.NotFound;
        _ = try app.core.reverseClip(id, dst, m.frames);
    }
};

/// "media/0003-kick.wav" → "kick-R.wav"; "media/0009-kick-R.wav" → "kick.wav".
fn reversedName(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var base = std.fs.path.basename(path);
    if (base.len > 5 and std.ascii.isDigit(base[0]) and base[4] == '-') base = base[5..];
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |k| base[0..k] else base;
    if (std.mem.endsWith(u8, stem, "-R")) return std.fmt.allocPrint(gpa, "{s}.wav", .{stem[0 .. stem.len - 2]});
    return std.fmt.allocPrint(gpa, "{s}-R.wav", .{stem});
}

fn render(gpa: std.mem.Allocator, j: *Job, src: []const []const f32, sr: f64) void {
    defer j.done.store(true, .release);
    j.bytes = renderBytes(gpa, src, sr) catch |e| {
        j.err = e;
        return;
    };
}

fn renderBytes(gpa: std.mem.Allocator, src: []const []const f32, sr: f64) ![]u8 {
    const ch = try gpa.alloc([]f32, src.len);
    var done: usize = 0;
    defer {
        for (ch[0..done]) |c| gpa.free(c);
        gpa.free(ch);
    }
    while (done < src.len) : (done += 1) {
        ch[done] = try gpa.alloc(f32, src[done].len);
        for (ch[done], 0..) |*x, k| x.* = src[done][src[done].len - 1 - k];
    }
    const cc: []const []const f32 = @ptrCast(ch);
    return io_mod.wav.write(gpa, cc, @intFromFloat(@round(sr)), .f32);
}

test "reversedName" {
    const gpa = std.testing.allocator;
    const a = try reversedName(gpa, "media/0003-kick.wav");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("kick-R.wav", a);
    const b = try reversedName(gpa, "media/0009-kick-R.wav");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("kick.wav", b);
}

test "renderBytes reverses every channel" {
    const gpa = std.testing.allocator;
    const l = [_]f32{ 0.1, 0.2, 0.3 };
    const r = [_]f32{ -0.1, -0.2, -0.3 };
    const bytes = try renderBytes(gpa, &.{ &l, &r }, 48_000);
    defer gpa.free(bytes);
    var a = try io_mod.wav.read(gpa, bytes);
    defer a.deinit(gpa);
    try std.testing.expectEqualSlices(f32, &.{ 0.3, 0.2, 0.1 }, a.channels[0]);
    try std.testing.expectEqualSlices(f32, &.{ -0.3, -0.2, -0.1 }, a.channels[1]);
}
