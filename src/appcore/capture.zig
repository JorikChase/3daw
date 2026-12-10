//! Live's Capture MIDI and Tap Tempo (docs/live-gaps.md), clean-room from Live's manual:
//!
//!   * Capture MIDI: Live keeps listening to the MIDI you play on armed tracks while it is not
//!     recording; Capture turns what you just played into a clip. Played against a running
//!     transport the notes keep their song positions and the clip spans whole bars around them.
//!     Played with the transport stopped, the tempo is guessed from the notes, the song tempo is
//!     set to it, the first note lands on the clip start and the loop length is guessed (a power
//!     of two bars).
//!   * Tap Tempo: each tap after the first sets the tempo from the average of the last taps.
//!
//! Everything here is pure (no engine, no project), so it is unit-tested directly; `Core` feeds it
//! the engine's capture ring and applies the result as one undo step.
const std = @import("std");
const core = @import("core");
const engine = @import("engine");

pub const CapMsg = engine.midi.CapMsg;
const tpq = core.time.ticks_per_quarter;

// ------------------------------------------------------------------ rolling buffer

/// The recent live input (messages, oldest first). Bounded: at most `max_msgs` messages and
/// nothing older than `max_age_s` before the newest.
pub const Buffer = struct {
    msgs: std.ArrayList(CapMsg) = .empty,

    pub const max_msgs = 8192;
    pub const max_age_s = 600.0;

    pub fn deinit(b: *Buffer, gpa: std.mem.Allocator) void {
        b.msgs.deinit(gpa);
    }

    pub fn add(b: *Buffer, gpa: std.mem.Allocator, xs: []const CapMsg, sample_rate: f64) !void {
        try b.msgs.appendSlice(gpa, xs);
        if (b.msgs.items.len == 0) return;
        const newest = b.msgs.items[b.msgs.items.len - 1].frame;
        const max_age: i64 = @intFromFloat(max_age_s * sample_rate);
        var drop: usize = 0;
        while (drop < b.msgs.items.len and (b.msgs.items.len - drop > max_msgs or newest - b.msgs.items[drop].frame > max_age)) drop += 1;
        if (drop > 0) {
            std.mem.copyForwards(CapMsg, b.msgs.items[0 .. b.msgs.items.len - drop], b.msgs.items[drop..]);
            b.msgs.shrinkRetainingCapacity(b.msgs.items.len - drop);
        }
    }

    pub fn clear(b: *Buffer) void {
        b.msgs.clearRetainingCapacity();
    }
};

// ------------------------------------------------------------------ notes and phrases

pub const Note = struct {
    /// Frames (engine clock) of note on / off.
    f0: i64,
    f1: i64,
    /// Song ticks of note on / off (valid when `playing`).
    t0: core.Tick,
    t1: core.Tick,
    /// Played while the transport ran (both ends).
    playing: bool,
    key: u8,
    velocity: f32,
};

/// Pair note-ons with note-offs (per channel and key). A note still held at the end ends at the
/// last message. Sorted by start.
pub fn notes(gpa: std.mem.Allocator, msgs: []const CapMsg) ![]Note {
    var out: std.ArrayList(Note) = .empty;
    errdefer out.deinit(gpa);
    const Open = struct { m: CapMsg, vel: f32 };
    var open: [16][128]?Open = @splat(@splat(null));
    for (msgs) |m| {
        const st = m.msg.bytes[0] & 0xF0;
        const ch = m.msg.bytes[0] & 0x0F;
        const key = m.msg.bytes[1] & 0x7F;
        const on = st == 0x90 and m.msg.bytes[2] > 0;
        if (!(on or st == 0x80 or st == 0x90)) continue;
        if (open[ch][key]) |o| { // an off, or a retrigger, ends the open note
            try out.append(gpa, .{ .f0 = o.m.frame, .f1 = @max(m.frame, o.m.frame + 1), .t0 = o.m.tick, .t1 = @max(m.tick, o.m.tick + 1), .playing = o.m.playing and m.playing, .key = key, .velocity = o.vel });
            open[ch][key] = null;
        }
        if (on) open[ch][key] = .{ .m = m, .vel = @as(f32, @floatFromInt(m.msg.bytes[2])) / 127 };
    }
    if (msgs.len > 0) {
        const last = msgs[msgs.len - 1];
        for (0..16) |ch| for (0..128) |k| if (open[ch][k]) |o| {
            try out.append(gpa, .{ .f0 = o.m.frame, .f1 = @max(last.frame, o.m.frame + 1), .t0 = o.m.tick, .t1 = @max(last.tick, o.m.tick + 1), .playing = o.m.playing and last.playing, .key = @intCast(k), .velocity = o.vel });
        };
    }
    std.mem.sort(Note, out.items, {}, struct {
        fn lt(_: void, a: Note, b: Note) bool {
            return if (a.f0 != b.f0) a.f0 < b.f0 else a.key < b.key;
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// The last phrase: the newest notes back to the first silence longer than `gap_s` (nothing
/// sounding), and only notes played in the same transport state (running / stopped) as the
/// newest one. A sub-slice of `ns`.
pub fn lastPhrase(ns: []const Note, sample_rate: f64, gap_s: f64) []const Note {
    if (ns.len == 0) return ns;
    const gap: i64 = @intFromFloat(gap_s * sample_rate);
    const state = ns[ns.len - 1].playing;
    var i = ns.len - 1;
    var start_of_rest = ns[i].f0;
    while (i > 0) {
        const p = ns[i - 1];
        if (p.playing != state) break;
        // the latest end among the earlier notes is at least p.f1; a gap only if all ended
        var end_before = p.f1;
        var j = i - 1;
        while (j > 0) : (j -= 1) end_before = @max(end_before, ns[j - 1].f1);
        if (start_of_rest - end_before > gap) break;
        i -= 1;
        start_of_rest = ns[i].f0;
    }
    return ns[i..];
}

// ------------------------------------------------------------------ tempo guess

pub const Tempo = struct {
    bpm: f64,
    /// Frame of the first beat (the first onset).
    origin: f64,
    /// Frames per beat.
    beat: f64,
};

/// Guess the tempo of notes played without a clock: onsets (chord notes within 40 ms merged),
/// the most common inter-onset interval as the pulse, folded into 80…160 BPM, then a
/// least-squares fit of the onsets to a sixteenth-note grid of that pulse. Fewer than 3 onsets:
/// `fallback_bpm`.
pub fn guessTempo(gpa: std.mem.Allocator, ns: []const Note, sample_rate: f64, fallback_bpm: f64) !Tempo {
    var on: std.ArrayList(f64) = .empty;
    defer on.deinit(gpa);
    const merge = 0.04 * sample_rate;
    for (ns) |n| {
        const f: f64 = @floatFromInt(n.f0);
        if (on.items.len > 0 and f - on.items[on.items.len - 1] < merge) continue;
        try on.append(gpa, f);
    }
    const fb: Tempo = .{ .bpm = fallback_bpm, .origin = if (on.items.len > 0) on.items[0] else 0, .beat = 60.0 / fallback_bpm * sample_rate };
    if (on.items.len < 3) return fb;
    const o = on.items;
    // 1. the pulse: the inter-onset interval with the most neighbours within ±8 %
    var best_ioi: f64 = 0;
    var best_votes: usize = 0;
    for (o[0 .. o.len - 1], o[1..]) |a, b| {
        const d = b - a;
        var votes: usize = 0;
        for (o[0 .. o.len - 1], o[1..]) |x, y| {
            const e = y - x;
            if (@abs(e - d) <= 0.08 * d) votes += 1;
        }
        if (votes > best_votes or (votes == best_votes and d < best_ioi)) {
            best_votes = votes;
            best_ioi = d;
        }
    }
    if (!(best_ioi > 0)) return fb;
    // its cluster's mean: one jittery interval is off by the jitter (12 ms on a 309 ms eighth
    // is 4 %), which the sixteenth-grid fit below cannot pull back once notes round to the
    // wrong line
    {
        var sum: f64 = 0;
        var n: f64 = 0;
        for (o[0 .. o.len - 1], o[1..]) |x, y| {
            const e = y - x;
            if (@abs(e - best_ioi) <= 0.08 * best_ioi) {
                sum += e;
                n += 1;
            }
        }
        if (n > 0) best_ioi = sum / n;
    }
    // 2. fold into 80 … 160 BPM
    var beat = best_ioi;
    while (60.0 * sample_rate / beat < 80) beat /= 2;
    while (60.0 * sample_rate / beat >= 160) beat *= 2;
    // 3. least squares on a sixteenth grid: onset k ≈ origin + idx_k · step
    var step = beat / 4;
    for (0..3) |_| {
        var sx: f64 = 0;
        var sy: f64 = 0;
        var sxx: f64 = 0;
        var sxy: f64 = 0;
        const nn: f64 = @floatFromInt(o.len);
        for (o) |f| {
            const idx = @round((f - o[0]) / step);
            sx += idx;
            sy += f;
            sxx += idx * idx;
            sxy += idx * f;
        }
        const den = nn * sxx - sx * sx;
        if (!(den > 0)) break;
        const s = (nn * sxy - sx * sy) / den;
        if (!(s > 0) or @abs(s - step) > 0.1 * step) break;
        step = s;
    }
    beat = step * 4;
    const bpm = std.math.clamp(@round(60.0 * sample_rate / beat * 100) / 100, 20, 999);
    return .{ .bpm = bpm, .origin = o[0], .beat = 60.0 / bpm * sample_rate };
}

// ------------------------------------------------------------------ the captured clip

pub const ClipNote = struct { tick: core.Tick, length: core.Tick, key: u8, velocity: f32 };

pub const Clip = struct {
    /// Song position and length of the clip (whole bars); loop = the whole clip.
    start: core.Tick,
    length: core.Tick,
    /// Tempo to set first (stopped transport: the guess), or null to keep the song tempo.
    tempo: ?f64,
    notes: []ClipNote,

    pub fn deinit(c: *Clip, gpa: std.mem.Allocator) void {
        gpa.free(c.notes);
    }
};

fn ceilDiv(a: core.Tick, b: core.Tick) core.Tick {
    return @divFloor(a + b - 1, b);
}

/// The clip Capture makes from phrase `ph` (non-empty). `playhead`: where a clip played without
/// the transport goes (its bar); `bpm` the song tempo.
pub fn makeClip(gpa: std.mem.Allocator, ph: []const Note, sample_rate: f64, bpm: f64, beats_per_bar: u8, playhead: core.Tick) !Clip {
    std.debug.assert(ph.len > 0);
    const bar: core.Tick = tpq * @as(core.Tick, beats_per_bar);
    const out = try gpa.alloc(ClipNote, ph.len);
    errdefer gpa.free(out);
    if (ph[ph.len - 1].playing) {
        // against the running transport: song positions as played, whole bars around them
        var t0: core.Tick = std.math.maxInt(core.Tick);
        var t1: core.Tick = 0;
        for (ph) |n| {
            t0 = @min(t0, n.t0);
            t1 = @max(t1, n.t1);
        }
        const start = @divFloor(@max(t0, 0), bar) * bar;
        const len = @max(bar, ceilDiv(t1 - start, bar) * bar);
        for (ph, out) |n, *o| o.* = .{ .tick = n.t0 - start, .length = @max(1, n.t1 - n.t0), .key = n.key, .velocity = n.velocity };
        return .{ .start = start, .length = len, .tempo = null, .notes = out };
    }
    // without a clock: guess the tempo, first note on the clip start, power-of-two bars
    const tg = try guessTempo(gpa, ph, sample_rate, bpm);
    const ticks_per_frame = @as(f64, @floatFromInt(tpq)) / tg.beat;
    for (ph, out) |n, *o| {
        const a: core.Tick = @intFromFloat(@round((@as(f64, @floatFromInt(n.f0)) - tg.origin) * ticks_per_frame));
        const b: core.Tick = @intFromFloat(@round((@as(f64, @floatFromInt(n.f1)) - tg.origin) * ticks_per_frame));
        o.* = .{ .tick = @max(a, 0), .length = @max(1, b - a), .key = n.key, .velocity = n.velocity };
    }
    // the loop ends at the bar after the last note starts (a held last note does not add a bar
    // of silence: it is cut at the loop end), then up to a power of two bars
    var last_start: core.Tick = 0;
    for (out) |o| last_start = @max(last_start, o.tick);
    const bars: core.Tick = @max(1, @divFloor(last_start, bar) + 1);
    var p2: core.Tick = 1;
    while (p2 < bars) p2 *= 2;
    const len = p2 * bar;
    for (out) |*o| o.length = @min(o.length, len - o.tick);
    const start = @divFloor(@max(playhead, 0), bar) * bar;
    return .{ .start = start, .length = len, .tempo = tg.bpm, .notes = out };
}

// ------------------------------------------------------------------ tap tempo

/// Live's Tap Tempo: from the second tap, the tempo is 60 s over the average of the last (up to
/// four) intervals; a pause of more than 2 s starts over.
pub const Tapper = struct {
    times: [5]i96 = undefined,
    n: usize = 0,

    pub const reset_ns: i96 = 2 * std.time.ns_per_s;

    /// A tap at monotonic time `now_ns`; the new tempo once there are two taps in a row.
    pub fn tap(t: *Tapper, now_ns: i96) ?f64 {
        if (t.n > 0 and (now_ns - t.times[t.n - 1] > reset_ns or now_ns <= t.times[t.n - 1])) t.n = 0;
        if (t.n == t.times.len) {
            std.mem.copyForwards(i96, t.times[0 .. t.n - 1], t.times[1..t.n]);
            t.n -= 1;
        }
        t.times[t.n] = now_ns;
        t.n += 1;
        if (t.n < 2) return null;
        const span: f64 = @floatFromInt(t.times[t.n - 1] - t.times[0]);
        const avg = span / @as(f64, @floatFromInt(t.n - 1));
        return std.math.clamp(@round(60.0 * std.time.ns_per_s / avg * 100) / 100, 20, 999);
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn msg(frame: i64, tick: core.Tick, playing: bool, on: bool, key: u8, vel: u8) CapMsg {
    return .{ .msg = .{ .bytes = .{ if (on) 0x90 else 0x80, key, vel }, .len = 3 }, .frame = frame, .tick = tick, .playing = playing };
}

test "tap tempo: second tap sets it, average of the last four, a pause restarts" {
    var t: Tapper = .{};
    const ms = std.time.ns_per_ms;
    try testing.expectEqual(@as(?f64, null), t.tap(1000 * ms));
    try testing.expectEqual(@as(?f64, 120), t.tap(1500 * ms));
    try testing.expectEqual(@as(?f64, 120), t.tap(2000 * ms));
    // 4 intervals: 500, 500, 600, 400 → 500 ms average
    _ = t.tap(2600 * ms);
    try testing.expectEqual(@as(?f64, 120), t.tap(3000 * ms));
    // a 5th interval drops the first: 500, 600, 400, 600 = 525 ms → 114.29
    try testing.expectEqual(@as(?f64, 114.29), t.tap(3600 * ms));
    // > 2 s later: starts over
    try testing.expectEqual(@as(?f64, null), t.tap(6000 * ms));
    try testing.expectEqual(@as(?f64, 100), t.tap(6600 * ms));
}

test "capture: a stopped-transport phrase gets its tempo guessed, a power-of-two loop" {
    const gpa = testing.allocator;
    const sr = 48_000.0;
    // 97 BPM eighth notes (beat = 29690.7 frames), 12 notes = 1.5 bars, human jitter (±12 ms)
    const beat = 60.0 / 97.0 * sr;
    var ms: std.ArrayList(CapMsg) = .empty;
    defer ms.deinit(gpa);
    const jit = [_]f64{ 0, 432, -288, 192, -576, 384, 0, -240, 528, -144, 336, -480 };
    for (0..12) |k| {
        const f: i64 = @intFromFloat(1_000_000 + @as(f64, @floatFromInt(k)) * beat / 2 + jit[k]);
        try ms.append(gpa, msg(f, 0, false, true, 60 + @as(u8, @intCast(k % 5)), 100));
        try ms.append(gpa, msg(f + 9000, 0, false, false, 60 + @as(u8, @intCast(k % 5)), 0));
    }
    const ns = try notes(gpa, ms.items);
    defer gpa.free(ns);
    try testing.expectEqual(@as(usize, 12), ns.len);
    const ph = lastPhrase(ns, sr, 8);
    try testing.expectEqual(@as(usize, 12), ph.len);
    var c = try makeClip(gpa, ph, sr, 120, 4, 5 * tpq + 7);
    defer c.deinit(gpa);
    try testing.expect(@abs(c.tempo.? - 97) < 0.3);
    try testing.expectEqual(@as(core.Tick, 4 * tpq), c.start); // the playhead's bar
    try testing.expectEqual(@as(core.Tick, 2 * 4 * tpq), c.length); // 1.5 bars → 2
    try testing.expectEqual(@as(core.Tick, 0), c.notes[0].tick);
    // the 9th note (k = 8) is on beat 5 = bar 2
    try testing.expect(@abs(c.notes[8].tick - 4 * tpq) < tpq / 16);
}

test "capture: with the transport running notes keep song time, whole bars; phrases split at gaps" {
    const gpa = testing.allocator;
    const sr = 48_000.0;
    var ms: std.ArrayList(CapMsg) = .empty;
    defer ms.deinit(gpa);
    // an old phrase (stopped), then 20 s later one against the running transport in bars 3–4
    try ms.append(gpa, msg(0, 0, false, true, 40, 90));
    try ms.append(gpa, msg(1000, 0, false, false, 40, 0));
    const bar = 4 * tpq;
    try ms.append(gpa, msg(960_000, 2 * bar + 100, true, true, 64, 100));
    try ms.append(gpa, msg(970_000, 2 * bar + 400, true, false, 64, 0));
    try ms.append(gpa, msg(1_000_000, 3 * bar + 200, true, true, 67, 64));
    try ms.append(gpa, msg(1_010_000, 3 * bar + 900, true, false, 67, 0));
    const ns = try notes(gpa, ms.items);
    defer gpa.free(ns);
    const ph = lastPhrase(ns, sr, 8);
    try testing.expectEqual(@as(usize, 2), ph.len);
    var c = try makeClip(gpa, ph, sr, 120, 4, 0);
    defer c.deinit(gpa);
    try testing.expectEqual(@as(?f64, null), c.tempo);
    try testing.expectEqual(2 * bar, c.start);
    try testing.expectEqual(2 * bar, c.length);
    try testing.expectEqual(@as(core.Tick, 100), c.notes[0].tick);
    try testing.expectEqual(@as(core.Tick, 300), c.notes[0].length);
    try testing.expectEqual(bar + 200, c.notes[1].tick);
}

test "capture: buffer stays bounded" {
    const gpa = testing.allocator;
    var b: Buffer = .{};
    defer b.deinit(gpa);
    try b.add(gpa, &.{ msg(0, 0, false, true, 60, 1), msg(10, 0, false, false, 60, 0) }, 48_000);
    try b.add(gpa, &.{msg(48_000 * 700, 0, false, true, 61, 1)}, 48_000); // 700 s later: old ones go
    try testing.expectEqual(@as(usize, 1), b.msgs.items.len);
}
