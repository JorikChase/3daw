//! Freeze, flatten and bounce in place (docs/export.md). The audio is rendered by the shell (a
//! Long job, engine/export.zig) and added to the project as media first; these commands only
//! change the model, each as one undo step and one shared-session op.
//!
//!   set_track_freeze  the track plays `media` from `start` instead of its clips and devices; the
//!                     devices stay (plug-ins stay loaded) but are skipped. Fader, pan, sends and
//!                     their automation still apply. `unfreeze_track` goes back.
//!   flatten_track     a frozen track becomes plain audio for good: its main-lane clips (audio and
//!                     MIDI), devices and track lanes go, the frozen media becomes one clip.
//!   apply_bounce      the main-lane clips inside [start, start + length) move to the track's
//!                     "Bounced" playlist (silent, hidden unless lanes are shown, restorable by
//!                     comping) and one clip of `media` takes their place. With `with_fx` the
//!                     media already holds the device chain and track lanes, so the devices are
//!                     bypassed and the lanes turned off (both stay, as they were, for undo).
const std = @import("std");
const P = @import("project.zig");
const time = @import("time.zig");

const Id = P.Id;
const Tick = time.Tick;
const Project = P.Project;
const Name = P.Name;
const none = P.none;

/// A track's frozen audio. `media` 0 = not frozen.
pub const Freeze = struct {
    media: P.MediaId = 0,
    /// Song position of the media's first frame (may be a little before 0: a device's latency
    /// lead, export.zig `Stem.lead`).
    start: Tick = 0,
};

pub const bounced_playlist = "Bounced";

pub const cmd = struct {
    pub const SetTrackFreeze = struct {
        track: Id,
        media: P.MediaId,
        start: Tick = 0,
        pub const docs = .{ .track = "Track id (a normal audio or MIDI track).", .media = "Media id of the track's rendered audio (post-devices, pre-fader).", .start = "Song position (ticks) of the media's first frame." };
    };
    pub const UnfreezeTrack = struct {
        track: Id,
        pub const docs = .{ .track = "Frozen track id." };
    };
    pub const FlattenTrack = struct {
        track: Id,
        pub const docs = .{ .track = "Frozen track id: its clips and devices are replaced by the frozen audio (one undo step)." };
    };
    pub const ApplyBounce = struct {
        track: Id,
        media: P.MediaId,
        start: Tick,
        length: Tick,
        with_fx: bool = false,
        pub const docs = .{ .track = "Audio track id.", .media = "Media id of the bounced audio (starts at `start`).", .start = "Range start (ticks); every main-lane clip touching the range must lie inside it.", .length = "Range length (ticks).", .with_fx = "The media includes the devices and track lanes: bypass the devices and turn the lanes off." };
    };
};

/// Media length in ticks at the project tempo.
fn mediaTicks(p: *const Project, m: *const P.Media) Tick {
    const secs = @as(f64, @floatFromInt(m.frames)) / m.sample_rate;
    return time.sampleToTick(secs * p.sample_rate, p.tempo_bpm, p.sample_rate);
}

fn normalTrack(p: *Project, id: Id) P.ApplyError!usize {
    const ti = p.trackIndex(id) orelse return error.NotFound;
    if (p.tracks.items[ti].role != .normal) return error.BadValue;
    return ti;
}

pub fn apply(p: *Project, gpa: std.mem.Allocator, c: P.Command) P.ApplyError!P.Applied {
    var out: P.Applied = .{};
    switch (c) {
        .set_track_freeze => |a| {
            const ti = try normalTrack(p, a.track);
            const m = p.findMedia(a.media) orelse return error.NotFound;
            if (m.frames == 0) return error.BadValue;
            p.tracks.items[ti].freeze = .{ .media = a.media, .start = a.start };
        },
        .unfreeze_track => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (t.freeze.media == 0) return error.BadValue;
            t.freeze = .{};
        },
        .flatten_track => |a| {
            const ti = try normalTrack(p, a.track);
            const fz = p.tracks.items[ti].freeze;
            if (fz.media == 0) return error.BadValue;
            const m = p.findMedia(fz.media) orelse return error.NotFound;
            const len = mediaTicks(p, m);
            if (len <= 0) return error.BadValue;
            // ids first: the removals below reorder the lists
            var ids: std.ArrayList(Id) = .empty;
            defer ids.deinit(gpa);
            for (p.tracks.items[ti].clips.items) |x| if (x.lane == none) try ids.append(gpa, x.id);
            for (ids.items) |id| _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = id } });
            ids.clearRetainingCapacity();
            // an instrument track's MIDI clips go with their own command (remove_clip is audio only)
            for (p.tracks.items[ti].midi_clips.items) |x| if (x.lane == none) try ids.append(gpa, x.id);
            for (ids.items) |id| _ = try p.apply(gpa, .{ .remove_midi_clip = .{ .clip = id } });
            ids.clearRetainingCapacity();
            for (p.tracks.items[ti].devices.items) |d| try ids.append(gpa, d.id);
            for (ids.items) |id| _ = try p.apply(gpa, .{ .remove_device = .{ .device = id } });
            ids.clearRetainingCapacity();
            for (p.tracks.items[ti].lanes.items) |l| if (l.clip == none) try ids.append(gpa, l.id);
            for (ids.items) |id| _ = try p.apply(gpa, .{ .remove_lane = .{ .lane = id } });
            const t = &p.tracks.items[ti];
            t.kind = .audio;
            t.freeze = .{};
            out.created = (try p.apply(gpa, .{ .add_clip = .{ .track = a.track, .media = fz.media, .start = fz.start, .length = len } })).created;
        },
        .apply_bounce => |a| {
            const ti = try normalTrack(p, a.track);
            const t0 = &p.tracks.items[ti];
            if (t0.kind != .audio or t0.freeze.media != 0 or a.length <= 0) return error.BadValue;
            const m = p.findMedia(a.media) orelse return error.NotFound;
            if (m.frames == 0) return error.BadValue;
            const end = a.start + a.length;
            var ids: std.ArrayList(Id) = .empty;
            defer ids.deinit(gpa);
            for (t0.clips.items) |x| if (x.lane == none and x.start < end and x.start + x.length > a.start) {
                if (x.start < a.start or x.start + x.length > end) return error.BadValue; // would cut a clip
                try ids.append(gpa, x.id);
            };
            // the track's "Bounced" playlist (made once)
            var pl: Id = none;
            for (t0.playlists.items) |x| if (std.mem.eql(u8, x.name.slice(), bounced_playlist)) {
                pl = x.id;
            };
            if (pl == none) pl = (try p.apply(gpa, .{ .add_playlist = .{ .track = a.track, .name = Name.from(bounced_playlist) } })).created;
            for (ids.items) |id| _ = try p.apply(gpa, .{ .set_clip_lane = .{ .clip = id, .lane = pl } });
            out.created = (try p.apply(gpa, .{ .add_clip = .{ .track = a.track, .media = a.media, .start = a.start, .length = a.length } })).created;
            if (a.with_fx) {
                const t = &p.tracks.items[ti];
                for (t.devices.items) |*d| d.bypass = true;
                for (t.lanes.items) |*l| if (l.clip == none) {
                    l.on = false;
                };
            }
        },
        else => unreachable,
    }
    return out;
}
