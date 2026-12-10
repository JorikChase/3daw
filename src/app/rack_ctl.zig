//! Sampler Rack in the app (docs/sampler-rack.md): the drum rack (`drums` device) driven by pad
//! notes. Loading files and folders onto pads (one undo step, files imported once per project),
//! swap / copy, pad settings, the state for MCP (rack_load, rack_swap, rack_pad_set,
//! rack_state) and a new rack from files dropped on a MIDI track.
const std = @import("std");
const core = @import("core");
const mcp = @import("mcp");
const app_mod = @import("app.zig");

const App = app_mod.App;
const F = core.fx;
const P = core.project;
const Io = std.Io;
const Stringify = std.json.Stringify;

/// The audio formats the I/O layer reads (WAV directly; the rest decoded).
pub const audio_exts = [_][]const u8{ ".wav", ".wave", ".aif", ".aiff", ".aifc", ".flac", ".mp3", ".m4a", ".caf" };

pub fn isAudio(path: []const u8) bool {
    for (audio_exts) |e| if (std.ascii.endsWithIgnoreCase(path, e)) return true;
    return false;
}

/// The pad grid's first note (C1, as in Live).
pub const first_note: u8 = 36;

/// Files to load, in order: a file stays where it is in the list; a folder adds its audio files
/// (and its subfolders'), sorted by path. Non-audio files are skipped.
pub fn expand(io: Io, a: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const cwd = Io.Dir.cwd();
    for (paths) |pth| {
        var dir = cwd.openDir(io, pth, .{ .iterate = true }) catch {
            if (isAudio(pth)) try out.append(a, pth);
            continue;
        };
        defer dir.close(io);
        var found: std.ArrayList([]const u8) = .empty;
        var w = try dir.walk(a);
        defer w.deinit();
        while (try w.next(io)) |e| {
            if (e.kind != .file or !isAudio(e.path)) continue;
            if (std.mem.startsWith(u8, std.fs.path.basename(e.path), ".")) continue; // ._ resource forks
            try found.append(a, try std.fs.path.join(a, &.{ pth, e.path }));
        }
        std.mem.sort([]const u8, found.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(x, y);
            }
        }.lt);
        try out.appendSlice(a, found.items);
    }
    return out.items;
}

fn trackOf(p: *const core.Project, device: core.Id) !*const core.Track {
    const loc = p.findDevice(device) orelse return error.NotFound;
    if (p.tracks.items[loc.track].devices.items[loc.device].kind != .drums) return error.BadValue;
    return &p.tracks.items[loc.track];
}

pub fn hasSample(t: *const core.Track, device: core.Id, index: u8) bool {
    for (t.zones.items) |z| if (z.device == device and z.pad == index) return true;
    return false;
}

/// True when the pad at `note` has no sample (or there is no pad there yet).
pub fn emptyAt(t: *const core.Track, device: core.Id, note: u8) bool {
    const i = P.padAtNote(t, device, note) orelse return true;
    return !hasSample(t, device, t.pads.items[i].index);
}

/// Where each of `n` files goes: `start` first (always, when `replace`), then the empty pads
/// above it in note order. Pure, for tests. Returns how many got a note.
pub fn plan(t: *const core.Track, device: core.Id, start: u8, replace: bool, out: []u8) usize {
    var k: usize = 0;
    var note: u16 = start;
    if (replace and out.len > 0) {
        out[0] = start;
        k = 1;
        note += 1;
    }
    while (k < out.len and note <= 127) : (note += 1) {
        if (!emptyAt(t, device, @intCast(note))) continue;
        out[k] = @intCast(note);
        k += 1;
    }
    return k;
}

pub const Loaded = struct { device: core.Id, notes: []const u8, paths: []const []const u8, skipped: usize };

var group_seq: u64 = 0;
fn groupKey(device: core.Id) u64 {
    group_seq +%= 1;
    return std.hash.Wyhash.hash(group_seq, std.mem.asBytes(&device)) | 1;
}

/// Load `paths` (files and folders) into the rack: files fill empty pads from `start` upward;
/// with `replace` the first file replaces the pad at `start`. One undo step.
pub fn load(app: *App, a: std.mem.Allocator, device: core.Id, paths: []const []const u8, start: ?u8, replace: bool) !Loaded {
    _ = try trackOf(&app.project, device);
    const files = try expand(app.io, a, paths);
    if (files.len == 0) return error.NoAudio;
    // samples first: imports publish and must not split the undo step
    const media = try a.alloc(?core.MediaId, files.len);
    for (files, media) |f, *m| m.* = app.mediaForFile(f) catch |e| blk: {
        app.say("Sample not loaded: {s} ({t})", .{ std.fs.path.basename(f), e });
        break :blk null;
    };
    const t = try trackOf(&app.project, device);
    var n_ok: usize = 0;
    for (media) |m| n_ok += @intFromBool(m != null);
    const notes = try a.alloc(u8, n_ok);
    const got = plan(t, device, start orelse first_note, replace, notes);
    const key = groupKey(device);
    var used: std.ArrayList([]const u8) = .empty;
    var k: usize = 0;
    for (files, media) |f, mo| {
        const m = mo orelse continue;
        if (k == got) break;
        const note = notes[k];
        k += 1;
        try placeSample(app, device, note, m, std.fs.path.stem(f), key);
        try used.append(a, f);
    }
    try app.syncEngine();
    return .{ .device = device, .notes = notes[0..got], .paths = used.items, .skipped = files.len - got };
}

/// The pad at `note` (created when missing) plays media `m` only, named `name`.
fn placeSample(app: *App, device: core.Id, note: u8, m: core.MediaId, name: []const u8, key: u64) !void {
    var t = try trackOf(&app.project, device);
    if (P.padAtNote(t, device, note) == null) {
        _ = try app.applyGrouped(.{ .add_pad = .{ .device = device, .note = note } }, key, false);
        t = try trackOf(&app.project, device);
    }
    const pd = t.pads.items[P.padAtNote(t, device, note) orelse return error.NotFound];
    if (hasSample(t, device, pd.index)) _ = try app.applyGrouped(.{ .clear_pad = .{ .pad = pd.id } }, key, false);
    _ = try app.applyGrouped(.{ .add_zone = .{ .device = device, .media = m, .pad = pd.index } }, key, false);
    _ = try app.applyGrouped(.{ .set_pad = .{ .pad = pd.id, .name = core.Name.from(name) } }, key, false);
}

/// The rack on `track` (its instrument when that is a drum rack), else a new one there; another
/// instrument is replaced only with `replace` (inserting the device), else left alone.
pub fn rackOn(app: *App, track: core.Id, replace: bool) !core.Id {
    const t = app.project.findTrack(track) orelse return error.NotFound;
    if (P.instrumentIndex(t)) |i| {
        const d = t.devices.items[i];
        if (d.kind == .drums) return d.id;
        if (!replace) return error.BadValue;
    }
    _ = try app.applyCommand(.{ .set_instrument = .{ .track = track, .kind = .drums } });
    const t2 = app.project.findTrack(track) orelse return error.NotFound;
    return t2.devices.items[P.instrumentIndex(t2) orelse return error.NotFound].id;
}

/// Audio files dropped on a MIDI track: a Sampler Rack with them loaded (the track's rack when
/// it has one). False = not a case for the rack (an audio track, or another instrument).
pub fn dropOnTrack(app: *App, track: core.Id, paths: []const []const u8) !bool {
    const t = app.project.findTrack(track) orelse return false;
    if (t.kind != .midi) return false;
    if (P.instrumentIndex(t)) |i| if (t.devices.items[i].kind != .drums) return false;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const files = try expand(app.io, arena.allocator(), paths);
    if (files.len == 0) return false;
    const dev = try rackOn(app, track, false);
    const r = try load(app, arena.allocator(), dev, files, null, false);
    app.say("Sampler Rack: {d} sample(s) loaded", .{r.notes.len});
    return true;
}

pub fn padSet(app: *App, device: core.Id, note: u8, s: mcp.host.RackPadSet) !void {
    const key = groupKey(device);
    var t = try trackOf(&app.project, device);
    if (P.padAtNote(t, device, note) == null) {
        _ = try app.applyGrouped(.{ .add_pad = .{ .device = device, .note = note } }, key, false);
        t = try trackOf(&app.project, device);
    }
    const pid = t.pads.items[P.padAtNote(t, device, note) orelse return error.NotFound].id;
    if (s.clear) _ = try app.applyGrouped(.{ .clear_pad = .{ .pad = pid } }, key, false);
    if (s.name != null or s.choke != null) _ = try app.applyGrouped(.{ .set_pad = .{ .pad = pid, .name = if (s.name) |n| core.Name.from(n) else null, .choke = s.choke } }, key, false);
    const pairs = [_]struct { ?f32, u32 }{
        .{ s.gain_db, F.pad.gain },        .{ s.pan, F.pad.pan },             .{ s.transpose, F.pad.tune },
        .{ s.fine, F.pad.fine },           .{ s.start, F.pad.start },         .{ s.end, F.pad.end },
        .{ s.attack_ms, F.pad.attack },    .{ s.decay_ms, F.pad.decay },      .{ s.release_ms, F.pad.release },
        .{ if (s.reverse) |r| @as(f32, if (r) 1 else 0) else null, F.pad.reverse },
        .{ if (s.mode) |m| try modeValue(m) else null, F.pad.mode },
    };
    for (pairs) |pr| if (pr[0]) |v| {
        _ = try app.applyGrouped(.{ .set_pad_param = .{ .pad = pid, .param = pr[1], .value = v } }, key, false);
    };
    try app.syncEngine();
}

fn modeValue(m: []const u8) !f32 {
    if (std.ascii.eqlIgnoreCase(m, "gate")) return 1;
    if (std.ascii.eqlIgnoreCase(m, "one_shot") or std.ascii.eqlIgnoreCase(m, "one-shot") or std.ascii.eqlIgnoreCase(m, "oneshot")) return 0;
    return error.BadValue;
}

const note_names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

pub fn writeState(app: *App, device: core.Id, s: *Stringify) !void {
    const t = try trackOf(&app.project, device);
    try s.beginObject();
    try s.objectField("device");
    try s.write(device);
    try s.objectField("track");
    try s.write(t.id);
    try s.objectField("pads");
    try s.beginArray();
    var note: u16 = 0;
    while (note <= 127) : (note += 1) {
        const i = P.padAtNote(t, device, @intCast(note)) orelse continue;
        const pd = t.pads.items[i];
        if (!hasSample(t, device, pd.index) and pd.name.len == 0) continue;
        try s.beginObject();
        try s.objectField("note");
        try s.write(pd.note);
        var nb: [8]u8 = undefined;
        try s.objectField("note_name");
        try s.write(std.fmt.bufPrint(&nb, "{s}{d}", .{ note_names[pd.note % 12], @as(i32, pd.note / 12) - 2 }) catch "?");
        try s.objectField("index");
        try s.write(pd.index);
        try s.objectField("name");
        try s.write(pd.name.slice());
        try s.objectField("samples");
        try s.beginArray();
        for (t.zones.items) |z| if (z.device == device and z.pad == pd.index) {
            const m = app.project.findMedia(z.media);
            try s.write(.{ .media = z.media, .path = if (m) |mm| mm.path.slice() else "", .frames = if (m) |mm| mm.frames else 0 });
        };
        try s.endArray();
        try s.objectField("choke");
        try s.write(pd.choke);
        try s.objectField("mode");
        try s.write(if (pd.p[F.pad.mode] >= 0.5) "gate" else "one_shot");
        const fields = [_]struct { []const u8, u32 }{ .{ "gain_db", F.pad.gain }, .{ "pan", F.pad.pan }, .{ "transpose", F.pad.tune }, .{ "fine", F.pad.fine }, .{ "start", F.pad.start }, .{ "end", F.pad.end }, .{ "attack_ms", F.pad.attack }, .{ "decay_ms", F.pad.decay }, .{ "release_ms", F.pad.release } };
        for (fields) |fd| {
            try s.objectField(fd[0]);
            try s.write(pd.p[fd[1]]);
        }
        try s.objectField("reverse");
        try s.write(pd.p[F.pad.reverse] >= 0.5);
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

/// MCP rack_* tools (mcp.InstRequest ops).
pub fn handle(app: *App, r: mcp.InstRequest, a: std.mem.Allocator, s: *Stringify) !void {
    switch (r.op) {
        .rack_load => {
            const dev = if (r.device != 0) r.device else if (r.track != 0) try rackOn(app, r.track, false) else return error.BadValue;
            const res = try load(app, a, dev, r.paths, r.note, r.replace);
            try s.beginObject();
            try s.objectField("device");
            try s.write(dev);
            try s.objectField("loaded");
            try s.beginArray();
            for (res.notes, res.paths) |n, pth| try s.write(.{ .note = n, .path = pth });
            try s.endArray();
            try s.objectField("skipped");
            try s.write(res.skipped);
            try s.endObject();
        },
        .rack_swap => {
            _ = try app.applyCommand(.{ .swap_pads = .{ .device = r.device, .a = r.note orelse return error.BadValue, .b = r.b, .copy = r.copy } });
            try s.write(.{ .ok = true });
        },
        .rack_pad_set => {
            try padSet(app, r.device, r.note orelse return error.BadValue, r.pad_set);
            try s.write(.{ .ok = true });
        },
        .rack_state => try writeState(app, r.device, s),
        else => unreachable,
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "rack: multi-file drop fills empty pads in note order, replace takes the target first" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const tr = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Rack"), .kind = .midi } })).created;
    _ = try p.apply(gpa, .{ .set_instrument = .{ .track = tr, .kind = .drums } });
    const t0 = p.findTrack(tr).?;
    const dev = t0.devices.items[P.instrumentIndex(t0).?].id;
    // C1 (36) and D1 (38) already hold samples
    const mid = try p.addMedia(gpa, "media/0001-x.wav", 48_000, 1, 1000);
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = dev, .media = mid, .pad = 0 } });
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = dev, .media = mid, .pad = 2 } });
    const t = p.findTrack(tr).?;
    var out: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), plan(t, dev, 36, false, &out));
    try testing.expectEqualSlices(u8, &.{ 37, 39, 40, 41 }, &out);
    // dropped on pad C1: it is replaced, the rest still skip D1
    try testing.expectEqual(@as(usize, 4), plan(t, dev, 36, true, &out));
    try testing.expectEqualSlices(u8, &.{ 36, 37, 39, 40 }, &out);
    // past the default 16 pads: empty notes without a pad count too
    var big: [100]u8 = undefined;
    try testing.expectEqual(@as(usize, 127 - 36 + 1 - 2), plan(t, dev, 36, false, &big));
    try testing.expect(isAudio("/x/Kick.AIFF") and isAudio("a.flac") and isAudio("b.mp3") and !isAudio("c.txt"));
}
