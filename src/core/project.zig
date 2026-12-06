//! M1 project model and the single edit path.
//!
//! Every change, from the mouse or from MCP, is a `Command` applied with `Project.apply` on the
//! UI thread. Commands are plain data (no pointers, no allocations inside) so they can be queued,
//! logged, sent over MCP and, in M2, mapped onto Loro operations (D38). `History` keeps undo as
//! whole-project snapshots: M1 projects are small, and Loro replaces this in M2.
const std = @import("std");
const time = @import("time.zig");
const Tick = time.Tick;

pub const Id = u64;
pub const MediaId = u32;
pub const none: Id = 0;

/// Fixed-size UTF-8 name so commands stay plain data.
pub const Name = struct {
    buf: [48]u8 = undefined,
    len: u8 = 0,

    pub fn from(s: []const u8) Name {
        var n: Name = .{};
        const l = @min(s.len, n.buf.len);
        // never cut a UTF-8 sequence in half
        var cut = l;
        while (cut > 0 and cut < s.len and (s[cut] & 0xC0) == 0x80) cut -= 1;
        @memcpy(n.buf[0..cut], s[0..cut]);
        n.len = @intCast(cut);
        return n;
    }

    pub fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

/// D49 clip view modes. `null` on a track or clip means "inherit".
pub const ViewMode = enum { clip_colour, rainbow, three_band, spectrogram };

pub const EqBandKind = enum { bell, low_shelf, high_shelf, low_cut, high_cut, notch };

pub const EqBand = struct {
    on: bool = false,
    kind: EqBandKind = .bell,
    freq_hz: f32 = 1000,
    gain_db: f32 = 0,
    q: f32 = 0.707,
    /// Cut slope in dB/oct for low/high cut (6..96, multiple of 6).
    slope_db: u8 = 12,
};

pub const eq_bands = 8; // M1 UI shows 8; R7's DSP supports 24.

pub const DeviceKind = enum { eq, shaper, plugin };

// ---- Shaper (D17): one curve engine used by timeline lanes and by the rack device (R7 §7.5).

pub const ShapeTarget = enum { volume, pan, filter_cutoff, time };

/// Cycle length of a shape. `free` uses `Shape.free_hz` instead of the tempo.
pub const ShapeRate = enum { bars_4, bars_2, bar_1, half, quarter, eighth, sixteenth, thirtysecond, eighth_triplet, sixteenth_triplet, eighth_dotted, sixteenth_dotted, free };

/// One breakpoint. x = position in the cycle 0..1, y = value 0..1, bend = curve of the
/// segment that ends at this point (-1..1, 0 = straight).
pub const ShapePoint = struct { x: f32 = 0, y: f32 = 1, bend: f32 = 0 };

pub const max_shape_points = 32;

pub const Shape = struct {
    target: ShapeTarget = .volume,
    rate: ShapeRate = .quarter,
    free_hz: f32 = 1,
    /// 0..1 amount the shape moves the target from its resting value.
    depth: f32 = 1,
    /// Cycle offset 0..1.
    phase: f32 = 0,
    n: u8 = 2,
    points: [max_shape_points]ShapePoint = [_]ShapePoint{ .{ .x = 0, .y = 1 }, .{ .x = 1, .y = 1 } } ++ [_]ShapePoint{.{}} ** (max_shape_points - 2),

    pub fn valid(s: *const Shape) bool {
        if (s.n < 2 or s.n > max_shape_points) return false;
        if (!(s.depth >= 0 and s.depth <= 1 and s.phase >= 0 and s.phase < 1 and s.free_hz > 0 and s.free_hz <= 200)) return false;
        var prev: f32 = -1;
        for (s.points[0..s.n]) |p| {
            if (!(p.x >= 0 and p.x <= 1 and p.y >= 0 and p.y <= 1 and p.bend >= -1 and p.bend <= 1)) return false;
            if (p.x < prev) return false; // x must not go backwards
            prev = p.x;
        }
        return true;
    }
};

/// A shaper lane drawn on the timeline (D17). `clip == none` means it follows the track's
/// arrangement position; otherwise it is pinned to that clip and moves with it.
pub const Lane = struct {
    id: Id,
    clip: Id = none,
    on: bool = true,
    shape: Shape = .{},
};

// ---- Plugins (D11, D41, D46)

pub const PluginFormat = enum { vst3, au, clap };

pub const PluginRef = struct {
    format: PluginFormat = .clap,
    /// Format-specific id: VST3 class id (hex), AU "type:subtype:manufacturer", CLAP plugin id.
    uid: Name = .{},
    name: Name = .{},
    /// Saved plugin state blob, relative to the project folder ("plugins/<hash>.bin"); empty = none.
    state_path: Name = .{},
    /// Run out of process (D46: opt-in, or set automatically after a crash).
    sandbox: bool = false,
};

pub const Device = struct {
    id: Id,
    kind: DeviceKind,
    bypass: bool = false,
    eq: [eq_bands]EqBand = @splat(.{}),
    /// Used when kind == .shaper.
    shape: Shape = .{},
    /// Used when kind == .plugin.
    plugin: PluginRef = .{},
};

pub const FadeShape = enum { linear, equal_power, s_curve };

pub const Clip = struct {
    id: Id,
    name: Name = .{},
    color: u32 = 0,
    media: MediaId,
    /// Position on the timeline.
    start: Tick,
    /// Length on the timeline.
    length: Tick,
    /// Offset into the media, in media sample frames.
    offset: u64 = 0,
    gain_db: f32 = 0,
    view_mode: ?ViewMode = null,
    fade_in: Tick = 0,
    fade_out: Tick = 0,
    fade_shape: FadeShape = .equal_power,
};

pub const Track = struct {
    id: Id,
    name: Name = .{},
    color: u32 = 0x8f9aa3,
    gain_db: f32 = 0,
    pan: f32 = 0, // -1 .. 1
    mute: bool = false,
    solo: bool = false,
    arm: bool = false,
    /// Input channel recorded when armed (0-based, mono in M1).
    input: u8 = 0,
    view_mode: ?ViewMode = null,
    clips: std.ArrayList(Clip) = .empty,
    devices: std.ArrayList(Device) = .empty,
    lanes: std.ArrayList(Lane) = .empty,
};

/// Media is registered by `io` (not a command; not undoable). Samples live in `io.MediaStore`.
pub const Media = struct {
    id: MediaId,
    /// Path relative to the project folder, e.g. "media/0001-vox.wav".
    path: Name,
    sample_rate: f64,
    channels: u8,
    frames: u64,
};

pub const Command = union(enum) {
    add_track: struct { name: Name, color: u32 = 0x8f9aa3, index: ?u32 = null },
    remove_track: struct { track: Id },
    rename_track: struct { track: Id, name: Name },
    set_track_color: struct { track: Id, color: u32 },
    set_track_gain: struct { track: Id, db: f32 },
    set_track_pan: struct { track: Id, pan: f32 },
    set_track_mute: struct { track: Id, on: bool },
    set_track_solo: struct { track: Id, on: bool },
    set_track_arm: struct { track: Id, on: bool },
    set_track_input: struct { track: Id, input: u8 },
    move_track: struct { track: Id, index: u32 },

    add_clip: struct { track: Id, media: MediaId, start: Tick, length: Tick, offset: u64 = 0, name: Name = .{}, color: ?u32 = null },
    move_clip: struct { clip: Id, track: Id, start: Tick },
    trim_clip: struct { clip: Id, start: Tick, length: Tick, offset: u64 },
    set_clip_gain: struct { clip: Id, db: f32 },
    rename_clip: struct { clip: Id, name: Name },
    remove_clip: struct { clip: Id },
    set_clip_fades: struct { clip: Id, fade_in: Tick, fade_out: Tick, shape: FadeShape = .equal_power },

    add_device: struct { track: Id, kind: DeviceKind, index: ?u32 = null },
    add_plugin: struct { track: Id, format: PluginFormat, uid: Name, name: Name = .{}, index: ?u32 = null, sandbox: bool = false },
    set_plugin_state: struct { device: Id, state_path: Name },
    set_plugin_sandbox: struct { device: Id, on: bool },
    /// Sets the shape of a shaper device or a shaper lane (`target` = device id or lane id).
    set_shape: struct { target: Id, shape: Shape },
    add_shaper_lane: struct { track: Id, clip: Id = none, target: ShapeTarget = .volume },
    set_lane_on: struct { lane: Id, on: bool },
    remove_lane: struct { lane: Id },
    remove_device: struct { device: Id },
    set_device_bypass: struct { device: Id, on: bool },
    set_eq_band: struct { device: Id, band: u8, value: EqBand },

    set_tempo: struct { bpm: f64 },
    set_view_mode: struct { target: enum { global, track, clip }, id: Id = none, mode: ?ViewMode },
};

pub const ApplyError = error{ NotFound, BadValue, OutOfMemory };

/// What an applied command created, if anything (track, clip or device id).
pub const Applied = struct { created: Id = none };

pub const Project = struct {
    name: Name = Name.from("Untitled"),
    tempo_bpm: f64 = 120,
    beats_per_bar: u8 = 4,
    sample_rate: f64 = 48_000,
    view_mode: ViewMode = .rainbow, // D28 default
    tracks: std.ArrayList(Track) = .empty,
    media: std.ArrayList(Media) = .empty,
    next_id: Id = 1,
    /// Bumped on every successful apply; the engine and UI use it to see staleness.
    revision: u64 = 0,

    pub fn deinit(p: *Project, gpa: std.mem.Allocator) void {
        for (p.tracks.items) |*t| {
            t.clips.deinit(gpa);
            t.devices.deinit(gpa);
            t.lanes.deinit(gpa);
        }
        p.tracks.deinit(gpa);
        p.media.deinit(gpa);
        p.* = undefined;
    }

    pub fn clone(p: *const Project, gpa: std.mem.Allocator) !Project {
        var c = p.*;
        c.tracks = .empty;
        c.media = try p.media.clone(gpa);
        errdefer c.media.deinit(gpa);
        try c.tracks.ensureTotalCapacity(gpa, p.tracks.items.len);
        errdefer c.deinit(gpa);
        for (p.tracks.items) |t| {
            var nt = t;
            nt.clips = try t.clips.clone(gpa);
            nt.devices = t.devices.clone(gpa) catch |e| {
                nt.clips.deinit(gpa);
                return e;
            };
            nt.lanes = t.lanes.clone(gpa) catch |e| {
                nt.clips.deinit(gpa);
                nt.devices.deinit(gpa);
                return e;
            };
            c.tracks.appendAssumeCapacity(nt);
        }
        return c;
    }

    fn newId(p: *Project) Id {
        defer p.next_id += 1;
        return p.next_id;
    }

    pub fn addMedia(p: *Project, gpa: std.mem.Allocator, path: []const u8, sample_rate: f64, channels: u8, frames: u64) !MediaId {
        const id: MediaId = @intCast(p.media.items.len + 1);
        try p.media.append(gpa, .{ .id = id, .path = Name.from(path), .sample_rate = sample_rate, .channels = channels, .frames = frames });
        return id;
    }

    pub fn findMedia(p: *const Project, id: MediaId) ?*const Media {
        for (p.media.items) |*m| if (m.id == id) return m;
        return null;
    }

    pub fn trackIndex(p: *const Project, id: Id) ?usize {
        for (p.tracks.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    pub fn findTrack(p: *Project, id: Id) ?*Track {
        const i = p.trackIndex(id) orelse return null;
        return &p.tracks.items[i];
    }

    pub const ClipLoc = struct { track: usize, clip: usize };

    pub fn findClip(p: *const Project, id: Id) ?ClipLoc {
        for (p.tracks.items, 0..) |t, ti| for (t.clips.items, 0..) |c, ci| if (c.id == id) return .{ .track = ti, .clip = ci };
        return null;
    }

    pub const DeviceLoc = struct { track: usize, device: usize };

    pub fn findDevice(p: *const Project, id: Id) ?DeviceLoc {
        for (p.tracks.items, 0..) |t, ti| for (t.devices.items, 0..) |d, di| if (d.id == id) return .{ .track = ti, .device = di };
        return null;
    }

    pub const LaneLoc = struct { track: usize, lane: usize };

    pub fn findLane(p: *const Project, id: Id) ?LaneLoc {
        for (p.tracks.items, 0..) |t, ti| for (t.lanes.items, 0..) |l, li| if (l.id == id) return .{ .track = ti, .lane = li };
        return null;
    }

    /// The effective D49 view mode for a clip: clip override, else track override, else global.
    pub fn effectiveViewMode(p: *const Project, track: *const Track, clip: *const Clip) ViewMode {
        return clip.view_mode orelse track.view_mode orelse p.view_mode;
    }

    pub fn apply(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
        var out: Applied = .{};
        switch (cmd) {
            .add_track => |a| {
                const t: Track = .{ .id = p.newId(), .name = a.name, .color = a.color };
                const at = if (a.index) |i| @min(i, p.tracks.items.len) else p.tracks.items.len;
                try p.tracks.insert(gpa, at, t);
                out.created = t.id;
            },
            .remove_track => |a| {
                const i = p.trackIndex(a.track) orelse return error.NotFound;
                var t = p.tracks.orderedRemove(i);
                t.clips.deinit(gpa);
                t.devices.deinit(gpa);
                t.lanes.deinit(gpa);
            },
            .rename_track => |a| (p.findTrack(a.track) orelse return error.NotFound).name = a.name,
            .set_track_color => |a| (p.findTrack(a.track) orelse return error.NotFound).color = a.color,
            .set_track_gain => |a| {
                if (!(a.db >= -150 and a.db <= 24)) return error.BadValue;
                (p.findTrack(a.track) orelse return error.NotFound).gain_db = a.db;
            },
            .set_track_pan => |a| {
                if (!(a.pan >= -1 and a.pan <= 1)) return error.BadValue;
                (p.findTrack(a.track) orelse return error.NotFound).pan = a.pan;
            },
            .set_track_mute => |a| (p.findTrack(a.track) orelse return error.NotFound).mute = a.on,
            .set_track_solo => |a| (p.findTrack(a.track) orelse return error.NotFound).solo = a.on,
            .set_track_arm => |a| (p.findTrack(a.track) orelse return error.NotFound).arm = a.on,
            .set_track_input => |a| (p.findTrack(a.track) orelse return error.NotFound).input = a.input,
            .move_track => |a| {
                const i = p.trackIndex(a.track) orelse return error.NotFound;
                const t = p.tracks.orderedRemove(i);
                p.tracks.insertAssumeCapacity(@min(a.index, p.tracks.items.len), t);
            },

            .add_clip => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                const m = p.findMedia(a.media) orelse return error.NotFound;
                if (a.length <= 0 or a.offset > m.frames) return error.BadValue;
                const c: Clip = .{
                    .id = p.next_id,
                    .name = a.name,
                    .color = a.color orelse t.color,
                    .media = a.media,
                    .start = a.start,
                    .length = a.length,
                    .offset = a.offset,
                };
                try t.clips.append(gpa, c);
                p.next_id += 1;
                out.created = c.id;
            },
            .move_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const dst = p.trackIndex(a.track) orelse return error.NotFound;
                var c = p.tracks.items[loc.track].clips.items[loc.clip];
                c.start = a.start;
                if (dst == loc.track) {
                    p.tracks.items[dst].clips.items[loc.clip] = c;
                } else {
                    const src = &p.tracks.items[loc.track];
                    const d = &p.tracks.items[dst];
                    var pinned: usize = 0;
                    for (src.lanes.items) |l| pinned += @intFromBool(l.clip == a.clip);
                    try d.clips.ensureUnusedCapacity(gpa, 1);
                    try d.lanes.ensureUnusedCapacity(gpa, pinned);
                    _ = src.clips.orderedRemove(loc.clip);
                    d.clips.appendAssumeCapacity(c);
                    var li: usize = 0;
                    while (li < src.lanes.items.len) {
                        if (src.lanes.items[li].clip == a.clip) d.lanes.appendAssumeCapacity(src.lanes.orderedRemove(li)) else li += 1;
                    }
                }
            },
            .trim_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const c = &p.tracks.items[loc.track].clips.items[loc.clip];
                const m = p.findMedia(c.media) orelse return error.NotFound;
                if (a.length <= 0 or a.offset > m.frames) return error.BadValue;
                c.start = a.start;
                c.length = a.length;
                c.offset = a.offset;
            },
            .set_clip_gain => |a| {
                if (!(a.db >= -150 and a.db <= 24)) return error.BadValue;
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                p.tracks.items[loc.track].clips.items[loc.clip].gain_db = a.db;
            },
            .rename_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                p.tracks.items[loc.track].clips.items[loc.clip].name = a.name;
            },
            .remove_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const t = &p.tracks.items[loc.track];
                _ = t.clips.orderedRemove(loc.clip);
                var li: usize = 0;
                while (li < t.lanes.items.len) {
                    if (t.lanes.items[li].clip == a.clip) _ = t.lanes.orderedRemove(li) else li += 1;
                }
            },
            .set_clip_fades => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const c = &p.tracks.items[loc.track].clips.items[loc.clip];
                if (a.fade_in < 0 or a.fade_out < 0 or a.fade_in + a.fade_out > c.length) return error.BadValue;
                c.fade_in = a.fade_in;
                c.fade_out = a.fade_out;
                c.fade_shape = a.shape;
            },

            .add_device => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                const d: Device = .{ .id = p.next_id, .kind = a.kind };
                const at = if (a.index) |i| @min(i, t.devices.items.len) else t.devices.items.len;
                try t.devices.insert(gpa, at, d);
                p.next_id += 1;
                out.created = d.id;
            },
            .add_plugin => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                if (a.uid.len == 0) return error.BadValue;
                const d: Device = .{ .id = p.next_id, .kind = .plugin, .plugin = .{ .format = a.format, .uid = a.uid, .name = a.name, .sandbox = a.sandbox } };
                const at = if (a.index) |i| @min(i, t.devices.items.len) else t.devices.items.len;
                try t.devices.insert(gpa, at, d);
                p.next_id += 1;
                out.created = d.id;
            },
            .set_plugin_state => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                const d = &p.tracks.items[loc.track].devices.items[loc.device];
                if (d.kind != .plugin) return error.BadValue;
                d.plugin.state_path = a.state_path;
            },
            .set_plugin_sandbox => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                const d = &p.tracks.items[loc.track].devices.items[loc.device];
                if (d.kind != .plugin) return error.BadValue;
                d.plugin.sandbox = a.on;
            },
            .set_shape => |a| {
                if (!a.shape.valid()) return error.BadValue;
                if (p.findDevice(a.target)) |loc| {
                    const d = &p.tracks.items[loc.track].devices.items[loc.device];
                    if (d.kind != .shaper) return error.BadValue;
                    d.shape = a.shape;
                } else if (p.findLane(a.target)) |loc| {
                    p.tracks.items[loc.track].lanes.items[loc.lane].shape = a.shape;
                } else return error.NotFound;
            },
            .add_shaper_lane => |a| {
                const ti = p.trackIndex(a.track) orelse return error.NotFound;
                if (a.clip != none) {
                    const cl = p.findClip(a.clip) orelse return error.NotFound;
                    if (cl.track != ti) return error.BadValue;
                }
                var l: Lane = .{ .id = p.next_id, .clip = a.clip, .shape = .{ .target = a.target } };
                // pan rests at centre; the other targets rest at full (WS-S)
                if (a.target == .pan) {
                    l.shape.points[0].y = 0.5;
                    l.shape.points[1].y = 0.5;
                }
                try p.tracks.items[ti].lanes.append(gpa, l);
                p.next_id += 1;
                out.created = l.id;
            },
            .set_lane_on => |a| {
                const loc = p.findLane(a.lane) orelse return error.NotFound;
                p.tracks.items[loc.track].lanes.items[loc.lane].on = a.on;
            },
            .remove_lane => |a| {
                const loc = p.findLane(a.lane) orelse return error.NotFound;
                _ = p.tracks.items[loc.track].lanes.orderedRemove(loc.lane);
            },
            .remove_device => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                _ = p.tracks.items[loc.track].devices.orderedRemove(loc.device);
            },
            .set_device_bypass => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                p.tracks.items[loc.track].devices.items[loc.device].bypass = a.on;
            },
            .set_eq_band => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                if (a.band >= eq_bands) return error.BadValue;
                const v = a.value;
                if (!(v.freq_hz >= 10 and v.freq_hz <= 30_000 and v.gain_db >= -30 and v.gain_db <= 30 and v.q > 0.01 and v.q <= 40)) return error.BadValue;
                if (v.slope_db < 6 or v.slope_db > 96 or v.slope_db % 6 != 0) return error.BadValue;
                p.tracks.items[loc.track].devices.items[loc.device].eq[a.band] = v;
            },

            .set_tempo => |a| {
                if (!(a.bpm >= 20 and a.bpm <= 999)) return error.BadValue;
                p.tempo_bpm = a.bpm;
            },
            .set_view_mode => |a| switch (a.target) {
                .global => p.view_mode = a.mode orelse return error.BadValue,
                .track => (p.findTrack(a.id) orelse return error.NotFound).view_mode = a.mode,
                .clip => {
                    const loc = p.findClip(a.id) orelse return error.NotFound;
                    p.tracks.items[loc.track].clips.items[loc.clip].view_mode = a.mode;
                },
            },
        }
        p.revision += 1;
        return out;
    }
};

/// Undo/redo by snapshot. `do` applies a command and records the state before it.
/// Consecutive commands with the same `coalesce` key (e.g. one knob drag) form one undo step.
pub const History = struct {
    undo_stack: std.ArrayList(Project) = .empty,
    redo_stack: std.ArrayList(Project) = .empty,
    limit: usize = 200,
    last_key: u64 = 0,

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        for (h.undo_stack.items) |*s| s.deinit(gpa);
        for (h.redo_stack.items) |*s| s.deinit(gpa);
        h.undo_stack.deinit(gpa);
        h.redo_stack.deinit(gpa);
    }

    /// `coalesce` = 0 always makes a new undo step.
    pub fn do(h: *History, gpa: std.mem.Allocator, p: *Project, cmd: Command, coalesce: u64) ApplyError!Applied {
        const merge = coalesce != 0 and coalesce == h.last_key and h.undo_stack.items.len > 0;
        var before: ?Project = if (merge) null else try p.clone(gpa);
        errdefer if (before) |*b| b.deinit(gpa);
        const r = try p.apply(gpa, cmd);
        if (before) |b| {
            if (h.undo_stack.items.len == h.limit) {
                var old = h.undo_stack.orderedRemove(0);
                old.deinit(gpa);
            }
            try h.undo_stack.append(gpa, b);
            before = null;
        }
        for (h.redo_stack.items) |*s| s.deinit(gpa);
        h.redo_stack.clearRetainingCapacity();
        h.last_key = coalesce;
        return r;
    }

    pub fn undo(h: *History, gpa: std.mem.Allocator, p: *Project) !bool {
        var prev = h.undo_stack.pop() orelse return false;
        errdefer prev.deinit(gpa);
        try h.redo_stack.append(gpa, p.*);
        const rev = p.revision;
        p.* = prev;
        p.revision = rev + 1;
        h.last_key = 0;
        return true;
    }

    pub fn redo(h: *History, gpa: std.mem.Allocator, p: *Project) !bool {
        var next = h.redo_stack.pop() orelse return false;
        errdefer next.deinit(gpa);
        try h.undo_stack.append(gpa, p.*);
        const rev = p.revision;
        p.* = next;
        p.revision = rev + 1;
        h.last_key = 0;
        return true;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn demo(gpa: std.mem.Allocator) !Project {
    var p: Project = .{};
    _ = try p.addMedia(gpa, "media/0001-test.wav", 48_000, 2, 480_000);
    return p;
}

test "add track, clip, device; move and trim; remove" {
    const gpa = testing.allocator;
    var p = try demo(gpa);
    defer p.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = time.bars(1, 4) } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .eq } })).created;
    try testing.expect(c != t1 and d != c);

    _ = try p.apply(gpa, .{ .move_clip = .{ .clip = c, .track = t2, .start = time.quarters(2) } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].clips.items.len);
    try testing.expectEqual(time.quarters(2), p.tracks.items[1].clips.items[0].start);

    _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = time.quarters(3), .length = time.quarters(1), .offset = 24_000 } });
    try testing.expectEqual(@as(u64, 24_000), p.tracks.items[1].clips.items[0].offset);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = 0, .length = 0, .offset = 0 } }));

    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 2, .value = .{ .on = true, .freq_hz = 3000, .gain_db = -4, .q = 2 } } });
    try testing.expectEqual(@as(f32, -4), p.tracks.items[1].devices.items[0].eq[2].gain_db);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 9, .value = .{} } }));

    _ = try p.apply(gpa, .{ .remove_track = .{ .track = t2 } });
    try testing.expectEqual(@as(usize, 1), p.tracks.items.len);
    try testing.expectEqual(@as(?Project.ClipLoc, null), p.findClip(c));
}

test "view mode inheritance (D49)" {
    const gpa = testing.allocator;
    var p = try demo(gpa);
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 100 } })).created;
    const tr = &p.tracks.items[0];
    try testing.expectEqual(ViewMode.rainbow, p.effectiveViewMode(tr, &tr.clips.items[0]));
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .track, .id = t, .mode = .three_band } });
    try testing.expectEqual(ViewMode.three_band, p.effectiveViewMode(tr, &tr.clips.items[0]));
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .clip, .id = c, .mode = .spectrogram } });
    try testing.expectEqual(ViewMode.spectrogram, p.effectiveViewMode(tr, &tr.clips.items[0]));
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .clip, .id = c, .mode = null } });
    try testing.expectEqual(ViewMode.three_band, p.effectiveViewMode(tr, &tr.clips.items[0]));
}

test "undo/redo with coalesced drags" {
    const gpa = testing.allocator;
    var p = try demo(gpa);
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Bass") } }, 0)).created;
    // a fader drag: many commands, one undo step
    var db: f32 = 0;
    while (db > -12) : (db -= 1) _ = try h.do(gpa, &p, .{ .set_track_gain = .{ .track = t, .db = db } }, 0xD8A6);
    try testing.expectEqual(@as(f32, -11), p.tracks.items[0].gain_db);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(@as(f32, 0), p.tracks.items[0].gain_db);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
    try testing.expect(!try h.undo(gpa, &p));
    try testing.expect(try h.redo(gpa, &p));
    try testing.expect(try h.redo(gpa, &p));
    try testing.expectEqual(@as(f32, -11), p.tracks.items[0].gain_db);
}

test "name never splits utf-8" {
    const n = Name.from("Ž" ** 30); // 60 bytes, 2 per char
    try testing.expect(std.unicode.utf8ValidateSlice(n.slice()));
    try testing.expectEqual(@as(u8, 48), n.len);
}

test "M2: fades, shaper device + lanes, plugins" {
    const gpa = testing.allocator;
    var p = try demo(gpa);
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("A") } }, 0)).created;
    const t2 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("B") } }, 0)).created;
    const c = (try h.do(gpa, &p, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = time.bars(1, 4) } }, 0)).created;

    _ = try h.do(gpa, &p, .{ .set_clip_fades = .{ .clip = c, .fade_in = time.quarters(0.5), .fade_out = time.quarters(1) } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_clip_fades = .{ .clip = c, .fade_in = time.bars(1, 4), .fade_out = 1 } }));

    const sh = (try h.do(gpa, &p, .{ .add_device = .{ .track = t1, .kind = .shaper } }, 0)).created;
    var shape: Shape = .{ .target = .volume, .rate = .eighth, .n = 3 };
    shape.points[0] = .{ .x = 0, .y = 0 };
    shape.points[1] = .{ .x = 0.1, .y = 1, .bend = -0.5 };
    shape.points[2] = .{ .x = 1, .y = 0.2 };
    _ = try h.do(gpa, &p, .{ .set_shape = .{ .target = sh, .shape = shape } }, 0);
    try testing.expectEqual(@as(u8, 3), p.tracks.items[0].devices.items[0].shape.n);
    var bad = shape;
    bad.points[1].x = 2;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shape = .{ .target = sh, .shape = bad } }));

    const lane = (try h.do(gpa, &p, .{ .add_shaper_lane = .{ .track = t1, .clip = c, .target = .pan } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .set_shape = .{ .target = lane, .shape = shape } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_shaper_lane = .{ .track = t2, .clip = c } }));
    // a clip-pinned lane follows its clip to another track, and dies with it
    _ = try h.do(gpa, &p, .{ .move_clip = .{ .clip = c, .track = t2, .start = 0 } }, 0);
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].lanes.items.len);
    try testing.expectEqual(lane, p.tracks.items[1].lanes.items[0].id);
    _ = try h.do(gpa, &p, .{ .remove_clip = .{ .clip = c } }, 0);
    try testing.expectEqual(@as(?Project.LaneLoc, null), p.findLane(lane));

    const pl = (try h.do(gpa, &p, .{ .add_plugin = .{ .track = t2, .format = .clap, .uid = Name.from("org.surge-synth-team.surge-xt-fx"), .name = Name.from("Surge XT Effects") } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .set_plugin_state = .{ .device = pl, .state_path = Name.from("plugins/ab12.bin") } }, 0);
    try testing.expectEqualStrings("plugins/ab12.bin", p.tracks.items[1].devices.items[0].plugin.state_path.slice());
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_plugin_sandbox = .{ .device = sh, .on = true } }));

    // undo all the way back keeps memory clean (leak check by testing allocator)
    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}
