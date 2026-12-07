//! Standard MIDI Files (M5 MIDI, D20): read type 0/1, write type 1.
//!
//! Read: any PPQ (SMPTE time division is rejected), running status, note-on with velocity 0 =
//! note-off, overlapping notes of one key paired first-in first-out, notes still sounding at the
//! end of a track closed there. A type-0 file is split into one track per channel used. Tempo:
//! the first tempo event is the song tempo, later ones are counted (core has one tempo).
//! Controllers, pitch bend, aftertouch, program changes and SysEx are counted and skipped.
//!
//! Write: type 1 at 960 PPQ (core ticks / 735); track 0 holds the song name, tempo and time
//! signature, then one track per MIDI track (its name, channel 1, note-offs before note-ons at
//! the same tick).
//!
//! `fromProject` / `importSong` connect it to the model: export a clip or the whole song, import
//! as new MIDI tracks (or into one given track) through any command applier.
const std = @import("std");
const core = @import("core");
const time = core.time;
const Tick = core.Tick;

pub const export_ppq: u16 = 960;

pub const Note = struct {
    /// Core ticks from the song (or clip) start.
    tick: Tick,
    length: Tick,
    key: u8,
    /// 0 < velocity ≤ 1.
    velocity: f32,
    channel: u4 = 0,
};

pub const Track = struct {
    name: []const u8 = "",
    notes: []Note = &.{},
};

pub const Song = struct {
    arena: std.heap.ArenaAllocator,
    format: u16 = 1,
    /// The file's ticks per quarter (export: `export_ppq`).
    ppq: u16 = export_ppq,
    name: []const u8 = "",
    tempo_bpm: f64 = 120,
    /// Tempo events after the first (not imported: core has one tempo).
    tempo_changes: usize = 0,
    time_sig: [2]u8 = .{ 4, 4 },
    /// Tracks with notes, in file order.
    tracks: []Track = &.{},
    /// Channel events other than notes (CC, bend, pressure, program) and SysEx, skipped.
    skipped_events: usize = 0,

    pub fn deinit(s: *Song) void {
        s.arena.deinit();
        s.* = undefined;
    }

    pub fn noteCount(s: *const Song) usize {
        var n: usize = 0;
        for (s.tracks) |t| n += t.notes.len;
        return n;
    }

    /// End of the last note (core ticks).
    pub fn end(s: *const Song) Tick {
        var e: Tick = 0;
        for (s.tracks) |t| for (t.notes) |n| {
            e = @max(e, n.tick + n.length);
        };
        return e;
    }
};

pub const Error = error{ NotMidiFile, BadMidiFile, SmpteUnsupported } || std.mem.Allocator.Error;

// ---------------------------------------------------------------- read

const Reader = struct {
    b: []const u8,
    i: usize = 0,

    fn byte(r: *Reader) Error!u8 {
        if (r.i >= r.b.len) return error.BadMidiFile;
        r.i += 1;
        return r.b[r.i - 1];
    }

    fn varlen(r: *Reader) Error!u32 {
        var v: u32 = 0;
        for (0..4) |_| {
            const c = try r.byte();
            v = (v << 7) | (c & 0x7f);
            if (c & 0x80 == 0) return v;
        }
        return error.BadMidiFile;
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.b.len - r.i) return error.BadMidiFile;
        r.i += n;
        return r.b[r.i - n .. r.i];
    }

    fn be(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
};

const Open = struct { tick: u64, vel: u8, key: u8, ch: u4 };

pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) Error!Song {
    var song: Song = .{ .arena = .init(gpa) };
    errdefer song.arena.deinit();
    const ar = song.arena.allocator();
    var r: Reader = .{ .b = bytes };
    if (bytes.len < 14 or !std.mem.eql(u8, bytes[0..4], "MThd")) return error.NotMidiFile;
    r.i = 4;
    const hlen = try r.be(u32);
    if (hlen < 6) return error.BadMidiFile;
    song.format = try r.be(u16);
    const ntrks = try r.be(u16);
    const div = try r.be(u16);
    _ = try r.take(hlen - 6);
    if (div & 0x8000 != 0) return error.SmpteUnsupported;
    if (div == 0 or song.format > 2) return error.BadMidiFile;
    song.ppq = div;
    const ppq: u64 = div;

    var tracks: std.ArrayList(Track) = .empty;
    var saw_tempo = false;
    var first_tempo_tick: u64 = std.math.maxInt(u64);
    var t: usize = 0;
    while (t < ntrks and r.i + 8 <= bytes.len) {
        const id = try r.take(4);
        const len = try r.be(u32);
        const body = try r.take(len);
        if (!std.mem.eql(u8, id, "MTrk")) continue; // unknown chunk
        t += 1;
        var tr: Reader = .{ .b = body };
        var name: []const u8 = "";
        var now: u64 = 0;
        var status: u8 = 0;
        var notes: std.ArrayList(Note) = .empty;
        var open: std.ArrayList(Open) = .empty;
        defer open.deinit(gpa);
        var channels: u16 = 0;
        while (tr.i < body.len) {
            now += try tr.varlen();
            var c = try tr.byte();
            if (c < 0x80) { // running status
                if (status == 0) return error.BadMidiFile;
                tr.i -= 1;
                c = status;
            } else if (c < 0xf0) status = c;
            switch (c) {
                0xff => {
                    status = 0;
                    const ty = try tr.byte();
                    const ml = try tr.varlen();
                    const d = try tr.take(ml);
                    switch (ty) {
                        0x03 => if (name.len == 0) {
                            name = try ar.dupe(u8, d);
                        },
                        0x51 => if (d.len == 3) {
                            const us = (@as(u32, d[0]) << 16) | (@as(u32, d[1]) << 8) | d[2];
                            if (us > 0) {
                                const bpm = 60_000_000.0 / @as(f64, @floatFromInt(us));
                                if (!saw_tempo or now < first_tempo_tick) {
                                    if (saw_tempo) song.tempo_changes += 1;
                                    song.tempo_bpm = bpm;
                                    first_tempo_tick = now;
                                    saw_tempo = true;
                                } else if (bpm != song.tempo_bpm) song.tempo_changes += 1;
                            }
                        },
                        0x58 => if (d.len >= 2 and now == 0 and d[1] < 8) {
                            song.time_sig = .{ d[0], @as(u8, 1) << @intCast(d[1]) };
                        },
                        0x2f => break,
                        else => {},
                    }
                },
                0xf0, 0xf7 => {
                    status = 0;
                    _ = try tr.take(try tr.varlen());
                    song.skipped_events += 1;
                },
                else => {
                    if (c >= 0xf0) return error.BadMidiFile; // system common/real-time don't belong in files
                    const ch: u4 = @intCast(c & 0x0f);
                    const k = c & 0xf0;
                    const d1 = try tr.byte();
                    const d2: u8 = if (k == 0xc0 or k == 0xd0) 0 else try tr.byte();
                    if (d1 > 127 or d2 > 127) return error.BadMidiFile;
                    if (k == 0x90 and d2 > 0) {
                        try open.append(gpa, .{ .tick = now, .vel = d2, .key = d1, .ch = ch });
                        channels |= @as(u16, 1) << ch;
                    } else if (k == 0x80 or k == 0x90) {
                        for (open.items, 0..) |o, i| if (o.key == d1 and o.ch == ch) {
                            try notes.append(ar, mkNote(o, now, ppq));
                            _ = open.orderedRemove(i);
                            break;
                        };
                    } else song.skipped_events += 1;
                },
            }
        }
        for (open.items) |o| try notes.append(ar, mkNote(o, now, ppq));
        if (notes.items.len == 0) {
            if (song.name.len == 0) song.name = name; // a conductor track names the song
            continue;
        }
        std.mem.sort(Note, notes.items, {}, noteLess);
        if (song.format == 0 and @popCount(channels) > 1) {
            // one track per channel
            for (0..16) |chu| {
                const ch: u4 = @intCast(chu);
                if (channels & (@as(u16, 1) << ch) == 0) continue;
                var sub: std.ArrayList(Note) = .empty;
                for (notes.items) |n| if (n.channel == ch) try sub.append(ar, n);
                const nm = if (name.len > 0)
                    try std.fmt.allocPrint(ar, "{s} ch {d}", .{ name, chu + 1 })
                else
                    try std.fmt.allocPrint(ar, "Channel {d}", .{chu + 1});
                try tracks.append(ar, .{ .name = nm, .notes = sub.items });
            }
        } else try tracks.append(ar, .{ .name = name, .notes = notes.items });
    }
    if (t == 0) return error.BadMidiFile;
    song.tracks = tracks.items;
    return song;
}

fn mkNote(o: Open, end: u64, ppq: u64) Note {
    const a = toCore(o.tick, ppq);
    const b = toCore(end, ppq);
    return .{ .tick = a, .length = @max(b - a, 1), .key = o.key, .velocity = @as(f32, @floatFromInt(o.vel)) / 127, .channel = o.ch };
}

fn toCore(t: u64, ppq: u64) Tick {
    const tpq: u128 = @intCast(time.ticks_per_quarter);
    return @intCast((@as(u128, t) * tpq + ppq / 2) / ppq);
}

fn noteLess(_: void, a: Note, b: Note) bool {
    return if (a.tick != b.tick) a.tick < b.tick else a.key < b.key;
}

// ---------------------------------------------------------------- write

fn putVar(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v0: u32) !void {
    var buf: [5]u8 = undefined;
    var n: usize = 0;
    var v = v0;
    buf[4] = @intCast(v & 0x7f);
    n = 1;
    v >>= 7;
    while (v > 0) : (v >>= 7) {
        buf[4 - n] = @intCast((v & 0x7f) | 0x80);
        n += 1;
    }
    try out.appendSlice(gpa, buf[5 - n ..]);
}

fn putMeta(out: *std.ArrayList(u8), gpa: std.mem.Allocator, ty: u8, data: []const u8) !void {
    try out.appendSlice(gpa, &.{ 0, 0xff, ty });
    try putVar(out, gpa, @intCast(data.len));
    try out.appendSlice(gpa, data);
}

fn chunk(file: *std.ArrayList(u8), gpa: std.mem.Allocator, body: []const u8) !void {
    try file.appendSlice(gpa, "MTrk");
    var lb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lb, @intCast(body.len), .big);
    try file.appendSlice(gpa, &lb);
    try file.appendSlice(gpa, body);
}

const Ev = struct { t: u64, on: bool, key: u8, vel: u8, ch: u4 };

fn evLess(_: void, a: Ev, b: Ev) bool {
    if (a.t != b.t) return a.t < b.t;
    if (a.on != b.on) return !a.on; // offs first
    return a.key < b.key;
}

/// Type 1 at `export_ppq`; `song.tracks` with no notes are still written (named, empty).
pub fn write(gpa: std.mem.Allocator, song: *const Song) ![]u8 {
    var file: std.ArrayList(u8) = .empty;
    errdefer file.deinit(gpa);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try file.appendSlice(gpa, "MThd");
    try file.appendSlice(gpa, &.{ 0, 0, 0, 6, 0, 1 });
    var hb: [4]u8 = undefined;
    std.mem.writeInt(u16, hb[0..2], @intCast(song.tracks.len + 1), .big);
    std.mem.writeInt(u16, hb[2..4], export_ppq, .big);
    try file.appendSlice(gpa, &hb);

    // conductor
    if (song.name.len > 0) try putMeta(&body, gpa, 0x03, song.name);
    const us: u32 = @intFromFloat(@round(60_000_000.0 / std.math.clamp(song.tempo_bpm, 1, 1000)));
    try putMeta(&body, gpa, 0x51, &.{ @intCast(us >> 16), @intCast((us >> 8) & 0xff), @intCast(us & 0xff) });
    const den_log: u8 = std.math.log2_int(u8, @max(song.time_sig[1], 1));
    try putMeta(&body, gpa, 0x58, &.{ song.time_sig[0], den_log, 24, 8 });
    try putMeta(&body, gpa, 0x2f, &.{});
    try chunk(&file, gpa, body.items);

    var evs: std.ArrayList(Ev) = .empty;
    defer evs.deinit(gpa);
    const per: Tick = @divExact(time.ticks_per_quarter, export_ppq);
    for (song.tracks) |tr| {
        body.clearRetainingCapacity();
        evs.clearRetainingCapacity();
        if (tr.name.len > 0) try putMeta(&body, gpa, 0x03, tr.name);
        for (tr.notes) |n| {
            const a: u64 = @intCast(@divFloor(@max(n.tick, 0) + @divTrunc(per, 2), per));
            const b: u64 = @max(a + 1, @as(u64, @intCast(@divFloor(@max(n.tick + n.length, 0) + @divTrunc(per, 2), per))));
            const v: u8 = @intFromFloat(std.math.clamp(@round(n.velocity * 127), 1, 127));
            try evs.append(gpa, .{ .t = a, .on = true, .key = n.key, .vel = v, .ch = n.channel });
            try evs.append(gpa, .{ .t = b, .on = false, .key = n.key, .vel = 64, .ch = n.channel });
        }
        std.mem.sort(Ev, evs.items, {}, evLess);
        var last: u64 = 0;
        for (evs.items) |e| {
            try putVar(&body, gpa, @intCast(e.t - last));
            last = e.t;
            try body.appendSlice(gpa, &.{ @as(u8, if (e.on) 0x90 else 0x80) | e.ch, e.key & 0x7f, e.vel });
        }
        try putMeta(&body, gpa, 0x2f, &.{}); // delta 0 after the last event
        try chunk(&file, gpa, body.items);
    }
    return file.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- model

/// The project's MIDI as a song: every MIDI track (muted clips and notes left out), notes at
/// song positions cut to their clip window. `clip` set: only that clip, from its start.
pub fn fromProject(gpa: std.mem.Allocator, p: *const core.Project, clip: ?core.Id) !Song {
    var song: Song = .{ .arena = .init(gpa), .tempo_bpm = p.tempo_bpm, .time_sig = .{ p.beats_per_bar, 4 } };
    errdefer song.arena.deinit();
    const ar = song.arena.allocator();
    song.name = try ar.dupe(u8, p.name.slice());
    var tracks: std.ArrayList(Track) = .empty;
    for (p.tracks.items) |*t| {
        if (t.kind != .midi) continue;
        var notes: std.ArrayList(Note) = .empty;
        for (t.midi_clips.items) |c| {
            if (clip) |id| {
                if (c.id != id) continue;
            } else if (c.mute or c.lane != core.project.none) continue; // D69: take lanes don't play
            const origin: Tick = if (clip != null) 0 else c.start;
            // D69: a linked clip's notes are its group's, on the group's home track
            const key = core.project.contentKey(c.link, c.id);
            const nt = if (c.link == core.project.none) t else &p.tracks.items[core.project.homeTrack(p, key) orelse 0];
            for (nt.notes.items) |n| {
                if (n.clip != key or n.mute) continue;
                if (n.tick < c.offset or n.tick >= c.offset + c.length) continue;
                const at = n.tick - c.offset;
                try notes.append(ar, .{ .tick = origin + at, .length = @min(n.length, c.length - at), .key = n.key, .velocity = n.velocity });
            }
        }
        if (clip != null and notes.items.len == 0) continue;
        if (clip != null) {
            const loc = core.project.findMidiClip(p, clip.?).?;
            const c = p.tracks.items[loc.track].midi_clips.items[loc.index];
            song.name = try ar.dupe(u8, if (c.name.len > 0) c.name.slice() else t.name.slice());
        }
        std.mem.sort(Note, notes.items, {}, noteLess);
        try tracks.append(ar, .{ .name = try ar.dupe(u8, t.name.slice()), .notes = notes.items });
    }
    song.tracks = tracks.items;
    return song;
}

/// Where imported notes go: `track` set = one clip on that MIDI track holding every note of
/// the file; null = a new MIDI track per file track (inserted at `index`, null = at the end).
pub const Target = struct { track: ?core.Id = null, at: Tick = 0, index: ?u32 = null, name: []const u8 = "" };

pub const Imported = struct { tracks: usize = 0, clips: usize = 0, notes: usize = 0, first_clip: core.Id = core.project.none };

/// Applies the song as commands through `ctx.apply(cmd) !core.project.Applied` (App: one undo
/// group; tests: `Project.apply`). Clips are a whole number of bars long.
pub fn importSong(song: *const Song, ctx: anytype, target: Target, beats_per_bar: u32, palette: []const u32) !Imported {
    var out: Imported = .{};
    const bar = time.ticks_per_quarter * @as(Tick, @max(beats_per_bar, 1));
    const end = song.end();
    const len = @max(bar, @divFloor(end + bar - 1, bar) * bar);
    if (target.track) |tid| {
        const clip = (try ctx.apply(.{ .add_midi_clip = .{ .track = tid, .start = @max(target.at, 0), .length = len, .name = core.Name.from(if (target.name.len > 0) target.name else song.name) } })).created;
        out.clips = 1;
        out.first_clip = clip;
        for (song.tracks) |tr| for (tr.notes) |n| {
            _ = try ctx.apply(.{ .add_note = .{ .clip = clip, .tick = n.tick, .length = n.length, .key = n.key, .velocity = n.velocity } });
            out.notes += 1;
        };
        return out;
    }
    for (song.tracks, 0..) |tr, i| {
        const nm = if (tr.name.len > 0) tr.name else if (target.name.len > 0) target.name else "MIDI";
        const color: u32 = if (palette.len > 0) palette[i % palette.len] else 0x8f9aa3;
        const idx: ?u32 = if (target.index) |x| x + @as(u32, @intCast(i)) else null;
        const tid = (try ctx.apply(.{ .add_track = .{ .name = core.Name.from(nm), .color = color, .index = idx, .kind = .midi } })).created;
        const clip = (try ctx.apply(.{ .add_midi_clip = .{ .track = tid, .start = @max(target.at, 0), .length = len, .name = core.Name.from(nm) } })).created;
        if (out.first_clip == core.project.none) out.first_clip = clip;
        out.tracks += 1;
        out.clips += 1;
        for (tr.notes) |n| {
            _ = try ctx.apply(.{ .add_note = .{ .clip = clip, .tick = n.tick, .length = n.length, .key = n.key, .velocity = n.velocity } });
            out.notes += 1;
        }
    }
    return out;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const ProjectApplier = struct {
    p: *core.Project,
    gpa: std.mem.Allocator,
    pub fn apply(s: @This(), c: core.Command) !core.project.Applied {
        return s.p.apply(s.gpa, c);
    }
};

test "type 0: running status, velocity-0 note-off, tempo, time signature, channels split" {
    // 96 PPQ; tempo 500000 µs (120 BPM) then 400000 later; 3/4
    const bytes = [_]u8{
        'M', 'T', 'h', 'd', 0, 0, 0, 6,  0, 0, 0, 1, 0, 96,
        'M', 'T', 'r', 'k', 0, 0, 0, 54,
        0, 0xff, 0x03, 2, 'H', 'i', // name
        0, 0xff, 0x51, 3, 0x07, 0xa1, 0x20, // tempo 120
        0, 0xff, 0x58, 4, 3, 2, 24, 8, // 3/4
        0, 0x90, 60, 100, // C on ch1
        0, 64, 80, // running status: E on
        0, 0x91, 40, 90, // ch2
        96, 0x90, 60, 0, // C off (vel 0)
        0, 64, 0, // running status: E off
        0, 0xb0, 7, 100, // CC skipped
        48, 0xff, 0x51, 3, 0x06, 0x1a, 0x80, // later tempo
        0, 0xff, 0x2f, 0, // end (ch2 note still open: closed here)
    };
    var s = try parse(testing.allocator, &bytes);
    defer s.deinit();
    try testing.expectEqual(@as(u16, 0), s.format);
    try testing.expectEqual(@as(f64, 120), s.tempo_bpm);
    try testing.expectEqual(@as(usize, 1), s.tempo_changes);
    try testing.expectEqual([2]u8{ 3, 4 }, s.time_sig);
    try testing.expectEqual(@as(usize, 1), s.skipped_events);
    try testing.expectEqual(@as(usize, 2), s.tracks.len);
    try testing.expectEqualStrings("Hi ch 1", s.tracks[0].name);
    const q = time.ticks_per_quarter;
    try testing.expectEqual(@as(usize, 2), s.tracks[0].notes.len);
    try testing.expectEqual(Note{ .tick = 0, .length = q, .key = 60, .velocity = 100.0 / 127.0 }, s.tracks[0].notes[0]);
    try testing.expectEqual(@as(u8, 64), s.tracks[0].notes[1].key);
    try testing.expectEqual(@as(f32, 80.0 / 127.0), s.tracks[0].notes[1].velocity);
    try testing.expectEqual(Note{ .tick = 0, .length = q + q / 2, .key = 40, .velocity = 90.0 / 127.0, .channel = 1 }, s.tracks[1].notes[0]);
}

test "rejects garbage and SMPTE" {
    try testing.expectError(error.NotMidiFile, parse(testing.allocator, "RIFF....WAVEfmt "));
    const smpte = [_]u8{ 'M', 'T', 'h', 'd', 0, 0, 0, 6, 0, 0, 0, 1, 0xe7, 0x28 };
    try testing.expectError(error.SmpteUnsupported, parse(testing.allocator, &smpte));
    const trunc = [_]u8{ 'M', 'T', 'h', 'd', 0, 0, 0, 6, 0, 1, 0, 1, 0, 96, 'M', 'T', 'r', 'k', 0, 0, 0, 9, 0, 0x90, 60 };
    try testing.expectError(error.BadMidiFile, parse(testing.allocator, &trunc));
}

test "round trip: project → .mid → new project keeps every note, names, tempo, time signature" {
    const gpa = testing.allocator;
    const q = time.ticks_per_quarter;
    var p: core.Project = .{ .name = core.Name.from("Song"), .beats_per_bar = 3 };
    defer p.deinit(gpa);
    _ = try p.apply(gpa, .{ .set_tempo = .{ .bpm = 93.5 } });
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Bass"), .kind = .midi } })).created;
    _ = try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Audio") } });
    // Keys: a clip at bar 2 left-trimmed by one beat (offset), a note before the window is dropped
    const c1 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t1, .start = 3 * q, .length = 3 * q } })).created;
    _ = try p.apply(gpa, .{ .trim_midi_clip = .{ .clip = c1, .start = 3 * q, .length = 3 * q, .offset = q } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c1, .tick = 0, .length = q, .key = 50 } }); // outside
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c1, .tick = q, .length = q / 2, .key = 60, .velocity = 1 } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c1, .tick = q, .length = q / 4, .key = 64, .velocity = 0.5 } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c1, .tick = 3 * q, .length = 4 * q, .key = 67 } }); // cut at clip end
    // Bass: overlapping same-key notes
    const c2 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t2, .start = 0, .length = 6 * q } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c2, .tick = 0, .length = 2 * q, .key = 36 } });
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c2, .tick = q, .length = 2 * q, .key = 36 } });

    var s = try fromProject(gpa, &p, null);
    defer s.deinit();
    const bytes = try write(gpa, &s);
    defer gpa.free(bytes);
    var back = try parse(gpa, bytes);
    defer back.deinit();
    try testing.expectEqual(@as(u16, 1), back.format);
    try testing.expectEqualStrings("Song", back.name);
    try testing.expectApproxEqAbs(@as(f64, 93.5), back.tempo_bpm, 1e-3);
    try testing.expectEqual([2]u8{ 3, 4 }, back.time_sig);
    try testing.expectEqual(@as(usize, 2), back.tracks.len);
    try testing.expectEqualStrings("Keys", back.tracks[0].name);
    try testing.expectEqualStrings("Bass", back.tracks[1].name);
    try testing.expectEqual(@as(usize, 3), back.tracks[0].notes.len);
    try testing.expectEqual(Note{ .tick = 3 * q, .length = q / 2, .key = 60, .velocity = 1 }, back.tracks[0].notes[0]);
    try testing.expectEqual(Note{ .tick = 3 * q, .length = q / 4, .key = 64, .velocity = 64.0 / 127.0 }, back.tracks[0].notes[1]);
    try testing.expectEqual(Note{ .tick = 5 * q, .length = q, .key = 67, .velocity = 102.0 / 127.0 }, back.tracks[0].notes[2]);
    try testing.expectEqual(@as(usize, 2), back.tracks[1].notes.len);
    try testing.expectEqual(@as(Tick, 2 * q), back.tracks[1].notes[0].length); // FIFO pairing
    try testing.expectEqual(@as(Tick, q), back.tracks[1].notes[1].tick);

    // into a fresh project: two MIDI tracks, one clip each (2 bars of 3/4), same notes
    var p2: core.Project = .{ .beats_per_bar = 3 };
    defer p2.deinit(gpa);
    const r = try importSong(&back, ProjectApplier{ .p = &p2, .gpa = gpa }, .{}, 3, &.{});
    try testing.expectEqual(@as(usize, 2), r.tracks);
    try testing.expectEqual(@as(usize, 5), r.notes);
    try testing.expectEqual(core.project.TrackKind.midi, p2.tracks.items[0].kind);
    try testing.expectEqual(@as(Tick, 6 * q), p2.tracks.items[0].midi_clips.items[0].length);
    var again = try fromProject(gpa, &p2, null);
    defer again.deinit();
    for (back.tracks, again.tracks) |a, b| try testing.expectEqualSlices(Note, a.notes, b.notes);

    // one clip: from its own start
    var one = try fromProject(gpa, &p, c1);
    defer one.deinit();
    try testing.expectEqual(@as(usize, 1), one.tracks.len);
    try testing.expectEqual(@as(Tick, 0), one.tracks[0].notes[0].tick);
    // into an existing track at beat 7
    const r2 = try importSong(&one, ProjectApplier{ .p = &p2, .gpa = gpa }, .{ .track = p2.tracks.items[1].id, .at = 7 * q }, 3, &.{});
    try testing.expectEqual(@as(usize, 3), r2.notes);
    try testing.expectEqual(@as(Tick, 7 * q), p2.tracks.items[1].midi_clips.items[1].start);
}
