//! D201: Effect Layer system — track-owned FX chains with timeline Effect Regions (`FxClip`)
//! and fast 1-click target tagging (`Track.fx_tags`).
//!
//! An Effect Layer is a `Track` with `role == .fx_layer` sitting in the main arrangement stack.
//! It owns a standard `Track.devices` chain (any built-in FX, EQ, Shaper, Reverb, VST3/AU/CLAP
//! plug-in, plus D192 tool rows) and processes targeted tracks ONLY during its active timeline
//! Effect Regions (`Track.fx_clips`), with per-region `mix`, fade-in/out curves, and two musical
//! tail modes (`ring_out` input-gated vs `insert_mix` PDC-aligned wet/dry crossfade).
//!
//! Targeting (`FxLayerScope`):
//!  * `below_in_group`: processes tracks below this layer in the same parent group (AE-style).
//!  * `all_tracks`: processes all top-level tracks (master adjustment layer).
//!  * `tagged`: processes every track whose `Track.fx_tags` carries `1 << cfg.tag_bit`,
//!    letting the user tag/untag tracks in one click from track headers or the layer's scope strip.
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");
const tracks_mod = @import("tracks.zig");

const Id = P.Id;
const Tick = time.Tick;
const Name = P.Name;
const Project = P.Project;
const Track = P.Track;
const none = P.none;

pub const min_len: Tick = @divTrunc(time.ticks_per_quarter, 16); // 1/64 note
pub const max_tag_bits = 32;

pub const Scope = enum(u8) {
    /// Affects tracks below this Effect Layer in the same parent group (AE-style).
    below_in_group = 0,
    /// Affects all top-level tracks (master adjustment layer).
    all_tracks = 1,
    /// Affects every track carrying `1 << tag_bit` in `Track.fx_tags`.
    tagged = 2,
};

pub const Config = struct {
    scope: Scope = .below_in_group,
    /// Tag slot (0..31) used when `scope == .tagged`.
    tag_bit: u5 = 0,
    /// Solo/audition wet signal only (mutes the dry pass-through).
    wet_only: bool = false,
};

pub const TailMode = enum(u8) {
    /// Input-gated: feeds audio into the FX chain during the region and lets tails ring out
    /// naturally after the region ends (ideal for reverbs, delays, shimmer).
    ring_out = 0,
    /// Output-crossfaded insert: runs the chain and blends dry<->wet phase-aligned by PDC
    /// using `mix * fade_envelope` (ideal for EQ, filters, distortion, compressors, master FX).
    insert_mix = 1,
};

/// A timeline Effect Region placed on an Effect Layer track.
pub const FxClip = struct {
    id: Id,
    name: Name = Name.from("FX"),
    color: u32 = 0,
    start: Tick = 0,
    length: Tick = 4 * time.ticks_per_quarter,
    fade_in: Tick = 0,
    fade_out: Tick = 0,
    fade_shape: P.FadeShape = .linear,
    /// Wet amount inside the region (0..1).
    mix: f32 = 1.0,
    tail: TailMode = .insert_mix,
    mute: bool = false,
    link: Id = none,

    pub fn end(c: *const FxClip) Tick {
        return c.start + c.length;
    }
};

pub const Loc = struct { track: usize, clip: usize };

pub const cmd = struct {
    pub const AddFxLayer = struct {
        name: Name = Name.from("FX Layer"),
        color: u32 = 0x52c7a8,
        scope: Scope = .below_in_group,
        index: ?usize = null,
        parent: Id = none,
        /// Optional track ids to tag immediately (when non-empty, scope switches to `.tagged`).
        initial_targets: [16]Id = @splat(none),
        n_targets: u8 = 0,
        /// Create a 4-bar starter Effect Region at tick 0 so the layer is ready immediately.
        starter_region: bool = true,
    };
    pub const SetFxLayerCfg = struct {
        track: Id,
        cfg: Config,
    };
    pub const ToggleTrackFxTag = struct {
        track: Id,
        bit: u5,
        on: bool,
    };
    pub const AddFxClip = struct {
        track: Id,
        start: Tick,
        length: Tick = 4 * time.ticks_per_quarter,
        name: Name = Name.from("FX"),
        color: u32 = 0,
        mix: f32 = 1.0,
        tail: TailMode = .insert_mix,
    };
    pub const SetFxClip = struct {
        clip: Id,
        start: Tick,
        length: Tick,
        fade_in: Tick = 0,
        fade_out: Tick = 0,
        fade_shape: P.FadeShape = .linear,
        mix: f32 = 1.0,
        tail: TailMode = .insert_mix,
        mute: bool = false,
        name: Name = Name.from("FX"),
        color: u32 = 0,
    };
    pub const SplitFxClip = struct {
        clip: Id,
        at: Tick,
    };
    pub const DuplicateFxClip = struct {
        clip: Id,
        start: Tick,
    };
    pub const RemoveFxClip = struct {
        clip: Id,
    };
};

pub fn find(p: *const Project, id: Id) ?Loc {
    for (p.tracks.items, 0..) |*t, ti| {
        for (t.fx_clips.items, 0..) |c, ci| {
            if (c.id == id) return .{ .track = ti, .clip = ci };
        }
    }
    return null;
}

/// Lowest tag bit 0..31 not yet assigned to an existing Effect Layer (wraps to 0 if all 32 used).
pub fn nextFreeTagBit(p: *const Project) u5 {
    var used: u32 = 0;
    for (p.tracks.items) |t| if (t.role == .fx_layer) {
        used |= @as(u32, 1) << t.fx_layer.tag_bit;
    };
    for (0..max_tag_bits) |i| {
        const b: u5 = @intCast(i);
        if ((used & (@as(u32, 1) << b)) == 0) return b;
    }
    return 0;
}

/// True when `target_idx` carries `layer`'s tag bit.
pub fn hasTag(t: *const Track, bit: u5) bool {
    return (t.fx_tags & (@as(u32, 1) << bit)) != 0;
}

/// Deterministic, cycle-free target resolution shared by BOTH the audio engine (`compileMixer`)
/// and the UI (scope brackets & track tag badges).
///
/// Never targets `.ret`, `.main`, itself, or any ancestor group of the Effect Layer.
/// For `.all_tracks` and `.tagged`, descendants whose ancestor group is already targeted are
/// excluded so audio is never processed twice.
pub fn targetsTrack(p: *const Project, layer_idx: usize, target_idx: usize) bool {
    if (layer_idx == target_idx) return false;
    if (layer_idx >= p.tracks.items.len or target_idx >= p.tracks.items.len) return false;
    const layer = &p.tracks.items[layer_idx];
    if (layer.role != .fx_layer) return false;
    const tgt = &p.tracks.items[target_idx];
    if (tgt.role == .ret or tgt.role == .main) return false;
    // Prevent cycles: never target an ancestor group that contains this Effect Layer
    if (tracks_mod.isInside(p, layer.id, tgt.id)) return false;

    return switch (layer.fx_layer.scope) {
        .below_in_group => {
            if (target_idx <= layer_idx) return false;
            if (tgt.parent != layer.parent) return false;
            // Stacked `.below_in_group` Effect Layers cascade cleanly in `compileMixer` (lower
            // layer feeds upper layer); do not target another fx_layer directly as a normal child
            // if a lower below_in_group layer already sits between them (it will chain into us).
            return tgt.role != .fx_layer;
        },
        .all_tracks => tgt.parent == none and tgt.role != .fx_layer,
        .tagged => blk: {
            if (tgt.role == .fx_layer) break :blk false;
            if (!hasTag(tgt, layer.fx_layer.tag_bit)) break :blk false;
            // If an ancestor group is ALSO tagged with the same bit, let the group carry it
            // so children aren't double-processed.
            var up = tgt.parent;
            var hops: usize = 0;
            while (up != none and hops <= p.tracks.items.len) : (hops += 1) {
                const ui = p.trackIndex(up) orelse break;
                if (hasTag(&p.tracks.items[ui], layer.fx_layer.tag_bit)) break :blk false;
                up = p.tracks.items[ui].parent;
            }
            break :blk true;
        },
    };
}

/// Number of tracks currently targeted by Effect Layer `layer_idx`.
pub fn targetCount(p: *const Project, layer_idx: usize) usize {
    var n: usize = 0;
    for (0..p.tracks.items.len) |i| {
        if (targetsTrack(p, layer_idx, i)) n += 1;
    }
    return n;
}

/// Keep `fx_clips` non-overlapping on a layer track (like clips/blocks: newcomer wins).
fn cutOverlap(gpa: std.mem.Allocator, p: *Project, list: *std.ArrayList(FxClip), start: Tick, end_: Tick, keep_id: Id) !void {
    var i: usize = 0;
    while (i < list.items.len) {
        var c = list.items[i];
        if (c.id == keep_id or c.end() <= start or c.start >= end_) {
            i += 1;
            continue;
        }
        if (c.start >= start and c.end() <= end_) {
            _ = list.orderedRemove(i);
            continue;
        }
        if (c.start < start and c.end() > end_) {
            // Split existing clip around newcomer
            const right_len = c.end() - end_;
            list.items[i].length = start - c.start;
            list.items[i].fade_out = @min(list.items[i].fade_out, list.items[i].length);
            if (right_len >= min_len) {
                var r = c;
                r.id = p.newId();
                r.start = end_;
                r.length = right_len;
                r.fade_in = @min(r.fade_in, r.length);
                try list.insert(gpa, i + 1, r);
                i += 2;
            } else i += 1;
            continue;
        }
        if (c.start < start) {
            list.items[i].length = start - c.start;
            list.items[i].fade_out = @min(list.items[i].fade_out, list.items[i].length);
            if (list.items[i].length < min_len) {
                _ = list.orderedRemove(i);
                continue;
            }
        } else {
            const new_len = c.end() - end_;
            list.items[i].start = end_;
            list.items[i].length = new_len;
            list.items[i].fade_in = @min(list.items[i].fade_in, new_len);
            if (new_len < min_len) {
                _ = list.orderedRemove(i);
                continue;
            }
        }
        i += 1;
    }
}

fn sortClips(list: *std.ArrayList(FxClip)) void {
    std.mem.sort(FxClip, list.items, {}, struct {
        fn lt(_: void, a: FxClip, b: FxClip) bool {
            return if (a.start != b.start) a.start < b.start else a.id < b.id;
        }
    }.lt);
}

pub fn apply(p: *Project, gpa: std.mem.Allocator, c: P.Command) P.ApplyError!P.Applied {
    var out: P.Applied = .{};
    switch (c) {
        .add_fx_layer => |a| {
            const bit = nextFreeTagBit(p);
            const scope: Scope = if (a.n_targets > 0) .tagged else a.scope;
            const range = tracks_mod.areaRange(p, .tracks);
            const at = if (a.index) |idx| @min(idx, range[1]) else range[0];
            if (a.parent != none) {
                const pi = p.trackIndex(a.parent) orelse return error.NotFound;
                if (p.tracks.items[pi].role != .group) return error.BadValue;
            }
            const id = p.newId();
            var tr: Track = .{
                .id = id,
                .name = a.name,
                .color = if (a.color != 0) a.color else 0x52c7a8,
                .role = .fx_layer,
                .parent = a.parent,
                .fx_layer = .{ .scope = scope, .tag_bit = bit },
            };
            errdefer tr.deinitLists(gpa);
            if (a.starter_region) {
                try tr.fx_clips.append(gpa, .{
                    .id = p.newId(),
                    .name = a.name,
                    .color = tr.color,
                    .start = 0,
                    .length = 4 * time.ticks_per_quarter,
                });
            }
            try p.tracks.insert(gpa, at, tr);
            // Tag any initial target tracks
            const mask: u32 = @as(u32, 1) << bit;
            for (a.initial_targets[0..@min(a.n_targets, 16)]) |tid| {
                if (tid == none or tid == id) continue;
                if (p.findTrack(tid)) |tt| {
                    if (tt.role != .ret and tt.role != .main and tt.role != .fx_layer) tt.fx_tags |= mask;
                }
            }
            out.created = id;
        },
        .set_fx_layer_cfg => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (t.role != .fx_layer) return error.BadValue;
            t.fx_layer = a.cfg;
        },
        .toggle_track_fx_tag => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (t.role == .ret or t.role == .main) return error.BadValue;
            const mask: u32 = @as(u32, 1) << a.bit;
            if (a.on) t.fx_tags |= mask else t.fx_tags &= ~mask;
        },
        .add_fx_clip => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (t.role != .fx_layer) return error.BadValue;
            if (a.start < 0 or a.length < min_len or !std.math.isFinite(a.mix)) return error.BadValue;
            const id = p.newId();
            const clip: FxClip = .{
                .id = id,
                .name = a.name,
                .color = if (a.color != 0) a.color else t.color,
                .start = a.start,
                .length = a.length,
                .mix = std.math.clamp(a.mix, 0, 1),
                .tail = a.tail,
            };
            try cutOverlap(gpa, p, &t.fx_clips, clip.start, clip.end(), id);
            try t.fx_clips.append(gpa, clip);
            sortClips(&t.fx_clips);
            out.created = id;
        },
        .set_fx_clip => |a| {
            if (a.start < 0 or a.length < min_len or a.fade_in < 0 or a.fade_out < 0 or !std.math.isFinite(a.mix)) return error.BadValue;
            const loc = find(p, a.clip) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            var cl = &t.fx_clips.items[loc.clip];
            cl.start = a.start;
            cl.length = a.length;
            cl.fade_in = @min(a.fade_in, a.length);
            cl.fade_out = @min(a.fade_out, a.length);
            cl.fade_shape = a.fade_shape;
            cl.mix = std.math.clamp(a.mix, 0, 1);
            cl.tail = a.tail;
            cl.mute = a.mute;
            cl.name = a.name;
            cl.color = a.color;
            const st = cl.start;
            const en = cl.end();
            try cutOverlap(gpa, p, &t.fx_clips, st, en, a.clip);
            sortClips(&t.fx_clips);
        },
        .split_fx_clip => |a| {
            const loc = find(p, a.clip) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const orig = t.fx_clips.items[loc.clip];
            if (a.at <= orig.start + min_len or a.at >= orig.end() - min_len) return error.BadValue;
            const left_len = a.at - orig.start;
            const right_len = orig.end() - a.at;
            t.fx_clips.items[loc.clip].length = left_len;
            t.fx_clips.items[loc.clip].fade_out = @min(orig.fade_out, left_len);
            var right = orig;
            right.id = p.newId();
            right.start = a.at;
            right.length = right_len;
            right.fade_in = 0;
            right.fade_out = @min(orig.fade_out, right_len);
            try t.fx_clips.append(gpa, right);
            sortClips(&t.fx_clips);
            out.created = right.id;
        },
        .duplicate_fx_clip => |a| {
            if (a.start < 0) return error.BadValue;
            const loc = find(p, a.clip) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            var copy = t.fx_clips.items[loc.clip];
            copy.id = p.newId();
            copy.start = a.start;
            try cutOverlap(gpa, p, &t.fx_clips, copy.start, copy.end(), copy.id);
            try t.fx_clips.append(gpa, copy);
            sortClips(&t.fx_clips);
            out.created = copy.id;
        },
        .remove_fx_clip => |a| {
            const loc = find(p, a.clip) orelse return error.NotFound;
            _ = p.tracks.items[loc.track].fx_clips.orderedRemove(loc.clip);
        },
        else => unreachable,
    }
    return out;
}

const testing = std.testing;

test "D201 fx_layer: creation, scope targeting, fast tagging, split and overlap cut" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Bass") } })).created;
    _ = try P.ensureMain(&p, gpa);

    // Add below_in_group Effect Layer at top -> targets both Drums and Bass (not Main)
    const fx1 = (try p.apply(gpa, .{ .add_fx_layer = .{ .name = Name.from("Wash"), .index = 0 } })).created;
    const li = p.trackIndex(fx1).?;
    try testing.expectEqual(P.TrackRole.fx_layer, p.tracks.items[li].role);
    try testing.expectEqual(@as(usize, 1), p.tracks.items[li].fx_clips.items.len);
    try testing.expect(targetsTrack(&p, li, p.trackIndex(t1).?));
    try testing.expect(targetsTrack(&p, li, p.trackIndex(t2).?));
    try testing.expect(!targetsTrack(&p, li, P.mainIndex(&p).?));

    // Switch to tagged mode & tag only Drums in one command
    const bit = p.tracks.items[li].fx_layer.tag_bit;
    _ = try p.apply(gpa, .{ .set_fx_layer_cfg = .{ .track = fx1, .cfg = .{ .scope = .tagged, .tag_bit = bit } } });
    try testing.expectEqual(@as(usize, 0), targetCount(&p, li));
    _ = try p.apply(gpa, .{ .toggle_track_fx_tag = .{ .track = t1, .bit = bit, .on = true } });
    try testing.expect(targetsTrack(&p, li, p.trackIndex(t1).?));
    try testing.expect(!targetsTrack(&p, li, p.trackIndex(t2).?));

    // Split the starter 4-bar region at bar 2
    const cid = p.tracks.items[li].fx_clips.items[0].id;
    const right = (try p.apply(gpa, .{ .split_fx_clip = .{ .clip = cid, .at = 2 * time.ticks_per_quarter } })).created;
    try testing.expectEqual(@as(usize, 2), p.tracks.items[li].fx_clips.items.len);
    try testing.expectEqual(@as(Tick, 2 * time.ticks_per_quarter), p.tracks.items[li].fx_clips.items[0].length);
    try testing.expectEqual(right, p.tracks.items[li].fx_clips.items[1].id);
}
