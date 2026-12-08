//! M4 MIDI in the engine: MIDI clips compiled to a sorted note list per track, and the scheduler
//! that turns it into sample-accurate note events for the track's instrument.
//!
//! Events for a chunk are a pure function of the song position (plus the per-track list of
//! sounding notes, which only depends on what was played before), so realtime and offline
//! renders with any block size send the same events at the same song samples. Stop, seek and
//! loop wrap end every sounding note at the first sample of the next chunk.
const std = @import("std");
const core = @import("core");
const plugins = @import("plugins");

pub const NoteEvent = plugins.types.NoteEvent;
pub const NoteExpr = plugins.types.NoteExpr;

/// A note on the timeline, in engine samples: [start, end).
pub const NoteC = struct {
    start: i64,
    end: i64,
    key: u8,
    vel: f32,
    id: i32,
    expr: bool = false,
    bend: f32 = 0,
    pressure: f32 = 0,
    timbre: f32 = 0.5,
    pan: f32 = 0,
};

fn lessNote(_: void, a: NoteC, b: NoteC) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.key < b.key;
}

/// Every unmuted note of every unmuted MIDI clip of `t`, cut to its clip's window, sorted by start.
/// D69: a linked clip plays its group's notes (keyed by the content key, on the key's home track);
/// clips in alternate playlists (take lanes) do not play.
pub fn compileNotes(a: std.mem.Allocator, p: *const core.Project, t: *const core.Track, bpm: f64, sr: f64) ![]const NoteC {
    var out: std.ArrayList(NoteC) = .empty;
    for (t.midi_clips.items) |*c| {
        if (c.mute or c.lane != core.project.none) continue;
        try appendClipNotes(a, &out, p, t, c, bpm, sr);
    }
    std.mem.sort(NoteC, out.items, {}, lessNote);
    return out.toOwnedSlice(a);
}

/// D75: one session clip's notes, in samples from the clip's first sample, cut to its length.
pub fn compileClipNotes(a: std.mem.Allocator, p: *const core.Project, t: *const core.Track, c: *const core.MidiClip, bpm: f64, sr: f64) ![]const NoteC {
    var out: std.ArrayList(NoteC) = .empty;
    var z = c.*;
    z.start = 0;
    if (!c.mute) try appendClipNotes(a, &out, p, t, &z, bpm, sr);
    std.mem.sort(NoteC, out.items, {}, lessNote);
    return out.toOwnedSlice(a);
}

fn appendClipNotes(a: std.mem.Allocator, out: *std.ArrayList(NoteC), p: *const core.Project, t: *const core.Track, c: *const core.MidiClip, bpm: f64, sr: f64) !void {
    const smp = struct {
        fn f(tk: core.Tick, b: f64, s: f64) i64 {
            return @intFromFloat(@round(core.time.tickToSample(tk, b, s)));
        }
    }.f;
    {
        const ce = c.start + c.length;
        const key = core.project.contentKey(c.link, c.id);
        const nt = if (c.link == core.project.none) t else if (core.project.homeTrack(p, key)) |hi| &p.tracks.items[hi] else t;
        for (nt.notes.items) |n| {
            if (n.clip != key or n.mute) continue;
            const ts = c.start + (n.tick - c.offset);
            if (ts < c.start or ts >= ce) continue;
            const te = @min(ts + n.length, ce);
            const s0 = smp(ts, bpm, sr);
            const s1 = smp(te, bpm, sr);
            if (s1 <= s0) continue;
            try out.append(a, .{
                .start = s0,
                .end = s1,
                .key = n.key,
                .vel = n.velocity,
                .id = @intCast(n.id & 0x7fff_ffff),
                .expr = n.hasExpression(),
                .bend = n.bend,
                .pressure = n.pressure,
                .timbre = n.timbre,
                .pan = n.pan,
            });
        }
    }
}

pub const max_active = 128;
const Active = struct { id: i32, key: u8, ch: u8, end: i64 };

/// Per-track scheduler state (lives in the renderer's track state, reset with the slot).
pub const State = struct {
    active: [max_active]Active = undefined,
    n: u16 = 0,
    /// Song sample the next chunk is expected at while playing (-1 = none): anything else is a
    /// jump (seek / loop wrap) and ends the sounding notes.
    expect: i64 = -1,
    /// MPE member channel round robin (1..15).
    rr: u8 = 0,
};

pub const Track = struct {
    notes: []const NoteC,
    /// Member channel per note + expression as MPE (VST3/AU); CLAP always gets note ids.
    mpe: bool,
    /// Send note expressions at all (CLAP, or MPE).
    expr: bool,
};

fn rank(k: plugins.types.NoteKind) u8 {
    return switch (k) {
        .off => 0,
        .on, .midi => 1,
        .expr => 2,
    };
}

/// Stable sort by (offset, off < on < expr). Lists are short; insertion sort keeps it alloc-free.
pub fn sortEvents(ev: []NoteEvent) void {
    var i: usize = 1;
    while (i < ev.len) : (i += 1) {
        const x = ev[i];
        var j = i;
        while (j > 0 and (ev[j - 1].offset > x.offset or (ev[j - 1].offset == x.offset and rank(ev[j - 1].kind) > rank(x.kind)))) : (j -= 1) ev[j] = ev[j - 1];
        ev[j] = x;
    }
}

fn firstAtOrAfter(notes: []const NoteC, x: i64) usize {
    var lo: usize = 0;
    var hi: usize = notes.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (notes[mid].start < x) lo = mid + 1 else hi = mid;
    }
    return lo;
}

const Out = struct {
    buf: []NoteEvent,
    n: usize = 0,
    fn put(o: *Out, e: NoteEvent) void {
        if (o.n < o.buf.len) {
            o.buf[o.n] = e;
            o.n += 1;
        }
    }
};

fn offAll(st: *State, o: *Out) void {
    for (st.active[0..st.n]) |a| o.put(.{ .offset = 0, .kind = .off, .key = a.key, .channel = a.ch, .note_id = a.id });
    st.n = 0;
}

/// Note events for the chunk [x0, x0+n) into `buf` (offsets relative to x0, sorted). Returns the
/// number written. `playing` false: only ends sounding notes.
pub fn schedule(st: *State, t: Track, playing: bool, x0: i64, n: usize, buf: []NoteEvent) usize {
    var o: Out = .{ .buf = buf };
    if (!playing) {
        offAll(st, &o);
        st.expect = -1;
        return o.n;
    }
    if (st.expect != x0) offAll(st, &o);
    const x1 = x0 + @as(i64, @intCast(n));
    var i = firstAtOrAfter(t.notes, x0);
    while (i < t.notes.len and t.notes[i].start < x1) : (i += 1) {
        const nt = &t.notes[i];
        const off: u32 = @intCast(nt.start - x0);
        if (st.n == max_active) { // out of voices: end the oldest now
            const a = st.active[0];
            o.put(.{ .offset = off, .kind = .off, .key = a.key, .channel = a.ch, .note_id = a.id });
            std.mem.copyForwards(Active, st.active[0 .. st.n - 1], st.active[1..st.n]);
            st.n -= 1;
        }
        var ch: u8 = 0;
        if (t.mpe) {
            ch = 1 + st.rr;
            st.rr = (st.rr + 1) % 15;
        }
        o.put(.{ .offset = off, .kind = .on, .key = nt.key, .channel = ch, .note_id = nt.id, .value = nt.vel });
        if (t.expr and nt.expr) {
            const ex = [_]struct { NoteExpr, f32 }{ .{ .tuning, nt.bend }, .{ .pressure, nt.pressure }, .{ .brightness, nt.timbre }, .{ .pan, (nt.pan + 1) / 2 } };
            for (ex) |e| o.put(.{ .offset = off, .kind = .expr, .key = nt.key, .channel = ch, .note_id = nt.id, .expr = @intFromEnum(e[0]), .value = e[1] });
        }
        st.active[st.n] = .{ .id = nt.id, .key = nt.key, .ch = ch, .end = nt.end };
        st.n += 1;
    }
    // notes that end inside this chunk (including ones that just started)
    var k: usize = 0;
    while (k < st.n) {
        const a = st.active[k];
        if (a.end < x1) {
            o.put(.{ .offset = @intCast(@max(0, a.end - x0)), .kind = .off, .key = a.key, .channel = a.ch, .note_id = a.id });
            std.mem.copyForwards(Active, st.active[k .. st.n - 1], st.active[k + 1 .. st.n]);
            st.n -= 1;
        } else k += 1;
    }
    st.expect = x1;
    sortEvents(o.buf[0..o.n]);
    return o.n;
}

// ---------------------------------------------------------------- live input (CoreMIDI → audio)

/// Lock-free single-producer / single-consumer ring (fixed capacity, no allocation).
pub fn Spsc(comptime T: type, comptime capacity: u32) type {
    return struct {
        const Self = @This();
        pub const cap = capacity;
        head: std.atomic.Value(u32) = .init(0),
        tail: std.atomic.Value(u32) = .init(0),
        items: [cap]T = undefined,

        pub fn push(q: *Self, m: T) bool {
            const t = q.tail.load(.monotonic);
            if (t -% q.head.load(.acquire) >= cap) return false;
            q.items[t % cap] = m;
            q.tail.store(t +% 1, .release);
            return true;
        }

        pub fn pop(q: *Self) ?T {
            const h = q.head.load(.monotonic);
            if (h == q.tail.load(.acquire)) return null;
            const m = q.items[h % cap];
            q.head.store(h +% 1, .release);
            return m;
        }
    };
}

pub const Msg = extern struct {
    bytes: [3]u8,
    len: u8,
    /// M5 MIDI: the CoreMIDI source (`sourceId` of its name; 0 = unknown) for per-track filters.
    src: u16 = 0,
    _pad: u16 = 0,
    /// M5 MIDI: CoreMIDI host time of the message (mach_absolute_time units); 0 = block start.
    host_time: u64 = 0,
    /// M5 MIDI: audition target (piano-roll click), delivered to this track only and never
    /// recorded; 0 = live input for armed MIDI tracks.
    track: u64 = 0,
};

/// M5 MIDI: a stable non-zero id for a MIDI source name (matches `Track.midi_in_device`).
pub fn sourceId(name: []const u8) u16 {
    if (name.len == 0) return 0;
    return @as(u16, @truncate(std.hash.Wyhash.hash(0x3da5, name))) | 1;
}

/// M5 MIDI: does live message `m` reach a track listening to source `src` (0 = all) on channel
/// `ch` (0 = all, 1..16)?
pub fn accepts(m: Msg, src: u16, ch: u8) bool {
    if (src != 0 and m.src != src) return false;
    return ch == 0 or (m.bytes[0] & 0x0f) + 1 == ch;
}

/// M5 MIDI: sample offset inside a block of `n` samples for a message stamped `host_time`.
/// The block's first sample is due at host time `block_host`; a message that arrived while the
/// previous block played lands at the same distance into this one (constant one-block latency,
/// no jitter). Unstamped messages, or no clock, play at the block start; late ones are clamped.
pub fn liveOffset(host_time: u64, block_host: u64, n: usize, host_per_sample: f64) usize {
    if (host_time == 0 or block_host == 0 or n == 0 or !(host_per_sample > 0)) return 0;
    const nf: f64 = @floatFromInt(n);
    const prev_start = @as(f64, @floatFromInt(block_host)) - nf * host_per_sample;
    const d = (@as(f64, @floatFromInt(host_time)) - prev_start) / host_per_sample;
    if (!(d > 0)) return 0;
    if (d >= nf - 1) return n - 1;
    return @intFromFloat(d);
}

test "M5: live offsets keep a constant one-block latency; filters" {
    const hps = 1000.0; // host units per sample
    // block of 100 samples due at host 1_000_000: previous block started at 900_000
    try testing.expectEqual(@as(usize, 0), liveOffset(900_000, 1_000_000, 100, hps));
    try testing.expectEqual(@as(usize, 37), liveOffset(937_000, 1_000_000, 100, hps));
    try testing.expectEqual(@as(usize, 0), liveOffset(800_000, 1_000_000, 100, hps)); // late
    try testing.expectEqual(@as(usize, 99), liveOffset(1_200_000, 1_000_000, 100, hps)); // early: clamped
    try testing.expectEqual(@as(usize, 0), liveOffset(0, 1_000_000, 100, hps)); // unstamped
    const a = sourceId("Keystep");
    try testing.expect(a != 0 and a != sourceId("Launchkey"));
    const m: Msg = .{ .bytes = .{ 0x93, 60, 100 }, .len = 3, .src = a };
    try testing.expect(accepts(m, 0, 0));
    try testing.expect(accepts(m, a, 4));
    try testing.expect(!accepts(m, a, 1));
    try testing.expect(!accepts(m, sourceId("Launchkey"), 0));
}

/// Raw MIDI messages from the CoreMIDI thread to the audio thread.
pub const Ring = struct {
    pub const Msg = midi_msg;
    q: Spsc(midi_msg, 1024) = .{},
    pub fn push(r: *Ring, m: midi_msg) bool {
        return r.q.push(m);
    }
    pub fn pop(r: *Ring) ?midi_msg {
        return r.q.pop();
    }
};
const midi_msg = Msg;

// ---------------------------------------------------------------- recording (audio → control)

/// What the audio thread reports while recording: a take begins / a message arrives / it ends,
/// per armed MIDI track, at a song tick (live input lands at its block's first sample).
pub const RecMsg = struct {
    kind: enum(u8) { begin, msg, end },
    track: core.Id,
    tick: core.Tick,
    msg: Msg = .{ .bytes = .{ 0, 0, 0 }, .len = 0 },
};
pub const RecRing = Spsc(RecMsg, 4096);

pub const RecNote = struct { tick: core.Tick, length: core.Tick, key: u8, velocity: f32 };

/// A finished MIDI take: a clip [start, end) on `track` with notes relative to `start`.
pub const Take = struct {
    track: core.Id,
    start: core.Tick,
    end: core.Tick,
    notes: []RecNote,

    pub fn deinit(t: *Take, gpa: std.mem.Allocator) void {
        gpa.free(t.notes);
    }
};

/// Control-thread side: pairs note-ons with note-offs into takes.
pub const Recorder = struct {
    const Open = struct { tick: core.Tick, vel: f32 };
    const Cur = struct {
        track: core.Id,
        start: core.Tick,
        notes: std.ArrayList(RecNote) = .empty,
        open: [16][128]?Open = @splat(@splat(null)),
    };
    cur: std.ArrayList(Cur) = .empty,
    done: std.ArrayList(Take) = .empty,

    pub fn deinit(r: *Recorder, gpa: std.mem.Allocator) void {
        for (r.cur.items) |*c| c.notes.deinit(gpa);
        r.cur.deinit(gpa);
        for (r.done.items) |*t| t.deinit(gpa);
        r.done.deinit(gpa);
    }

    fn find(r: *Recorder, track: core.Id) ?usize {
        for (r.cur.items, 0..) |c, i| if (c.track == track) return i;
        return null;
    }

    fn close(c: *Cur, gpa: std.mem.Allocator, ch: usize, key: usize, at: core.Tick) !void {
        const o = c.open[ch][key] orelse return;
        c.open[ch][key] = null;
        const s = @max(o.tick, c.start);
        try c.notes.append(gpa, .{ .tick = s - c.start, .length = @max(1, at - s), .key = @intCast(key), .velocity = o.vel });
    }

    pub fn feed(r: *Recorder, gpa: std.mem.Allocator, m: RecMsg) !void {
        switch (m.kind) {
            .begin => {
                if (r.find(m.track) != null) return;
                try r.cur.append(gpa, .{ .track = m.track, .start = m.tick });
            },
            .msg => {
                const i = r.find(m.track) orelse return;
                const c = &r.cur.items[i];
                const st = m.msg.bytes[0] & 0xF0;
                const ch = m.msg.bytes[0] & 0x0F;
                const key = m.msg.bytes[1] & 0x7F;
                if (st == 0x90 and m.msg.bytes[2] > 0) {
                    try close(c, gpa, ch, key, m.tick); // retrigger ends the previous one
                    c.open[ch][key] = .{ .tick = m.tick, .vel = @as(f32, @floatFromInt(m.msg.bytes[2])) / 127 };
                } else if (st == 0x80 or st == 0x90) try close(c, gpa, ch, key, m.tick);
            },
            .end => {
                const i = r.find(m.track) orelse return;
                var c = r.cur.swapRemove(i);
                defer c.notes.deinit(gpa);
                for (0..16) |ch| for (0..128) |k| try close(&c, gpa, ch, k, m.tick);
                if (c.notes.items.len == 0) return;
                std.mem.sort(RecNote, c.notes.items, {}, struct {
                    fn lt(_: void, a: RecNote, b: RecNote) bool {
                        return if (a.tick != b.tick) a.tick < b.tick else a.key < b.key;
                    }
                }.lt);
                try r.done.append(gpa, .{ .track = c.track, .start = c.start, .end = @max(m.tick, c.start + 1), .notes = try c.notes.toOwnedSlice(gpa) });
            },
        }
    }

    /// Finished takes (caller owns the slice and each Take).
    pub fn drain(r: *Recorder, gpa: std.mem.Allocator) ![]Take {
        return r.done.toOwnedSlice(gpa);
    }
};

/// A raw MIDI message as a live note event at offset 0 (CLAP: NOTE_ON/OFF for notes, MIDI for
/// the rest; VST3/AU: the bytes as they came).
pub fn liveEvent(m: Msg) ?NoteEvent {
    if (m.len == 0) return null;
    const st = m.bytes[0];
    const ch = st & 0x0F;
    switch (st & 0xF0) {
        0x90 => if (m.bytes[2] > 0) return .{ .offset = 0, .kind = .on, .key = m.bytes[1], .channel = ch, .value = @as(f32, @floatFromInt(m.bytes[2])) / 127 } else return .{ .offset = 0, .kind = .off, .key = m.bytes[1], .channel = ch },
        0x80 => return .{ .offset = 0, .kind = .off, .key = m.bytes[1], .channel = ch, .value = @as(f32, @floatFromInt(m.bytes[2])) / 127 },
        0xA0, 0xB0, 0xC0, 0xD0, 0xE0 => return .{ .offset = 0, .kind = .midi, .channel = st, .key = m.bytes[1], .expr = if (m.len > 2) m.bytes[2] else 0 },
        else => return null,
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn trk(notes: []const NoteC) Track {
    return .{ .notes = notes, .mpe = false, .expr = true };
}

test "schedule: ons and offs land on their samples for any chunking" {
    const notes = [_]NoteC{
        .{ .start = 10, .end = 50, .key = 60, .vel = 1, .id = 1 },
        .{ .start = 50, .end = 51, .key = 60, .vel = 0.5, .id = 2 }, // retrigger same key at the off sample
        .{ .start = 70, .end = 200, .key = 64, .vel = 0.5, .id = 3, .expr = true, .bend = 2 },
    };
    // collect (absolute sample, kind, id) for two chunkings
    var runs: [2][32][3]i64 = undefined;
    var counts: [2]usize = .{ 0, 0 };
    for ([_]usize{ 7, 64 }, 0..) |chunk, r| {
        var st: State = .{};
        var x: i64 = 0;
        var buf: [32]NoteEvent = undefined;
        while (x < 256) : (x += @intCast(chunk)) {
            const k = schedule(&st, trk(&notes), true, x, chunk, &buf);
            for (buf[0..k]) |e| {
                runs[r][counts[r]] = .{ x + e.offset, @intFromEnum(e.kind), e.note_id };
                counts[r] += 1;
            }
        }
    }
    try testing.expectEqual(counts[0], counts[1]);
    try testing.expectEqualSlices([3]i64, runs[0][0..counts[0]], runs[1][0..counts[1]]);
    // on 10, off 50 before the retrigger on 50, off 51, on 70 + 4 expressions, off 200
    try testing.expectEqual(@as(usize, 10), counts[0]);
    try testing.expectEqual([3]i64{ 50, @intFromEnum(plugins.types.NoteKind.off), 1 }, runs[0][1]);
    try testing.expectEqual([3]i64{ 50, @intFromEnum(plugins.types.NoteKind.on), 2 }, runs[0][2]);
    try testing.expectEqual([3]i64{ 200, @intFromEnum(plugins.types.NoteKind.off), 3 }, runs[0][9]);
}

test "schedule: a jump or stop ends sounding notes at the chunk start; MPE channels rotate" {
    const notes = [_]NoteC{
        .{ .start = 0, .end = 1000, .key = 60, .vel = 1, .id = 1 },
        .{ .start = 0, .end = 1000, .key = 64, .vel = 1, .id = 2 },
    };
    var st: State = .{};
    var buf: [16]NoteEvent = undefined;
    const t: Track = .{ .notes = &notes, .mpe = true, .expr = true };
    var k = schedule(&st, t, true, 0, 64, &buf);
    try testing.expectEqual(@as(usize, 2), k);
    try testing.expectEqual(@as(u8, 1), buf[0].channel);
    try testing.expectEqual(@as(u8, 2), buf[1].channel);
    k = schedule(&st, t, true, 500, 64, &buf); // loop wrap / seek
    try testing.expectEqual(@as(usize, 2), k);
    try testing.expect(buf[0].kind == .off and buf[0].offset == 0);
    _ = schedule(&st, t, true, 0, 64, &buf);
    k = schedule(&st, t, false, 64, 64, &buf); // stop
    try testing.expectEqual(@as(usize, 2), k);
    try testing.expectEqual(@as(u16, 0), st.n);
}

test "compileNotes: clip window, offset, mute" {
    const gpa = testing.allocator;
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    const q = core.time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("K"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 4 * q, .length = 2 * q } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = q, .key = 60 } }); // trimmed away by offset
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = q, .length = 4 * q, .key = 62 } }); // cut at clip end
    const m = (try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 2 * q, .length = q, .key = 64 } })).created;
    _ = try p.apply(gpa, .{ .set_note_mute = .{ .note = m, .on = true } });
    _ = try p.apply(gpa, .{ .trim_midi_clip = .{ .clip = c, .start = 4 * q, .length = 2 * q, .offset = q } });
    const notes = try compileNotes(gpa, &p, &p.tracks.items[0], 120, 48000);
    defer gpa.free(notes);
    try testing.expectEqual(@as(usize, 1), notes.len);
    try testing.expectEqual(@as(i64, 96000), notes[0].start); // beat 4 at 120 bpm
    try testing.expectEqual(@as(i64, 144000), notes[0].end); // clip end (beat 6)
    try testing.expectEqual(@as(u8, 62), notes[0].key);
}

test "recorder: note pairs become a take relative to its start; open notes end with the take" {
    const gpa = testing.allocator;
    var r: Recorder = .{};
    defer r.deinit(gpa);
    try r.feed(gpa, .{ .kind = .begin, .track = 7, .tick = 1000 });
    try r.feed(gpa, .{ .kind = .msg, .track = 7, .tick = 1100, .msg = .{ .bytes = .{ 0x90, 60, 127 }, .len = 3 } });
    try r.feed(gpa, .{ .kind = .msg, .track = 9, .tick = 1100, .msg = .{ .bytes = .{ 0x90, 61, 127 }, .len = 3 } }); // not recording
    try r.feed(gpa, .{ .kind = .msg, .track = 7, .tick = 1200, .msg = .{ .bytes = .{ 0x91, 64, 64 }, .len = 3 } });
    try r.feed(gpa, .{ .kind = .msg, .track = 7, .tick = 1500, .msg = .{ .bytes = .{ 0x90, 60, 0 }, .len = 3 } });
    try r.feed(gpa, .{ .kind = .end, .track = 7, .tick = 2000 });
    const takes = try r.drain(gpa);
    defer {
        for (takes) |*t| t.deinit(gpa);
        gpa.free(takes);
    }
    try testing.expectEqual(@as(usize, 1), takes.len);
    try testing.expectEqual(@as(core.Tick, 1000), takes[0].start);
    try testing.expectEqual(@as(core.Tick, 2000), takes[0].end);
    try testing.expectEqual(@as(usize, 2), takes[0].notes.len);
    try testing.expectEqual(RecNote{ .tick = 100, .length = 400, .key = 60, .velocity = 1 }, takes[0].notes[0]);
    try testing.expectEqual(@as(core.Tick, 800), takes[0].notes[1].length); // held to the end
}
