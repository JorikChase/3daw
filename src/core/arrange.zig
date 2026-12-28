//! Live-style arrangement edits (docs/live-workflow.md): split, crop, consolidate (MIDI),
//! delete / insert / duplicate / cut / paste time, duplicate, clear + paste clips, nudge, fades.
//! Clean-room: behaviour from Live 12's manual (Arrangement View, Editing), our own code.
//!
//! Every op is a sequence of ordinary `Command`s applied through `a.apply(cmd)`, which the caller
//! groups into ONE undo step (appcore `applyGrouped`, tests `History.do` with one key). No new
//! command types: the CRDT schema and the collab fuzzers stay as they are, and a peer sees the
//! plain commands. `a.project()` must return the project as it is after the last apply (ids that
//! a `duplicate_clip` created are read back from `Applied.created`).
//!
//! Scope of an op = the main playlist (`lane == none`) of the given tracks: take lanes and
//! Session slots are left alone, as in Live.
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");
/// D151: automation of moved / copied ranges.
pub const auto = @import("arrange_auto.zig");

const Id = P.Id;
const Tick = time.Tick;
const Project = P.Project;
const none = P.none;
const tpq = time.ticks_per_quarter;

pub const Range = struct {
    start: Tick,
    end: Tick,
    pub fn len(r: Range) Tick {
        return r.end - r.start;
    }
    pub fn valid(r: Range) bool {
        return r.end > r.start and r.start >= 0;
    }
};

/// A clip on a main playlist, audio or MIDI, by value (stable while the op runs only through
/// its id).
pub const Span = struct { id: Id, track: usize, start: Tick, end: Tick, midi: bool };

/// Smallest piece a split leaves (shorter pieces are not created).
pub const min_piece: Tick = @divTrunc(tpq, 64);

fn spanOf(p: *const Project, id: Id) ?Span {
    const any = P.findAnyClip(p, id) orelse return null;
    return switch (any) {
        .audio => |l| blk: {
            const c = p.tracks.items[l.track].clips.items[l.clip];
            break :blk .{ .id = id, .track = l.track, .start = c.start, .end = c.start + c.length, .midi = false };
        },
        .midi => |l| blk: {
            const c = p.tracks.items[l.track].midi_clips.items[l.index];
            break :blk .{ .id = id, .track = l.track, .start = c.start, .end = c.start + c.length, .midi = true };
        },
    };
}

/// Main-playlist clips of track `ti` that overlap `r` (half-open), appended to `out`.
pub fn clipsIn(gpa: std.mem.Allocator, p: *const Project, ti: usize, r: Range, out: *std.ArrayList(Span)) !void {
    const t = &p.tracks.items[ti];
    for (t.clips.items) |c| if (c.lane == none and c.start < r.end and c.start + c.length > r.start)
        try out.append(gpa, .{ .id = c.id, .track = ti, .start = c.start, .end = c.start + c.length, .midi = false });
    for (t.midi_clips.items) |c| if (c.lane == none and c.start < r.end and c.start + c.length > r.start)
        try out.append(gpa, .{ .id = c.id, .track = ti, .start = c.start, .end = c.start + c.length, .midi = true });
}

/// Source frame an audio clip plays at `at` (timeline tick inside the clip), through its warp
/// markers when warped (same maths as the UI's left-edge trim).
pub fn frameAt(gpa: std.mem.Allocator, p: *const Project, ti: usize, c: *const P.Clip, at: Tick) u64 {
    const dt = at - c.start;
    const sr = if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
    if (c.warp.on) {
        const key = P.contentKey(c.link, c.id);
        const mti = if (c.link == none) ti else P.homeTrack(p, key) orelse ti;
        if (P.clipMarkers(gpa, &p.tracks.items[mti], key)) |m| {
            defer gpa.free(m);
            if (m.len >= 2) {
                const tau0 = P.warpTickAt(m, @floatFromInt(c.offset));
                return @intFromFloat(@max(0, @round(P.warpFrameAt(m, tau0 + @as(f64, @floatFromInt(dt))))));
            }
        } else |_| {}
    }
    const f = @as(f64, @floatFromInt(c.offset)) + time.tickToSample(dt, p.tempo_bpm, sr);
    return @intFromFloat(@max(0, @round(f)));
}

/// Split clip `id` at timeline tick `at`. Returns the right-hand piece (an independent copy), or
/// null when `at` is not strictly inside the clip. The left piece keeps the fade in, the right
/// piece the fade out (Live: a split adds no fade of its own).
pub fn splitAt(a: anytype, gpa: std.mem.Allocator, id: Id, at: Tick) !?Id {
    const p = a.project();
    const s = spanOf(p, id) orelse return error.NotFound;
    if (at - s.start < min_piece or s.end - at < min_piece) return null;
    if (s.midi) {
        const l = P.findMidiClip(p, id).?;
        const c = p.tracks.items[l.track].midi_clips.items[l.index];
        const right = (try a.apply(.{ .duplicate_clip = .{ .clip = id, .start = c.start, .linked = false } })).created;
        _ = try a.apply(.{ .trim_midi_clip = .{ .clip = right, .start = at, .length = s.end - at, .offset = c.offset + (at - c.start) } });
        _ = try a.apply(.{ .trim_midi_clip = .{ .clip = id, .start = c.start, .length = at - c.start, .offset = c.offset } });
        return right;
    }
    const loc = p.findClip(id).?;
    const c = p.tracks.items[loc.track].clips.items[loc.clip];
    const off = frameAt(gpa, p, loc.track, &c, at);
    const right = (try a.apply(.{ .duplicate_clip = .{ .clip = id, .start = c.start, .linked = false } })).created;
    _ = try a.apply(.{ .trim_clip = .{ .clip = right, .start = at, .length = s.end - at, .offset = off } });
    _ = try a.apply(.{ .trim_clip = .{ .clip = id, .start = c.start, .length = at - c.start, .offset = c.offset } });
    _ = try a.apply(.{ .set_clip_fades = .{ .clip = id, .fade_in = @min(c.fade_in, at - c.start), .fade_out = 0, .shape = c.fade_shape } });
    _ = try a.apply(.{ .set_clip_fades = .{ .clip = right, .fade_in = 0, .fade_out = @min(c.fade_out, s.end - at), .shape = c.fade_shape } });
    return right;
}

/// ⌘E with a time selection: split every clip of `tracks` that crosses an edge of `r`.
/// Without one (`r.start == r.end`): split at that point. Returns how many splits were made.
pub fn split(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !usize {
    var n: usize = 0;
    const edges = [2]Tick{ r.start, r.end };
    for (edges, 0..) |at, k| {
        if (k == 1 and r.end == r.start) break;
        for (tracks) |tid| {
            const ti = a.project().trackIndex(tid) orelse continue;
            var spans: std.ArrayList(Span) = .empty;
            defer spans.deinit(gpa);
            try clipsIn(gpa, a.project(), ti, .{ .start = at, .end = at + 1 }, &spans);
            for (spans.items) |s| if (try splitAt(a, gpa, s.id, at) != null) {
                n += 1;
            };
        }
    }
    return n;
}

/// Split at both edges, then remove every main-playlist clip inside `r` on `tracks`.
pub fn clear(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !void {
    _ = try split(a, gpa, tracks, r);
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, r, &spans);
        for (spans.items) |s| if (s.start >= r.start and s.end <= r.end) try remove(a, s);
    }
}

fn remove(a: anytype, s: Span) !void {
    _ = try a.apply(if (s.midi) .{ .remove_midi_clip = .{ .clip = s.id } } else .{ .remove_clip = .{ .clip = s.id } });
}

fn move(a: anytype, s: Span, track: Id, start: Tick) !void {
    _ = try a.apply(if (s.midi) .{ .move_midi_clip = .{ .clip = s.id, .track = track, .start = start } } else .{ .move_clip = .{ .clip = s.id, .track = track, .start = start } });
}

/// ⌘⇧J crop: keep only the parts of the clips on `tracks` that lie inside `r`.
pub fn crop(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !void {
    _ = try split(a, gpa, tracks, r);
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        // only clips that touch the selection are cropped; their outside pieces go
        try clipsIn(gpa, a.project(), ti, .{ .start = r.start - 1, .end = r.end + 1 }, &spans);
        for (spans.items) |s| if (s.end <= r.start or s.start >= r.end) try remove(a, s);
    }
}

/// Shift everything on `tracks` that starts at or after `at` by `delta` (clips and automation).
fn shiftFrom(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, at: Tick, delta: Tick) !void {
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, .{ .start = at, .end = std.math.maxInt(Tick) / 4 }, &spans);
        // later clips first when moving right, earlier first when moving left (no transient overlap)
        std.mem.sort(Span, spans.items, delta > 0, struct {
            fn lt(desc: bool, x: Span, y: Span) bool {
                return if (desc) x.start > y.start else x.start < y.start;
            }
        }.lt);
        for (spans.items) |s| if (s.start >= at) try move(a, s, tid, s.start + delta);
        try shiftAuto(a, gpa, tid, at, delta);
    }
}

fn shiftAuto(a: anytype, gpa: std.mem.Allocator, tid: Id, at: Tick, delta: Tick) !void {
    const ti = a.project().trackIndex(tid) orelse return;
    var pts: std.ArrayList(P.AutoPoint) = .empty;
    defer pts.deinit(gpa);
    for (a.project().tracks.items[ti].auto_points.items) |pt| if (pt.tick >= at) try pts.append(gpa, pt);
    std.mem.sort(P.AutoPoint, pts.items, delta > 0, struct {
        fn lt(desc: bool, x: P.AutoPoint, y: P.AutoPoint) bool {
            return if (desc) x.tick > y.tick else x.tick < y.tick;
        }
    }.lt);
    for (pts.items) |pt| _ = try a.apply(.{ .move_auto_point = .{ .point = pt.id, .tick = pt.tick + delta, .value = pt.value } });
}

fn clearAuto(a: anytype, gpa: std.mem.Allocator, tid: Id, r: Range) !void {
    const ti = a.project().trackIndex(tid) orelse return;
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    for (a.project().tracks.items[ti].auto_points.items) |pt| if (pt.tick >= r.start and pt.tick < r.end) try ids.append(gpa, pt.id);
    for (ids.items) |id| _ = try a.apply(.{ .remove_auto_point = .{ .point = id } });
}

/// ⌘⇧⌫ delete time: remove `r` from `tracks` and close the gap (clips and automation).
pub fn deleteTime(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !void {
    if (!r.valid()) return error.BadValue;
    try clear(a, gpa, tracks, r);
    for (tracks) |tid| try clearAuto(a, gpa, tid, r);
    try shiftFrom(a, gpa, tracks, r.end, -r.len());
    try blocksRange(a, tracks, r, .delete);
}

/// ⌘I insert silence: open a gap of `r.len()` at `r.start` on `tracks`.
pub fn insertSilence(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !void {
    if (!r.valid()) return error.BadValue;
    _ = try split(a, gpa, tracks, .{ .start = r.start, .end = r.start });
    try shiftFrom(a, gpa, tracks, r.start, r.len());
    try blocksRange(a, tracks, r, .insert);
}

/// Copy the material of `r` on `tracks` to `dst` (independent copies; clips are cut at the
/// range edges first). Automation in the range is copied as well. Destination is not cleared.
fn copyRange(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range, dst: Tick) !void {
    _ = try split(a, gpa, tracks, r);
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, r, &spans);
        for (spans.items) |s| if (s.start >= r.start and s.end <= r.end) {
            _ = try a.apply(.{ .duplicate_clip = .{ .clip = s.id, .start = s.start - r.start + dst, .linked = false } });
        };
        var pts: std.ArrayList(P.AutoPoint) = .empty;
        defer pts.deinit(gpa);
        for (a.project().tracks.items[ti].auto_points.items) |pt| if (pt.tick >= r.start and pt.tick < r.end) try pts.append(gpa, pt);
        for (pts.items) |pt| _ = try a.apply(.{ .add_auto_point = .{ .lane = pt.lane, .tick = pt.tick - r.start + dst, .value = pt.value, .bend = pt.bend } });
    }
    try carryBlocks(a, gpa, tracks, &.{}, r, dst - r.start, true);
}

/// ⌘⇧D duplicate time: insert a copy of `r` right after it, pushing later material right.
pub fn duplicateTime(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !Range {
    if (!r.valid()) return error.BadValue;
    try insertSilence(a, gpa, tracks, .{ .start = r.end, .end = r.end + r.len() });
    try copyRange(a, gpa, tracks, r, r.end);
    return .{ .start = r.end, .end = r.end + r.len() };
}

/// ⌘D on a time selection: a copy of `r` right after it, replacing what was there (Live's
/// arrangement paste overwrites). Returns the copy's range (the new selection).
pub fn duplicateRange(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !Range {
    if (!r.valid()) return error.BadValue;
    const dst: Range = .{ .start = r.end, .end = r.end + r.len() };
    try clear(a, gpa, tracks, dst);
    for (tracks) |tid| try clearAuto(a, gpa, tid, dst); // the copy's automation replaces it too
    try blocksRange(a, tracks, dst, .clear);
    try copyRange(a, gpa, tracks, r, r.end);
    return dst;
}

/// ⌘D on selected clips: copies placed right after the selection's extent, each on its own track.
/// Returns the new clip ids (caller frees).
pub fn duplicateClips(a: anytype, gpa: std.mem.Allocator, clips: []const Id) ![]Id {
    var lo: Tick = std.math.maxInt(Tick);
    var hi: Tick = std.math.minInt(Tick);
    for (clips) |id| if (spanOf(a.project(), id)) |s| {
        lo = @min(lo, s.start);
        hi = @max(hi, s.end);
    };
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    if (hi <= lo) return out.toOwnedSlice(gpa);
    for (clips) |id| if (spanOf(a.project(), id)) |s| {
        const tid = a.project().tracks.items[s.track].id;
        try clear(a, gpa, &.{tid}, .{ .start = s.start + (hi - lo), .end = s.end + (hi - lo) });
        try out.append(gpa, (try a.apply(.{ .duplicate_clip = .{ .clip = id, .start = s.start + (hi - lo), .linked = false } })).created);
    };
    return out.toOwnedSlice(gpa);
}

/// One clip on the clipboard: where it sat relative to the copy origin.
pub const Clipped = struct { clip: Id, track_offset: usize, at: Tick };

/// ⌘V: place copies of `items` (sources must still exist) with the first track at `track` and
/// time 0 at `at`; what they land on is replaced. Returns the new clip ids (caller frees).
pub fn paste(a: anytype, gpa: std.mem.Allocator, items: []const Clipped, track: Id, at: Tick) ![]Id {
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    const t0 = a.project().trackIndex(track) orelse return error.NotFound;
    for (items) |it| {
        const s = spanOf(a.project(), it.clip) orelse continue;
        const ti = t0 + it.track_offset;
        if (ti >= a.project().tracks.items.len) continue;
        const dst = a.project().tracks.items[ti];
        if (dst.role == .main) continue;
        if (s.midi != (dst.kind == .midi)) continue; // audio onto audio, MIDI onto MIDI
        const start = at + it.at;
        try clear(a, gpa, &.{dst.id}, .{ .start = start, .end = start + (s.end - s.start) });
        try out.append(gpa, (try a.apply(.{ .duplicate_clip = .{ .clip = it.clip, .start = start, .track = dst.id, .linked = false } })).created);
    }
    return out.toOwnedSlice(gpa);
}

/// ←/→ nudge: move clips by `delta` (clamped at 0), keeping their tracks.
pub fn nudge(a: anytype, clips: []const Id, delta: Tick) !void {
    for (clips) |id| {
        const s = spanOf(a.project(), id) orelse continue;
        const tid = a.project().tracks.items[s.track].id;
        try move(a, s, tid, @max(0, s.start + delta));
    }
}

/// ⌘⌥F: fades from a time selection — a clip whose start lies in `r` fades in until `r.end`, a
/// clip whose end lies in `r` fades out from `r.start` (two adjacent clips = a crossfade pair).
/// Without a selection (`clips` only): short default fades on those clips.
pub fn makeFades(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range, clips: []const Id) !usize {
    var n: usize = 0;
    if (r.valid()) {
        for (tracks) |tid| {
            const ti = a.project().trackIndex(tid) orelse continue;
            var spans: std.ArrayList(Span) = .empty;
            defer spans.deinit(gpa);
            try clipsIn(gpa, a.project(), ti, r, &spans);
            for (spans.items) |s| if (!s.midi) {
                const loc = a.project().findClip(s.id).?;
                const c = a.project().tracks.items[loc.track].clips.items[loc.clip];
                var fi = c.fade_in;
                var fo = c.fade_out;
                const half = @divTrunc(c.length, 2);
                if (s.start >= r.start and s.start < r.end) fi = @min(r.end - s.start, half);
                if (s.end > r.start and s.end <= r.end) fo = @min(s.end - r.start, half);
                if (fi == c.fade_in and fo == c.fade_out) continue;
                _ = try a.apply(.{ .set_clip_fades = .{ .clip = s.id, .fade_in = fi, .fade_out = fo, .shape = c.fade_shape } });
                n += 1;
            };
        }
        return n;
    }
    for (clips) |id| if (a.project().findClip(id)) |loc| {
        const c = a.project().tracks.items[loc.track].clips.items[loc.clip];
        const d = @min(@divTrunc(tpq, 4), @divTrunc(c.length, 4));
        _ = try a.apply(.{ .set_clip_fades = .{ .clip = id, .fade_in = d, .fade_out = d, .shape = c.fade_shape } });
        n += 1;
    };
    return n;
}

/// ⌘⌥⌫: remove the fades of the given clips (or of every audio clip touching `r`).
pub fn deleteFades(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range, clips: []const Id) !usize {
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    try ids.appendSlice(gpa, clips);
    if (r.valid()) for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, r, &spans);
        for (spans.items) |s| if (!s.midi) try ids.append(gpa, s.id);
    };
    var n: usize = 0;
    for (ids.items) |id| if (a.project().findClip(id)) |loc| {
        const c = a.project().tracks.items[loc.track].clips.items[loc.clip];
        if (c.fade_in == 0 and c.fade_out == 0) continue;
        _ = try a.apply(.{ .set_clip_fades = .{ .clip = id, .fade_in = 0, .fade_out = 0, .shape = c.fade_shape } });
        n += 1;
    };
    return n;
}

/// ⌘J on MIDI: the MIDI clips of each track inside `r` become one clip spanning `r` (their
/// audible notes copied in). Audio consolidation needs a render and is not done here.
/// Returns the number of new clips.
pub fn consolidateMidi(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !usize {
    return consolidate(a, gpa, tracks, r, &.{});
}

/// D173: one track's rendered audio for `consolidate`: `media` holds the clips of `track` over
/// the range (clip gain, fades, warp; before the devices), `offset` frames in.
pub const Rendered = struct { track: Id, media: P.MediaId, frames: u64, offset: u64 = 0 };

/// D173 ⌘J, Live's Consolidate: on every track of `tracks`, the clips in `r` (cut at its edges)
/// become one clip spanning `r`. MIDI: their audible notes merge into it (timeline positions
/// kept). Audio: the track's entry in `audio` (rendered by the shell; tracks without one are left
/// alone) replaces them, gaps included as silence. Returns how many clips were made.
pub fn consolidate(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range, audio: []const Rendered) !usize {
    if (!r.valid()) return error.BadValue;
    var made: usize = 0;
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        if (a.project().tracks.items[ti].kind != .midi) {
            const rd = for (audio) |x| {
                if (x.track == tid) break x;
            } else continue;
            var spans: std.ArrayList(Span) = .empty;
            defer spans.deinit(gpa);
            try clipsIn(gpa, a.project(), ti, r, &spans);
            if (spans.items.len == 0) continue;
            var first = spans.items[0];
            for (spans.items) |sp| if (sp.start < first.start) {
                first = sp;
            };
            const c0 = a.project().tracks.items[ti].clips.items[a.project().findClip(first.id).?.clip];
            const m = a.project().findMedia(rd.media) orelse return error.NotFound;
            // never longer than the rendered file (a frame of rounding)
            const avail = time.sampleToTick(@as(f64, @floatFromInt(rd.frames -| rd.offset)) / m.sample_rate * a.project().sample_rate, a.project().tempo_bpm, a.project().sample_rate);
            try clear(a, gpa, &.{tid}, r);
            _ = try a.apply(.{ .add_clip = .{ .track = tid, .media = rd.media, .start = r.start, .length = @min(r.len(), avail), .offset = rd.offset, .name = c0.name, .color = c0.color } });
            made += 1;
            continue;
        }
        _ = try split(a, gpa, &.{tid}, r);
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, r, &spans);
        var notes: std.ArrayList(P.NewNote) = .empty;
        defer notes.deinit(gpa);
        var name: P.Name = .{};
        var color: ?u32 = null;
        for (spans.items) |s| if (s.midi and s.start >= r.start and s.end <= r.end) {
            const l = P.findMidiClip(a.project(), s.id).?;
            const tr = &a.project().tracks.items[l.track];
            const c = tr.midi_clips.items[l.index];
            if (name.len == 0) {
                name = c.name;
                color = c.color;
            }
            const key = P.contentKey(c.link, c.id);
            const home = &a.project().tracks.items[if (c.link == none) l.track else P.homeTrack(a.project(), key) orelse l.track];
            for (home.notes.items) |nt| if (nt.clip == key and !nt.mute) {
                const on = c.start + nt.tick - c.offset; // timeline position
                if (on < c.start or on >= c.start + c.length) continue;
                try notes.append(gpa, .{ .tick = on - r.start, .length = @min(nt.length, c.start + c.length - on), .key = nt.key, .velocity = nt.velocity });
            };
        };
        if (spans.items.len == 0) continue;
        try clear(a, gpa, &.{tid}, r);
        const nc = (try a.apply(.{ .add_midi_clip = .{ .track = tid, .start = r.start, .length = r.len(), .name = name, .color = color } })).created;
        if (notes.items.len > 0) _ = try a.apply(.{ .add_notes = .{ .clip = nc, .notes = notes.items } });
        made += 1;
    }
    return made;
}

// ------------------------------------------------------------------ clipboard (⌘C / ⌘X / ⌘V)

/// A clip copied by value, so a paste still works after the original was cut or deleted.
/// Audio keeps media, window, gain, fades, warp + markers and gain points; MIDI keeps its notes
/// (pitch, time, length, velocity, mute). `track_offset` / `at` place it relative to the copy
/// origin (first track, selection start).
pub const ClipData = struct {
    midi: bool,
    track_offset: usize,
    at: Tick,
    length: Tick,
    name: P.Name = .{},
    color: u32 = 0,
    // audio
    media: P.MediaId = 0,
    offset: u64 = 0,
    gain_db: f32 = 0,
    fade_in: Tick = 0,
    fade_out: Tick = 0,
    fade_shape: P.FadeShape = .equal_power,
    warp: P.Warp = .{},
    markers: []P.WarpMarker = &.{},
    gain_points: []P.GainPoint = &.{},
    transients: []P.Transient = &.{},
    /// D192: pinned tools and their blocks (block starts count from this piece).
    pinned: []P.Lane = &.{},
    blocks: []P.Block = &.{},
    // MIDI
    midi_offset: Tick = 0,
    notes: []P.NewNote = &.{},
    muted: []bool = &.{},

    pub fn deinit(d: *ClipData, gpa: std.mem.Allocator) void {
        gpa.free(d.markers);
        gpa.free(d.gain_points);
        gpa.free(d.transients);
        gpa.free(d.pinned);
        gpa.free(d.blocks);
        gpa.free(d.notes);
        gpa.free(d.muted);
    }
};

pub fn freeClips(gpa: std.mem.Allocator, items: []ClipData) void {
    for (items) |*d| d.deinit(gpa);
    gpa.free(items);
}

/// Copy clips by value. With a valid `r`: the parts of every main-playlist clip of `tracks` inside
/// `r` (cut at the edges, nothing in the project changes), origin = `r.start`, track offsets
/// counted from `tracks[0]`'s index. Without: the clips `clips`, origin = the earliest start and
/// the topmost track among them. Caller frees with `freeClips`.
pub fn capture(gpa: std.mem.Allocator, p: *const Project, tracks: []const Id, r: Range, clips: []const Id) ![]ClipData {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    var lo: Tick = std.math.maxInt(Tick);
    var top: usize = std.math.maxInt(usize);
    if (r.valid()) {
        for (tracks) |tid| if (p.trackIndex(tid)) |ti| try clipsIn(gpa, p, ti, r, &spans);
        lo = r.start;
        for (tracks) |tid| if (p.trackIndex(tid)) |ti| {
            top = @min(top, ti);
        };
    } else for (clips) |id| if (spanOf(p, id)) |sp| {
        try spans.append(gpa, sp);
        lo = @min(lo, sp.start);
        top = @min(top, sp.track);
    };
    var out: std.ArrayList(ClipData) = .empty;
    errdefer {
        for (out.items) |*d| d.deinit(gpa);
        out.deinit(gpa);
    }
    for (spans.items) |sp| {
        const s0 = if (r.valid()) @max(sp.start, r.start) else sp.start;
        const s1 = if (r.valid()) @min(sp.end, r.end) else sp.end;
        if (s1 - s0 < min_piece) continue;
        var d: ClipData = .{ .midi = sp.midi, .track_offset = sp.track - top, .at = s0 - lo, .length = s1 - s0 };
        if (sp.midi) {
            const l = P.findMidiClip(p, sp.id).?;
            const c = p.tracks.items[l.track].midi_clips.items[l.index];
            d.name = c.name;
            d.color = c.color;
            d.midi_offset = c.offset + (s0 - c.start);
            const key = P.contentKey(c.link, c.id);
            const home = &p.tracks.items[if (c.link == none) l.track else P.homeTrack(p, key) orelse l.track];
            var ns: std.ArrayList(P.NewNote) = .empty;
            defer ns.deinit(gpa);
            var ms: std.ArrayList(bool) = .empty;
            defer ms.deinit(gpa);
            for (home.notes.items) |nt| if (nt.clip == key) {
                try ns.append(gpa, .{ .tick = nt.tick, .length = nt.length, .key = nt.key, .velocity = nt.velocity });
                try ms.append(gpa, nt.mute);
            };
            d.notes = try ns.toOwnedSlice(gpa);
            d.muted = try ms.toOwnedSlice(gpa);
        } else {
            const loc = p.findClip(sp.id).?;
            const c = p.tracks.items[loc.track].clips.items[loc.clip];
            d.name = c.name;
            d.color = c.color;
            d.media = c.media;
            d.offset = frameAt(gpa, p, loc.track, &c, s0);
            d.gain_db = c.gain_db;
            d.fade_in = if (s0 == c.start) c.fade_in else 0;
            d.fade_out = if (s1 == c.start + c.length) c.fade_out else 0;
            d.fade_shape = c.fade_shape;
            d.warp = c.warp;
            const key = P.contentKey(c.link, c.id);
            const home = &p.tracks.items[if (c.link == none) loc.track else P.homeTrack(p, key) orelse loc.track];
            d.markers = try P.clipMarkers(gpa, home, key);
            var gp: std.ArrayList(P.GainPoint) = .empty;
            defer gp.deinit(gpa);
            for (home.gain_points.items) |g| if (g.clip == key) try gp.append(gpa, g);
            d.gain_points = try gp.toOwnedSlice(gpa);
            var tr_: std.ArrayList(P.Transient) = .empty;
            defer tr_.deinit(gpa);
            for (home.transients.items) |m| if (m.clip == key) try tr_.append(gpa, m);
            d.transients = try tr_.toOwnedSlice(gpa);
            const pin = try pinnedOf(gpa, &p.tracks.items[loc.track], c.id, s0 - c.start);
            d.pinned = pin.lanes;
            d.blocks = pin.blocks;
        }
        try out.append(gpa, d);
    }
    return out.toOwnedSlice(gpa);
}

/// Total time span of clipboard items (for clearing the paste destination).
pub fn extent(items: []const ClipData) Tick {
    var hi: Tick = 0;
    for (items) |d| hi = @max(hi, d.at + d.length);
    return hi;
}

/// ⌘V of copied data: first item track = `track`, origin at `at`; what the clips land on is
/// replaced (`span` = length cleared on every destination track, Live's time paste). Clips go
/// only onto tracks of their kind (audio / MIDI); returns the new clip ids (caller frees).
pub fn pasteData(a: anytype, gpa: std.mem.Allocator, items: []const ClipData, track: Id, at: Tick, span: Tick) ![]Id {
    const t0 = a.project().trackIndex(track) orelse return error.NotFound;
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    // clear each destination track once
    var cleared: std.ArrayList(Id) = .empty;
    defer cleared.deinit(gpa);
    for (items) |d| {
        const ti = t0 + d.track_offset;
        if (ti >= a.project().tracks.items.len) continue;
        const dst = a.project().tracks.items[ti];
        if (dst.role == .main or d.midi != (dst.kind == .midi)) continue;
        if (std.mem.indexOfScalar(Id, cleared.items, dst.id) == null) {
            try cleared.append(gpa, dst.id);
            try clear(a, gpa, &.{dst.id}, .{ .start = at, .end = at + @max(span, extent(items)) });
        }
    }
    for (items) |d| {
        const ti = t0 + d.track_offset;
        if (ti >= a.project().tracks.items.len) continue;
        const dst = a.project().tracks.items[ti];
        if (dst.role == .main or d.midi != (dst.kind == .midi)) continue;
        try out.append(gpa, try restore(a, gpa, d, dst.id, at + d.at));
    }
    return out.toOwnedSlice(gpa);
}

/// Re-create one copied clip on `track` at `start`.
pub fn restore(a: anytype, gpa: std.mem.Allocator, d: ClipData, track: Id, start: Tick) !Id {
    if (d.midi) {
        const id = (try a.apply(.{ .add_midi_clip = .{ .track = track, .start = start, .length = d.length, .name = d.name, .color = d.color } })).created;
        if (d.midi_offset != 0) _ = try a.apply(.{ .trim_midi_clip = .{ .clip = id, .start = start, .length = d.length, .offset = d.midi_offset } });
        if (d.notes.len > 0) {
            const first = (try a.apply(.{ .add_notes = .{ .clip = id, .notes = d.notes } })).created;
            var muted: std.ArrayList(Id) = .empty;
            defer muted.deinit(gpa);
            for (d.muted, 0..) |m, k| if (m) try muted.append(gpa, first + @as(Id, @intCast(k)));
            if (muted.items.len > 0) _ = try a.apply(.{ .set_notes_mute = .{ .notes = muted.items, .on = true } });
        }
        return id;
    }
    const id = (try a.apply(.{ .add_clip = .{ .track = track, .media = d.media, .start = start, .length = d.length, .offset = d.offset, .name = d.name, .color = d.color } })).created;
    if (d.gain_db != 0) _ = try a.apply(.{ .set_clip_gain = .{ .clip = id, .db = d.gain_db } });
    if (d.fade_in != 0 or d.fade_out != 0 or d.fade_shape != .equal_power) _ = try a.apply(.{ .set_clip_fades = .{ .clip = id, .fade_in = d.fade_in, .fade_out = d.fade_out, .shape = d.fade_shape } });
    if (d.warp.on) {
        for (d.markers) |m| _ = try a.apply(.{ .add_warp_marker = .{ .clip = id, .frame = m.frame, .tick = m.tick } });
        _ = try a.apply(.{ .set_clip_warp = .{ .clip = id, .on = true, .mode = d.warp.mode } });
    }
    if (d.warp.transpose != 0 or d.warp.detune != 0) _ = try a.apply(.{ .set_clip_pitch = .{ .clip = id, .transpose = d.warp.transpose, .detune = d.warp.detune } });
    if (d.warp.preserve != .transients or d.warp.transient_loop != .back_forth or d.warp.transient_env != 100) _ = try a.apply(.{ .set_clip_beats = .{ .clip = id, .preserve = d.warp.preserve, .loop = d.warp.transient_loop, .envelope = d.warp.transient_env } });
    for (d.gain_points) |g| _ = try a.apply(.{ .add_gain_point = .{ .clip = id, .frame = g.frame, .db = g.db } });
    for (d.transients) |m| _ = try a.apply(.{ .add_transient = .{ .clip = id, .frame = m.frame, .on = m.on } });
    try pinTo(a, track, id, d.pinned, d.blocks);
    return id;
}

/// D192: the tools pinned to clip `clip` and their blocks, by value; block starts count from
/// `skip` ticks into the clip.
fn pinnedOf(gpa: std.mem.Allocator, t: *const P.Track, clip: Id, skip: Tick) !struct { lanes: []P.Lane, blocks: []P.Block } {
    var ls: std.ArrayList(P.Lane) = .empty;
    defer ls.deinit(gpa);
    var bs: std.ArrayList(P.Block) = .empty;
    defer bs.deinit(gpa);
    for (t.lanes.items) |l| if (l.clip == clip) {
        try ls.append(gpa, l);
        for (t.blocks.items) |b| if (b.lane == l.id) {
            try bs.append(gpa, b);
            bs.items[bs.items.len - 1].start -= skip;
        };
    };
    const lanes = try ls.toOwnedSlice(gpa);
    errdefer gpa.free(lanes);
    return .{ .lanes = lanes, .blocks = try bs.toOwnedSlice(gpa) };
}

/// Pin copies of `lanes` and their `blocks` to clip `clip` on `track`.
fn pinTo(a: anytype, track: Id, clip: Id, lanes: []const P.Lane, blocks: []const P.Block) !void {
    for (lanes) |l| {
        const n = (try a.apply(.{ .add_shaper_lane = .{ .track = track, .clip = clip, .target = l.shape.target } })).created;
        var sh = l.shape;
        if (sh.input != none and !a.project().isCurveInput(sh.input)) sh.input = none; // its source is gone
        _ = try a.apply(.{ .set_shape = .{ .target = n, .shape = sh } });
        for (blocks) |b| if (b.lane == l.id) {
            const id = (try a.apply(.{ .add_block = .{ .lane = n, .start = b.start, .length = b.length, .loop = b.loop, .offset = b.offset, .shape = b.shape } })).created;
            if (b.own) _ = try a.apply(.{ .set_block_shape = .{ .block = id, .shape = b.shape, .own = true } });
            if (!b.on) _ = try a.apply(.{ .set_block_on = .{ .block = id, .on = false } });
        };
        _ = try a.apply(.{ .set_lane_on = .{ .lane = n, .on = l.on } });
    }
}

/// D192: `op` on the timeline blocks of every track of `tracks` over `r`.
fn blocksRange(a: anytype, tracks: []const Id, r: Range, op: P.blocks.RangeOp) !void {
    if (!r.valid()) return;
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        if (a.project().tracks.items[ti].blocks.items.len == 0) continue; // no empty commands
        _ = try a.apply(.{ .blocks_range = .{ .track = tid, .start = r.start, .end = r.end, .op = op } });
    }
}

/// D151 for blocks: carry the blocks inside `r` along by `delta`, onto `to` when given.
fn carryBlocks(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, to: []const Id, r: Range, delta: Tick, copy: bool) !void {
    _ = gpa;
    // moving several tracks onto each other: the order that never overwrites unread blocks
    const down = to.len > 0 and (a.project().trackIndex(to[0]) orelse 0) > (a.project().trackIndex(tracks[0]) orelse 0);
    for (0..tracks.len) |i| {
        const k = if (down) tracks.len - 1 - i else i;
        const ti = a.project().trackIndex(tracks[k]) orelse continue;
        if (a.project().tracks.items[ti].blocks.items.len == 0) continue;
        _ = try a.apply(.{ .blocks_range = .{ .track = tracks[k], .start = r.start, .end = r.end, .op = if (copy) .copy else .move, .delta = delta, .to = if (to.len > 0) to[k] else none } });
    }
}

// ------------------------------------------------------------------ reverse (R)

/// R: replace audio clip `id` by the same window of `media`, the clip's sample reversed
/// (`frames` long; rendered by the shell). Position, length, lane, gain and pitch stay; fades
/// swap ends; warp markers and gain points are mirrored. Returns the new clip.
pub fn reverseClip(a: anytype, gpa: std.mem.Allocator, id: Id, media: P.MediaId, frames: u64) !Id {
    const p = a.project();
    const loc = p.findClip(id) orelse return error.NotFound;
    const c = p.tracks.items[loc.track].clips.items[loc.clip];
    const tid = p.tracks.items[loc.track].id;
    const F: i64 = @intCast(frames);
    const end_f: i64 = @intCast(frameAt(gpa, p, loc.track, &c, c.start + c.length));
    const off: u64 = @intCast(std.math.clamp(F - end_f, 0, F));
    const key = P.contentKey(c.link, c.id);
    const home = &p.tracks.items[if (c.link == none) loc.track else P.homeTrack(p, key) orelse loc.track];
    const markers = try P.clipMarkers(gpa, home, key);
    defer gpa.free(markers);
    var gps: std.ArrayList(P.GainPoint) = .empty;
    defer gps.deinit(gpa);
    for (home.gain_points.items) |g| if (g.clip == key) try gps.append(gpa, g);
    var trs: std.ArrayList(P.Transient) = .empty;
    defer trs.deinit(gpa);
    for (home.transients.items) |m| if (m.clip == key) try trs.append(gpa, m);

    const n = (try a.apply(.{ .add_clip = .{ .track = tid, .media = media, .start = c.start, .length = c.length, .offset = off, .name = c.name, .color = c.color } })).created;
    if (c.gain_db != 0) _ = try a.apply(.{ .set_clip_gain = .{ .clip = n, .db = c.gain_db } });
    if (c.fade_in != 0 or c.fade_out != 0) _ = try a.apply(.{ .set_clip_fades = .{ .clip = n, .fade_in = c.fade_out, .fade_out = c.fade_in, .shape = c.fade_shape } });
    if (c.warp.on and markers.len >= 2) {
        const t_end = P.warpTickAt(markers, @floatFromInt(F)); // the mirror axis in content ticks
        for (markers) |m| _ = try a.apply(.{ .add_warp_marker = .{ .clip = n, .frame = F - m.frame, .tick = @intFromFloat(@round(t_end - @as(f64, @floatFromInt(m.tick)))) } });
        _ = try a.apply(.{ .set_clip_warp = .{ .clip = n, .on = true, .mode = c.warp.mode } });
    }
    if (c.warp.transpose != 0 or c.warp.detune != 0) _ = try a.apply(.{ .set_clip_pitch = .{ .clip = n, .transpose = c.warp.transpose, .detune = c.warp.detune } });
    if (c.warp.preserve != .transients or c.warp.transient_loop != .back_forth or c.warp.transient_env != 100) _ = try a.apply(.{ .set_clip_beats = .{ .clip = n, .preserve = c.warp.preserve, .loop = c.warp.transient_loop, .envelope = c.warp.transient_env } });
    for (gps.items) |g| _ = try a.apply(.{ .add_gain_point = .{ .clip = n, .frame = F - g.frame, .db = g.db } });
    for (trs.items) |m| if (F - m.frame >= 0) {
        _ = try a.apply(.{ .add_transient = .{ .clip = n, .frame = F - m.frame, .on = m.on } });
    };
    if (c.lane != none) _ = try a.apply(.{ .set_clip_lane = .{ .clip = n, .lane = c.lane } });
    // D192: the sample turns around, its pinned tools keep their place and rhythm
    const pin = try pinnedOf(gpa, &a.project().tracks.items[a.project().findClip(id).?.track], id, 0);
    defer gpa.free(pin.lanes);
    defer gpa.free(pin.blocks);
    try pinTo(a, tid, n, pin.lanes, pin.blocks);
    _ = try a.apply(.{ .remove_clip = .{ .clip = id } });
    return n;
}

// ------------------------------------------------------------------ D118: move, stretch

fn has(ids: []const Id, id: Id) bool {
    return std.mem.indexOfScalar(Id, ids, id) != null;
}

/// Make room for moved material: on track `tid`, the main-playlist clips not in `keep` are cut
/// at the edges of `r` and their parts inside it removed (Live: material dropped onto clips
/// replaces what it covers).
fn clearExcept(a: anytype, gpa: std.mem.Allocator, tid: Id, r: Range, keep: []const Id) !void {
    if (!r.valid()) return;
    for ([2]Tick{ r.start, r.end }) |at| {
        const ti = a.project().trackIndex(tid) orelse return;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, .{ .start = at, .end = at + 1 }, &spans);
        for (spans.items) |s| if (!has(keep, s.id)) {
            _ = try splitAt(a, gpa, s.id, at);
        };
    }
    const ti = a.project().trackIndex(tid) orelse return;
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    try clipsIn(gpa, a.project(), ti, r, &spans);
    for (spans.items) |s| if (!has(keep, s.id) and s.start >= r.start and s.end <= r.end) try remove(a, s);
}

/// Move the pieces `ids` (each currently on a track of `tracks`) by `delta` and onto the
/// matching track of `to` (same index; `to` empty = same tracks), replacing what they land on.
fn movePieces(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, to: []const Id, ids: []const Id, delta: Tick) !void {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    for (ids) |id| if (spanOf(a.project(), id)) |s| try spans.append(gpa, s);
    // destination track of each piece
    const dsts = try gpa.alloc(Id, spans.items.len);
    defer gpa.free(dsts);
    for (spans.items, 0..) |s, k| {
        const tid = a.project().tracks.items[s.track].id;
        dsts[k] = tid;
        if (to.len == tracks.len) if (std.mem.indexOfScalar(Id, tracks, tid)) |j| {
            dsts[k] = to[j];
        };
        const di = a.project().trackIndex(dsts[k]) orelse return error.NotFound;
        const dt = a.project().tracks.items[di];
        if (dt.role == .main or s.midi != (dt.kind == .midi)) return error.BadValue; // audio onto audio, MIDI onto MIDI
    }
    for (spans.items, 0..) |s, k| try clearExcept(a, gpa, dsts[k], .{ .start = s.start + delta, .end = s.end + delta }, ids);
    // later pieces first when moving right, earlier first when moving left
    const order = try gpa.alloc(usize, spans.items.len);
    defer gpa.free(order);
    for (order, 0..) |*o, k| o.* = k;
    const Ctx = struct { s: []const Span, right: bool };
    std.mem.sort(usize, order, Ctx{ .s = spans.items, .right = delta > 0 }, struct {
        fn lt(c: Ctx, x: usize, y: usize) bool {
            return if (c.right) c.s[x].start > c.s[y].start else c.s[x].start < c.s[y].start;
        }
    }.lt);
    for (order) |k| {
        const s = spanOf(a.project(), spans.items[k].id) orelse continue;
        try move(a, s, dsts[k], s.start + delta);
    }
}

/// D118 ←/→/↑/↓ with a time selection (Live 12 manual §6.9 "you can nudge a selection of
/// material using the left and right arrow keys"; §42.26.1 Move Clips with Arrow Keys): the clips
/// of `tracks` are cut at the edges of `r`, the parts inside move by `delta` and onto `to`
/// (the track each source track moves to; empty = the same tracks), replacing only what they
/// cover (D152/D153: empty space in the range erases nothing). D151: the automation inside `r`
/// is cut at its edges and moves with it, onto the target tracks' same parameters
/// (`arrange_auto.zig`). Returns the moved range.
pub fn moveRange(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, to: []const Id, r: Range, delta_in: Tick) !Range {
    if (!r.valid()) return error.BadValue;
    const delta = @max(delta_in, -r.start); // the song starts at 0
    const across = to.len == tracks.len and !std.mem.eql(Id, to, tracks);
    if (delta == 0 and !across) return r;
    _ = try split(a, gpa, tracks, r);
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, r, &spans);
        for (spans.items) |s| if (s.start >= r.start and s.end <= r.end) try ids.append(gpa, s.id);
    }
    const dst: Range = .{ .start = r.start + delta, .end = r.end + delta };
    // D153: only what the moved pieces cover is replaced; empty space in the range erases nothing
    try movePieces(a, gpa, tracks, if (across) to else &.{}, ids.items, delta);
    _ = try auto.moveRange(a, gpa, tracks, if (across) to else &.{}, .{ .start = r.start, .end = r.end }, delta, false);
    try carryBlocks(a, gpa, tracks, if (across) to else &.{}, r, delta, false);
    return dst;
}

/// D118 arrows on selected clips: move `clips` by `delta` (clamped so the earliest stays ≥ 0)
/// and onto `to` (per source track in `tracks`; empty = same tracks), replacing what they land
/// on, keeping their ids.
pub fn moveClips(a: anytype, gpa: std.mem.Allocator, clips: []const Id, tracks: []const Id, to: []const Id, delta_in: Tick) !Tick {
    var lo: Tick = std.math.maxInt(Tick);
    for (clips) |id| if (spanOf(a.project(), id)) |s| {
        lo = @min(lo, s.start);
    };
    if (lo == std.math.maxInt(Tick)) return 0;
    const delta = @max(delta_in, -lo);
    try movePieces(a, gpa, tracks, to, clips, delta);
    return delta;
}

/// A newly recorded arrangement take wins, as in Live: recording over existing clips replaces
/// the parts the take covers (the uncovered sides stay as their own clips), the same rule as a
/// dropped clip (D152). Click-through test 2026-12-18: before, the take was laid on top and the
/// covered clip kept playing under it. Call it with the take's new clip id, in the take's step.
pub fn landTake(a: anytype, gpa: std.mem.Allocator, clip: Id) !void {
    const s = spanOf(a.project(), clip) orelse return;
    try clearExcept(a, gpa, a.project().tracks.items[s.track].id, .{ .start = s.start, .end = s.end }, &.{clip});
}

/// Destination track of each span: its own, or the matching entry of `to` (per source track in
/// `tracks`). Audio goes only onto audio tracks, MIDI only onto MIDI tracks (else BadValue).
fn destTracks(a: anytype, gpa: std.mem.Allocator, spans: []const Span, tracks: []const Id, to: []const Id) ![]Id {
    const dsts = try gpa.alloc(Id, spans.len);
    errdefer gpa.free(dsts);
    for (spans, 0..) |s, k| {
        const tid = a.project().tracks.items[s.track].id;
        dsts[k] = tid;
        if (to.len == tracks.len) if (std.mem.indexOfScalar(Id, tracks, tid)) |j| {
            dsts[k] = to[j];
        };
        const di = a.project().trackIndex(dsts[k]) orelse return error.NotFound;
        const dt = a.project().tracks.items[di];
        if (dt.role == .main or s.midi != (dt.kind == .midi)) return error.BadValue;
    }
    return dsts;
}

/// ⌥-drag of selected clips (Live 12: holding Alt/Option while dragging copies): copies of
/// `clips` land `delta` later (clamped so the earliest stays ≥ 0) and on `to` (per source track
/// in `tracks`; empty = the same tracks). The originals stay; what the copies land on is
/// replaced, the originals' covered parts included. Returns the new clip ids (caller frees).
pub fn copyClipsTo(a: anytype, gpa: std.mem.Allocator, clips: []const Id, tracks: []const Id, to: []const Id, delta_in: Tick) ![]Id {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(gpa);
    var lo: Tick = std.math.maxInt(Tick);
    for (clips) |id| if (spanOf(a.project(), id)) |s| {
        try spans.append(gpa, s);
        lo = @min(lo, s.start);
    };
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    if (spans.items.len == 0) return out.toOwnedSlice(gpa);
    const delta = @max(delta_in, -lo);
    const dsts = try destTracks(a, gpa, spans.items, tracks, to);
    defer gpa.free(dsts);
    for (spans.items, 0..) |s, k| try out.append(gpa, (try a.apply(.{ .duplicate_clip = .{ .clip = s.id, .start = s.start + delta, .track = dsts[k], .linked = false } })).created);
    for (spans.items, 0..) |s, k| try clearExcept(a, gpa, dsts[k], .{ .start = s.start + delta, .end = s.end + delta }, out.items);
    return out.toOwnedSlice(gpa);
}

/// ⌥-drag of a time selection: the material of `tracks` inside `r` (clip parts, cut at its edges
/// by value: the originals are not touched) is copied `delta` later and onto `to` (per track;
/// empty = the same tracks), replacing only what the copies cover (D153); the automation inside
/// `r` is copied too (D151, cut at the edges, onto the target tracks' same parameters). A copy
/// onto itself does nothing. Returns the copy's range.
pub fn copyRangeTo(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, to: []const Id, r: Range, delta_in: Tick) !Range {
    if (!r.valid()) return error.BadValue;
    const delta = @max(delta_in, -r.start);
    const across = to.len == tracks.len and !std.mem.eql(Id, to, tracks);
    if (delta == 0 and !across) return r;
    const dst: Range = .{ .start = r.start + delta, .end = r.end + delta };
    // everything is read before anything is written: the destination may overlap the source
    const data = try gpa.alloc([]ClipData, tracks.len);
    defer gpa.free(data);
    var n_data: usize = 0;
    defer for (data[0..n_data]) |d| freeClips(gpa, d);
    for (tracks, 0..) |tid, k| {
        data[k] = try capture(gpa, a.project(), &.{tid}, r, &.{});
        n_data += 1;
        const dt = if (across) to[k] else tid;
        const di = a.project().trackIndex(dt) orelse return error.NotFound;
        const dtr = a.project().tracks.items[di];
        for (data[k]) |d| if (dtr.role == .main or d.midi != (dtr.kind == .midi)) return error.BadValue;
    }
    // D151 (read before the clips change): the automation inside the range is copied too
    _ = try auto.moveRange(a, gpa, tracks, if (across) to else &.{}, .{ .start = r.start, .end = r.end }, delta, true);
    try carryBlocks(a, gpa, tracks, if (across) to else &.{}, r, delta, true);
    for (tracks, 0..) |tid, k| {
        const dt = if (across) to[k] else tid;
        // D153: a copy replaces only what its clips cover
        for (data[k]) |d| {
            try clearExcept(a, gpa, dt, .{ .start = dst.start + d.at, .end = dst.start + d.at + d.length }, &.{});
            _ = try restore(a, gpa, d, dt, dst.start + d.at);
        }
    }
    return dst;
}

/// Main-playlist audio clips of `tracks` lying wholly inside `r` (after a split at its edges
/// these are the selected parts). `midi` is set when a MIDI clip overlaps `r`. Caller frees.
pub fn audioInside(gpa: std.mem.Allocator, p: *const Project, tracks: []const Id, r: Range, midi: *bool) ![]Id {
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    midi.* = false;
    for (tracks) |tid| {
        const ti = p.trackIndex(tid) orelse continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, p, ti, r, &spans);
        for (spans.items) |s| {
            if (s.midi) midi.* = true else if (s.start >= r.start and s.end <= r.end) try out.append(gpa, s.id);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// D118 Shift-drag at a clip edge (Live 12 manual §42.16 "Stretch Warped Clip"): `clips` keep
/// their order and proportions while their joint span `from` becomes `to`. Audio clips are
/// warped (Warp switches on if it was off, keeping the sound as it is) and their warp markers
/// scaled, so the material plays faster or slower; MIDI clips scale their notes, start marker
/// and loop. Fades scale with the clip. Returns how many clips changed.
pub fn stretch(a: anytype, gpa: std.mem.Allocator, clips: []const Id, from: Range, to: Range) !usize {
    if (!from.valid() or !to.valid()) return error.BadValue;
    const k = @as(f64, @floatFromInt(to.len())) / @as(f64, @floatFromInt(from.len()));
    if (k == 1 and to.start == from.start) return 0;
    const map = struct {
        fn at(fr: Range, tr: Range, t: Tick) Tick {
            const u = @as(f64, @floatFromInt(t - fr.start)) / @as(f64, @floatFromInt(fr.len()));
            return tr.start + @as(Tick, @intFromFloat(@round(u * @as(f64, @floatFromInt(tr.len())))));
        }
    };
    var n: usize = 0;
    var keys: std.ArrayList(Id) = .empty; // content (markers / notes) scaled once per link
    defer keys.deinit(gpa);
    for (clips) |id| {
        const s = spanOf(a.project(), id) orelse continue;
        const ns = map.at(from, to, s.start);
        const ne = @max(ns + min_piece, map.at(from, to, s.end));
        if (s.midi) try stretchMidi(a, gpa, id, ns, ne - ns, k, &keys) else try stretchAudio(a, gpa, id, ns, ne - ns, k, &keys);
        n += 1;
    }
    return n;
}

fn scaleT(t: anytype, k: f64) @TypeOf(t) {
    return @intFromFloat(@round(@as(f64, @floatFromInt(t)) * k));
}

fn stretchAudio(a: anytype, gpa: std.mem.Allocator, id: Id, start: Tick, length: Tick, k: f64, keys: *std.ArrayList(Id)) !void {
    var loc = a.project().findClip(id) orelse return error.NotFound;
    var c = a.project().tracks.items[loc.track].clips.items[loc.clip];
    if (!c.warp.on) {
        const was = c.loop;
        _ = try a.apply(.{ .set_clip_warp = .{ .clip = id, .on = true, .mode = c.warp.mode } });
        loc = a.project().findClip(id).?;
        c = a.project().tracks.items[loc.track].clips.items[loc.clip];
        // warping keeps the clip as it was otherwise: no loop it did not have
        if (!was.on and c.loop.on) _ = try a.apply(.{ .set_clip_loop = .{ .clip = id, .on = false, .start = c.loop.start, .end = c.loop.end } });
    }
    const key = P.contentKey(c.link, c.id);
    if (!has(keys.items, key)) {
        try keys.append(gpa, key);
        const home = &a.project().tracks.items[if (c.link == none) loc.track else P.homeTrack(a.project(), key) orelse loc.track];
        const ms = try P.clipMarkers(gpa, home, key);
        defer gpa.free(ms);
        // content time scales about beat 0 of the media: frame → tick·k
        for (ms) |m| _ = try a.apply(.{ .remove_warp_marker = .{ .marker = m.id } });
        var last: ?Tick = null;
        for (ms) |m| {
            const t = scaleT(m.tick, k);
            if (last != null and t <= last.?) continue;
            last = t;
            _ = try a.apply(.{ .add_warp_marker = .{ .clip = id, .frame = m.frame, .tick = t } });
        }
    }
    _ = try a.apply(.{ .trim_clip = .{ .clip = id, .start = start, .length = length, .offset = c.offset } });
    if (c.fade_in != 0 or c.fade_out != 0) {
        const fi = @min(scaleT(c.fade_in, k), length);
        _ = try a.apply(.{ .set_clip_fades = .{ .clip = id, .fade_in = fi, .fade_out = @min(scaleT(c.fade_out, k), length - fi), .shape = c.fade_shape } });
    }
    // D192: pinned blocks stretch with the audio they sit on
    const pin = try pinnedOf(gpa, &a.project().tracks.items[loc.track], id, 0);
    defer gpa.free(pin.lanes);
    defer gpa.free(pin.blocks);
    std.mem.sort(P.Block, pin.blocks, {}, P.blocks.before);
    for (0..pin.blocks.len) |i| { // the far one first when growing, so none cuts the next
        const b = pin.blocks[if (k > 1) pin.blocks.len - 1 - i else i];
        const s0 = scaleT(b.start, k);
        const len = @max(P.blocks.min_len, scaleT(b.start + b.length, k) - s0);
        _ = try a.apply(.{ .set_block = .{ .block = b.id, .start = s0, .length = len, .loop = @max(P.blocks.min_len, scaleT(b.loop, k)), .offset = scaleT(b.offset, k) } });
    }
}

fn stretchMidi(a: anytype, gpa: std.mem.Allocator, id: Id, start: Tick, length: Tick, k: f64, keys: *std.ArrayList(Id)) !void {
    const l = P.findMidiClip(a.project(), id) orelse return error.NotFound;
    const c = a.project().tracks.items[l.track].midi_clips.items[l.index];
    const key = P.contentKey(c.link, c.id);
    if (!has(keys.items, key)) {
        try keys.append(gpa, key);
        const home = &a.project().tracks.items[if (c.link == none) l.track else P.homeTrack(a.project(), key) orelse l.track];
        var edits: std.ArrayList(P.NoteEdit) = .empty;
        defer edits.deinit(gpa);
        for (home.notes.items) |nt| if (nt.clip == key) try edits.append(gpa, .{ .note = nt.id, .tick = scaleT(nt.tick, k), .length = @max(1, scaleT(nt.length, k)), .key = nt.key, .velocity = nt.velocity });
        if (edits.items.len > 0) _ = try a.apply(.{ .edit_notes = .{ .edits = edits.items } });
    }
    _ = try a.apply(.{ .trim_midi_clip = .{ .clip = id, .start = start, .length = length, .offset = scaleT(c.offset, k) } });
    const lp = c.loop; // as it was: trim_midi_clip moved it with the start marker
    if (lp.on) {
        const s0 = scaleT(lp.start, k);
        _ = try a.apply(.{ .set_clip_loop = .{ .clip = id, .on = true, .start = s0, .end = @max(s0 + 1, scaleT(lp.end, k)) } });
    }
}

// ------------------------------------------------------------------ one entry point

pub const Op = enum {
    /// ⌘E: split at the range edges (or at `range.start` when the range is empty).
    split,
    /// ⌘⇧J: keep only the parts inside the range.
    crop,
    /// ⌫ on a time selection: remove the material inside the range (the gap stays).
    clear,
    /// ⌘⇧⌫: remove the range and close the gap.
    delete_time,
    /// ⌘I: open a gap of the range's length at its start.
    insert_silence,
    /// ⌘⇧D: copy the range after itself, pushing later material right.
    duplicate_time,
    /// ⌘D: a time range → its copy after it (overwrites); else `clips` → copies after them.
    duplicate,
    /// ⌘V of `data` (copied clips) at `track` / `at`; `span` = time length to clear.
    paste,
    /// MCP copy+paste in one call: the range of `tracks` → `track` / `at`.
    paste_range,
    /// ←/→: move `clips` by `delta`.
    nudge,
    /// ⌘⌥F / ⌘⌥⌫.
    fades,
    delete_fades,
    /// ⌘J (MIDI clips; audio needs a render).
    consolidate,
    /// ⌘0: toggle the MIDI clips in the range (split at its edges first) or `clips` on/off.
    /// Audio clips have no activator yet; they are left as they are.
    deactivate,
    /// ⌘⇧M: an empty MIDI clip over the range on every MIDI track of `tracks` with room there.
    insert_midi_clip,
    /// D118 arrows: a valid `range` moves the material of `tracks` inside it (cut at its edges)
    /// by `delta` and onto `to` (one destination per track; empty = same tracks); else `clips`
    /// move (their source tracks in `tracks`, destinations in `to`). What they land on goes.
    move,
    /// ⌥-drag (Live: Alt/Option while dragging copies): as `.move`, but copies land there and
    /// the originals stay. The history step is named "duplicate clips".
    copy,
    /// D118 Shift-drag at a clip edge: `clips` spanning `range` are stretched (warped) to span
    /// `at` .. `at + span`.
    stretch,
};

pub const Request = struct {
    op: Op,
    tracks: []const Id = &.{},
    range: Range = .{ .start = 0, .end = 0 },
    clips: []const Id = &.{},
    delta: Tick = 0,
    track: Id = none,
    at: Tick = 0,
    span: Tick = 0,
    data: []const ClipData = &.{},
    /// `.move`: destination track of each of `tracks` (same length), or empty.
    to: []const Id = &.{},
    /// Non-zero: the undo-step key to use (a drag that already made a step folds into it).
    group: u64 = 0,
    /// `.move` / `.copy`: onto new tracks (one per source track, its kind, before the returns),
    /// as when material is dropped on the empty space below the last track (Live). `to` is
    /// ignored then.
    new_tracks: bool = false,
};

/// The name of the history step an op makes, when it differs from its first command's.
pub fn stepLabel(op: Op) ?[]const u8 {
    return switch (op) {
        .copy => "duplicate_clips",
        .consolidate => "consolidate",
        else => null,
    };
}

pub const Outcome = struct {
    /// Splits made, clips created, fades changed … (op-dependent count).
    count: usize = 0,
    /// The range to select afterwards (Live moves the selection onto a duplicate).
    range: ?Range = null,
    /// `.move` of clips: the distance they actually moved (clamped at the song start).
    delta: Tick = 0,
};

pub fn run(a: anytype, gpa: std.mem.Allocator, r: Request) !Outcome {
    switch (r.op) {
        .split => return .{ .count = try split(a, gpa, r.tracks, r.range) },
        .crop => {
            try crop(a, gpa, r.tracks, r.range);
            return .{ .range = r.range };
        },
        .clear => {
            if (r.range.valid()) {
                try clear(a, gpa, r.tracks, r.range);
                for (r.tracks) |tid| try clearAuto(a, gpa, tid, r.range);
                try blocksRange(a, r.tracks, r.range, .clear);
            }
            for (r.clips) |id| if (spanOf(a.project(), id)) |sp| try remove(a, sp);
            return .{};
        },
        .delete_time => {
            try deleteTime(a, gpa, r.tracks, r.range);
            return .{ .range = .{ .start = r.range.start, .end = r.range.start } };
        },
        .insert_silence => {
            try insertSilence(a, gpa, r.tracks, r.range);
            return .{ .range = r.range };
        },
        .duplicate_time => return .{ .range = try duplicateTime(a, gpa, r.tracks, r.range) },
        .duplicate => {
            if (r.range.valid()) return .{ .range = try duplicateRange(a, gpa, r.tracks, r.range) };
            const ids = try duplicateClips(a, gpa, r.clips);
            defer gpa.free(ids);
            return .{ .count = ids.len };
        },
        .paste => {
            const ids = try pasteData(a, gpa, r.data, r.track, r.at, r.span);
            defer gpa.free(ids);
            return .{ .count = ids.len, .range = .{ .start = r.at, .end = r.at + @max(r.span, extent(r.data)) } };
        },
        .paste_range => {
            const data = try capture(gpa, a.project(), r.tracks, r.range, r.clips);
            defer freeClips(gpa, data);
            const span = if (r.range.valid()) r.range.len() else extent(data);
            const ids = try pasteData(a, gpa, data, r.track, r.at, span);
            defer gpa.free(ids);
            return .{ .count = ids.len, .range = .{ .start = r.at, .end = r.at + span } };
        },
        .nudge => {
            try nudge(a, r.clips, r.delta);
            return .{ .count = r.clips.len };
        },
        .fades => return .{ .count = try makeFades(a, gpa, r.tracks, r.range, r.clips) },
        .delete_fades => return .{ .count = try deleteFades(a, gpa, r.tracks, r.range, r.clips) },
        .consolidate => return .{ .count = try consolidateMidi(a, gpa, r.tracks, r.range), .range = r.range },
        .deactivate => return .{ .count = try deactivate(a, gpa, r.tracks, r.range, r.clips), .range = if (r.range.valid()) r.range else null },
        .insert_midi_clip => return .{ .count = try insertMidiClips(a, gpa, r.tracks, r.range), .range = r.range },
        .move, .copy => {
            const made = if (r.new_tracks) try newTracks(a, gpa, r.tracks) else null;
            defer if (made) |m| gpa.free(m);
            const to = made orelse r.to;
            if (r.op == .move) {
                if (r.range.valid()) return .{ .range = try moveRange(a, gpa, r.tracks, to, r.range, r.delta) };
                const d = try moveClips(a, gpa, r.clips, r.tracks, to, r.delta);
                return .{ .count = r.clips.len, .delta = d };
            }
            if (r.range.valid()) return .{ .range = try copyRangeTo(a, gpa, r.tracks, to, r.range, r.delta) };
            const ids = try copyClipsTo(a, gpa, r.clips, r.tracks, to, r.delta);
            defer gpa.free(ids);
            return .{ .count = ids.len };
        },
        .stretch => return .{ .count = try stretch(a, gpa, r.clips, r.range, .{ .start = r.at, .end = r.at + r.span }), .range = .{ .start = r.at, .end = r.at + r.span } },
    }
}

/// D154 / draft B.16: material dropped below the last track lands on new tracks, one per source
/// track, of its kind (audio / MIDI), added after the last ordinary track (before the returns
/// and Main, where Live adds tracks). Returns their ids in `tracks` order (caller frees).
pub fn newTracks(a: anytype, gpa: std.mem.Allocator, tracks: []const Id) ![]Id {
    const out = try gpa.alloc(Id, tracks.len);
    errdefer gpa.free(out);
    for (tracks, 0..) |tid, k| {
        const p = a.project();
        const ti = p.trackIndex(tid) orelse return error.NotFound;
        const midi = p.tracks.items[ti].kind == .midi;
        var at: u32 = @intCast(p.tracks.items.len);
        for (p.tracks.items, 0..) |t, i| if (t.role == .ret or t.role == .main) {
            at = @intCast(i);
            break;
        };
        out[k] = (try a.apply(.{ .add_track = .{ .name = P.Name.from(if (midi) "MIDI" else "Audio"), .color = if (midi) 0x9b7bff else 0x8f9aa3, .index = at, .kind = if (midi) .midi else .audio } })).created;
    }
    return out;
}

/// ⌘0 (Live's Deactivate Clip(s)): a time range splits at its edges, then the MIDI clips inside
/// it switch on/off together (all off unless every one is already off); else `clips` do.
pub fn deactivate(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range, clips: []const Id) !usize {
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    if (r.valid()) {
        _ = try split(a, gpa, tracks, r);
        for (tracks) |tid| {
            const ti = a.project().trackIndex(tid) orelse continue;
            var spans: std.ArrayList(Span) = .empty;
            defer spans.deinit(gpa);
            try clipsIn(gpa, a.project(), ti, r, &spans);
            for (spans.items) |sp| if (sp.midi and sp.start >= r.start and sp.end <= r.end) try ids.append(gpa, sp.id);
        }
    } else for (clips) |id| if (P.findMidiClip(a.project(), id) != null) try ids.append(gpa, id);
    var all_off = ids.items.len > 0;
    for (ids.items) |id| {
        const l = P.findMidiClip(a.project(), id).?;
        if (!a.project().tracks.items[l.track].midi_clips.items[l.index].mute) all_off = false;
    }
    for (ids.items) |id| _ = try a.apply(.{ .set_midi_clip_mute = .{ .clip = id, .on = !all_off } });
    return ids.items.len;
}

/// ⌘⇧M (Live's Insert MIDI Clip): an empty clip over `r` on each MIDI track with no clip there.
pub fn insertMidiClips(a: anytype, gpa: std.mem.Allocator, tracks: []const Id, r: Range) !usize {
    if (!r.valid()) return 0;
    var n: usize = 0;
    for (tracks) |tid| {
        const ti = a.project().trackIndex(tid) orelse continue;
        if (a.project().tracks.items[ti].kind != .midi) continue;
        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try clipsIn(gpa, a.project(), ti, r, &spans);
        if (spans.items.len > 0) continue;
        _ = try a.apply(.{ .add_midi_clip = .{ .track = tid, .start = r.start, .length = r.len() } });
        n += 1;
    }
    return n;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// Test applier: every op is one History step (key = 7), like appcore's applyGrouped.
const TA = struct {
    gpa: std.mem.Allocator,
    p: *Project,
    h: *P.History,
    pub fn apply(s: TA, cmd: P.Command) !P.Applied {
        return s.h.do(s.gpa, s.p, cmd, 7);
    }
    pub fn project(s: TA) *const Project {
        return s.p;
    }
};

const q = tpq;

fn fixture(gpa: std.mem.Allocator, p: *Project) !struct { t: Id, m: Id, c: Id, mc: Id } {
    const media = try p.addMedia(gpa, "x.wav", 48_000, 2, 48_000 * 60);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = media, .start = 0, .length = 8 * q } })).created;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = c, .fade_in = q / 2, .fade_out = q / 2 } });
    const m = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("M"), .kind = .midi } })).created;
    const mc = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 0, .length = 8 * q } })).created;
    _ = try p.apply(gpa, .{ .add_notes = .{ .clip = mc, .notes = &.{ .{ .tick = q, .length = q, .key = 60 }, .{ .tick = 5 * q, .length = q, .key = 64 } } } });
    return .{ .t = t, .m = m, .c = c, .mc = mc };
}

test {
    _ = auto;
}

test "split: audio offset follows the cut, fades stay on the outer edges, one undo step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const right = (try splitAt(a, gpa, f.c, 4 * q)).?;
    const l = p.tracks.items[0].clips.items[p.findClip(f.c).?.clip];
    const r = p.tracks.items[0].clips.items[p.findClip(right).?.clip];
    try testing.expectEqual(@as(Tick, 4 * q), l.length);
    try testing.expectEqual(@as(Tick, 4 * q), r.start);
    try testing.expectEqual(@as(Tick, 4 * q), r.length);
    try testing.expectEqual(@as(u64, 96_000), r.offset); // 4 beats at 120 BPM, 48 kHz
    try testing.expectEqual(@as(Tick, q / 2), l.fade_in);
    try testing.expectEqual(@as(Tick, 0), l.fade_out);
    try testing.expectEqual(@as(Tick, 0), r.fade_in);
    try testing.expectEqual(@as(Tick, q / 2), r.fade_out);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(Tick, 8 * q), p.tracks.items[0].clips.items[0].length);
}

test "split MIDI keeps every note audible in its own piece; a point at an edge does nothing" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    try testing.expect(try splitAt(a, gpa, f.mc, 0) == null);
    const right = (try splitAt(a, gpa, f.mc, 4 * q)).?;
    const rl = P.findMidiClip(&p, right).?;
    const rc = p.tracks.items[rl.track].midi_clips.items[rl.index];
    try testing.expectEqual(@as(Tick, 4 * q), rc.start);
    try testing.expectEqual(@as(Tick, 4 * q), rc.offset); // content 4 q plays at 4 q: note 64 stays at 5 q
}

test "delete time closes the gap; insert silence opens one; automation follows" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = f.t, .addr = .{ .owner = f.t, .param = P.params.track_gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 6 * q, .value = 0.5 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 3 * q, .value = 0.2 } });
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    try deleteTime(a, gpa, &.{ f.t, f.m }, .{ .start = 2 * q, .end = 4 * q });
    const t = &p.tracks.items[0];
    try testing.expectEqual(@as(usize, 2), t.clips.items.len);
    var total: Tick = 0;
    for (t.clips.items) |c| total += c.length;
    try testing.expectEqual(@as(Tick, 6 * q), total);
    try testing.expectEqual(@as(usize, 1), t.auto_points.items.len); // the point at 3 q is gone
    try testing.expectEqual(@as(Tick, 4 * q), t.auto_points.items[0].tick); // 6 q → 4 q
    try testing.expect(try h.undo(gpa, &p)); // one step
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try insertSilence(a, gpa, &.{f.t}, .{ .start = 4 * q, .end = 6 * q });
    var last: Tick = 0;
    for (p.tracks.items[0].clips.items) |c| last = @max(last, c.start + c.length);
    try testing.expectEqual(@as(Tick, 10 * q), last);
}

test "duplicate range overwrites after the selection; duplicate time pushes later material" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const nr = try duplicateRange(a, gpa, &.{f.t}, .{ .start = 0, .end = 2 * q });
    try testing.expectEqual(@as(Tick, 2 * q), nr.start);
    var end: Tick = 0;
    for (p.tracks.items[0].clips.items) |c| end = @max(end, c.start + c.length);
    try testing.expectEqual(@as(Tick, 8 * q), end); // overwrite: the song did not grow
    try testing.expect(try h.undo(gpa, &p));
    _ = try duplicateTime(a, gpa, &.{f.t}, .{ .start = 0, .end = 2 * q });
    end = 0;
    for (p.tracks.items[0].clips.items) |c| end = @max(end, c.start + c.length);
    try testing.expectEqual(@as(Tick, 10 * q), end);
}

test "clipboard: cut a time range, paste it back elsewhere (the source is gone by then)" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const r: Range = .{ .start = 2 * q, .end = 6 * q };
    const data = try capture(gpa, &p, &.{ f.t, f.m }, r, &.{});
    defer freeClips(gpa, data);
    try testing.expectEqual(@as(usize, 2), data.len);
    try clear(a, gpa, &.{ f.t, f.m }, r); // ⌘X = capture + clear
    const ids = try pasteData(a, gpa, data, f.t, 10 * q, r.len());
    defer gpa.free(ids);
    try testing.expectEqual(@as(usize, 2), ids.len);
    const c = p.tracks.items[0].clips.items[p.findClip(ids[0]).?.clip];
    try testing.expectEqual(@as(Tick, 10 * q), c.start);
    try testing.expectEqual(@as(u64, 48_000), c.offset); // from 2 q: one second in
    const ml = P.findMidiClip(&p, ids[1]).?;
    const mc = p.tracks.items[ml.track].midi_clips.items[ml.index];
    try testing.expectEqual(@as(Tick, 2 * q), mc.offset);
    var n: usize = 0;
    for (p.tracks.items[1].notes.items) |nt| n += @intFromBool(nt.clip == ids[1]);
    try testing.expectEqual(@as(usize, 2), n);
}

test "reverse: the clip plays the mirrored window of the reversed sample; fades swap; one undo step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p); // clip 0..8 q at offset 0 of a 60 s / 48 kHz file, fades ½ q
    _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = f.c, .start = 0, .length = 8 * q, .offset = 48_000 } }); // plays 1 s .. 5 s
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = f.c, .fade_in = q, .fade_out = q / 2 } });
    const rev = try p.addMedia(gpa, "x-R.wav", 48_000, 2, 48_000 * 60);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const n = try reverseClip(a, gpa, f.c, rev, 48_000 * 60);
    try testing.expect(p.findClip(f.c) == null);
    const c = p.tracks.items[0].clips.items[p.findClip(n).?.clip];
    try testing.expectEqual(rev, c.media);
    try testing.expectEqual(@as(u64, 48_000 * 55), c.offset); // the reversed file's 55 s .. 59 s = source 5 s .. 1 s
    try testing.expectEqual(@as(Tick, 8 * q), c.length);
    try testing.expectEqual(@as(Tick, q / 2), c.fade_in);
    try testing.expectEqual(@as(Tick, q), c.fade_out);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expect(p.findClip(f.c) != null);
}

test "crop, paste over, nudge, fades, MIDI consolidate" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    try crop(a, gpa, &.{f.t}, .{ .start = 2 * q, .end = 5 * q });
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(Tick, 2 * q), p.tracks.items[0].clips.items[0].start);
    try testing.expectEqual(@as(Tick, 3 * q), p.tracks.items[0].clips.items[0].length);
    const cid = p.tracks.items[0].clips.items[0].id;
    const pasted = try paste(a, gpa, &.{.{ .clip = cid, .track_offset = 0, .at = 0 }}, f.t, 3 * q);
    defer gpa.free(pasted);
    try testing.expectEqual(@as(usize, 1), pasted.len);
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].clips.items.len); // 2..3 left + pasted 3..6
    try nudge(a, pasted, -q);
    try testing.expectEqual(@as(Tick, 2 * q), p.tracks.items[0].clips.items[p.findClip(pasted[0]).?.clip].start);
    try testing.expect(try makeFades(a, gpa, &.{}, .{ .start = 0, .end = 0 }, pasted) == 1);
    try testing.expect(try deleteFades(a, gpa, &.{}, .{ .start = 0, .end = 0 }, pasted) == 1);
    // MIDI: split, then consolidate the pieces back into one clip with both notes
    _ = try splitAt(a, gpa, f.mc, 3 * q);
    try testing.expectEqual(@as(usize, 1), try consolidateMidi(a, gpa, &.{f.m}, .{ .start = 0, .end = 8 * q }));
    const mt = &p.tracks.items[1];
    try testing.expectEqual(@as(usize, 1), mt.midi_clips.items.len);
    var n: usize = 0;
    for (mt.notes.items) |nt| n += @intFromBool(nt.clip == mt.midi_clips.items[0].id);
    try testing.expectEqual(@as(usize, 2), n);
}

test "D118 move a time selection: clips cut at its edges, the parts inside move, what they land on goes; one undo step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p); // audio 0..8 q, MIDI 0..8 q (notes at 1 q and 5 q)
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = f.t, .addr = .{ .owner = f.t, .param = P.params.track_gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 3 * q, .value = 0.2 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 6 * q, .value = 0.9 } });
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const nr = try moveRange(a, gpa, &.{ f.t, f.m }, &.{}, .{ .start = 2 * q, .end = 4 * q }, 3 * q);
    try testing.expectEqual(@as(Tick, 5 * q), nr.start);
    // audio: 0..2 | gap | moved 5..7 (plays the source from 2 q = 1 s) | 7..8 rest
    const t = &p.tracks.items[0];
    var moved: ?P.Clip = null;
    var cover: Tick = 0;
    for (t.clips.items) |c| {
        cover += c.length;
        if (c.start == 5 * q) moved = c;
        try testing.expect(c.start >= 4 * q or c.start + c.length <= 2 * q); // 2..4 is empty now
    }
    try testing.expectEqual(@as(Tick, 2 * q), moved.?.length);
    try testing.expectEqual(@as(u64, 48_000), moved.?.offset);
    try testing.expectEqual(@as(Tick, 6 * q), cover); // 0..2, 4..5, moved 5..7, 7..8
    // D151 automation (0.2 at 3 q, 0.9 at 6 q): cut at 2 q / 4 q, the 2..4 q part (flat 0.2)
    // lands on 5..7 q, the rest reads as before
    try testing.expect(@abs(auto.valueAt(&p, lane, 5 * q + q / 2) - 0.2) < 1e-4);
    try testing.expect(@abs(auto.valueAt(&p, lane, 6 * q + q / 2) - (0.2 + 0.7 * 0.5 / 3.0)) < 1e-4); // the ramp's start, moved
    try testing.expect(@abs(auto.valueAt(&p, lane, 1 * q) - 0.2) < 1e-4);
    try testing.expect(@abs(auto.valueAt(&p, lane, 8 * q) - 0.9) < 1e-4);
    try testing.expect(@abs(auto.valueAt(&p, lane, 4 * q + q / 2) - (0.2 + 0.7 * 1.5 / 3.0)) < 1e-4); // 4..5 q: the ramp, untouched
    // MIDI moved too: a piece 5..7 exists
    var mfound = false;
    for (p.tracks.items[1].midi_clips.items) |c| mfound = mfound or (c.start == 5 * q and c.length == 2 * q and c.offset == 2 * q);
    try testing.expect(mfound);
    try testing.expect(try h.undo(gpa, &p)); // one step
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].auto_points.items.len);
}

test "D118 move clips onto another track; kinds must match; clamped at the song start" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    const media = p.tracks.items[0].clips.items[0].media;
    const other = (try p.apply(gpa, .{ .add_clip = .{ .track = t2, .media = media, .start = 2 * q, .length = 2 * q } })).created;
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    try testing.expectError(error.BadValue, moveClips(a, gpa, &.{f.c}, &.{f.t}, &.{f.m}, 0)); // audio onto MIDI
    const d = try moveClips(a, gpa, &.{f.c}, &.{f.t}, &.{t2}, -q);
    try testing.expectEqual(@as(Tick, 0), d); // already at 0
    const l = p.findClip(f.c).?;
    try testing.expectEqual(@as(usize, 2), l.track); // on B, same id
    try testing.expect(p.findClip(other) == null); // covered → replaced
}

test "a recorded take wins over the clips it covers (audio and MIDI); the sides stay; one undo step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p); // audio clip 0..8 beats, MIDI clip 0..8 beats
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const media = p.tracks.items[0].clips.items[0].media;
    // a take recorded over beats 2..5 of the audio clip
    const take = (try h.do(gpa, &p, .{ .add_clip = .{ .track = f.t, .media = media, .start = 2 * q, .length = 3 * q } }, 7)).created;
    try landTake(a, gpa, take);
    const cs = p.tracks.items[0].clips.items;
    try testing.expectEqual(@as(usize, 3), cs.len);
    for (cs) |c| if (c.id != take) try testing.expect(c.start + c.length <= 2 * q or c.start >= 5 * q);
    const tail = for (cs) |c| {
        if (c.start == 5 * q) break c;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(Tick, 3 * q), tail.length);
    try testing.expectEqual(@as(u64, 5 * 24_000), tail.offset); // still its own audio from beat 5
    try testing.expect(try h.undo(gpa, &p)); // take + cut are one step (key 7)
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(Tick, 8 * q), p.tracks.items[0].clips.items[0].length);
    // a MIDI take over the whole MIDI clip removes it
    const mt = (try h.do(gpa, &p, .{ .add_midi_clip = .{ .track = f.m, .start = 0, .length = 8 * q } }, 9)).created;
    try landTake(a, gpa, mt);
    const ms = p.tracks.items[1].midi_clips.items;
    try testing.expectEqual(@as(usize, 1), ms.len);
    try testing.expectEqual(mt, ms[0].id);
}

test "D118 stretch: audio warps (markers scaled, length doubled, same source window); MIDI notes scale" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p); // audio 0..8 q unwarped, fades ½ q
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const end0 = frameAt(gpa, &p, 0, &p.tracks.items[0].clips.items[0], 8 * q);
    try testing.expectEqual(@as(usize, 2), try stretch(a, gpa, &.{ f.c, f.mc }, .{ .start = 0, .end = 8 * q }, .{ .start = 0, .end = 16 * q }));
    const c = p.tracks.items[0].clips.items[p.findClip(f.c).?.clip];
    try testing.expect(c.warp.on);
    try testing.expect(!c.loop.on);
    try testing.expectEqual(@as(Tick, 16 * q), c.length);
    try testing.expectEqual(@as(Tick, q), c.fade_in);
    // the clip's end still plays the same source frame: the audio is slowed, not extended
    const end1 = frameAt(gpa, &p, 0, &c, 16 * q);
    try testing.expect(@abs(@as(i64, @intCast(end1)) - @as(i64, @intCast(end0))) <= 2);
    const ml = P.findMidiClip(&p, f.mc).?;
    try testing.expectEqual(@as(Tick, 16 * q), p.tracks.items[ml.track].midi_clips.items[ml.index].length);
    var ticks: [2]Tick = undefined;
    var n: usize = 0;
    for (p.tracks.items[1].notes.items) |nt| if (nt.clip == f.mc) {
        ticks[n] = nt.tick;
        n += 1;
        try testing.expectEqual(@as(Tick, 2 * q), nt.length);
    };
    std.mem.sort(Tick, ticks[0..n], {}, std.sort.asc(Tick));
    try testing.expectEqualSlices(Tick, &.{ 2 * q, 10 * q }, ticks[0..n]);
    try testing.expect(try h.undo(gpa, &p)); // one step
    try testing.expect(!p.tracks.items[0].clips.items[0].warp.on);
    // shrinking from the left keeps the right edge
    _ = try stretch(a, gpa, &.{f.c}, .{ .start = 0, .end = 8 * q }, .{ .start = 4 * q, .end = 8 * q });
    const c2 = p.tracks.items[0].clips.items[0];
    try testing.expectEqual(@as(Tick, 4 * q), c2.start);
    try testing.expectEqual(@as(Tick, 4 * q), c2.length);
}

test "D118 audioInside: the audio parts inside a range; MIDI flagged" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    _ = try split(a, gpa, &.{f.t}, .{ .start = 2 * q, .end = 4 * q });
    var midi = false;
    const ids = try audioInside(gpa, &p, &.{f.t}, .{ .start = 2 * q, .end = 4 * q }, &midi);
    defer gpa.free(ids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expect(!midi);
    const ids2 = try audioInside(gpa, &p, &.{ f.t, f.m }, .{ .start = 2 * q, .end = 4 * q }, &midi);
    defer gpa.free(ids2);
    try testing.expect(midi);
}

test "⌥-drag copy of clips: copies land on other tracks, originals stay, what they cover goes; one undo step named duplicate clips" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p); // audio 0..8 q on A, MIDI 0..8 q on M
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("B") } })).created;
    const media = p.tracks.items[0].clips.items[0].media;
    const under = (try p.apply(gpa, .{ .add_clip = .{ .track = t2, .media = media, .start = 4 * q, .length = 2 * q } })).created;
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    try testing.expectError(error.BadValue, run(a, gpa, .{ .op = .copy, .clips = &.{f.c}, .tracks = &.{f.t}, .to = &.{f.m}, .delta = 0 })); // audio onto MIDI
    const out = try run(a, gpa, .{ .op = .copy, .clips = &.{f.c}, .tracks = &.{f.t}, .to = &.{t2}, .delta = 3 * q });
    try testing.expectEqual(@as(usize, 1), out.count);
    h.labelLast(7, stepLabel(.copy).?);
    // the original is where it was, the copy on B at 3 q plays the same window
    try testing.expectEqual(@as(Tick, 0), p.tracks.items[0].clips.items[p.findClip(f.c).?.clip].start);
    try testing.expect(p.findClip(under) == null); // 4..6 lay under the copy (3..11)
    const b = &p.tracks.items[2];
    try testing.expectEqual(@as(usize, 1), b.clips.items.len);
    try testing.expectEqual(@as(Tick, 3 * q), b.clips.items[0].start);
    try testing.expectEqual(@as(Tick, 8 * q), b.clips.items[0].length);
    try testing.expect(b.clips.items[0].id != f.c);
    try testing.expectEqualStrings("duplicate_clips", h.tree.?.nodes.items[h.tree.?.head].labelSlice());
    try testing.expect(try h.undo(gpa, &p)); // one step: B has its own clip back, no copy
    try testing.expectEqual(@as(usize, 1), p.tracks.items[2].clips.items.len);
    try testing.expect(p.findClip(under) != null);
    // a copy onto its own original (half a clip later): the original keeps its uncovered part
    _ = try run(a, gpa, .{ .op = .copy, .clips = &.{f.mc}, .delta = 4 * q });
    const ms = p.tracks.items[1].midi_clips.items;
    try testing.expectEqual(@as(usize, 2), ms.len);
    var lens: Tick = 0;
    for (ms) |c| lens += c.length;
    try testing.expectEqual(@as(Tick, 12 * q), lens); // 0..4 (trimmed original) + 4..12 (copy)
}

test "⌥-drag copy of a time selection: the parts inside copied by value (originals untouched), automation too; onto itself = nothing" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const f = try fixture(gpa, &p);
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = f.t, .addr = .{ .owner = f.t, .param = P.params.track_gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 3 * q, .value = 0.2 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 4 * q, .value = 0.6 } });
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const same = try copyRangeTo(a, gpa, &.{ f.t, f.m }, &.{}, .{ .start = 2 * q, .end = 4 * q }, 0);
    try testing.expectEqual(@as(Tick, 2 * q), same.start);
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len); // nothing happened
    const nr = try copyRangeTo(a, gpa, &.{ f.t, f.m }, &.{}, .{ .start = 2 * q, .end = 4 * q }, 8 * q);
    try testing.expectEqual(@as(Tick, 10 * q), nr.start);
    const t = &p.tracks.items[0];
    try testing.expectEqual(@as(usize, 2), t.clips.items.len); // the original (not split) + the copy
    try testing.expectEqual(@as(Tick, 8 * q), t.clips.items[p.findClip(f.c).?.clip].length);
    var copy: ?P.Clip = null;
    for (t.clips.items) |c| if (c.start == 10 * q) {
        copy = c;
    };
    try testing.expectEqual(@as(Tick, 2 * q), copy.?.length);
    try testing.expectEqual(@as(u64, 48_000), copy.?.offset); // plays the source from 2 q = 1 s
    // D151: 2..4 q of the envelope (0.2 flat, then 0.2 → 0.6) copied onto 10..12 q; the source stays
    for ([_]Tick{ 2 * q, 3 * q, 3 * q + q / 2, 4 * q - 1 }) |at| {
        try testing.expect(@abs(auto.valueAt(&p, lane, at + 8 * q) - auto.valueAt(&p, lane, at)) < 1e-4);
    }
    try testing.expect(@abs(auto.valueAt(&p, lane, 3 * q + q / 2) - 0.4) < 1e-4);
    try testing.expect(@abs(auto.valueAt(&p, lane, 12 * q) - 0.6) < 1e-4); // after the copy: the envelope's own value
    var mfound = false;
    for (p.tracks.items[1].midi_clips.items) |c| mfound = mfound or (c.start == 10 * q and c.length == 2 * q);
    try testing.expect(mfound);
    try testing.expect(try h.undo(gpa, &p)); // one step
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].auto_points.items.len);
}

test "⌥-drag copies elsewhere are named in the history: a Session slot copy is \"duplicate_clip\"" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("K"), .kind = .midi } })).created;
    const s0 = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const s1 = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const s2 = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const c = (try p.apply(gpa, .{ .add_session_clip = .{ .track = t, .scene = s0 } })).created;
    _ = try h.do(gpa, &p, .{ .set_clip_slot = .{ .clip = c, .track = t, .scene = s1, .copy = true } }, 0);
    try testing.expectEqualStrings("duplicate_clip", h.tree.?.nodes.items[h.tree.?.head].labelSlice());
    _ = try h.do(gpa, &p, .{ .set_clip_slot = .{ .clip = c, .track = t, .scene = s2, .copy = false } }, 0);
    try testing.expectEqualStrings("set_clip_slot", h.tree.?.nodes.items[h.tree.?.head].labelSlice());
}

test "D173 consolidate: audio clips + gap → one clip of the rendered media over the range; MIDI (overlapping) → one clip, notes where they played; one undo step; redo" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: P.History = .{};
    defer h.deinit(gpa);
    const media = try p.addMedia(gpa, "x.wav", 48_000, 2, 48_000 * 60);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = media, .start = 0, .length = 4 * q, .name = P.Name.from("first") } });
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = media, .start = 6 * q, .length = 4 * q, .offset = 96_000 } });
    const m = (try p.apply(gpa, .{ .add_track = .{ .name = P.Name.from("M"), .kind = .midi } })).created;
    const m1 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 0, .length = 4 * q } })).created;
    _ = try p.apply(gpa, .{ .add_notes = .{ .clip = m1, .notes = &.{ .{ .tick = q, .length = q, .key = 60 }, .{ .tick = 3 * q, .length = 2 * q, .key = 62 } } } });
    const m2 = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = m, .start = 2 * q, .length = 6 * q } })).created; // overlaps m1
    _ = try p.apply(gpa, .{ .add_notes = .{ .clip = m2, .notes = &.{.{ .tick = 4 * q, .length = q, .key = 64 }} } });
    // the render of 1..9 q (8 beats = 4 s), as the shell would add it
    const rendered = try p.addMedia(gpa, "A consolidated.wav", 48_000, 2, 192_000);
    const a: TA = .{ .gpa = gpa, .p = &p, .h = &h };
    const r: Range = .{ .start = 1 * q, .end = 9 * q };
    try testing.expectEqual(@as(usize, 2), try consolidate(a, gpa, &.{ t, m }, r, &.{.{ .track = t, .media = rendered, .frames = 192_000 }}));
    // audio: 0..1 (outside, kept), the new clip 1..9, 9..10 (outside, kept)
    const at = &p.tracks.items[0];
    var new: ?P.Clip = null;
    for (at.clips.items) |c| if (c.media == rendered) {
        new = c;
    };
    try testing.expectEqual(@as(Tick, 1 * q), new.?.start);
    try testing.expectEqual(@as(Tick, 8 * q), new.?.length);
    try testing.expectEqual(@as(u64, 0), new.?.offset);
    try testing.expectEqualStrings("first", new.?.name.slice());
    try testing.expectEqual(@as(usize, 3), at.clips.items.len);
    // MIDI: one clip over 1..9 with every note that played there, at its timeline position
    const mt = &p.tracks.items[1];
    var mc: ?P.MidiClip = null;
    for (mt.midi_clips.items) |c| if (c.start == 1 * q) {
        mc = c;
    };
    try testing.expectEqual(@as(Tick, 8 * q), mc.?.length);
    var ticks: [8]Tick = undefined;
    var n: usize = 0;
    for (mt.notes.items) |nt| if (nt.clip == mc.?.id) {
        ticks[n] = mc.?.start + nt.tick - mc.?.offset;
        n += 1;
    };
    std.mem.sort(Tick, ticks[0..n], {}, std.sort.asc(Tick));
    try testing.expectEqualSlices(Tick, &.{ 1 * q, 3 * q, 6 * q }, ticks[0..n]); // 60 at 1, 62 at 3, 64 at 2 + 4
    try testing.expect(try h.undo(gpa, &p)); // one step
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(@as(usize, 2), p.tracks.items[1].midi_clips.items.len);
    try testing.expect(try h.redo(gpa, &p));
    try testing.expectEqual(@as(usize, 3), p.tracks.items[0].clips.items.len);
}
