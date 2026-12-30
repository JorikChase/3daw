//! M4 MIDI in the engine: MIDI clips compiled to a sorted note list per track, and the scheduler
//! that turns it into sample-accurate note events for the track's instrument.
//!
//! Events for a chunk are a pure function of the song position (plus the per-track list of
//! sounding notes, which only depends on what was played before), so realtime and offline
//! renders with any block size send the same events at the same song samples. Stop, seek and
//! loop wrap end every sounding note at the first sample of the next chunk.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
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
    /// MIDI depth: note-off velocity and per-note MPE curves (pitch, pressure, slide).
    rel: f32 = 0.5,
    curves: [3]core.project.ExprCurve = @splat(.{}),
    has_curve: bool = false,

    pub fn exprAt(n: *const NoteC, k: core.project.CurveKind, u: f32) f32 {
        const c = &n.curves[@intFromEnum(k)];
        if (c.n > 0) return c.at(k, u);
        return switch (k) {
            .pitch => n.bend,
            .pressure => n.pressure,
            .slide => n.timbre,
        };
    }
};

/// Curves are sampled on this song-sample grid (any block size sends the same events).
pub const curve_grid = 64;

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
        if (c.mute or c.lane != core.project.none or p.isForeign(c.id)) continue; // R32 placeholder: silent
        try appendClipNotes(a, &out, p, t, c, bpm, sr);
    }
    try liveMidiFx(a, &out, t, bpm, sr);
    std.mem.sort(NoteC, out.items, {}, lessNote);
    return out.toOwnedSlice(a);
}

/// D75: one session clip's notes, in samples from the clip's first sample, cut to its length.
pub fn compileClipNotes(a: std.mem.Allocator, p: *const core.Project, t: *const core.Track, c: *const core.MidiClip, bpm: f64, sr: f64) ![]const NoteC {
    var out: std.ArrayList(NoteC) = .empty;
    var z = c.*;
    z.start = 0;
    if (!c.mute) try appendClipNotes(a, &out, p, t, &z, bpm, sr);
    try liveMidiFx(a, &out, t, bpm, sr);
    std.mem.sort(NoteC, out.items, {}, lessNote);
    return out.toOwnedSlice(a);
}

/// D100: the Live MIDI effects kept on the track that 3DAW plays (`core.fx.liveMidiSpecs`, not
/// bypassed), in chain order, on the compiled notes. Measured on Live 12.2.7 by capturing their
/// output (docs/tests/render-parity/report.md §3d):
///  - Pitch: notes whose *input* key is outside Lowest…Lowest+Range are blocked (Block mode);
///    the rest are transposed by Pitch, and a result past 0…127 is clamped, not dropped.
///  - Note Length (note-on trigger, unsynced): every note lasts Time Length × Gate.
/// A note that now overlaps a later note of the same key ends where that one starts (Live cut
/// the clamped note there). The other kept MIDI effects pass notes through.
fn liveMidiFx(a: std.mem.Allocator, out: *std.ArrayList(NoteC), t: *const core.Track, bpm: f64, sr: f64) !void {
    var changed = false;
    for (t.devices.items) |*d| {
        if (d.bypass) continue;
        // Wave 3 Native MIDI FX (Arpeggiator / Chord / Scale Lock)
        if (d.kind == .arpeggiator or d.kind == .chord or d.kind == .scale_lock) {
            if (out.items.len > 0) {
                try runNativeMidiFx(a, out, d, bpm, sr);
                changed = true;
            }
            continue;
        }
        const ss = core.project.deviceSpecs(d) orelse continue;
        if (ss.ptr == (core.fx.liveMidiSpecs("MidiPitcher") orelse continue).ptr) {
            const L = core.fx.live_pitch;
            if (d.fx[L.played] < 0.5) continue;
            const shift: i32 = @intFromFloat(@round(d.fx[L.pitch]));
            const lo: i32 = @intFromFloat(@round(d.fx[L.lowest]));
            const hi: i32 = lo + @as(i32, @intFromFloat(@round(d.fx[L.range])));
            var k: usize = 0;
            for (out.items) |n| {
                if (n.key < lo or n.key > hi) continue;
                var m = n;
                m.key = @intCast(std.math.clamp(@as(i32, n.key) + shift, 0, 127));
                out.items[k] = m;
                k += 1;
            }
            out.items.len = k;
            changed = changed or shift != 0;
        } else if (ss.ptr == (core.fx.liveMidiSpecs("MidiNoteLength") orelse continue).ptr) {
            const L = core.fx.live_note_length;
            if (d.fx[L.played] < 0.5) continue;
            const len: i64 = @max(1, @as(i64, @intFromFloat(@round(@as(f64, d.fx[L.time_ms]) * d.fx[L.gate] / 100 * sr / 1000))));
            for (out.items) |*n| n.end = n.start + len;
            changed = true;
        }
    }
    if (!changed) return;
    std.mem.sort(NoteC, out.items, {}, lessNote);
    for (out.items, 0..) |*n, i| {
        for (out.items[i + 1 ..]) |m| {
            if (m.start >= n.end) break;
            if (m.key == n.key and m.start > n.start) {
                n.end = m.start;
                break;
            }
        }
    }
}

/// Run a Wave 3 native MIDI FX (`dsp.midifx`) deterministically over compiled track notes.
fn runNativeMidiFx(a: std.mem.Allocator, out: *std.ArrayList(NoteC), d: *const core.Device, bpm: f64, sr: f64) !void {
    const M = dsp.midifx;
    const EvAt = struct { pos: i64, key: u8, vel: u8, on: bool };
    var evs: std.ArrayList(EvAt) = .empty;
    defer evs.deinit(a);
    var max_end: i64 = 0;
    for (out.items) |n| {
        const v: u8 = @intFromFloat(std.math.clamp(@round(n.vel * 127.0), 1.0, 127.0));
        try evs.append(a, .{ .pos = n.start, .key = n.key, .vel = v, .on = true });
        try evs.append(a, .{ .pos = n.end, .key = n.key, .vel = 0, .on = false });
        if (n.end > max_end) max_end = n.end;
    }
    const lessEvAt = struct {
        fn f(_: void, x: EvAt, y: EvAt) bool {
            if (x.pos != y.pos) return x.pos < y.pos;
            if (x.on != y.on) return !x.on;
            return x.key < y.key;
        }
    }.f;
    std.mem.sort(EvAt, evs.items, {}, lessEvAt);

    // Extra tail for strum/arpeggiator gate release (0.5 s)
    const total_end: i64 = max_end + @as(i64, @intFromFloat(@round(sr * 0.5)));
    const block: i64 = 2048;

    var arp_st = M.Arpeggiator.init(sr);
    var chd_st = M.Chord.init(sr);
    var scl_st = M.ScaleLock.init(sr);
    const arp_p = M.Arpeggiator.paramsOf(d.fx[0..32], bpm);
    const chd_p = M.Chord.paramsOf(d.fx[0..32], bpm);
    const scl_p = M.ScaleLock.paramsOf(d.fx[0..32], bpm);

    var next_id: i32 = 1;
    var open_start: [128]?i64 = @splat(null);
    var open_vel: [128]f32 = @splat(0.8);
    var result: std.ArrayList(NoteC) = .empty;
    errdefer result.deinit(a);

    var in_buf: [512]M.NoteEv = undefined;
    var out_buf: [2048]M.NoteEv = undefined;
    var ei: usize = 0;
    var pos: i64 = 0;
    while (pos < total_end) : (pos += block) {
        const n_f: u32 = @intCast(@min(block, total_end - pos));
        var n_in: usize = 0;
        while (ei < evs.items.len and evs.items[ei].pos < pos + n_f) : (ei += 1) {
            if (n_in < in_buf.len) {
                const e = evs.items[ei];
                in_buf[n_in] = .{
                    .sample = @intCast(@max(0, e.pos - pos)),
                    .key = e.key,
                    .vel = e.vel,
                    .on = e.on,
                };
                n_in += 1;
            }
        }
        const n_out = switch (d.kind) {
            .arpeggiator => arp_st.process(&arp_p, in_buf[0..n_in], n_f, &out_buf),
            .chord => chd_st.process(&chd_p, in_buf[0..n_in], n_f, &out_buf),
            .scale_lock => scl_st.process(&scl_p, in_buf[0..n_in], n_f, &out_buf),
            else => 0,
        };
        for (out_buf[0..n_out]) |oe| {
            if (oe.key >= 128) continue;
            const at = pos + @as(i64, oe.sample);
            if (oe.on and oe.vel > 0) {
                if (open_start[oe.key]) |st0| {
                    if (at > st0) {
                        try result.append(a, .{ .start = st0, .end = at, .key = oe.key, .vel = open_vel[oe.key], .id = next_id });
                        next_id +%= 1;
                    }
                }
                open_start[oe.key] = at;
                open_vel[oe.key] = @as(f32, @floatFromInt(oe.vel)) / 127.0;
            } else {
                if (open_start[oe.key]) |st0| {
                    if (at > st0) {
                        try result.append(a, .{ .start = st0, .end = at, .key = oe.key, .vel = open_vel[oe.key], .id = next_id });
                        next_id +%= 1;
                    }
                    open_start[oe.key] = null;
                }
            }
        }
    }
    for (0..128) |k| if (open_start[k]) |st0| {
        if (total_end > st0) {
            try result.append(a, .{ .start = st0, .end = total_end, .key = @intCast(k), .vel = open_vel[k], .id = next_id });
            next_id +%= 1;
        }
    };
    out.deinit(a);
    out.* = result;
}

fn appendClipNotes(a: std.mem.Allocator, out: *std.ArrayList(NoteC), p: *const core.Project, t: *const core.Track, c: *const core.MidiClip, bpm: f64, sr: f64) !void {
    if (!c.loop.active()) return appendPassNotes(a, out, p, t, c, bpm, sr);
    // Live's clip loop: each pass plays its own window of the content
    var buf: [1024]core.project.LoopPass = undefined;
    for (core.project.midiPasses(&buf, c)) |ps| {
        var z = c.*;
        z.start = ps.start;
        z.length = ps.length;
        z.offset = ps.offset;
        try appendPassNotes(a, out, p, t, &z, bpm, sr);
    }
}

fn appendPassNotes(a: std.mem.Allocator, out: *std.ArrayList(NoteC), p: *const core.Project, t: *const core.Track, c: *const core.MidiClip, bpm: f64, sr: f64) !void {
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
            // Live's Chance and Velocity Range: one roll per note and pass (song tick), the same
            // in realtime and offline renders
            if (n.chance < 1 and rollOf(n.id, ts, 0) >= n.chance) continue;
            const vel = if (n.vel_range != 0) std.math.clamp(n.velocity + n.vel_range * rollOf(n.id, ts, 1), 1.0 / 127.0, 1) else n.velocity;
            try out.append(a, .{
                .start = s0,
                .end = s1,
                .key = n.key,
                .vel = vel,
                .id = @intCast(n.id & 0x7fff_ffff),
                .expr = n.hasExpression(),
                .bend = n.bend,
                .pressure = n.pressure,
                .timbre = n.timbre,
                .pan = n.pan,
                .rel = n.release,
                .curves = .{ n.pitch_curve, n.pressure_curve, n.slide_curve },
                .has_curve = n.pitch_curve.n > 0 or n.pressure_curve.n > 0 or n.slide_curve.n > 0,
            });
        }
    }
}

/// A uniform 0..1 from a note id, its pass position and a salt (splitmix64).
pub fn rollOf(id: core.Id, tick: core.Tick, salt: u64) f32 {
    var z: u64 = id *% 0x9E3779B97F4A7C15 ^ @as(u64, @bitCast(tick)) ^ (salt *% 0xD1B54A32D192ED03);
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    z ^= z >> 31;
    return @as(f32, @floatFromInt(z >> 40)) / @as(f32, @floatFromInt(@as(u64, 1) << 24));
}

pub const max_active = 128;
const Active = struct {
    id: i32,
    key: u8,
    ch: u8,
    end: i64,
    rel: f32 = 0.5,
    /// MIDI depth: index into Track.notes (curves) and the last values sent per curve kind.
    start: i64 = 0,
    idx: u32 = 0,
    curve: bool = false,
    last: [3]f32 = .{ 0, 0, 0 },
};

const curve_expr = [3]NoteExpr{ .tuning, .pressure, .brightness };
/// Smallest change worth an event per kind (pitch in semitones, others 0..1).
const curve_res = [3]f32{ 1.0 / 256.0, 1.0 / 512.0, 1.0 / 512.0 };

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
    for (st.active[0..st.n]) |a| o.put(.{ .offset = 0, .kind = .off, .key = a.key, .channel = a.ch, .note_id = a.id, .value = a.rel });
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
            o.put(.{ .offset = off, .kind = .off, .key = a.key, .channel = a.ch, .note_id = a.id, .value = a.rel });
            std.mem.copyForwards(Active, st.active[0 .. st.n - 1], st.active[1..st.n]);
            st.n -= 1;
        }
        var ch: u8 = 0;
        if (t.mpe) {
            ch = 1 + st.rr;
            st.rr = (st.rr + 1) % 15;
        }
        o.put(.{ .offset = off, .kind = .on, .key = nt.key, .channel = ch, .note_id = nt.id, .value = nt.vel });
        var last: [3]f32 = .{ nt.bend, nt.pressure, nt.timbre };
        if (t.expr and nt.expr) {
            last = .{ nt.exprAt(.pitch, 0), nt.exprAt(.pressure, 0), nt.exprAt(.slide, 0) };
            const ex = [_]struct { NoteExpr, f32 }{ .{ .tuning, last[0] }, .{ .pressure, last[1] }, .{ .brightness, last[2] }, .{ .pan, (nt.pan + 1) / 2 } };
            for (ex) |e| o.put(.{ .offset = off, .kind = .expr, .key = nt.key, .channel = ch, .note_id = nt.id, .expr = @intFromEnum(e[0]), .value = e[1] });
        }
        st.active[st.n] = .{ .id = nt.id, .key = nt.key, .ch = ch, .end = nt.end, .rel = nt.rel, .start = nt.start, .idx = @intCast(i), .curve = t.expr and nt.has_curve, .last = last };
        st.n += 1;
    }
    // MIDI depth: curves of sounding notes, sampled on the absolute curve grid
    for (st.active[0..st.n]) |*a| {
        if (!a.curve or a.idx >= t.notes.len or t.notes[a.idx].id != a.id) continue; // graph swapped: keep last values
        const nt = &t.notes[a.idx];
        var g = @divFloor(x0 + curve_grid - 1, curve_grid) * curve_grid;
        while (g < x1 and g < a.end) : (g += curve_grid) {
            if (g <= a.start) continue;
            const u: f32 = @floatCast(@as(f64, @floatFromInt(g - a.start)) / @as(f64, @floatFromInt(@max(1, a.end - a.start))));
            for (0..3) |k| {
                if (nt.curves[k].n == 0) continue;
                const val = nt.curves[k].at(@enumFromInt(k), u);
                if (@abs(val - a.last[k]) < curve_res[k]) continue;
                a.last[k] = val;
                o.put(.{ .offset = @intCast(g - x0), .kind = .expr, .key = a.key, .channel = a.ch, .note_id = a.id, .expr = @intFromEnum(curve_expr[k]), .value = val });
            }
        }
    }
    // notes that end inside this chunk (including ones that just started)
    var k: usize = 0;
    while (k < st.n) {
        const a = st.active[k];
        if (a.end < x1) {
            o.put(.{ .offset = @intCast(@max(0, a.end - x0)), .kind = .off, .key = a.key, .channel = a.ch, .note_id = a.id, .value = a.rel });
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

/// Live's Capture MIDI: every live input message (auditions excluded), recording or not, with
/// the renderer's free-running frame clock and, while the transport plays, its song tick. The
/// control thread keeps the recent ones and turns a phrase into a clip on request.
pub const CapMsg = struct {
    msg: Msg,
    /// Frames the renderer had processed when the message plays (monotonic, never reset).
    frame: i64,
    /// Song tick of the message while playing (meaningless when `playing` is false).
    tick: core.Tick,
    playing: bool,
};
pub const CapRing = Spsc(CapMsg, 4096);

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

test "MIDI depth: per-note curves on the song grid are chunking-independent; note-offs carry release velocity" {
    var n0: NoteC = .{ .start = 100, .end = 2100, .key = 60, .vel = 1, .id = 1, .expr = true, .rel = 0.25, .has_curve = true };
    n0.curves[0] = core.project.ExprCurve.pack(.pitch, &.{ .{ .t = 0, .v = 0 }, .{ .t = 1, .v = 12 } });
    const notes = [_]NoteC{n0};
    var runs: [2][256][3]i64 = undefined;
    var counts: [2]usize = .{ 0, 0 };
    var last_off_vel: f32 = 0;
    for ([_]usize{ 37, 512 }, 0..) |chunk, r| {
        var st: State = .{};
        var x: i64 = 0;
        var buf: [128]NoteEvent = undefined;
        while (x < 2600) : (x += @intCast(chunk)) {
            const k = schedule(&st, trk(&notes), true, x, chunk, &buf);
            for (buf[0..k]) |e| {
                runs[r][counts[r]] = .{ x + e.offset, @intFromEnum(e.kind), @intFromFloat(@round(e.value * 1000)) };
                counts[r] += 1;
                if (e.kind == .off) last_off_vel = e.value;
            }
        }
    }
    try testing.expectEqual(counts[0], counts[1]);
    try testing.expectEqualSlices([3]i64, runs[0][0..counts[0]], runs[1][0..counts[1]]);
    try testing.expect(counts[0] > 20); // pitch glides in steps over the note
    try testing.expectEqual(@as(f32, 0.25), last_off_vel);
    // the glide ends near +12 st just before the off
    const lastp = runs[0][counts[0] - 2];
    try testing.expectEqual(@as(i64, @intFromEnum(plugins.types.NoteKind.expr)), lastp[1]);
    try testing.expect(lastp[2] > 11_500); // last grid sample at 97 % of the note
}

test "clip loop: a looped MIDI clip extended on the timeline repeats its loop; off plays through" {
    const gpa = testing.allocator;
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    const q = core.time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("K"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = q } })).created;
    try testing.expect(p.tracks.items[0].midi_clips.items[0].loop.on); // Live: new MIDI clips loop
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = q / 2, .key = 60 } });
    _ = try p.apply(gpa, .{ .trim_midi_clip = .{ .clip = c, .start = 0, .length = 4 * q, .offset = 0 } }); // right edge → 4 beats
    var notes = try compileNotes(gpa, &p, &p.tracks.items[0], 120, 48000);
    try testing.expectEqual(@as(usize, 4), notes.len); // one per pass
    try testing.expectEqual(@as(i64, 3 * 24000), notes[3].start);
    gpa.free(notes);
    _ = try p.apply(gpa, .{ .set_clip_loop = .{ .clip = c, .on = false, .start = 0, .end = q } });
    notes = try compileNotes(gpa, &p, &p.tracks.items[0], 120, 48000);
    defer gpa.free(notes);
    try testing.expectEqual(@as(usize, 1), notes.len);
}

test "MIDI Clip View: per-note chance and velocity range roll per pass, the same every compile" {
    const gpa = testing.allocator;
    var p: core.Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    const q = core.time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("K"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = q } })).created;
    const n = (try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = q / 2, .key = 60, .velocity = 0.5 } })).created;
    _ = try p.apply(gpa, .{ .trim_midi_clip = .{ .clip = c, .start = 0, .length = 200 * q, .offset = 0 } }); // 200 loop passes
    _ = try p.apply(gpa, .{ .edit_notes = .{ .edits = &.{.{ .note = n, .tick = 0, .length = q / 2, .key = 60, .velocity = 0.5, .chance = 0.5, .vel_range = 0.4 }} } });
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .edit_notes = .{ .edits = &.{.{ .note = n, .tick = 0, .length = q / 2, .key = 60, .velocity = 0.5, .chance = 1.5 }} } }));
    const a = try compileNotes(gpa, &p, &p.tracks.items[0], 120, 48000);
    defer gpa.free(a);
    const b = try compileNotes(gpa, &p, &p.tracks.items[0], 120, 48000);
    defer gpa.free(b);
    // about half the passes play (binomial, 200 trials: 70..130 is > 99.99 %)
    try testing.expect(a.len > 70 and a.len < 130);
    try testing.expectEqual(a.len, b.len);
    var lo: f32 = 1;
    var hi: f32 = 0;
    for (a, b) |x, y| {
        try testing.expectEqual(x.start, y.start);
        try testing.expectEqual(x.vel, y.vel);
        try testing.expect(x.vel >= 0.5 and x.vel <= 0.9);
        lo = @min(lo, x.vel);
        hi = @max(hi, x.vel);
    }
    try testing.expect(hi - lo > 0.2); // the range is used
}

test "D100: kept Live Pitch and Note Length play the notes Live's capture shows" {
    // Live 12.2.7 capture (report §3d): source keys 20 + 5i at beat i, i = 0..20, lengths
    // .1/.25/.5/1/1.75 beats; at 157.2 bpm
    const gpa = testing.allocator;
    const bpm = 157.2;
    var p: core.Project = .{ .tempo_bpm = bpm };
    defer p.deinit(gpa);
    const q = core.time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("K"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = 24 * q } })).created;
    const lens = [_]f64{ 0.1, 0.25, 0.5, 1.0, 1.75 };
    for (0..21) |i| _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = @as(core.Tick, @intCast(i)) * q, .length = @intFromFloat(lens[i % 5] * @as(f64, @floatFromInt(q))), .key = @intCast(20 + 5 * i) } });
    _ = try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .live, .uid = core.Name.from("MidiVelocity"), .name = core.Name.from("Velocity") } });
    const pitch = (try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .live, .uid = core.Name.from("MidiPitcher"), .name = core.Name.from("Pitch") } })).created;
    const sr = 48000.0;
    const beat = sr * 60 / bpm;
    // Live's defaults: no change
    var notes = try compileNotes(gpa, &p, &p.tracks.items[0], bpm, sr);
    try testing.expectEqual(@as(usize, 21), notes.len);
    try testing.expectEqual(@as(u8, 60), notes[8].key);
    gpa.free(notes);
    // +12: keys over 127 clamp; the clamped note at beat 19 ends where beat 20's starts
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = pitch, .param = core.fx.live_pitch.pitch, .value = 12 } });
    notes = try compileNotes(gpa, &p, &p.tracks.items[0], bpm, sr);
    try testing.expectEqual(@as(usize, 21), notes.len);
    try testing.expectEqual(@as(u8, 32), notes[0].key);
    try testing.expectEqual(@as(u8, 127), notes[19].key);
    try testing.expectEqual(@as(u8, 127), notes[20].key);
    try testing.expectEqual(notes[20].start, notes[19].end);
    gpa.free(notes);
    // +7, Lowest 50, Range 30: inputs 50..80 pass (as 57..87), the rest are blocked
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = pitch, .param = core.fx.live_pitch.pitch, .value = 7 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = pitch, .param = core.fx.live_pitch.lowest, .value = 50 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = pitch, .param = core.fx.live_pitch.range, .value = 30 } });
    notes = try compileNotes(gpa, &p, &p.tracks.items[0], bpm, sr);
    try testing.expectEqual(@as(usize, 7), notes.len);
    try testing.expectEqual(@as(u8, 57), notes[0].key);
    try testing.expectEqual(@as(u8, 87), notes[6].key);
    gpa.free(notes);
    _ = try p.apply(gpa, .{ .set_device_bypass = .{ .device = pitch, .on = true } });
    // Note Length at Live's defaults: every note 100 ms (Live: 0.262 beats at 157.2 bpm)
    _ = try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .live, .uid = core.Name.from("MidiNoteLength"), .name = core.Name.from("Note Length") } });
    notes = try compileNotes(gpa, &p, &p.tracks.items[0], bpm, sr);
    defer gpa.free(notes);
    try testing.expectEqual(@as(usize, 21), notes.len);
    for (notes) |n| try testing.expectEqual(@as(i64, 4800), n.end - n.start);
    try testing.expectApproxEqAbs(@as(f64, 0.262), @as(f64, 4800) / beat, 5e-4);
    // the settings are not a native FX's: set_fx_param on another plug-in is refused
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_fx_param = .{ .device = p.tracks.items[0].devices.items[0].id, .param = 0, .value = 1 } }));
}

test "Wave 3 MIDI FX: Chord + Scale Lock + Arpeggiator chain deterministically" {
    const gpa = testing.allocator;
    const bpm = 120.0;
    const sr = 48000.0;
    var p: core.Project = .{ .tempo_bpm = bpm };
    defer p.deinit(gpa);
    const q = core.time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Synth"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = 4 * q } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = 2 * q, .key = 60, .velocity = 0.8 } });

    // 1. Chord: root +4 (major third) +7 (fifth) => 3 notes
    const ch = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .chord } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = ch, .param = core.fx.chord_fx.shift1, .value = 4 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = ch, .param = core.fx.chord_fx.shift2, .value = 7 } });
    // 2. Scale Lock: C minor (scale=2: C, D, Eb, F, G, Ab, Bb) snaps E (64) -> Eb (63) or F (65)
    const sl = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .scale_lock } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sl, .param = core.fx.scale_lock.root, .value = 0 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sl, .param = core.fx.scale_lock.scale, .value = 2 } }); // Minor
    // 3. Arpeggiator: 1/16 steps (rate_div=3) across 2 beats => 8 steps, ascending
    const arp = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .arpeggiator } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = arp, .param = core.fx.arp.rate_div, .value = 3 } }); // 1/16
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = arp, .param = core.fx.arp.style, .value = 0 } }); // Up

    const a = try compileNotes(gpa, &p, &p.tracks.items[0], bpm, sr);
    defer gpa.free(a);
    const b = try compileNotes(gpa, &p, &p.tracks.items[0], bpm, sr);
    defer gpa.free(b);
    // Bit-exact determinism
    try testing.expectEqual(a.len, b.len);
    try testing.expect(a.len >= 6);
    for (a, b) |na, nb| {
        try testing.expectEqual(na.start, nb.start);
        try testing.expectEqual(na.end, nb.end);
        try testing.expectEqual(na.key, nb.key);
        // No E natural (pc=4) should survive C minor Scale Lock
        try testing.expect(na.key % 12 != 4);
    }
}
