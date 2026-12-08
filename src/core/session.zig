//! Session view (D75): scenes, clip slots and launch settings, as `core.Command`s like everything
//! else (one undo step each, MCP tools generated from them, synced by the collab layer).
//!
//! Model (clean-room, D2/D6; the behaviour follows what a Live-style clip launcher does):
//! - A **scene** is a row (`Project.scenes`, in display order). A **slot** is (track, scene).
//!   The session commands keep one clip per slot; other edits (a plain clip move, a concurrent
//!   collab edit) can leave two, and then the first one in the track's lists is the slot's clip
//!   (`slotClip`), the other stays put until moved.
//! - A **session clip** is an ordinary `Clip` / `MidiClip` whose `lane` is a scene id. Lanes were
//!   playlists only (D69); a scene id is never a playlist id (one id counter), so every
//!   arrangement path that plays or draws `lane == none` clips leaves session clips alone, and
//!   notes, warp markers, gain envelopes and linked content work on them unchanged.
//!   For a session clip `start` is 0 and `length` is the loop length (audio: from `offset`).
//! - `Launch` per clip: mode (trigger / gate / toggle / repeat), quantisation (or the project's
//!   global one), legato, loop on/off and a follow action (A/B with chance).
//! - Playback state (what plays, what is queued, back-to-arrangement) is engine state, not
//!   project state: launching is a transport action, never an undo step. The engine works
//!   from `quantStart` / `followPick` below so launches land on the same sample in realtime
//!   and offline render.
//! - `capture_session` writes what the session played into the arrangement (one clip per loop
//!   pass, copies of the slot's content).
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");

const Id = P.Id;
const Tick = time.Tick;
const Project = P.Project;
const Name = P.Name;
const none = P.none;
const tpq = time.ticks_per_quarter;

pub const max_scenes = 256;

pub const LaunchMode = enum(u8) {
    /// Press launches (again: restarts). Release does nothing.
    trigger,
    /// Press launches, release stops (quantised).
    gate,
    /// Press launches, the next press stops.
    toggle,
    /// While held, the clip restarts on every quantisation step; release stops it.
    repeat,
};

/// Launch quantisation. `global` = the project's `launch_quant`.
pub const Quant = enum(u8) { global, none, bars_8, bars_4, bars_2, bar_1, half, quarter, eighth, sixteenth, thirtysecond };

pub const FollowAct = enum(u8) {
    none,
    stop,
    /// Restart this clip.
    again,
    previous,
    next,
    first,
    last,
    /// Any clip of the track's session column (this one included).
    any,
    /// Any other clip of the column.
    other,
    /// The clip in the scene at the given index (`jump_a` / `jump_b`, 0-based).
    jump,
};

pub const Follow = struct {
    on: bool = false,
    /// true: after `count` loop passes of the clip; false: after `time` ticks.
    linked: bool = true,
    count: u16 = 1,
    time: Tick = 4 * tpq,
    a: FollowAct = .next,
    b: FollowAct = .none,
    /// Chance of A in percent (B gets the rest).
    chance_a: u8 = 100,
    jump_a: u16 = 0,
    jump_b: u16 = 0,
};

pub const Launch = struct {
    mode: LaunchMode = .trigger,
    quant: Quant = .global,
    /// Start at the playing clip's position instead of from the top.
    legato: bool = false,
    /// Off: the clip plays once and stops (a one-shot).
    loop: bool = true,
    follow: Follow = .{},
};

pub const Scene = struct {
    id: Id,
    name: Name = .{},
    color: u32 = 0,
};

/// Ticks of one quantisation step (`global` resolved by the caller); null = no quantisation.
pub fn quantTicks(q: Quant, beats_per_bar: u8) ?Tick {
    const bar = tpq * @as(Tick, @max(1, beats_per_bar));
    return switch (q) {
        .global, .none => null,
        .bars_8 => 8 * bar,
        .bars_4 => 4 * bar,
        .bars_2 => 2 * bar,
        .bar_1 => bar,
        .half => tpq * 2,
        .quarter => tpq,
        .eighth => @divExact(tpq, 2),
        .sixteenth => @divExact(tpq, 4),
        .thirtysecond => @divExact(tpq, 8),
    };
}

pub fn resolve(q: Quant, global: Quant) Quant {
    return if (q == .global) (if (global == .global) .bar_1 else global) else q;
}

/// First tick ≥ `t` on the grid of step `q` (grid anchored at 0). `t` itself when unquantised.
pub fn quantStart(t: Tick, step: ?Tick) Tick {
    const s = step orelse return t;
    if (s <= 0) return t;
    const k = std.math.divCeil(Tick, @max(t, 0), s) catch unreachable;
    return k * s;
}

/// What a follow action does when it fires.
pub const Pick = union(enum) {
    /// Nothing (the clip keeps playing, no further follow action).
    keep,
    stop,
    /// Launch the clip in this scene index (the playing one = restart).
    play: usize,
};

/// Deterministic choice for a follow action: the same clip, launch count and column always give
/// the same answer (offline render == realtime). `filled[i]` = scene i holds a clip on this
/// track; `cur` = this clip's scene index.
pub fn followPick(f: Follow, clip: Id, launches: u32, cur: usize, filled: []const bool) Pick {
    var h: u64 = clip *% 0x9E3779B97F4A7C15 ^ (@as(u64, launches) *% 0xBF58476D1CE4E5B9);
    h ^= h >> 31;
    h *%= 0x94D049BB133111EB;
    h ^= h >> 29;
    const roll: u8 = @intCast(h % 100);
    const use_a = roll < f.chance_a;
    const act = if (use_a) f.a else f.b;
    const jump = if (use_a) f.jump_a else f.jump_b;
    const n = filled.len;
    const r2 = h >> 8;
    const same: Pick = .{ .play = cur };
    return switch (act) {
        .none => .keep,
        .stop => .stop,
        .again => same,
        .previous => blk: {
            var i = cur;
            for (0..n) |_| {
                i = if (i == 0) n - 1 else i - 1;
                if (filled[i]) break :blk .{ .play = i };
            }
            break :blk same;
        },
        .next => blk: {
            var i = cur;
            for (0..n) |_| {
                i = (i + 1) % n;
                if (filled[i]) break :blk .{ .play = i };
            }
            break :blk same;
        },
        .first => blk: {
            for (filled, 0..) |x, i| if (x) break :blk .{ .play = i };
            break :blk same;
        },
        .last => blk: {
            var i = n;
            while (i > 0) {
                i -= 1;
                if (filled[i]) break :blk .{ .play = i };
            }
            break :blk same;
        },
        .any, .other => blk: {
            var k: usize = 0;
            for (filled, 0..) |x, i| k += @intFromBool(x and !(act == .other and i == cur));
            if (k == 0) break :blk same;
            var pick = r2 % k;
            for (filled, 0..) |x, i| if (x and !(act == .other and i == cur)) {
                if (pick == 0) break :blk .{ .play = i };
                pick -= 1;
            };
            break :blk same;
        },
        .jump => if (jump < n and filled[jump]) .{ .play = jump } else same,
    };
}

// ---------------------------------------------------------------- lookups

pub fn sceneIndex(p: *const Project, id: Id) ?usize {
    if (id == none) return null;
    for (p.scenes.items, 0..) |s, i| if (s.id == id) return i;
    return null;
}

pub fn isScene(p: *const Project, id: Id) bool {
    return sceneIndex(p, id) != null;
}

/// The clip in slot (track index, scene id), audio or MIDI.
pub fn slotClip(p: *const Project, ti: usize, scene: Id) ?P.AnyClip {
    const t = &p.tracks.items[ti];
    for (t.clips.items, 0..) |c, i| if (c.lane == scene) return .{ .audio = .{ .track = ti, .clip = i } };
    for (t.midi_clips.items, 0..) |c, i| if (c.lane == scene) return .{ .midi = .{ .track = ti, .index = i } };
    return null;
}

pub fn slotClipId(p: *const Project, ti: usize, scene: Id) Id {
    const any = slotClip(p, ti, scene) orelse return none;
    return switch (any) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].id,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].id,
    };
}

/// A session clip's slot: track index, scene index.
pub const Slot = struct { track: usize, scene: usize };

pub fn slotOf(p: *const Project, clip: Id) ?Slot {
    const any = P.findAnyClip(p, clip) orelse return null;
    const lane, const ti = switch (any) {
        .audio => |l| .{ p.tracks.items[l.track].clips.items[l.clip].lane, l.track },
        .midi => |l| .{ p.tracks.items[l.track].midi_clips.items[l.index].lane, l.track },
    };
    const si = sceneIndex(p, lane) orelse return null;
    return .{ .track = ti, .scene = si };
}

pub fn launchOf(p: *const Project, clip: Id) ?Launch {
    const any = P.findAnyClip(p, clip) orelse return null;
    return switch (any) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].launch,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].launch,
    };
}

fn canHoldClips(t: *const P.Track) bool {
    return t.role == .normal;
}

// ---------------------------------------------------------------- commands

pub const cmd = struct {
    pub const AddScene = struct {
        /// Insert position (0 = top); null = after the last scene.
        index: ?u32 = null,
        name: Name = .{},
        pub const docs = .{ .index = "Row to insert at (0 = top); omit to append.", .name = "Scene name (empty = numbered)." };
    };
    pub const RemoveScene = struct {
        scene: Id,
        pub const docs = .{ .scene = "Scene id. Its clips are removed with it." };
    };
    pub const SetScene = struct {
        scene: Id,
        name: ?Name = null,
        color: ?u32 = null,
        /// Move the scene to this row.
        index: ?u32 = null,
        pub const docs = .{ .scene = "Scene id.", .name = "New name.", .color = "0xRRGGBB (0 = default).", .index = "Move to this row (0 = top)." };
    };
    pub const DuplicateScene = struct {
        scene: Id,
        pub const docs = .{ .scene = "Scene id. The copy goes right below it, with independent copies of its clips." };
    };
    pub const AddSessionClip = struct {
        track: Id,
        scene: Id,
        /// Loop length (ticks).
        length: Tick = 4 * tpq,
        /// Audio: the media to play (0 on a MIDI track = an empty MIDI clip).
        media: core_MediaId = 0,
        /// Audio: first media frame.
        offset: u64 = 0,
        name: Name = .{},
        pub const docs = .{ .track = "Track id (audio: give media; MIDI: an empty clip).", .scene = "Scene id (the row).", .length = "Loop length in ticks (705600 per quarter note).", .media = "Audio media id (media_import).", .offset = "Audio: first media frame.", .name = "Clip name." };
    };
    pub const SetClipSlot = struct {
        clip: Id,
        /// Destination track (0 = the clip's own).
        track: Id = none,
        /// Destination scene; 0 = the arrangement at `start`.
        scene: Id = none,
        start: Tick = 0,
        /// Copy (independent) instead of move.
        copy: bool = false,
        pub const docs = .{ .clip = "Audio or MIDI clip id (arrangement or session).", .track = "Destination track (0 = same track).", .scene = "Destination scene id; 0 = the arrangement.", .start = "Arrangement position (ticks) when scene = 0.", .copy = "true: copy, false: move." };
    };
    pub const SetClipLaunch = struct {
        clip: Id,
        launch: Launch,
        pub const docs = .{ .clip = "Session clip id.", .launch = "mode trigger|gate|toggle|repeat; quant global|none|bars_8|bars_4|bars_2|bar_1|half|quarter|eighth|sixteenth|thirtysecond; legato; loop; follow {on, linked, count, time, a, b, chance_a, jump_a, jump_b} with actions none|stop|again|previous|next|first|last|any|other|jump." };
    };
    pub const SetLaunchQuant = struct {
        quant: Quant,
        pub const docs = .{ .quant = "Global launch quantisation: none|bars_8|bars_4|bars_2|bar_1|half|quarter|eighth|sixteenth|thirtysecond." };
    };
    /// One stretch of a session clip's playback, to write into the arrangement.
    pub const Span = struct {
        clip: Id,
        /// Arrangement position of the span (ticks).
        start: Tick,
        length: Tick,
        /// Position inside the clip's loop where the span starts (legato / late launch).
        phase: Tick = 0,
    };
    pub const CaptureSession = struct {
        spans: []const Span,
        pub const docs = .{ .spans = "What played: {clip (session clip id), start (arrangement tick), length, phase (position in the loop at start)}. Each span becomes one arrangement clip per loop pass on the clip's track." };
    };
};

const core_MediaId = P.MediaId;

pub const max_spans = 4096;

pub fn apply(p: *Project, gpa: std.mem.Allocator, c: P.Command) P.ApplyError!P.Applied {
    var out: P.Applied = .{};
    switch (c) {
        .add_scene => |a| {
            if (p.scenes.items.len >= max_scenes) return error.BadValue;
            const at: usize = if (a.index) |i| @min(i, p.scenes.items.len) else p.scenes.items.len;
            var name = a.name;
            if (name.slice().len == 0) {
                var b: [16]u8 = undefined;
                name = Name.from(std.fmt.bufPrint(&b, "{d}", .{p.scenes.items.len + 1}) catch "");
            }
            const id = p.next_id;
            p.next_id += 1;
            try p.scenes.insert(gpa, at, .{ .id = id, .name = name });
            out.created = id;
        },
        .remove_scene => |a| {
            const si = sceneIndex(p, a.scene) orelse return error.NotFound;
            var ids: std.ArrayList(Id) = .empty;
            defer ids.deinit(gpa);
            for (p.tracks.items) |t| {
                for (t.clips.items) |x| if (x.lane == a.scene) try ids.append(gpa, x.id);
                for (t.midi_clips.items) |x| if (x.lane == a.scene) try ids.append(gpa, x.id);
            }
            for (ids.items) |id| _ = try removeClip(p, gpa, id);
            _ = p.scenes.orderedRemove(si);
        },
        .set_scene => |a| {
            const si = sceneIndex(p, a.scene) orelse return error.NotFound;
            if (a.name) |n| p.scenes.items[si].name = n;
            if (a.color) |col| p.scenes.items[si].color = col;
            if (a.index) |to_| {
                const to = @min(to_, p.scenes.items.len - 1);
                const s = p.scenes.orderedRemove(si);
                p.scenes.insertAssumeCapacity(to, s);
            }
        },
        .duplicate_scene => |a| {
            const si = sceneIndex(p, a.scene) orelse return error.NotFound;
            if (p.scenes.items.len >= max_scenes) return error.BadValue;
            var name_b: [64]u8 = undefined;
            const name = Name.from(std.fmt.bufPrint(&name_b, "{s} copy", .{p.scenes.items[si].name.slice()}) catch p.scenes.items[si].name.slice());
            const nid = (try apply(p, gpa, .{ .add_scene = .{ .index = @intCast(si + 1), .name = name } })).created;
            p.scenes.items[si + 1].color = p.scenes.items[si].color;
            for (0..p.tracks.items.len) |ti| {
                const id = slotClipId(p, ti, a.scene);
                if (id == none) continue;
                _ = try apply(p, gpa, .{ .set_clip_slot = .{ .clip = id, .scene = nid, .copy = true } });
            }
            out.created = nid;
        },
        .add_session_clip => |a| {
            const ti = p.trackIndex(a.track) orelse return error.NotFound;
            _ = sceneIndex(p, a.scene) orelse return error.NotFound;
            const t = &p.tracks.items[ti];
            if (!canHoldClips(t) or a.length <= 0) return error.BadValue;
            if (slotClip(p, ti, a.scene) != null) return error.BadValue; // slot taken
            const created = switch (t.kind) {
                .midi => blk: {
                    if (a.media != 0) return error.BadValue;
                    break :blk (try p.apply(gpa, .{ .add_midi_clip = .{ .track = a.track, .start = 0, .length = a.length, .name = a.name } })).created;
                },
                .audio => blk: {
                    if (a.media == 0) return error.BadValue;
                    break :blk (try p.apply(gpa, .{ .add_clip = .{ .track = a.track, .media = a.media, .start = 0, .length = a.length, .offset = a.offset, .name = a.name } })).created;
                },
            };
            setLane(p, created, a.scene);
            out.created = created;
        },
        .set_clip_slot => |a| {
            const any = P.findAnyClip(p, a.clip) orelse return error.NotFound;
            const src_ti = switch (any) {
                .audio => |l| l.track,
                .midi => |l| l.track,
            };
            const ti = if (a.track == none) src_ti else p.trackIndex(a.track) orelse return error.NotFound;
            const dst = &p.tracks.items[ti];
            if (!canHoldClips(dst)) return error.BadValue;
            const is_midi = any == .midi;
            if (is_midi != (dst.kind == .midi)) return error.BadValue; // kinds stay on their tracks
            if (a.scene != none) {
                _ = sceneIndex(p, a.scene) orelse return error.NotFound;
                if (slotClip(p, ti, a.scene)) |o| {
                    const oid = switch (o) {
                        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].id,
                        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].id,
                    };
                    if (oid != a.clip) return error.BadValue; // slot taken
                    if (!a.copy) return out; // onto itself
                    return error.BadValue;
                }
            } else if (a.start < 0) return error.BadValue;
            const start: Tick = if (a.scene != none) 0 else a.start;
            var id = a.clip;
            if (a.copy or ti != src_ti) {
                id = (try p.apply(gpa, .{ .duplicate_clip = .{ .clip = a.clip, .start = start, .track = p.tracks.items[ti].id, .linked = false } })).created;
                if (!a.copy) _ = try removeClip(p, gpa, a.clip);
            }
            setLane(p, id, a.scene);
            setStart(p, id, start);
            out.created = id;
        },
        .set_clip_launch => |a| {
            const any = P.findAnyClip(p, a.clip) orelse return error.NotFound;
            const f = a.launch.follow;
            if (f.chance_a > 100 or f.count == 0 or f.time <= 0) return error.BadValue;
            switch (any) {
                .audio => |l| p.tracks.items[l.track].clips.items[l.clip].launch = a.launch,
                .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].launch = a.launch,
            }
        },
        .set_launch_quant => |a| {
            if (a.quant == .global) return error.BadValue;
            p.launch_quant = a.quant;
        },
        .capture_session => |a| {
            if (a.spans.len == 0 or a.spans.len > max_spans) return error.BadValue;
            for (a.spans) |s| {
                _ = slotOf(p, s.clip) orelse return error.NotFound;
                if (s.start < 0 or s.length <= 0 or s.phase < 0) return error.BadValue;
            }
            for (a.spans) |s| try captureSpan(p, gpa, s, &out);
        },
        else => unreachable,
    }
    return out;
}

fn setLane(p: *Project, id: Id, lane: Id) void {
    switch (P.findAnyClip(p, id).?) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].lane = lane,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].lane = lane,
    }
}

fn setStart(p: *Project, id: Id, start: Tick) void {
    switch (P.findAnyClip(p, id).?) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].start = start,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].start = start,
    }
}

fn removeClip(p: *Project, gpa: std.mem.Allocator, id: Id) P.ApplyError!P.Applied {
    return switch (P.findAnyClip(p, id) orelse return error.NotFound) {
        .audio => p.apply(gpa, .{ .remove_clip = .{ .clip = id } }),
        .midi => p.apply(gpa, .{ .remove_midi_clip = .{ .clip = id } }),
    };
}

/// One span → arrangement clips, one per loop pass (copies of the slot's content). Audio passes
/// move through the media by the pass's phase; MIDI passes keep the notes and set `offset`.
fn captureSpan(p: *Project, gpa: std.mem.Allocator, s: cmd.Span, out: *P.Applied) P.ApplyError!void {
    const any = P.findAnyClip(p, s.clip).?;
    const len, const loop = switch (any) {
        .audio => |l| .{ p.tracks.items[l.track].clips.items[l.clip].length, p.tracks.items[l.track].clips.items[l.clip].launch.loop },
        .midi => |l| .{ p.tracks.items[l.track].midi_clips.items[l.index].length, p.tracks.items[l.track].midi_clips.items[l.index].launch.loop },
    };
    if (len <= 0) return;
    var at = s.start;
    var phase = @mod(s.phase, len);
    const end = s.start + if (loop) s.length else @min(s.length, len - phase);
    var guard: usize = 0;
    while (at < end and guard < max_spans) : (guard += 1) {
        const piece = @min(end - at, len - phase);
        const id = (try p.apply(gpa, .{ .set_clip_slot = .{ .clip = s.clip, .scene = none, .start = at, .copy = true } })).created;
        switch (P.findAnyClip(p, id).?) {
            .audio => |l| {
                const c = &p.tracks.items[l.track].clips.items[l.clip];
                const m = p.findMedia(c.media);
                const rate = if (m) |x| x.sample_rate else p.sample_rate;
                const frames: u64 = @intFromFloat(@round(time.tickToSample(phase, p.tempo_bpm, rate)));
                c.offset += frames;
                c.length = piece;
                c.launch = .{};
            },
            .midi => |l| {
                const c = &p.tracks.items[l.track].midi_clips.items[l.index];
                c.offset += phase;
                c.length = piece;
                c.launch = .{};
            },
        }
        if (out.created == none) out.created = id;
        at += piece;
        phase = 0;
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn testProject(gpa: std.mem.Allocator) !Project {
    var p: Project = .{};
    errdefer p.deinit(gpa);
    _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } });
    _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox") } });
    _ = try p.addMedia(gpa, "vox.wav", 48_000, 1, 48_000 * 60);
    return p;
}

test "session: scenes, slots, move/copy between slots and the arrangement" {
    const gpa = testing.allocator;
    var p = try testProject(gpa);
    defer p.deinit(gpa);
    const keys = p.tracks.items[0].id;
    const vox = p.tracks.items[1].id;
    const s1 = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const s2 = (try p.apply(gpa, .{ .add_scene = .{ .name = Name.from("Chorus") } })).created;
    const s0 = (try p.apply(gpa, .{ .add_scene = .{ .index = 0 } })).created;
    try testing.expectEqual(s0, p.scenes.items[0].id);
    try testing.expectEqualStrings("1", p.scenes.items[1].name.slice());
    try testing.expectEqualStrings("Chorus", p.scenes.items[2].name.slice());

    const m = (try p.apply(gpa, .{ .add_session_clip = .{ .track = keys, .scene = s1, .length = 4 * tpq } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = m, .tick = tpq, .length = tpq, .key = 60 } });
    const a = (try p.apply(gpa, .{ .add_session_clip = .{ .track = vox, .scene = s1, .media = 1, .length = 8 * tpq } })).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_session_clip = .{ .track = vox, .scene = s1, .media = 1 } })); // taken
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_session_clip = .{ .track = keys, .scene = s2, .media = 1 } })); // audio on MIDI
    try testing.expectEqual(Slot{ .track = 0, .scene = 1 }, slotOf(&p, m).?);
    try testing.expectEqual(a, slotClipId(&p, 1, s1));

    // move to another scene, copy back, copy to the arrangement
    _ = try p.apply(gpa, .{ .set_clip_slot = .{ .clip = m, .scene = s2 } });
    try testing.expectEqual(Slot{ .track = 0, .scene = 2 }, slotOf(&p, m).?);
    const cp = (try p.apply(gpa, .{ .set_clip_slot = .{ .clip = m, .scene = s1, .copy = true } })).created;
    try testing.expect(cp != m);
    const arr = (try p.apply(gpa, .{ .set_clip_slot = .{ .clip = cp, .scene = none, .start = 16 * tpq, .copy = true } })).created;
    const ml = P.findMidiClip(&p, arr).?;
    try testing.expectEqual(none, p.tracks.items[0].midi_clips.items[ml.index].lane);
    try testing.expectEqual(16 * tpq, p.tracks.items[0].midi_clips.items[ml.index].start);
    var notes: usize = 0;
    for (p.tracks.items[0].notes.items) |n| notes += @intFromBool(n.clip == arr);
    try testing.expectEqual(@as(usize, 1), notes);

    // duplicate and remove scenes
    const d = (try p.apply(gpa, .{ .duplicate_scene = .{ .scene = s1 } })).created;
    try testing.expectEqual(d, p.scenes.items[2].id);
    try testing.expect(slotClipId(&p, 0, d) != none and slotClipId(&p, 1, d) != none);
    _ = try p.apply(gpa, .{ .remove_scene = .{ .scene = s1 } });
    try testing.expectEqual(none, slotClipId(&p, 1, s1));
    try testing.expect(P.findAnyClip(&p, a) == null);
    _ = try p.apply(gpa, .{ .set_scene = .{ .scene = s2, .index = 0, .name = Name.from("B") } });
    try testing.expectEqual(s2, p.scenes.items[0].id);
    try testing.expectEqualStrings("B", p.scenes.items[0].name.slice());
}

test "session: launch settings and global quantisation" {
    const gpa = testing.allocator;
    var p = try testProject(gpa);
    defer p.deinit(gpa);
    const s = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const m = (try p.apply(gpa, .{ .add_session_clip = .{ .track = p.tracks.items[0].id, .scene = s } })).created;
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = m, .launch = .{ .mode = .gate, .quant = .quarter, .legato = true, .follow = .{ .on = true, .a = .stop } } } });
    const l = launchOf(&p, m).?;
    try testing.expectEqual(LaunchMode.gate, l.mode);
    try testing.expect(l.legato and l.follow.on);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_clip_launch = .{ .clip = m, .launch = .{ .follow = .{ .chance_a = 101 } } } }));
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .bars_2 } });
    try testing.expectEqual(Quant.bars_2, p.launch_quant);
    try testing.expectEqual(Quant.bars_2, resolve(.global, p.launch_quant));
    try testing.expectEqual(Quant.quarter, resolve(.quarter, p.launch_quant));
}

test "session: quantised start and follow picks" {
    const bar = quantTicks(.bar_1, 4).?;
    try testing.expectEqual(4 * tpq, bar);
    try testing.expectEqual(@as(Tick, 0), quantStart(0, bar));
    try testing.expectEqual(bar, quantStart(1, bar));
    try testing.expectEqual(bar, quantStart(bar, bar));
    try testing.expectEqual(@as(Tick, 123), quantStart(123, null));
    try testing.expectEqual(3 * tpq, quantTicks(.bar_1, 3).?);

    const filled = [_]bool{ true, false, true, true };
    const f: Follow = .{ .on = true, .a = .next };
    const P_ = Pick;
    try testing.expectEqual(P_{ .play = 2 }, followPick(f, 5, 0, 0, &filled));
    try testing.expectEqual(P_{ .play = 0 }, followPick(f, 5, 0, 3, &filled)); // wraps
    try testing.expectEqual(P_{ .play = 3 }, followPick(.{ .a = .previous }, 5, 0, 0, &filled));
    try testing.expectEqual(P_.stop, followPick(.{ .a = .stop }, 5, 0, 0, &filled));
    try testing.expectEqual(P_.keep, followPick(.{ .a = .none }, 5, 0, 0, &filled));
    try testing.expectEqual(P_{ .play = 3 }, followPick(.{ .a = .last }, 5, 0, 0, &filled));
    try testing.expectEqual(P_{ .play = 2 }, followPick(.{ .a = .jump, .jump_a = 2 }, 5, 0, 0, &filled));
    // "other" never repeats; same inputs, same answer
    for (0..50) |k| {
        const x = followPick(.{ .a = .other }, 9, @intCast(k), 2, &filled).play;
        try testing.expect(x != 2 and filled[x]);
        try testing.expectEqual(x, followPick(.{ .a = .other }, 9, @intCast(k), 2, &filled).play);
    }
    // chance: B when the roll misses A
    var b_seen = false;
    for (0..50) |k| b_seen = b_seen or followPick(.{ .a = .next, .b = .stop, .chance_a = 50 }, 9, @intCast(k), 0, &filled) == .stop;
    try testing.expect(b_seen);
}

test "session: capture writes one arrangement clip per loop pass" {
    const gpa = testing.allocator;
    var p = try testProject(gpa);
    defer p.deinit(gpa);
    const s = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    const m = (try p.apply(gpa, .{ .add_session_clip = .{ .track = p.tracks.items[0].id, .scene = s, .length = 4 * tpq } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = m, .tick = 0, .length = tpq, .key = 60 } });
    const a = (try p.apply(gpa, .{ .add_session_clip = .{ .track = p.tracks.items[1].id, .scene = s, .media = 1, .length = 4 * tpq, .offset = 100 } })).created;
    _ = try p.apply(gpa, .{ .capture_session = .{ .spans = &.{
        .{ .clip = m, .start = 8 * tpq, .length = 10 * tpq, .phase = tpq },
        .{ .clip = a, .start = 0, .length = 4 * tpq, .phase = 2 * tpq },
    } } });
    // MIDI: 3 + 4 + 3 quarters
    var lens: [8]Tick = undefined;
    var n: usize = 0;
    for (p.tracks.items[0].midi_clips.items) |c| if (c.lane == none) {
        lens[n] = c.length;
        n += 1;
    };
    try testing.expectEqualSlices(Tick, &.{ 3 * tpq, 4 * tpq, 3 * tpq }, lens[0..n]);
    try testing.expectEqual(tpq, p.tracks.items[0].midi_clips.items[1].offset);
    // audio: 2 + 2 quarters, the first one 2 quarters (at 120 bpm: 1 s) into the media
    n = 0;
    for (p.tracks.items[1].clips.items) |c| if (c.lane == none) {
        lens[n] = c.length;
        n += 1;
    };
    try testing.expectEqualSlices(Tick, &.{ 2 * tpq, 2 * tpq }, lens[0..n]);
    try testing.expectEqual(@as(u64, 100 + 48_000), p.tracks.items[1].clips.items[1].offset);
    try testing.expectEqual(@as(u64, 100), p.tracks.items[1].clips.items[2].offset);
    // the session clips are untouched
    try testing.expectEqual(s, p.tracks.items[1].clips.items[0].lane);
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .capture_session = .{ .spans = &.{.{ .clip = 999, .start = 0, .length = 1 }} } }));
}
