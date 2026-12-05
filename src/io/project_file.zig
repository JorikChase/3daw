//! Project folder I/O: `Name.3daw/project.json` + `Name.3daw/media/`.
//!
//! The JSON is a versioned mirror of `core.Project` (tracks, clips, devices with EQ bands,
//! media table, tempo, D49 view modes, id counter). `revision` is runtime-only and not saved.
//! Media paths in the table are relative to the project folder ("media/0001-vox.wav").
const std = @import("std");
const core = @import("core");
const wav = @import("wav.zig");
const media = @import("media.zig");
const Io = std.Io;

pub const format_name = "3daw-project";
pub const format_version: u32 = 1;
pub const json_name = "project.json";
pub const media_dir = "media";

const P = core.project;

// ---- JSON mirror (plain data, slices instead of ArrayLists, strings instead of Name)

const MediaJ = struct { id: core.MediaId, path: []const u8, sample_rate: f64, channels: u8, frames: u64 };
const ClipJ = struct {
    id: core.Id,
    name: []const u8 = "",
    color: u32 = 0,
    media: core.MediaId,
    start: core.Tick,
    length: core.Tick,
    offset: u64 = 0,
    gain_db: f32 = 0,
    view_mode: ?core.ViewMode = null,
};
const DeviceJ = struct { id: core.Id, kind: P.DeviceKind, bypass: bool = false, eq: []const core.EqBand = &.{} };
const TrackJ = struct {
    id: core.Id,
    name: []const u8 = "",
    color: u32 = 0x8f9aa3,
    gain_db: f32 = 0,
    pan: f32 = 0,
    mute: bool = false,
    solo: bool = false,
    arm: bool = false,
    input: u8 = 0,
    view_mode: ?core.ViewMode = null,
    clips: []const ClipJ = &.{},
    devices: []const DeviceJ = &.{},
};
const FileJ = struct {
    format: []const u8 = format_name,
    version: u32 = format_version,
    name: []const u8 = "Untitled",
    tempo_bpm: f64 = 120,
    beats_per_bar: u8 = 4,
    sample_rate: f64 = 48_000,
    view_mode: core.ViewMode = .rainbow,
    next_id: core.Id = 1,
    media: []const MediaJ = &.{},
    tracks: []const TrackJ = &.{},
};

/// Serialize a project to JSON text (caller frees).
pub fn toJson(gpa: std.mem.Allocator, p: *const core.Project) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ms = try a.alloc(MediaJ, p.media.items.len);
    for (p.media.items, ms) |*m, *o| o.* = .{ .id = m.id, .path = m.path.slice(), .sample_rate = m.sample_rate, .channels = m.channels, .frames = m.frames };
    const ts = try a.alloc(TrackJ, p.tracks.items.len);
    for (p.tracks.items, ts) |*t, *o| {
        const cs = try a.alloc(ClipJ, t.clips.items.len);
        for (t.clips.items, cs) |*c, *oc| oc.* = .{ .id = c.id, .name = c.name.slice(), .color = c.color, .media = c.media, .start = c.start, .length = c.length, .offset = c.offset, .gain_db = c.gain_db, .view_mode = c.view_mode };
        const ds = try a.alloc(DeviceJ, t.devices.items.len);
        for (t.devices.items, ds) |*d, *od| od.* = .{ .id = d.id, .kind = d.kind, .bypass = d.bypass, .eq = &d.eq };
        o.* = .{ .id = t.id, .name = t.name.slice(), .color = t.color, .gain_db = t.gain_db, .pan = t.pan, .mute = t.mute, .solo = t.solo, .arm = t.arm, .input = t.input, .view_mode = t.view_mode, .clips = cs, .devices = ds };
    }
    const f: FileJ = .{ .name = p.name.slice(), .tempo_bpm = p.tempo_bpm, .beats_per_bar = p.beats_per_bar, .sample_rate = p.sample_rate, .view_mode = p.view_mode, .next_id = p.next_id, .media = ms, .tracks = ts };
    return std.json.Stringify.valueAlloc(gpa, f, .{ .whitespace = .indent_2 });
}

pub const LoadError = error{ NotA3dawProject, UnsupportedVersion, BadProject };

/// Parse JSON text into a new project (caller deinits with `Project.deinit(gpa)`).
pub fn fromJson(gpa: std.mem.Allocator, text: []const u8) !core.Project {
    const parsed = std.json.parseFromSlice(FileJ, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadProject;
    defer parsed.deinit();
    const f = parsed.value;
    if (!std.mem.eql(u8, f.format, format_name)) return error.NotA3dawProject;
    if (f.version > format_version) return error.UnsupportedVersion;

    var p: core.Project = .{
        .name = core.Name.from(f.name),
        .tempo_bpm = f.tempo_bpm,
        .beats_per_bar = f.beats_per_bar,
        .sample_rate = f.sample_rate,
        .view_mode = f.view_mode,
        .next_id = f.next_id,
    };
    errdefer p.deinit(gpa);
    try p.media.ensureTotalCapacity(gpa, f.media.len);
    for (f.media) |m| p.media.appendAssumeCapacity(.{ .id = m.id, .path = core.Name.from(m.path), .sample_rate = m.sample_rate, .channels = m.channels, .frames = m.frames });
    try p.tracks.ensureTotalCapacity(gpa, f.tracks.len);
    for (f.tracks) |t| {
        var nt: core.Track = .{ .id = t.id, .name = core.Name.from(t.name), .color = t.color, .gain_db = t.gain_db, .pan = t.pan, .mute = t.mute, .solo = t.solo, .arm = t.arm, .input = t.input, .view_mode = t.view_mode };
        p.tracks.appendAssumeCapacity(nt); // owned by p from here (errdefer frees lists)
        const tp = &p.tracks.items[p.tracks.items.len - 1];
        try tp.clips.ensureTotalCapacity(gpa, t.clips.len);
        for (t.clips) |c| tp.clips.appendAssumeCapacity(.{ .id = c.id, .name = core.Name.from(c.name), .color = c.color, .media = c.media, .start = c.start, .length = c.length, .offset = c.offset, .gain_db = c.gain_db, .view_mode = c.view_mode });
        try tp.devices.ensureTotalCapacity(gpa, t.devices.len);
        for (t.devices) |d| {
            var nd: core.Device = .{ .id = d.id, .kind = d.kind, .bypass = d.bypass };
            for (d.eq[0..@min(d.eq.len, P.eq_bands)], 0..) |b, i| nd.eq[i] = b;
            tp.devices.appendAssumeCapacity(nd);
        }
        nt = undefined;
    }
    // Keep ids unique even if the file's counter is stale.
    var max_id: core.Id = 0;
    for (p.tracks.items) |t| {
        max_id = @max(max_id, t.id);
        for (t.clips.items) |c| max_id = @max(max_id, c.id);
        for (t.devices.items) |d| max_id = @max(max_id, d.id);
    }
    p.next_id = @max(p.next_id, max_id + 1);
    return p;
}

/// Save `p` into the folder `folder` (created if missing, e.g. "Song.3daw") under `dir`.
/// Writes `project.json` via a temp file + rename so a crash never leaves half a project.
pub fn save(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, p: *const core.Project) !void {
    var pd = try dir.createDirPathOpen(io, folder, .{});
    defer pd.close(io);
    try pd.createDirPath(io, media_dir);
    const text = try toJson(gpa, p);
    defer gpa.free(text);
    try pd.writeFile(io, .{ .sub_path = json_name ++ ".tmp", .data = text });
    try pd.rename(json_name ++ ".tmp", pd, json_name, io);
}

/// Load `folder/project.json` (samples are not read; see `loadMedia`).
pub fn load(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8) !core.Project {
    var pd = try dir.openDir(io, folder, .{});
    defer pd.close(io);
    const text = try pd.readFileAlloc(io, json_name, gpa, .limited(256 << 20));
    defer gpa.free(text);
    return fromJson(gpa, text);
}

/// Read every media file of `p` into `store`. Missing or unreadable files are skipped and
/// counted (the engine plays silence for media it does not have).
pub fn loadMedia(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, p: *const core.Project, store: *media.MediaStore) !usize {
    var pd = try dir.openDir(io, folder, .{});
    defer pd.close(io);
    var missing: usize = 0;
    for (p.media.items) |m| {
        var a = wav.readFile(gpa, io, pd, m.path.slice()) catch {
            missing += 1;
            continue;
        };
        _ = store.put(m.id, @floatFromInt(a.sample_rate), a.channels) catch |e| {
            a.deinit(gpa);
            return e;
        };
    }
    return missing;
}

/// Import a WAV: copy `src_path` (relative to `src_dir`, or absolute) into
/// `folder/media/NNNN-<basename>`, decode it, register it with `Project.addMedia` and put the
/// samples into `store`. Returns the new MediaId. Media registration is not a Command (core).
pub fn importWav(gpa: std.mem.Allocator, io: Io, src_dir: Io.Dir, src_path: []const u8, dir: Io.Dir, folder: []const u8, p: *core.Project, store: *media.MediaStore) !core.MediaId {
    const bytes = try src_dir.readFileAlloc(io, src_path, gpa, .limited(4 << 30));
    defer gpa.free(bytes);
    var a = try wav.read(gpa, bytes);
    errdefer a.deinit(gpa);

    var pd = try dir.createDirPathOpen(io, folder, .{});
    defer pd.close(io);
    try pd.createDirPath(io, media_dir);
    const next_id: core.MediaId = @intCast(p.media.items.len + 1);
    var base = std.fs.path.basename(src_path);
    if (base.len > 30) base = base[base.len - 30 ..]; // keep the Name (48 bytes) intact
    var buf: [64]u8 = undefined;
    const rel = try std.fmt.bufPrint(&buf, "{s}/{d:0>4}-{s}", .{ media_dir, next_id, base });
    try pd.writeFile(io, .{ .sub_path = rel, .data = bytes });

    const id = try p.addMedia(gpa, rel, @floatFromInt(a.sample_rate), @intCast(@min(a.channels.len, 255)), a.frames());
    std.debug.assert(id == next_id);
    _ = try store.put(id, @floatFromInt(a.sample_rate), a.channels);
    return id;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn demoProject(gpa: std.mem.Allocator) !core.Project {
    var p: core.Project = .{ .name = core.Name.from("Round Trip ✓"), .tempo_bpm = 97.5 };
    errdefer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 44100, 2, 1000);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Drums") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox \"lead\"") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 100, .length = 2000, .offset = 5, .name = core.Name.from("kick") } });
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 3, .value = .{ .on = true, .kind = .high_cut, .freq_hz = 9000, .slope_db = 48 } } });
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = t2, .pan = -0.25 } });
    _ = try p.apply(gpa, .{ .set_track_solo = .{ .track = t2, .on = true } });
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .track, .id = t1, .mode = .spectrogram } });
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .global, .mode = .three_band } });
    return p;
}

fn expectSameProject(a: *const core.Project, b: *const core.Project) !void {
    try testing.expectEqualStrings(a.name.slice(), b.name.slice());
    try testing.expectEqual(a.tempo_bpm, b.tempo_bpm);
    try testing.expectEqual(a.view_mode, b.view_mode);
    try testing.expectEqual(a.next_id, b.next_id);
    try testing.expectEqual(a.media.items.len, b.media.items.len);
    for (a.media.items, b.media.items) |x, y| {
        try testing.expectEqualStrings(x.path.slice(), y.path.slice());
        try testing.expectEqual(x.frames, y.frames);
        try testing.expectEqual(x.sample_rate, y.sample_rate);
    }
    try testing.expectEqual(a.tracks.items.len, b.tracks.items.len);
    for (a.tracks.items, b.tracks.items) |x, y| {
        try testing.expectEqualStrings(x.name.slice(), y.name.slice());
        try testing.expectEqual(x.id, y.id);
        try testing.expectEqual(x.pan, y.pan);
        try testing.expectEqual(x.solo, y.solo);
        try testing.expectEqual(x.view_mode, y.view_mode);
        try testing.expectEqual(x.clips.items.len, y.clips.items.len);
        for (x.clips.items, y.clips.items) |c, d| {
            try testing.expectEqualStrings(c.name.slice(), d.name.slice());
            try testing.expectEqual(c.start, d.start);
            try testing.expectEqual(c.length, d.length);
            try testing.expectEqual(c.offset, d.offset);
            try testing.expectEqual(c.media, d.media);
        }
        try testing.expectEqual(x.devices.items.len, y.devices.items.len);
        for (x.devices.items, y.devices.items) |c, d| {
            try testing.expectEqual(c.id, d.id);
            try testing.expectEqual(c.bypass, d.bypass);
            try testing.expectEqualDeep(c.eq, d.eq);
        }
    }
}

test "json round trip" {
    const gpa = testing.allocator;
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    try testing.expectError(error.BadProject, fromJson(gpa, "{nope"));
    try testing.expectError(error.NotA3dawProject, fromJson(gpa, "{\"format\":\"other\"}"));
}

test "save → load folder round trip, import copies media" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = media.MediaStore.init(gpa, io);
    defer store.deinit();

    var src: [480]f32 = undefined;
    for (&src, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i)) / 480.0 - 0.5;
    try wav.writeFile(gpa, io, tmp.dir, "take one.wav", &.{&src}, 44100, .pcm24);

    var p: core.Project = .{};
    defer p.deinit(gpa);
    const id = try importWav(gpa, io, tmp.dir, "take one.wav", tmp.dir, "Song.3daw", &p, &store);
    try testing.expectEqual(@as(core.MediaId, 1), id);
    try testing.expectEqualStrings("media/0001-take one.wav", p.media.items[0].path.slice());
    try testing.expectEqual(@as(u64, 480), p.media.items[0].frames);
    try testing.expectEqual(@as(f64, 44100), store.get(1).?.sample_rate);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = id, .start = 0, .length = 1000 } });

    try save(gpa, io, tmp.dir, "Song.3daw", &p);
    var q = try load(gpa, io, tmp.dir, "Song.3daw");
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);

    var store2 = media.MediaStore.init(gpa, io);
    defer store2.deinit();
    try testing.expectEqual(@as(usize, 0), try loadMedia(gpa, io, tmp.dir, "Song.3daw", &q, &store2));
    try testing.expectEqualSlices(f32, store.get(1).?.channels[0], store2.get(1).?.channels[0]);
}
