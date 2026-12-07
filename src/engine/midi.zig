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
pub fn compileNotes(a: std.mem.Allocator, t: *const core.Track, bpm: f64, sr: f64) ![]const NoteC {
    var out: std.ArrayList(NoteC) = .empty;
    const smp = struct {
        fn f(tk: core.Tick, b: f64, s: f64) i64 {
            return @intFromFloat(@round(core.time.tickToSample(tk, b, s)));
        }
    }.f;
    for (t.midi_clips.items) |c| {
        if (c.mute) continue;
        const ce = c.start + c.length;
        for (t.notes.items) |n| {
            if (n.clip != c.id or n.mute) continue;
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
    std.mem.sort(NoteC, out.items, {}, lessNote);
    return out.toOwnedSlice(a);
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

/// Single-producer (MIDI thread) / single-consumer (audio thread) ring of raw MIDI messages.
pub const Ring = struct {
    pub const cap = 1024;
    pub const Msg = extern struct { bytes: [3]u8, len: u8 };
    head: std.atomic.Value(u32) = .init(0),
    tail: std.atomic.Value(u32) = .init(0),
    items: [cap]Msg = undefined,

    pub fn push(q: *Ring, m: Msg) bool {
        const t = q.tail.load(.monotonic);
        if (t -% q.head.load(.acquire) >= cap) return false;
        q.items[t % cap] = m;
        q.tail.store(t +% 1, .release);
        return true;
    }

    pub fn pop(q: *Ring) ?Msg {
        const h = q.head.load(.monotonic);
        if (h == q.tail.load(.acquire)) return null;
        const m = q.items[h % cap];
        q.head.store(h +% 1, .release);
        return m;
    }
};

/// A raw MIDI message as a live note event at offset 0 (CLAP: NOTE_ON/OFF for notes, MIDI for
/// the rest; VST3/AU: the bytes as they came).
pub fn liveEvent(m: Ring.Msg) ?NoteEvent {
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
    const notes = try compileNotes(gpa, &p.tracks.items[0], 120, 48000);
    defer gpa.free(notes);
    try testing.expectEqual(@as(usize, 1), notes.len);
    try testing.expectEqual(@as(i64, 96000), notes[0].start); // beat 4 at 120 bpm
    try testing.expectEqual(@as(i64, 144000), notes[0].end); // clip end (beat 6)
    try testing.expectEqual(@as(u8, 62), notes[0].key);
}
