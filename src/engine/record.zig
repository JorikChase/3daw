//! Recording. The audio thread only copies input samples into fixed-size chunks on a wait-free
//! SPSC ring; the disk thread (this file) drains the ring and writes 24-bit WAVs into the
//! project's `media/` folder, then hands finished takes to the UI thread (`Engine.drainRecorded`).
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const Io = std.Io;

pub const chunk_frames = 256;
pub const max_rec_tracks = 16;

extern "c" fn pthread_set_qos_class_self_np(qos: c_uint, rel: c_int) c_int;

pub const Chunk = struct {
    kind: enum(u8) { begin, data, end },
    take: u32,
    track: core.Id,
    /// begin: timeline sample where the take starts; data: timeline sample of data[0].
    pos: i64,
    /// begin only: where the take lands (latency-compensated) and how many leading frames to
    /// drop (compensation reaching before the song start).
    start_tick: core.Tick = 0,
    skip: u32 = 0,
    sample_rate: f64 = 0,
    n: u16 = 0,
    data: [chunk_frames]f32 = undefined,
};

/// ≈ 8.7 MiB: ~44 s of one mono track at 48 kHz, ~11 s of four. A loaded machine (a screenshot,
/// other apps) once held the disk thread off for ~2.7 s, more than the old 2048 chunks of 4 tracks.
pub const Ring = core.rt.Spsc(Chunk, 8192);

/// A finished recording. `samples` are the take (mono, at `sample_rate`), owned until `commit`.
pub const Take = struct {
    track: core.Id,
    /// Relative to the project folder, e.g. "media/rec-0003-t12.wav".
    path: core.Name,
    sample_rate: f64,
    start: core.Tick,
    frames: u64,
    samples: []f32,

    /// Register the take's media in `project` (Project.addMedia) and its samples in `store`
    /// (ownership moves to the store), and return the proposed `add_clip` command. The caller
    /// applies it through `core.History.do` so the clip is undoable.
    pub fn commit(t: *Take, gpa: std.mem.Allocator, project: *core.Project, store: *io_mod.MediaStore) !core.Command {
        const id = try project.addMedia(gpa, t.path.slice(), t.sample_rate, 1, t.frames);
        const chans = try gpa.alloc([]f32, 1);
        chans[0] = t.samples;
        _ = store.put(id, t.sample_rate, chans) catch |e| {
            gpa.free(chans);
            return e;
        };
        t.samples = &.{};
        const len_tick = core.time.sampleToTick(@floatFromInt(t.frames), project.tempo_bpm, t.sample_rate);
        const base = std.fs.path.stem(t.path.slice());
        return .{ .add_clip = .{ .track = t.track, .media = id, .start = t.start, .length = @max(len_tick, 1), .name = core.Name.from(base) } };
    }

    pub fn deinit(t: *Take, gpa: std.mem.Allocator) void {
        gpa.free(t.samples);
        t.samples = &.{};
    }
};

const Writer = struct {
    track: core.Id,
    take: u32,
    file: Io.File,
    path: core.Name,
    start_pos: i64,
    start_tick: core.Tick,
    sample_rate: f64,
    frames: u64 = 0,
    /// Frames received (gap detection) and leading frames still to drop.
    raw: u64 = 0,
    skip: u32 = 0,
    samples: std.ArrayList(f32) = .empty,
};

/// Disk thread state. Owned by the Engine.
pub const Recorder = struct {
    gpa: std.mem.Allocator,
    io: Io,
    ring: *Ring,
    running: std.atomic.Value(bool) = .init(true),
    /// Guarded by `mutex`: target folder (project's media/) and finished takes.
    mutex: Io.Mutex = .init,
    media_dir: ?Io.Dir = null,
    media_rel: []const u8 = "media",
    done: std.ArrayList(Take) = .empty,
    errors: core.rt.Atomic(u64) = .init(0),
    writers: [max_rec_tracks]?Writer = @splat(null),

    pub fn deinit(r: *Recorder) void {
        for (&r.writers) |*w| if (w.*) |*x| {
            x.file.close(r.io);
            x.samples.deinit(r.gpa);
            w.* = null;
        };
        for (r.done.items) |*t| t.deinit(r.gpa);
        r.done.deinit(r.gpa);
        if (r.media_dir) |d| d.close(r.io);
    }

    /// Set (or replace) the folder takes are written to (the project's `media/`).
    pub fn setDir(r: *Recorder, d: Io.Dir) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.media_dir) |old| old.close(r.io);
        r.media_dir = d;
    }

    pub fn takeDone(r: *Recorder, gpa: std.mem.Allocator) ![]Take {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const out = try gpa.dupe(Take, r.done.items);
        r.done.clearRetainingCapacity();
        return out;
    }

    pub fn threadMain(r: *Recorder) void {
        // macOS: user-interactive QoS, so a busy main thread / GPU never starves the writer
        if (comptime @import("builtin").os.tag == .macos) _ = pthread_set_qos_class_self_np(0x21, 0);
        while (true) {
            const had = r.drain();
            if (!r.running.load(.acquire) and !had) break;
            if (!had) r.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }

    /// Process everything on the ring. Returns whether anything was there.
    pub fn drain(r: *Recorder) bool {
        var any = false;
        while (r.ring.peek()) |c| {
            any = true;
            r.handle(c) catch {
                _ = r.errors.fetchAdd(1, .monotonic);
            };
            _ = r.ring.pop();
        }
        return any;
    }

    fn find(r: *Recorder, take: u32, track: core.Id) ?*Writer {
        for (&r.writers) |*w| if (w.*) |*x| if (x.take == take and x.track == track) return x;
        return null;
    }

    fn handle(r: *Recorder, c: *const Chunk) !void {
        switch (c.kind) {
            .begin => {
                const slot = for (&r.writers) |*w| {
                    if (w.* == null) break w;
                } else return error.TooManyTakes;
                r.mutex.lockUncancelable(r.io);
                const dir = r.media_dir;
                r.mutex.unlock(r.io);
                const d = dir orelse return error.NoRecordDir;
                var name_buf: [48]u8 = undefined;
                var file: Io.File = undefined;
                var name: []const u8 = undefined;
                var attempt: u32 = 0;
                while (true) : (attempt += 1) {
                    name = if (attempt == 0)
                        try std.fmt.bufPrint(&name_buf, "rec-{d:0>4}-t{d}.wav", .{ c.take, c.track })
                    else
                        try std.fmt.bufPrint(&name_buf, "rec-{d:0>4}-t{d}-{d}.wav", .{ c.take, c.track, attempt });
                    file = d.createFile(r.io, name, .{ .exclusive = true }) catch |e| switch (e) {
                        error.PathAlreadyExists => if (attempt < 1000) continue else return e,
                        else => return e,
                    };
                    break;
                }
                errdefer file.close(r.io);
                const h = io_mod.wav.header(.pcm24, 1, @intFromFloat(c.sample_rate), 0);
                try file.writePositionalAll(r.io, &h, 0);
                var rel_buf: [64]u8 = undefined;
                const rel = try std.fmt.bufPrint(&rel_buf, "{s}/{s}", .{ r.media_rel, name });
                slot.* = .{ .track = c.track, .take = c.take, .file = file, .path = core.Name.from(rel), .start_pos = c.pos, .start_tick = c.start_tick, .sample_rate = c.sample_rate, .skip = c.skip };
            },
            .data => {
                const w = r.find(c.take, c.track) orelse return error.NoTake;
                // Fill a gap (dropped chunks when the ring was full) with silence to keep sync.
                const expect = w.start_pos + @as(i64, @intCast(w.raw));
                if (c.pos > expect) {
                    var z: [chunk_frames]f32 = @splat(0);
                    var gap: u64 = @intCast(c.pos - expect);
                    while (gap > 0) {
                        const k: usize = @intCast(@min(gap, chunk_frames));
                        try r.feed(w, z[0..k]);
                        gap -= k;
                    }
                }
                try r.feed(w, c.data[0..c.n]);
            },
            .end => {
                const w = r.find(c.take, c.track) orelse return error.NoTake;
                defer {
                    for (&r.writers) |*x| if (x.*) |*y| if (y == w) {
                        x.* = null;
                    };
                }
                const h = io_mod.wav.header(.pcm24, 1, @intFromFloat(w.sample_rate), w.frames);
                w.file.writePositionalAll(r.io, &h, 0) catch |e| {
                    w.file.close(r.io);
                    w.samples.deinit(r.gpa);
                    return e;
                };
                w.file.close(r.io);
                const samples = w.samples.toOwnedSlice(r.gpa) catch |e| {
                    w.samples.deinit(r.gpa);
                    return e;
                };
                r.mutex.lockUncancelable(r.io);
                defer r.mutex.unlock(r.io);
                r.done.append(r.gpa, .{ .track = w.track, .path = w.path, .sample_rate = w.sample_rate, .start = w.start_tick, .frames = w.frames, .samples = samples }) catch |e| {
                    r.gpa.free(samples);
                    return e;
                };
            },
        }
    }

    /// Received frames: drop the leading `skip`, write the rest.
    fn feed(r: *Recorder, w: *Writer, x: []const f32) !void {
        w.raw += x.len;
        const d = @min(w.skip, x.len);
        w.skip -= @intCast(d);
        if (d < x.len) try r.append(w, x[d..]);
    }

    fn append(r: *Recorder, w: *Writer, x: []const f32) !void {
        var bytes: [chunk_frames * 3]u8 = undefined;
        io_mod.wav.encodeFrames(.pcm24, &.{x}, 0, x.len, bytes[0 .. x.len * 3]);
        try w.file.writePositionalAll(r.io, bytes[0 .. x.len * 3], io_mod.wav.header_len + w.frames * 3);
        // Keep the exact samples the file holds (24-bit quantised) for the MediaStore.
        try w.samples.ensureUnusedCapacity(r.gpa, x.len);
        for (bytes[0 .. x.len * 3], 0..) |_, k| if (k % 3 == 0) {
            const u = (@as(u32, bytes[k]) << 8) | (@as(u32, bytes[k + 1]) << 16) | (@as(u32, bytes[k + 2]) << 24);
            w.samples.appendAssumeCapacity(@as(f32, @floatFromInt(@as(i32, @bitCast(u)) >> 8)) / 8388608.0);
        };
        w.frames += x.len;
    }
};
