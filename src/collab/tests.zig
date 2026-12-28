//! WS-M tests: schema round trip, fuzzed two-peer convergence over every Command variant,
//! per-user undo, iroh join with media transfer + wrong-secret rejection, drags and presence.
const std = @import("std");
const core = @import("core");
const collab = @import("root.zig");
const schema = collab.schema;
const ffi = collab.ffi;
const P = core.project;
const Command = core.Command;
const Name = core.Name;
const testing = std.testing;
const Session = collab.Session;

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(f: *anyopaque) c_int;
extern "c" fn fwrite(p: [*]const u8, size: usize, n: usize, f: *anyopaque) usize;
extern "c" fn fread(p: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;

pub fn tmpDir(buf: *[64]u8) []const u8 {
    const t = "/tmp/3daw-collab-XXXXXX";
    @memcpy(buf[0..t.len], t);
    buf[t.len] = 0;
    const r = mkdtemp(@ptrCast(buf)) orelse @panic("mkdtemp");
    return std.mem.span(r);
}

pub fn writeFile(path: [:0]const u8, bytes: []const u8) void {
    const f = fopen(path, "wb") orelse @panic("fopen");
    _ = fwrite(bytes.ptr, 1, bytes.len, f);
    _ = fclose(f);
}

pub fn readFile(gpa: std.mem.Allocator, path: [:0]const u8, max: usize) ![]u8 {
    const f = fopen(path, "rb") orelse return error.FileNotFound;
    defer _ = fclose(f);
    const buf = try gpa.alloc(u8, max);
    const n = fread(buf.ptr, 1, max, f);
    return gpa.realloc(buf, n);
}

pub fn canon(gpa: std.mem.Allocator, s: *Session) ![]u8 {
    _ = try s.refresh();
    return schema.canonical(gpa, &s.cur);
}

/// A fresh rebuild from the document (bypassing the adopted scratch copy).
fn canonFresh(gpa: std.mem.Allocator, s: *Session) ![]u8 {
    s.cur_version = -1;
    return canon(gpa, s);
}

pub fn demoProject(gpa: std.mem.Allocator) !P.Project {
    var p: P.Project = .{};
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 2, 480_000);
    _ = try p.addMedia(gpa, "media/0002-b.wav", 44_100, 1, 96_000);
    return p;
}

// ---------------------------------------------------------------- random commands

const names = [_][]const u8{ "Drums", "Bass", "Vox", "Keys", "Ž-pad", "FX", "Gtr" };

fn pick(r: std.Random, comptime T: type, items: []const T) ?*const T {
    if (items.len == 0) return null;
    return &items[r.uintLessThan(usize, items.len)];
}

fn anyTrack(r: std.Random, p: *const P.Project) core.Id {
    if (r.uintLessThan(u8, 20) == 0) return 0xdead; // sometimes a missing id
    return if (pick(r, P.Track, p.tracks.items)) |t| t.id else 0xdead;
}

/// A Tune device when the project has one (most random devices are not).
fn anyTuneDevice(r: std.Random, p: *const P.Project) core.Id {
    for (p.tracks.items) |t| for (t.devices.items) |d| if (d.kind == .tune and r.uintLessThan(u8, 4) != 0) return d.id;
    return anyOf(r, p, "devices");
}

fn anyOf(r: std.Random, p: *const P.Project, comptime field: []const u8) core.Id {
    if (r.uintLessThan(u8, 20) == 0) return 0xbeef;
    var n: usize = 0;
    for (p.tracks.items) |t| n += @field(t, field).items.len;
    if (n == 0) return 0xbeef;
    var k = r.uintLessThan(usize, n);
    for (p.tracks.items) |t| {
        if (k < @field(t, field).items.len) return @field(t, field).items[k].id;
        k -= @field(t, field).items.len;
    }
    unreachable;
}

fn randShape(r: std.Random) P.Shape {
    var s: P.Shape = .{
        .target = r.enumValue(P.ShapeTarget),
        .rate = r.enumValue(P.ShapeRate),
        .free_hz = 0.1 + r.float(f32) * 20,
        .depth = r.float(f32),
        .phase = r.float(f32) * 0.99,
        .n = 2 + r.uintLessThan(u8, 6),
    };
    var x: f32 = 0;
    for (0..s.n) |i| {
        s.points[i] = .{ .x = x, .y = r.float(f32), .bend = r.float(f32) * 2 - 1 };
        if (r.uintLessThan(u8, 3) == 0) s.points[i].seg = r.enumValue(P.curves.Seg);
        if (r.uintLessThan(u8, 5) == 0) s.points[i].tan = r.float(f32) * 2 - 1;
        x = @min(1, x + r.float(f32) * 0.3);
    }
    if (r.uintLessThan(u8, 4) == 0) {
        s.src = r.enumValue(P.curves.Source);
        s.wave = r.enumValue(P.curves.Wave);
        for (&s.sp) |*v| v.* = r.float(f32) * 10;
    }
    return s;
}

/// M5: a compressor if there is one (set_sidechain only applies to compressors), else any device.
fn anyCompressor(r: std.Random, p: *const P.Project) core.Id {
    var n: u32 = 0;
    for (p.tracks.items) |t| for (t.devices.items) |d| {
        n += @intFromBool(d.kind == .compressor);
    };
    if (n == 0) return anyOf(r, p, "devices");
    var k = r.uintLessThan(u32, n);
    for (p.tracks.items) |t| for (t.devices.items) |d| if (d.kind == .compressor) {
        if (k == 0) return d.id;
        k -= 1;
    };
    unreachable;
}

/// The first device of `kind` (more DeviceKinds make a random pick of the right kind rarer).
fn kindDevice(p: *const P.Project, kind: P.DeviceKind) ?core.Id {
    for (p.tracks.items) |t| for (t.devices.items) |d| if (d.kind == kind) return d.id;
    return null;
}

fn randAddr(r: std.Random, p: *const P.Project) P.ParamAddr {
    if (r.uintLessThan(u8, 15) == 0) return .{ .owner = 0xdead, .param = 0 };
    if (r.boolean()) return .{ .owner = anyTrack(r, p), .param = r.uintLessThan(u32, 3) }; // 2 = invalid
    if (r.uintLessThan(u8, 6) == 0) return .{ .owner = anyOf(r, p, "pads"), .param = r.uintLessThan(u32, 18) }; // drum pad params (16, 17 invalid)
    const d = anyOf(r, p, "devices");
    const loc = p.findDevice(d) orelse return .{ .owner = d, .param = 0 };
    return .{ .owner = d, .param = switch (p.tracks.items[loc.track].devices.items[loc.device].kind) {
        .eq => P.params.eq(r.uintLessThan(u32, 8), r.uintLessThan(u32, 5)),
        .shaper => r.uintLessThan(u32, 3),
        .plugin => r.uintLessThan(u32, 4),
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => r.uintLessThan(u32, 20), // some invalid
    } };
}

const M5Slot = struct { new: [4]P.NewNote = undefined, edits: [4]P.NoteEdit = undefined, ids: [4]core.Id = undefined };
var m5_slots: [8]M5Slot = @splat(.{});
var m5_next: usize = 0;
const AutoSlot = struct { new: [5]P.auto_takes.NewAutoPoint = undefined, edits: [5]P.auto_takes.AutoEdit = undefined, ids: [5]core.Id = undefined };
var auto_slots: [16]AutoSlot = @splat(.{});
var auto_next: usize = 0;
fn autoSlot() *AutoSlot {
    auto_next = (auto_next + 1) % auto_slots.len;
    return &auto_slots[auto_next];
}

var span_slots: [16][4]P.session.cmd.Span = undefined;
var span_next: usize = 0;

fn anyScene(r: std.Random, p: *const P.Project) core.Id {
    if (p.scenes.items.len == 0 or r.uintLessThan(u8, 20) == 0) return 0xcafe;
    return p.scenes.items[r.uintLessThan(usize, p.scenes.items.len)].id;
}

/// A main-lane audio clip: its track and extent (for bounces that apply).
fn anyClipLoc(r: std.Random, p: *const P.Project) ?struct { track: core.Id, start: core.Tick, length: core.Tick } {
    var n: usize = 0;
    for (p.tracks.items) |t| for (t.clips.items) |c| {
        if (c.lane == P.none) n += 1;
    };
    if (n == 0) return null;
    var k = r.uintLessThan(usize, n);
    for (p.tracks.items) |t| for (t.clips.items) |c| if (c.lane == P.none) {
        if (k == 0) return .{ .track = t.id, .start = c.start, .length = c.length };
        k -= 1;
    };
    return null;
}

fn anyClipId(r: std.Random, p: *const P.Project) core.Id {
    return if (r.boolean()) anyOf(r, p, "clips") else anyOf(r, p, "midi_clips");
}

fn randLaunch(r: std.Random) P.session.Launch {
    return .{ .mode = r.enumValue(P.session.LaunchMode), .quant = r.enumValue(P.session.Quant), .legato = r.boolean(), .loop = r.boolean(), .follow = .{ .on = r.boolean(), .linked = r.boolean(), .count = r.intRangeAtMost(u16, 0, 4), .time = r.intRangeAtMost(i64, 0, 8) * 705_600, .a = r.enumValue(P.session.FollowAct), .b = r.enumValue(P.session.FollowAct), .chance_a = r.intRangeAtMost(u8, 0, 110), .jump_a = r.uintLessThan(u16, 6), .jump_b = r.uintLessThan(u16, 6) } };
}

fn m5Slot() *M5Slot {
    m5_next = (m5_next + 1) % m5_slots.len;
    return &m5_slots[m5_next];
}

/// Set by the fuzz test to steer some commands toward variants that have not been applied yet, so
/// coverage of every Command variant does not depend on luck as variants are added.
var force_tag: ?std.meta.Tag(Command) = null;

pub fn randomCommand(r: std.Random, p: *const P.Project) Command {
    const Tag = std.meta.Tag(Command);
    const tags = comptime std.enums.values(Tag);
    // keep removals rarer so the project grows
    var tag = tags[r.uintLessThan(usize, tags.len)];
    if ((tag == .remove_track or tag == .remove_clip or tag == .remove_device or tag == .remove_lane or tag == .remove_auto_lane or tag == .remove_modulator) and r.boolean())
        tag = if (r.boolean()) .add_clip else .add_track;
    // automation points are the bulk of real projects
    if (tag == .add_track and r.boolean()) tag = .add_auto_point;
    if (tag == .add_clip and r.boolean()) tag = .add_auto_lane;
    if (tag == .set_tempo and r.boolean()) tag = .remove_auto_point;
    if (tag == .set_track_kind and r.boolean()) tag = .add_note;
    if ((tag == .remove_midi_clip or tag == .remove_note) and r.boolean()) tag = .add_midi_clip;
    if (force_tag) |f| tag = f; // coverage steering (fuzz test): the least-applied variant
    // M4 added four variants; keep the rarer route edits covered on every seed
    if (tag == .remove_send and r.boolean()) tag = .set_route;
    if (tag == .set_view_mode and r.boolean()) tag = .set_send; // a send needs a return track: give it more tries
    if (tag == .add_goodizer and r.uintLessThan(u8, 4) != 0) tag = .set_fx_param; // M5: 5 devices per goodizer
    if (tag == .set_fx_param and r.uintLessThan(u8, 3) == 0) tag = .set_sidechain;
    // M5 MIDI: six more variants dilute the rest; lend their turns to the rare ones
    if (tag == .set_track_midi_input and r.boolean()) tag = .set_send;
    if (tag == .legato_notes and r.boolean()) tag = .set_track_role;
    // D62/D63: six shaper variants; the move needs a hosted module first
    if ((tag == .set_shape_preset or tag == .set_shape_input) and r.boolean()) tag = .move_shaper_module;
    // freeze/bounce: four variants; flatten needs a frozen track first
    if (tag == .unfreeze_track and r.boolean()) tag = .set_track_freeze;
    if (tag == .flatten_track and r.uintLessThan(u8, 3) == 0) tag = .set_track_freeze;
    // D155: one more variant; lend its turns to the sampler zones (edits need a zone first)
    if (tag == .set_track_width and r.boolean()) tag = if (r.boolean()) .add_zone else .edit_zone;
    const nm = Name.from(names[r.uintLessThan(usize, names.len)]);
    const media: core.MediaId = if (pick(r, P.Media, p.media.items)) |m| m.id else 1;
    return switch (tag) {
        .add_track => .{ .add_track = .{ .name = nm, .color = r.int(u32) & 0xffffff, .index = if (r.boolean()) r.uintLessThan(u32, 6) else null } },
        .remove_track => .{ .remove_track = .{ .track = anyTrack(r, p) } },
        .rename_track => .{ .rename_track = .{ .track = anyTrack(r, p), .name = nm } },
        .set_track_color => .{ .set_track_color = .{ .track = anyTrack(r, p), .color = r.int(u32) & 0xffffff } },
        .set_track_gain => .{ .set_track_gain = .{ .track = anyTrack(r, p), .db = r.float(f32) * 60 - 50 } },
        .set_track_pan => .{ .set_track_pan = .{ .track = anyTrack(r, p), .pan = r.float(f32) * 2.2 - 1.1 } },
        .set_track_width => .{ .set_track_width = .{ .track = anyTrack(r, p), .width = r.float(f32) * 2.4 - 0.2 } }, // D155; some out of range
        .set_track_mute => .{ .set_track_mute = .{ .track = anyTrack(r, p), .on = r.boolean() } },
        // Live's crossfader (docs/live-gaps.md); some values out of range are rejected
        .set_track_xfade => .{ .set_track_xfade = .{ .track = anyTrack(r, p), .side = r.enumValue(P.XfadeSide) } },
        .set_crossfader => .{ .set_crossfader = .{ .value = r.float(f32) * 2.4 - 1.2, .curve = if (r.boolean()) r.enumValue(P.XfadeCurve) else null } },
        .set_track_solo => .{ .set_track_solo = .{ .track = anyTrack(r, p), .on = r.boolean() } },
        .set_track_arm => .{ .set_track_arm = .{ .track = anyTrack(r, p), .on = r.boolean() } },
        .set_track_input => .{ .set_track_input = .{ .track = anyTrack(r, p), .input = r.uintLessThan(u8, 8) } },
        .move_track => .{ .move_track = .{ .track = anyTrack(r, p), .index = r.uintLessThan(u32, 8) } },
        .add_clip => .{ .add_clip = .{
            .track = anyTrack(r, p),
            .media = media,
            .start = r.intRangeAtMost(i64, 0, 64) * 705_600,
            .length = r.intRangeAtMost(i64, 1, 16) * 705_600,
            .offset = r.uintLessThan(u64, 90_000),
            .name = nm,
            .color = if (r.boolean()) r.int(u32) & 0xffffff else null,
        } },
        .move_clip => .{ .move_clip = .{ .clip = anyOf(r, p, "clips"), .track = anyTrack(r, p), .start = r.intRangeAtMost(i64, 0, 64) * 705_600 } },
        .trim_clip => .{ .trim_clip = .{ .clip = anyOf(r, p, "clips"), .start = r.intRangeAtMost(i64, 0, 64) * 705_600, .length = r.intRangeAtMost(i64, 0, 16) * 705_600, .offset = r.uintLessThan(u64, 90_000) } },
        .set_clip_gain => .{ .set_clip_gain = .{ .clip = anyOf(r, p, "clips"), .db = r.float(f32) * 40 - 30 } },
        .rename_clip => .{ .rename_clip = .{ .clip = anyOf(r, p, "clips"), .name = nm } },
        .set_clip_loop => blk: {
            const st = r.intRangeAtMost(i64, 0, 4) * 176_400;
            break :blk .{ .set_clip_loop = .{ .clip = if (r.boolean()) anyOf(r, p, "clips") else anyOf(r, p, "midi_clips"), .on = r.boolean(), .start = st, .end = st + r.intRangeAtMost(i64, 1, 4) * 176_400 } };
        },
        .set_clip_color => .{ .set_clip_color = .{ .clip = if (r.boolean()) anyOf(r, p, "clips") else anyOf(r, p, "midi_clips"), .color = if (r.uintLessThan(u8, 10) == 0) 0x1000000 else r.int(u32) & 0xffffff } },
        .remove_clip => .{ .remove_clip = .{ .clip = anyOf(r, p, "clips") } },
        .set_clip_fades => .{ .set_clip_fades = .{ .clip = anyOf(r, p, "clips"), .fade_in = r.intRangeAtMost(i64, 0, 4) * 176_400, .fade_out = r.intRangeAtMost(i64, 0, 4) * 176_400, .shape = r.enumValue(P.FadeShape) } },
        .add_device => .{ .add_device = .{ .track = anyTrack(r, p), .kind = if (r.uintLessThan(u8, 6) == 0) .tune else r.enumValue(P.DeviceKind), .index = if (r.boolean()) r.uintLessThan(u32, 4) else null } },
        .add_plugin => .{ .add_plugin = .{ .track = anyTrack(r, p), .format = r.enumValue(P.PluginFormat), .uid = Name.from("org.example.fx"), .name = nm, .index = if (r.boolean()) 0 else null, .sandbox = r.boolean() } },
        .set_plugin_state => .{ .set_plugin_state = .{ .device = anyOf(r, p, "devices"), .state_path = Name.from(if (r.boolean()) "plugins/ab12.bin" else "plugins/cd34.bin") } },
        .set_plugin_sandbox => .{ .set_plugin_sandbox = .{ .device = anyOf(r, p, "devices"), .on = r.boolean() } },
        .set_shape => .{ .set_shape = .{ .target = if (r.boolean()) anyOf(r, p, "devices") else anyOf(r, p, "lanes"), .shape = randShape(r) } },
        .add_shaper_lane => blk: {
            const t = anyTrack(r, p);
            var clip: core.Id = P.none;
            if (r.boolean()) if (p.trackIndex(t)) |ti| if (pick(r, P.Clip, p.tracks.items[ti].clips.items)) |c| {
                clip = c.id;
            };
            break :blk .{ .add_shaper_lane = .{ .track = t, .clip = clip, .target = r.enumValue(P.ShapeTarget) } };
        },
        // ---- Shaper modules (D62)
        .add_shaper_module => .{ .add_shaper_module = .{ .device = if (r.uintLessThan(u8, 4) != 0) kindDevice(p, .shaper) orelse return .{ .add_device = .{ .track = anyTrack(r, p), .kind = .shaper } } else anyOf(r, p, "devices"), .target = r.enumValue(P.ShapeTarget), .index = if (r.boolean()) r.uintLessThan(u32, 3) else null } },
        .move_shaper_module => .{ .move_shaper_module = .{ .lane = blk: {
            var found: ?core.Id = null; // a hosted module, else add one so later rounds can move it
            for (p.tracks.items) |t| for (t.lanes.items) |l| if (l.host != P.none and (found == null or r.boolean())) {
                found = l.id;
            };
            break :blk found orelse return .{ .add_shaper_module = .{ .device = anyOf(r, p, "devices"), .target = r.enumValue(P.ShapeTarget) } };
        }, .index = r.uintLessThan(u32, 4) } },
        .set_shaper_param => .{ .set_shaper_param = .{ .target = if (r.boolean()) anyOf(r, p, "devices") else anyOf(r, p, "lanes"), .param = r.uintLessThan(u8, 5), .value = r.float(f32) * 40 - 10 } },
        .set_shape_preset => .{ .set_shape_preset = .{ .target = if (r.boolean()) anyOf(r, p, "devices") else anyOf(r, p, "lanes"), .preset = r.uintLessThan(u16, P.curve_presets.len + 1) } },
        .set_shape_input => .{ .set_shape_input = .{ .target = if (r.boolean()) anyOf(r, p, "devices") else anyOf(r, p, "lanes"), .input = if (r.boolean()) P.none else if (r.boolean()) anyOf(r, p, "lanes") else anyOf(r, p, "auto_lanes") } },
        .set_lane_on => .{ .set_lane_on = .{ .lane = if (r.uintLessThan(u8, 4) == 0) anyOf(r, p, "devices") else anyOf(r, p, "lanes"), .on = r.boolean() } },
        .remove_lane => .{ .remove_lane = .{ .lane = anyOf(r, p, "lanes") } },
        .remove_device => .{ .remove_device = .{ .device = anyOf(r, p, "devices") } },
        .set_device_bypass => .{ .set_device_bypass = .{ .device = anyOf(r, p, "devices"), .on = r.boolean() } },
        .set_eq_band => .{ .set_eq_band = .{ .device = anyOf(r, p, "devices"), .band = r.uintLessThan(u8, P.eq_bands + 1), .value = .{
            .on = r.boolean(),
            .kind = r.enumValue(P.EqBandKind),
            .freq_hz = 20 + r.float(f32) * 18_000,
            .gain_db = r.float(f32) * 40 - 20,
            .q = 0.1 + r.float(f32) * 10,
            .slope_db = 6 * (1 + r.uintLessThan(u8, 16)),
            .bypass = r.uintLessThan(u8, 4) == 0,
            .place = r.enumValue(P.EqPlace),
            .dyn = r.boolean(),
            .dyn_thresh_db = -r.float(f32) * 60,
            .dyn_range_db = r.float(f32) * 40 - 20,
            .dyn_ext = r.boolean(),
        } } },
        // ---- EQ v2
        .set_eq_config => .{ .set_eq_config = .{ .device = anyOf(r, p, "devices"), .value = .{
            .phase = r.enumValue(P.EqPhase),
            .lin_quality = r.enumValue(P.EqLinQuality),
            .auto_gain = r.boolean(),
            .out_gain_db = r.float(f32) * 30 - 15,
            .out_pan = r.float(f32) * 2 - 1,
            .gain_scale = r.float(f32) * 2,
            .ana_speed = r.enumValue(P.EqAnaSpeed),
            .collide = if (r.boolean()) anyTrack(r, p) else P.none,
            .width = 400 + r.uintLessThan(u16, 1200),
        } } },
        .add_auto_lane => .{ .add_auto_lane = .{ .track = anyTrack(r, p), .addr = randAddr(r, p) } },
        .set_auto_lane_on => .{ .set_auto_lane_on = .{ .lane = anyOf(r, p, "auto_lanes"), .on = r.boolean() } },
        .remove_auto_lane => .{ .remove_auto_lane = .{ .lane = anyOf(r, p, "auto_lanes") } },
        .add_auto_point => .{ .add_auto_point = .{ .lane = anyOf(r, p, "auto_lanes"), .tick = r.intRangeAtMost(i64, -1, 64) * 176_400, .value = r.float(f32) * 1.1, .bend = r.float(f32) * 2 - 1 } },
        .move_auto_point => .{ .move_auto_point = .{ .point = anyOf(r, p, "auto_points"), .tick = r.intRangeAtMost(i64, 0, 64) * 176_400, .value = r.float(f32) } },
        .set_auto_bend => .{ .set_auto_bend = .{ .point = anyOf(r, p, "auto_points"), .bend = r.float(f32) * 2.2 - 1.1 } },
        .remove_auto_point => .{ .remove_auto_point = .{ .point = anyOf(r, p, "auto_points") } },
        .add_modulator => .{ .add_modulator = .{ .track = anyTrack(r, p), .kind = r.enumValue(P.ModulatorKind), .name = nm } },
        .set_modulator_shape => .{ .set_modulator_shape = .{ .modulator = anyOf(r, p, "modulators"), .shape = randShape(r) } },
        .set_macro_value => .{ .set_macro_value = .{ .modulator = blk: {
            var found: ?core.Id = null;
            for (p.tracks.items) |t| for (t.modulators.items) |m| if (m.kind == .macro and (found == null or r.boolean())) {
                found = m.id;
            };
            break :blk found orelse return .{ .add_modulator = .{ .track = anyTrack(r, p), .kind = .macro, .name = nm } };
        }, .value = r.float(f32) * 1.05 } },
        .set_modulator_on => .{ .set_modulator_on = .{ .modulator = anyOf(r, p, "modulators"), .on = r.boolean() } },
        .set_modulator_source => .{ .set_modulator_source = .{ .modulator = anyOf(r, p, "modulators"), .source = if (r.boolean()) P.none else anyTrack(r, p), .smooth_ms = r.float(f32) * 100 } },
        .remove_modulator => .{ .remove_modulator = .{ .modulator = anyOf(r, p, "modulators") } },
        .add_route => .{ .add_route = .{ .modulator = anyOf(r, p, "modulators"), .addr = randAddr(r, p), .depth = r.float(f32) * 2 - 1, .bipolar = r.boolean() } },
        .set_route => .{ .set_route = .{ .route = anyOf(r, p, "routes"), .depth = r.float(f32) * 2.2 - 1.1, .bipolar = r.boolean() } },
        .remove_route => .{ .remove_route = .{ .route = anyOf(r, p, "routes") } },
        // M4 mixer
        .set_track_role => .{ .set_track_role = .{ .track = anyTrack(r, p), .role = blk: {
            // .main succeeds once per project: keep it rare so returns (for sends) still appear
            const role = r.enumValue(P.TrackRole);
            break :blk if (role == .main and r.uintLessThan(u8, 4) != 0) .ret else role;
        } } },
        .set_track_parent => .{ .set_track_parent = .{ .track = anyTrack(r, p), .parent = if (r.uintLessThan(u8, 4) == 0) P.none else anyTrack(r, p) } },
        .set_send => .{ .set_send = .{ .track = anyTrack(r, p), .target = blk: {
            for (p.tracks.items) |t| if (t.role == .ret and r.boolean()) break :blk t.id;
            break :blk anyTrack(r, p);
        }, .db = r.float(f32) * 40 - 30, .pre = r.boolean() } },
        .remove_send => .{ .remove_send = .{ .track = anyTrack(r, p), .target = anyTrack(r, p) } },
        .set_tempo => .{ .set_tempo = .{ .bpm = 60 + r.float(f64) * 140 } },
        // D117: locators (a bad id or tick is rejected), signature, monitor
        .set_signature => .{ .set_signature = .{ .beats = r.uintLessThan(u8, 9) } },
        .set_loop => blk: { // D162 (a bad brace is rejected)
            const s0 = r.intRangeAtMost(i64, -1, 16) * 705_600;
            break :blk .{ .set_loop = .{ .start = s0, .end = s0 + r.intRangeAtMost(i64, 0, 8) * 705_600, .on = r.boolean() } };
        },
        .add_locator => .{ .add_locator = .{ .tick = r.intRangeAtMost(i64, -1, 64) * 705_600, .name = nm } },
        .move_locator => .{ .move_locator = .{ .locator = if (pick(r, P.Locator, p.locators.items)) |l| l.id else 999_999, .tick = r.intRangeAtMost(i64, 0, 64) * 705_600 } },
        .rename_locator => .{ .rename_locator = .{ .locator = if (pick(r, P.Locator, p.locators.items)) |l| l.id else 999_999, .name = nm } },
        .remove_locator => .{ .remove_locator = .{ .locator = if (pick(r, P.Locator, p.locators.items)) |l| l.id else 999_999 } },
        .set_track_monitor => .{ .set_track_monitor = .{ .track = anyTrack(r, p), .monitor = r.enumValue(P.Monitor) } },
        // M4 MIDI
        .set_track_kind => .{ .set_track_kind = .{ .track = anyTrack(r, p), .kind = r.enumValue(P.TrackKind) } },
        .set_track_mpe => .{ .set_track_mpe = .{ .track = anyTrack(r, p), .on = r.boolean() } },
        .set_instrument => .{ .set_instrument = .{ .track = anyTrack(r, p), .format = r.enumValue(P.PluginFormat), .uid = Name.from(if (r.uintLessThan(u8, 5) == 0) "" else "org.example.synth"), .name = nm, .kind = switch (r.uintLessThan(u8, 5)) {
            0 => .sampler,
            1 => .drums,
            2 => .specimen,
            3 => .eq, // invalid
            else => .plugin,
        } } },
        .add_midi_clip => .{ .add_midi_clip = .{ .track = anyTrack(r, p), .start = r.intRangeAtMost(i64, -1, 64) * 705_600, .length = r.intRangeAtMost(i64, 0, 16) * 705_600, .name = nm, .color = if (r.boolean()) r.int(u32) & 0xffffff else null } },
        .move_midi_clip => .{ .move_midi_clip = .{ .clip = anyOf(r, p, "midi_clips"), .track = anyTrack(r, p), .start = r.intRangeAtMost(i64, 0, 64) * 705_600 } },
        .trim_midi_clip => .{ .trim_midi_clip = .{ .clip = anyOf(r, p, "midi_clips"), .start = r.intRangeAtMost(i64, 0, 64) * 705_600, .length = r.intRangeAtMost(i64, 0, 16) * 705_600, .offset = r.intRangeAtMost(i64, 0, 4) * 176_400 } },
        .rename_midi_clip => .{ .rename_midi_clip = .{ .clip = anyOf(r, p, "midi_clips"), .name = nm } },
        .set_midi_clip_mute => .{ .set_midi_clip_mute = .{ .clip = anyOf(r, p, "midi_clips"), .on = r.boolean() } },
        .remove_midi_clip => .{ .remove_midi_clip = .{ .clip = anyOf(r, p, "midi_clips") } },
        .add_note => .{ .add_note = .{ .clip = anyOf(r, p, "midi_clips"), .tick = r.intRangeAtMost(i64, -1, 32) * 88_200, .length = r.intRangeAtMost(i64, 0, 8) * 88_200, .key = r.uintLessThan(u8, 132), .velocity = r.float(f32) * 1.05 } },
        .move_note => .{ .move_note = .{ .note = anyOf(r, p, "notes"), .tick = r.intRangeAtMost(i64, 0, 32) * 88_200, .key = r.uintLessThan(u8, 130) } },
        .resize_note => .{ .resize_note = .{ .note = anyOf(r, p, "notes"), .tick = r.intRangeAtMost(i64, 0, 32) * 88_200, .length = r.intRangeAtMost(i64, 0, 8) * 88_200 } },
        .set_note_velocity => .{ .set_note_velocity = .{ .note = anyOf(r, p, "notes"), .velocity = r.float(f32) * 1.05 } },
        .set_note_expression => .{ .set_note_expression = .{ .note = anyOf(r, p, "notes"), .bend = r.float(f32) * 100 - 50, .pressure = r.float(f32), .timbre = r.float(f32), .pan = r.float(f32) * 2 - 1 } },
        .set_note_mute => .{ .set_note_mute = .{ .note = anyOf(r, p, "notes"), .on = r.boolean() } },
        .remove_note => .{ .remove_note = .{ .note = anyOf(r, p, "notes") } },
        // M5 MIDI: batch payloads live in a small ring (a command is applied before 8 more are made)
        .add_notes => blk: {
            const b = m5Slot();
            const n = r.uintLessThan(usize, 5);
            for (b.new[0..n]) |*x| x.* = .{ .tick = r.intRangeAtMost(i64, -1, 32) * 88_200, .length = r.intRangeAtMost(i64, 0, 8) * 88_200, .key = r.uintLessThan(u8, 132), .velocity = r.float(f32) * 1.05 };
            break :blk .{ .add_notes = .{ .clip = anyOf(r, p, "midi_clips"), .notes = b.new[0..n] } };
        },
        .edit_notes => blk: {
            const b = m5Slot();
            const n = r.uintLessThan(usize, 5);
            for (b.edits[0..n]) |*x| x.* = .{ .note = anyOf(r, p, "notes"), .tick = r.intRangeAtMost(i64, -1, 32) * 88_200, .length = r.intRangeAtMost(i64, 0, 8) * 88_200, .key = r.uintLessThan(u8, 130), .velocity = r.float(f32) * 1.05 };
            break :blk .{ .edit_notes = .{ .edits = b.edits[0..n] } };
        },
        .set_track_midi_input => .{ .set_track_midi_input = .{ .track = anyTrack(r, p), .device = if (r.boolean()) nm else .{}, .channel = r.uintLessThan(u8, 18) } },
        .remove_notes, .quantize_notes, .legato_notes => blk: {
            const b = m5Slot();
            const n = r.uintLessThan(usize, 5);
            for (b.ids[0..n]) |*x| x.* = anyOf(r, p, "notes");
            const ids = b.ids[0..n];
            break :blk switch (tag) {
                .remove_notes => .{ .remove_notes = .{ .notes = ids } },
                .quantize_notes => .{ .quantize_notes = .{ .notes = ids, .grid = r.intRangeAtMost(i64, -1, 4) * 176_400, .strength = r.float(f32) * 1.1, .ends = r.boolean(), .swing = r.float(f32) * 1.1 } },
                else => .{ .legato_notes = .{ .notes = ids } },
            };
        },
        // MIDI depth
        .humanize_notes, .glue_notes, .split_notes, .strum_notes, .arpeggiate_notes, .set_notes_mute, .transform_notes => blk: {
            const b = m5Slot();
            const n = r.uintLessThan(usize, 5);
            for (b.ids[0..n]) |*x| x.* = anyOf(r, p, "notes");
            const ids = b.ids[0..n];
            break :blk switch (tag) {
                .humanize_notes => .{ .humanize_notes = .{ .notes = ids, .timing = r.intRangeAtMost(i64, -1, 4) * 22_050, .velocity = r.float(f32) * 1.1, .seed = r.int(u64) } },
                .glue_notes => .{ .glue_notes = .{ .notes = ids } },
                .split_notes => .{ .split_notes = .{ .notes = ids, .at = if (r.boolean()) r.intRangeAtMost(i64, -1, 32) * 88_200 else -1, .every = if (r.boolean()) r.intRangeAtMost(i64, -1, 4) * 88_200 else 0 } },
                .strum_notes => .{ .strum_notes = .{ .notes = ids, .step = r.intRangeAtMost(i64, -1, 4) * 22_050, .down = r.boolean() } },
                .arpeggiate_notes => .{ .arpeggiate_notes = .{ .notes = ids, .rate = r.intRangeAtMost(i64, -1, 4) * 88_200, .style = r.enumValue(P.ArpStyle), .gate = r.float(f32) * 1.2 } },
                .transform_notes => .{ .transform_notes = .{ .notes = ids, .op = r.enumValue(P.NoteOp), .amount = r.float(f32) * 1.2, .seed = r.int(u64) } },
                else => .{ .set_notes_mute = .{ .notes = ids, .on = r.boolean() } },
            };
        },
        // D93 drum-pattern edits
        .pattern_edit => .{ .pattern_edit = .{ .clip = anyOf(r, p, "midi_clips"), .op = r.enumValue(P.PatternOp), .step = r.intRangeAtMost(i64, -1, 4) * 44_100, .steps = r.intRangeAtMost(i32, -20, 20), .key = r.uintLessThan(u8, 130), .every = r.uintLessThan(u8, 9), .velocity = r.float(f32) * 1.1, .amount = r.float(f32) * 1.1, .seed = r.int(u64) } },
        .set_note_curve => blk: {
            const S = struct {
                var ring: [8][P.max_curve_points + 1]P.CurvePoint = undefined;
                var at: usize = 0;
            };
            S.at = (S.at + 1) % S.ring.len;
            const buf = &S.ring[S.at];
            const n = r.uintLessThan(usize, P.max_curve_points + 2);
            var t: f32 = 0;
            for (buf[0..n]) |*x| {
                t = @min(1.05, t + r.float(f32) * 0.3);
                x.* = .{ .t = t, .v = r.float(f32) * 2 - 0.5 };
            }
            break :blk .{ .set_note_curve = .{ .note = anyOf(r, p, "notes"), .kind = r.enumValue(P.CurveKind), .points = buf[0..n] } };
        },
        // M4 stretch
        .set_clip_warp => .{ .set_clip_warp = .{ .clip = anyOf(r, p, "clips"), .on = r.boolean(), .mode = r.enumValue(P.WarpMode) } },
        .set_clip_pitch => .{ .set_clip_pitch = .{ .clip = anyOf(r, p, "clips"), .transpose = r.intRangeAtMost(i8, -50, 50), .detune = r.float(f32) * 110 - 55 } },
        .set_clip_beats => .{ .set_clip_beats = .{ .clip = anyOf(r, p, "clips"), .preserve = r.enumValue(P.BeatsPreserve), .loop = r.enumValue(P.TransientLoop), .envelope = r.float(f32) * 110 - 5 } },
        .add_warp_marker => .{ .add_warp_marker = .{ .clip = anyOf(r, p, "clips"), .frame = r.intRangeAtMost(i64, -2, 40) * 4000, .tick = r.intRangeAtMost(i64, -2, 40) * 176_400 } },
        .move_warp_marker => .{ .move_warp_marker = .{ .marker = anyOf(r, p, "warp_markers"), .frame = r.intRangeAtMost(i64, -2, 40) * 4000, .tick = r.intRangeAtMost(i64, -2, 40) * 176_400 } },
        .remove_warp_marker => .{ .remove_warp_marker = .{ .marker = anyOf(r, p, "warp_markers") } },
        // ---- M5 FX
        .set_fx_param => .{ .set_fx_param = .{ .device = anyOf(r, p, "devices"), .param = r.uintLessThan(u32, if (r.uintLessThan(u8, 6) == 0) 980 else 21), .value = r.float(f32) * 400 - 200 } },
        .set_sidechain => .{ .set_sidechain = .{ .device = anyCompressor(r, p), .track = if (r.uintLessThan(u8, 4) != 0) anyTrack(r, p) else P.none } },
        .add_goodizer => .{ .add_goodizer = .{ .track = anyTrack(r, p), .index = if (r.boolean()) r.uintLessThan(u32, 4) else null } },
        // ---- Linked clips + playlists
        .duplicate_clip => .{ .duplicate_clip = .{ .clip = if (r.boolean()) anyOf(r, p, "clips") else anyOf(r, p, "midi_clips"), .start = r.intRangeAtMost(i64, -1, 64) * 705_600, .track = if (r.boolean()) P.none else anyTrack(r, p), .linked = r.uintLessThan(u8, 4) != 0 } },
        .make_clip_unique => .{ .make_clip_unique = .{ .clip = if (r.boolean()) anyOf(r, p, "clips") else anyOf(r, p, "midi_clips") } },
        .add_playlist => .{ .add_playlist = .{ .track = anyTrack(r, p), .name = if (r.boolean()) nm else .{}, .duplicate = r.boolean() } },
        .remove_playlist => .{ .remove_playlist = .{ .playlist = anyOf(r, p, "playlists") } },
        .rename_playlist => .{ .rename_playlist = .{ .playlist = anyOf(r, p, "playlists"), .name = nm } },
        .rate_playlist => .{ .rate_playlist = .{ .playlist = anyOf(r, p, "playlists"), .rating = r.uintLessThan(u8, 7) } },
        .swap_playlist => .{ .swap_playlist = .{ .playlist = anyOf(r, p, "playlists") } },
        .comp_playlist => blk: {
            const s0 = r.intRangeAtMost(i64, 0, 32) * 352_800;
            break :blk .{ .comp_playlist = .{ .playlist = anyOf(r, p, "playlists"), .start = s0, .end = s0 + r.intRangeAtMost(i64, -1, 16) * 352_800 } };
        },
        .set_clip_lane => .{ .set_clip_lane = .{ .clip = if (r.boolean()) anyOf(r, p, "clips") else anyOf(r, p, "midi_clips"), .lane = if (r.uintLessThan(u8, 3) == 0) P.none else anyOf(r, p, "playlists") } },
        .set_track_lanes_shown => .{ .set_track_lanes_shown = .{ .track = anyTrack(r, p), .on = r.boolean() } },
        .add_gain_point => .{ .add_gain_point = .{ .clip = anyOf(r, p, "clips"), .frame = r.intRangeAtMost(i64, -2, 40) * 4000, .db = r.float(f32) * 200 - 160 } },
        .move_gain_point => .{ .move_gain_point = .{ .point = anyOf(r, p, "gain_points"), .frame = r.intRangeAtMost(i64, -2, 40) * 4000, .db = r.float(f32) * 60 - 40 } },
        .remove_gain_point => .{ .remove_gain_point = .{ .point = anyOf(r, p, "gain_points") } },
        .clear_gain_points => .{ .clear_gain_points = .{ .clip = anyOf(r, p, "clips") } },
        // ---- D192 tool blocks
        .add_block => .{ .add_block = .{ .lane = switch (r.uintLessThan(u8, 6)) {
            0 => kindDevice(p, .shaper) orelse anyOf(r, p, "lanes"),
            1 => anyOf(r, p, "auto_lanes"),
            else => anyOf(r, p, "lanes"),
        }, .start = r.intRangeAtMost(i64, -1, 32) * 352_800, .length = r.intRangeAtMost(i64, 1, 16) * 352_800, .loop = r.intRangeAtMost(i64, 0, 4) * 352_800, .offset = r.intRangeAtMost(i64, 0, 2) * 176_400, .shape = if (r.boolean()) randShape(r) else null } },
        .set_block => .{ .set_block = .{ .block = anyOf(r, p, "blocks"), .start = r.intRangeAtMost(i64, 0, 32) * 352_800, .length = r.intRangeAtMost(i64, 1, 16) * 352_800, .loop = r.intRangeAtMost(i64, 1, 8) * 176_400, .lane = if (r.uintLessThan(u8, 3) == 0) anyOf(r, p, "lanes") else P.none } },
        .set_block_shape => .{ .set_block_shape = .{ .block = anyOf(r, p, "blocks"), .shape = randShape(r), .own = if (r.boolean()) r.boolean() else null } },
        .set_block_on => .{ .set_block_on = .{ .block = anyOf(r, p, "blocks"), .on = r.boolean() } },
        .split_block => blk: {
            const id = anyOf(r, p, "blocks");
            break :blk .{ .split_block = .{ .block = id, .tick = if (P.blocks.get(p, id)) |b| b.start + @divTrunc(b.length, 2) else 0 } };
        },
        .duplicate_block => .{ .duplicate_block = .{ .block = anyOf(r, p, "blocks"), .start = r.intRangeAtMost(i64, 0, 32) * 352_800 } },
        .remove_block => .{ .remove_block = .{ .block = anyOf(r, p, "blocks") } },
        .loop_blocks => .{ .loop_blocks = .{ .lane = if (pick(r, P.Block, blk: {
            for (p.tracks.items) |t| if (t.blocks.items.len > 0) break :blk t.blocks.items;
            break :blk &.{};
        })) |b| b.lane else P.none } },
        .blocks_range => blk: {
            const st = r.intRangeAtMost(i64, 0, 32) * 176_400;
            break :blk .{ .blocks_range = .{ .track = anyTrack(r, p), .start = st, .end = st + r.intRangeAtMost(i64, 1, 16) * 176_400, .op = r.enumValue(P.blocks.RangeOp), .delta = r.intRangeAtMost(i64, -8, 8) * 176_400, .to = if (r.boolean()) anyTrack(r, p) else P.none } };
        },
        .edit_curve => .{ .edit_curve = .{ .target = if (r.boolean()) anyOf(r, p, "blocks") else anyOf(r, p, "lanes"), .op = r.enumValue(P.curves.CurveOp), .from = r.float(f32) * 0.5, .to = 0.5 + r.float(f32) * 0.5, .dx = r.float(f32) - 0.5, .dy = r.float(f32) - 0.5, .sx = 0.2 + r.float(f32), .sy = r.float(f32) * 2 - 1, .seg = r.enumValue(P.curves.Seg), .bend = r.float(f32) * 2 - 1, .preset = r.uintLessThan(u16, 30) } },
        .set_station_curve => .{ .set_station_curve = .{ .device = anyOf(r, p, "devices"), .scene = r.uintLessThan(u8, 2), .lfo = r.uintLessThan(u8, 13), .shape = randShape(r) } },
        .add_transient => .{ .add_transient = .{ .clip = anyOf(r, p, "clips"), .frame = r.intRangeAtMost(i64, -1, 40) * 4000, .on = r.boolean() } },
        .move_transient => .{ .move_transient = .{ .mark = anyOf(r, p, "transients"), .frame = r.intRangeAtMost(i64, -1, 40) * 4000 } },
        .remove_transient => .{ .remove_transient = .{ .mark = anyOf(r, p, "transients") } },
        // ---- Native instruments
        .add_zone => blk: {
            const lo = r.uintLessThan(u8, 130);
            break :blk .{ .add_zone = .{ .device = switch (r.uintLessThan(u8, 3)) {
                0 => kindDevice(p, .sampler) orelse anyOf(r, p, "devices"),
                1 => kindDevice(p, .drums) orelse anyOf(r, p, "devices"),
                else => anyOf(r, p, "devices"),
            }, .media = if (p.media.items.len > 0 and r.uintLessThan(u8, 8) != 0) p.media.items[r.uintLessThan(usize, p.media.items.len)].id else 99, .pad = if (r.boolean()) r.uintLessThan(u8, 18) else null, .root = r.uintLessThan(u8, 128), .lo_key = lo, .hi_key = lo +| r.uintLessThan(u8, 40), .rr = r.uintLessThan(u8, 3), .loop = r.boolean(), .loop_start = r.uintLessThan(u64, 4) * 10_000, .loop_end = r.uintLessThan(u64, 8) * 10_000, .xfade = r.uintLessThan(u32, 3) * 2000, .gain_db = r.float(f32) * 40 - 30 } };
        },
        .edit_zone => .{ .edit_zone = .{ .zone = anyOf(r, p, "zones"), .root = if (r.boolean()) r.uintLessThan(u8, 130) else null, .hi_key = if (r.boolean()) r.uintLessThan(u8, 128) else null, .tune = if (r.boolean()) r.float(f32) * 3000 - 1500 else null, .loop = if (r.boolean()) r.boolean() else null, .loop_end = if (r.boolean()) r.uintLessThan(u64, 8) * 10_000 else null } },
        .remove_zone => .{ .remove_zone = .{ .zone = anyOf(r, p, "zones") } },
        .add_pad => .{ .add_pad = .{ .device = if (r.boolean()) kindDevice(p, .drums) orelse anyOf(r, p, "devices") else anyOf(r, p, "devices"), .note = if (r.boolean()) r.uintLessThan(u8, 130) else null } },
        .set_pad => .{ .set_pad = .{ .pad = anyOf(r, p, "pads"), .note = if (r.boolean()) r.uintLessThan(u8, 130) else null, .choke = if (r.boolean()) r.uintLessThan(u8, 18) else null, .mute = if (r.boolean()) r.boolean() else null, .name = if (r.boolean()) nm else null } },
        .set_pad_param => .{ .set_pad_param = .{ .pad = anyOf(r, p, "pads"), .param = r.uintLessThan(u32, 18), .value = r.float(f32) * 30000 - 100 } },
        .remove_pad => .{ .remove_pad = .{ .pad = anyOf(r, p, "pads") } },
        .swap_pads => .{ .swap_pads = .{ .device = if (r.boolean()) kindDevice(p, .drums) orelse anyOf(r, p, "devices") else anyOf(r, p, "devices"), .a = r.uintLessThan(u8, 130), .b = r.uintLessThan(u8, 130), .copy = r.boolean() } },
        .clear_pad => .{ .clear_pad = .{ .pad = anyOf(r, p, "pads") } },
        .specimen_slot => .{ .specimen_slot = .{ .device = if (r.boolean()) kindDevice(p, .specimen) orelse anyOf(r, p, "devices") else anyOf(r, p, "devices"), .slot = r.uintLessThan(u8, 7), .op = switch (r.uintLessThan(u8, 3)) {
            0 => .store,
            1 => .recall,
            else => .clear,
        } } },
        // ---- Tune graph notes (D82)
        .add_tune_note => blk: {
            const s0 = r.intRangeAtMost(i64, 0, 40) * 2000;
            break :blk .{ .add_tune_note = .{ .device = anyTuneDevice(r, p), .clip = anyOf(r, p, "clips"), .start = s0, .end = s0 + r.intRangeAtMost(i64, 1, 20) * 1000, .centre = 40 + r.float(f32) * 40, .target = if (r.boolean()) -1 else 50 + r.float(f32) * 20, .amount = r.float(f32) } };
        },
        .set_tune_note => blk: {
            const s0 = r.intRangeAtMost(i64, 0, 40) * 2000;
            break :blk .{ .set_tune_note = .{ .note = anyOf(r, p, "tune_notes"), .start = s0, .end = s0 + r.intRangeAtMost(i64, 1, 20) * 1000, .target = if (r.boolean()) -1 else 50 + r.float(f32) * 20, .amount = r.float(f32), .speed_ms = if (r.boolean()) -1 else r.float(f32) * 200, .keep = if (r.boolean()) -1 else r.float(f32) } };
        },
        .remove_tune_note => .{ .remove_tune_note = .{ .note = anyOf(r, p, "tune_notes") } },
        .split_tune_note => blk: {
            const nid = anyOf(r, p, "tune_notes");
            var at: i64 = r.intRangeAtMost(i64, 0, 60) * 1000;
            if (P.findTuneNote(p, nid)) |l| {
                const n = p.tracks.items[l.track].tune_notes.items[l.index];
                if (n.end - n.start > 1) at = n.start + @divTrunc(n.end - n.start, 2);
            }
            break :blk .{ .split_tune_note = .{ .note = nid, .at = at } };
        },
        .clear_tune_notes => .{ .clear_tune_notes = .{ .device = anyTuneDevice(r, p) } },
        // ---- takes + automation polish
        .add_auto_points => blk: {
            const b = autoSlot();
            const n = r.uintLessThan(usize, 5);
            for (b.new[0..n]) |*x| x.* = .{ .tick = r.intRangeAtMost(i64, -1, 64) * 176_400, .value = r.float(f32) * 1.1, .bend = r.float(f32) * 2.2 - 1.1, .shape = r.enumValue(P.auto_takes.AutoShape) };
            const f0 = r.intRangeAtMost(i64, 0, 32) * 176_400;
            break :blk .{ .add_auto_points = .{ .lane = anyOf(r, p, "auto_lanes"), .points = b.new[0..n], .replace_from = f0, .replace_to = if (r.boolean()) f0 + 705_600 else 0 } };
        },
        .edit_auto_points => blk: {
            const b = autoSlot();
            const n = r.uintLessThan(usize, 5);
            for (b.edits[0..n]) |*x| x.* = .{ .point = anyOf(r, p, "auto_points"), .tick = r.intRangeAtMost(i64, -1, 64) * 176_400, .value = r.float(f32) * 1.1 };
            break :blk .{ .edit_auto_points = .{ .edits = b.edits[0..n] } };
        },
        .remove_auto_points => blk: {
            const b = autoSlot();
            const n = r.uintLessThan(usize, 5);
            for (b.ids[0..n]) |*x| x.* = anyOf(r, p, "auto_points");
            break :blk .{ .remove_auto_points = .{ .points = b.ids[0..n] } };
        },
        .set_auto_shape => .{ .set_auto_shape = .{ .point = anyOf(r, p, "auto_points"), .shape = r.enumValue(P.auto_takes.AutoShape) } },
        .add_loop_takes => blk: {
            const ls = r.intRangeAtMost(i64, 0, 8) * 705_600;
            break :blk .{ .add_loop_takes = .{ .track = anyTrack(r, p), .media = if (p.media.items.len > 0) p.media.items[r.uintLessThan(usize, p.media.items.len)].id else 1, .start = ls, .length = r.intRangeAtMost(i64, -1, 40) * 705_600, .loop_start = ls, .loop_end = ls + r.intRangeAtMost(i64, -1, 16) * 705_600 } };
        },
        .flatten_takes => .{ .flatten_takes = .{ .track = anyTrack(r, p) } },
        // ---- Session view (D75)
        .add_scene => .{ .add_scene = .{ .index = if (r.boolean()) r.uintLessThan(u32, 6) else null, .name = P.Name.from(if (r.boolean()) "Verse" else "") } },
        .remove_scene => .{ .remove_scene = .{ .scene = anyScene(r, p) } },
        .set_scene => .{ .set_scene = .{ .scene = anyScene(r, p), .name = if (r.boolean()) P.Name.from("Drop") else null, .color = if (r.boolean()) r.int(u32) & 0xffffff else null, .index = if (r.boolean()) r.uintLessThan(u32, 6) else null } },
        .duplicate_scene => .{ .duplicate_scene = .{ .scene = anyScene(r, p) } },
        .add_session_clip => .{ .add_session_clip = .{ .track = anyTrack(r, p), .scene = anyScene(r, p), .length = r.intRangeAtMost(i64, -1, 16) * 705_600, .media = if (r.boolean() and p.media.items.len > 0) p.media.items[r.uintLessThan(usize, p.media.items.len)].id else 0, .offset = r.uintLessThan(u64, 1000) } },
        .set_clip_slot => .{ .set_clip_slot = .{ .clip = anyClipId(r, p), .track = if (r.boolean()) anyTrack(r, p) else 0, .scene = if (r.boolean()) anyScene(r, p) else 0, .start = r.intRangeAtMost(i64, -1, 32) * 705_600, .copy = r.boolean() } },
        .set_clip_launch => .{ .set_clip_launch = .{ .clip = anyClipId(r, p), .launch = randLaunch(r) } },
        .set_launch_quant => .{ .set_launch_quant = .{ .quant = r.enumValue(P.session.Quant) } },
        .capture_session => blk: {
            span_next = (span_next + 1) % span_slots.len;
            const b = &span_slots[span_next];
            // Mostly valid spans over slotted (session) clips so the variant really applies in
            // some seed; one in five keeps the edge values (empty, negative, unslotted).
            const valid = r.uintLessThan(u8, 5) != 0;
            const n = if (valid) 1 + r.uintLessThan(usize, 2) else r.uintLessThan(usize, 4);
            for (b[0..n]) |*x| x.* = if (valid) .{ .clip = slottedClip(r, p) orelse anyClipId(r, p), .start = r.intRangeAtMost(i64, 0, 32) * 705_600, .length = r.intRangeAtMost(i64, 1, 16) * 352_800, .phase = r.intRangeAtMost(i64, 0, 8) * 352_800 } else .{ .clip = anyClipId(r, p), .start = r.intRangeAtMost(i64, -1, 32) * 705_600, .length = r.intRangeAtMost(i64, -1, 16) * 352_800, .phase = r.intRangeAtMost(i64, -1, 8) * 352_800 };
            break :blk .{ .capture_session = .{ .spans = b[0..n] } };
        },
        // freeze / flatten / bounce (docs/export.md): mostly a real clip's extent on its track so
        // bounces apply; some edge values (missing ids, cut clips) are rejected
        .set_track_freeze => .{ .set_track_freeze = .{ .track = anyTrack(r, p), .media = media, .start = r.intRangeAtMost(i64, -1, 16) * 705_600 } },
        .unfreeze_track => .{ .unfreeze_track = .{ .track = anyTrack(r, p) } },
        .flatten_track => .{ .flatten_track = .{ .track = anyTrack(r, p) } },
        .apply_bounce => blk: {
            if (anyClipLoc(r, p)) |c| if (r.uintLessThan(u8, 5) != 0)
                break :blk .{ .apply_bounce = .{ .track = c.track, .media = media, .start = c.start, .length = c.length, .with_fx = r.boolean() } };
            break :blk .{ .apply_bounce = .{ .track = anyTrack(r, p), .media = media, .start = r.intRangeAtMost(i64, -1, 16) * 705_600, .length = r.intRangeAtMost(i64, -1, 8) * 705_600, .with_fx = r.boolean() } };
        },
        .set_view_mode => switch (r.uintLessThan(u8, 3)) {
            0 => .{ .set_view_mode = .{ .target = .global, .mode = r.enumValue(P.ViewMode) } },
            1 => .{ .set_view_mode = .{ .target = .track, .id = anyTrack(r, p), .mode = if (r.boolean()) r.enumValue(P.ViewMode) else null } },
            else => .{ .set_view_mode = .{ .target = .clip, .id = anyOf(r, p, "clips"), .mode = if (r.boolean()) r.enumValue(P.ViewMode) else null } },
        },
    };
}

fn openOffline(gpa: std.mem.Allocator, user: []const u8) !*Session {
    var buf: [64]u8 = undefined;
    const dir = tmpDir(&buf);
    return Session.createWith(gpa, dir, .{ .user_id = user, .name = user }, .{ .network = .offline });
}

fn sync(gpa: std.mem.Allocator, a: *Session, b: *Session) !void {
    const ua = try a.exportUpdates();
    defer gpa.free(ua);
    const ub = try b.exportUpdates();
    defer gpa.free(ub);
    try b.importUpdates(ua);
    try a.importUpdates(ub);
}

// ---------------------------------------------------------------- tests

test "schema: seed + materialize round-trips a full project" {
    const gpa = testing.allocator;
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(7);
    var ok: usize = 0;
    while (ok < 300) {
        const cmd = randomCommand(prng.random(), &p);
        if (p.apply(gpa, cmd)) |_| ok += 1 else |_| {}
    }
    const s = try openOffline(gpa, "ana");
    defer s.close();
    try s.seed(&p);
    const want = try schema.canonical(gpa, &p);
    defer gpa.free(want);
    const got = try canonFresh(gpa, s);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "fuzz: two peers, every Command variant, concurrent rounds converge byte-identically" {
    // every seed must converge; every Command variant must be applied in at least one seed (per
    // seed it is random which rare variants come up, more so as variants are added)
    var seen = std.EnumArray(std.meta.Tag(Command), usize).initFill(0);
    for ([_]u64{ 0x3DA3, 1, 2, 3, 4, 5, 6, 7 }) |seed| try fuzzOnce(seed, &seen);
    for (std.enums.values(std.meta.Tag(Command))) |t| {
        if (seen.get(t) == 0) std.debug.print("variant never applied in any seed: {s}\n", .{@tagName(t)});
        try testing.expect(seen.get(t) > 0);
    }
}

fn fuzzOnce(seed: u64, seen: *std.EnumArray(std.meta.Tag(Command), usize)) !void {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    try sync(gpa, a, b);

    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const Tag = std.meta.Tag(Command);
    var applied = std.EnumArray(std.meta.Tag(Command), usize).initFill(0);
    var rejected: usize = 0;
    var undos: usize = 0;
    var rounds: usize = 0;
    while (rounds < 245) : (rounds += 1) { // M4 MIDI (16) + stretch (5) + mixer (4) + M5 MIDI (6) + MIDI depth (7) + instruments (7) variants
        for ([_]*Session{ a, b }, [_][]const u8{ "ana", "ben" }) |s, user| {
            for (0..r.intRangeAtMost(usize, 1, 10)) |_| {
                if (r.uintLessThan(u8, 12) == 0) {
                    if (if (r.boolean()) try s.undo(user) else try s.redo(user)) undos += 1;
                    continue;
                }
                _ = try s.refresh();
                force_tag = if (r.uintLessThan(u8, 3) == 0) leastApplied(seen, &applied) else null;
                defer force_tag = null;
                const cmd = randomCommand(r, &s.cur);
                // local fidelity: the doc after the edit materializes to exactly core's result
                var expect = try s.cur.clone(gpa);
                defer expect.deinit(gpa);
                expect.next_id = s.id_base | s.counter;
                const want_ok = if (expect.apply(gpa, cmd)) |_| true else |_| false;
                if (s.apply(cmd, user)) |_| {
                    try testing.expect(want_ok);
                    applied.getPtr(std.meta.activeTag(cmd)).* += 1;
                    const w = try schema.canonical(gpa, &expect);
                    defer gpa.free(w);
                    const g = try canonFresh(gpa, s);
                    defer gpa.free(g);
                    try testing.expectEqualStrings(w, g);
                } else |_| {
                    try testing.expect(!want_ok);
                    rejected += 1;
                }
            }
        }
        try sync(gpa, a, b);
        const ca = try canon(gpa, a);
        defer gpa.free(ca);
        const cb = try canon(gpa, b);
        defer gpa.free(cb);
        try testing.expectEqualStrings(ca, cb);
        // honest peers never trip libcollab's validation of incoming ops
        try testing.expectEqual(@as(u64, 0), a.rejectedCount() + b.rejectedCount());
    }
    for (std.enums.values(Tag)) |t| seen.getPtr(t).* += applied.get(t);
    // enough real work happened: most commands valid, some rejected, undo exercised
    var total: usize = 0;
    for (std.enums.values(Tag)) |t| total += applied.get(t);
    try testing.expect(total > 300 and rejected > 20 and undos > 5);
}

test "undo is per user: never reverts the other user's change" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Bass") } }, "ana")).created;
    try sync(gpa, a, b);

    _ = try b.apply(.{ .set_track_gain = .{ .track = t, .db = -6 } }, "ben");
    _ = try a.apply(.{ .set_track_pan = .{ .track = t, .pan = 0.5 } }, "ana");
    _ = try a.apply(.{ .rename_track = .{ .track = t, .name = Name.from("Sub") } }, "ana");
    try sync(gpa, a, b);

    // ana undoes twice: rename, then pan. ben's gain stays.
    try testing.expect(try a.undo("ana"));
    try testing.expect(try a.undo("ana"));
    try sync(gpa, a, b);
    for ([_]*Session{ a, b }) |s| {
        _ = try s.refresh();
        const tr = s.cur.tracks.items[0];
        try testing.expectEqual(@as(f32, -6), tr.gain_db);
        try testing.expectEqual(@as(f32, 0), tr.pan);
        try testing.expectEqualStrings("Bass", tr.name.slice());
    }
    // ben undoes his gain; ana's redo brings the pan back; both converge
    try testing.expect(try b.undo("ben"));
    try testing.expect(try a.redo("ana"));
    try sync(gpa, a, b);
    for ([_]*Session{ a, b }) |s| {
        _ = try s.refresh();
        try testing.expectEqual(@as(f32, 0), s.cur.tracks.items[0].gain_db);
        try testing.expectEqual(@as(f32, 0.5), s.cur.tracks.items[0].pan);
    }
    // two local users in one session (e.g. an MCP agent under its own identity)
    _ = try a.apply(.{ .set_track_mute = .{ .track = t, .on = true } }, "bot");
    _ = try a.apply(.{ .set_track_solo = .{ .track = t, .on = true } }, "ana");
    try testing.expect(try a.undo("bot"));
    _ = try a.refresh();
    try testing.expect(!a.cur.tracks.items[0].mute);
    try testing.expect(a.cur.tracks.items[0].solo);
    // undo of a removal brings the whole track back, children included
    const c = (try a.apply(.{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 705_600 } }, "ana")).created;
    _ = try a.apply(.{ .remove_track = .{ .track = t } }, "ana");
    _ = try a.refresh();
    try testing.expectEqual(@as(usize, 0), a.cur.tracks.items.len);
    try testing.expect(try a.undo("ana"));
    _ = try a.refresh();
    try testing.expect(a.cur.findClip(c) != null);
}

test "conflicts: concurrent moves, renames, fades vs trim, pinned lanes" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t1 = (try a.apply(.{ .add_track = .{ .name = Name.from("1") } }, "ana")).created;
    const t2 = (try a.apply(.{ .add_track = .{ .name = Name.from("2") } }, "ana")).created;
    const t3 = (try a.apply(.{ .add_track = .{ .name = Name.from("3") } }, "ana")).created;
    const c = (try a.apply(.{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = 4 * 705_600 } }, "ana")).created;
    const lane = (try a.apply(.{ .add_shaper_lane = .{ .track = t1, .clip = c } }, "ana")).created;
    try sync(gpa, a, b);
    // both move the same clip to different tracks; both move track 3
    _ = try a.apply(.{ .move_clip = .{ .clip = c, .track = t2, .start = 0 } }, "ana");
    _ = try b.apply(.{ .move_clip = .{ .clip = c, .track = t3, .start = 705_600 } }, "ben");
    _ = try a.apply(.{ .move_track = .{ .track = t3, .index = 0 } }, "ana");
    _ = try b.apply(.{ .move_track = .{ .track = t3, .index = 1 } }, "ben");
    // fades vs trim: both kept, same values on both peers (core keeps over-long fades after a trim too)
    _ = try a.apply(.{ .set_clip_fades = .{ .clip = c, .fade_in = 2 * 705_600, .fade_out = 2 * 705_600 } }, "ana");
    _ = try b.apply(.{ .trim_clip = .{ .clip = c, .start = 0, .length = 705_600, .offset = 0 } }, "ben");
    try sync(gpa, a, b);
    const ca = try canon(gpa, a);
    defer gpa.free(ca);
    const cb = try canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
    var n: usize = 0;
    for (a.cur.tracks.items) |t| {
        for (t.clips.items) |cl| if (cl.id == c) {
            n += 1;
        };
        // the pinned lane sits on the clip's track
        for (t.lanes.items) |l| if (l.id == lane) try testing.expect(t.clips.items.len == 1 and t.clips.items[0].id == c);
    }
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(usize, 3), a.cur.tracks.items.len);
}

test "iroh: join with ticket, converge, presence, drag, media by hash, wrong secret rejected" {
    const gpa = testing.allocator;
    var db: [64]u8 = undefined;
    const dir_a = tmpDir(&db);
    const media_dir = try std.fmt.allocPrintSentinel(gpa, "{s}/media", .{dir_a}, 0);
    defer gpa.free(media_dir);
    _ = mkdir(media_dir, 0o755);
    // 3 MB pseudo-audio file
    const audio = try gpa.alloc(u8, 3 << 20);
    defer gpa.free(audio);
    var x: u32 = 1;
    for (audio) |*c| {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        c.* = @truncate(x >> 24);
    }
    const fpath = try std.fmt.allocPrintSentinel(gpa, "{s}/media/take1.wav", .{dir_a}, 0);
    defer gpa.free(fpath);
    writeFile(fpath, audio);

    const a = try Session.createWith(gpa, dir_a, .{ .user_id = "ana", .name = "Ana" }, .{ .network = .local });
    defer a.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const mid = try a.addMedia("media/take1.wav", 48_000, 2, audio.len / 6);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Vox") } }, "ana")).created;
    _ = try a.apply(.{ .add_clip = .{ .track = t, .media = mid, .start = 0, .length = 705_600 } }, "ana");
    const ticket = try a.shareTicket(gpa);
    defer gpa.free(ticket);
    try testing.expect(std.mem.startsWith(u8, ticket, "3daw1."));

    // wrong join secret: flip the last hex digit
    {
        var bad = try gpa.dupe(u8, ticket);
        defer gpa.free(bad);
        bad[bad.len - 1] = if (bad[bad.len - 1] == '0') '1' else '0';
        var dc: [64]u8 = undefined;
        try testing.expectError(error.Rejected, Session.joinWith(gpa, tmpDir(&dc), .{ .user_id = "eve", .name = "Eve" }, bad, .{ .network = .local, .join_timeout_ms = 3000 }));
        try testing.expectEqual(@as(usize, 0), a.peerCount());
    }

    var dbb: [64]u8 = undefined;
    const dir_b = tmpDir(&dbb);
    const b = try Session.joinWith(gpa, dir_b, .{ .user_id = "ben", .name = "Ben" }, ticket, .{ .network = .local });
    defer b.close();
    const ca0 = try canon(gpa, a);
    defer gpa.free(ca0);
    const cb0 = try canon(gpa, b);
    defer gpa.free(cb0);
    try testing.expectEqualStrings(ca0, cb0);

    // concurrent edits over the wire
    _ = try b.apply(.{ .set_track_gain = .{ .track = t, .db = -3 } }, "ben");
    _ = try a.apply(.{ .set_track_pan = .{ .track = t, .pan = -0.25 } }, "ana");
    try waitConverged(gpa, a, b);

    // presence + drag preview
    a.setPresence(.{ .cursor_tick = 1234, .cursor_track = t, .selection = &.{t} });
    try b.drag(.{ .set_track_gain = .{ .track = t, .db = -12 } }, "ben");
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        const ps = try b.peers(gpa);
        defer gpa.free(ps);
        const ds = try a.drags(gpa);
        defer Session.freeDrags(gpa, ds);
        if (ps.len == 1 and ds.len == 1) {
            try testing.expectEqual(@as(core.Tick, 1234), ps[0].cursor_tick);
            try testing.expectEqualStrings("Ana", ps[0].name.slice());
            try testing.expectEqual(collab.colourOf("ana"), ps[0].colour);
            var view = try a.cur.clone(gpa);
            defer view.deinit(gpa);
            try a.overlayDrags(&view);
            try testing.expectEqual(@as(f32, -12), view.tracks.items[0].gain_db);
            break;
        }
        ffi.c3d_sleep_ms(5);
    }
    try testing.expect(tries < 500);
    _ = try b.release(.{ .set_track_gain = .{ .track = t, .db = -9 } }, "ben");
    try waitConverged(gpa, a, b);
    try testing.expectEqual(@as(f32, -9), a.cur.tracks.items[0].gain_db);
    tries = 0; // the release also clears the preview on the other side
    while (tries < 500) : (tries += 1) {
        const ds = try a.drags(gpa);
        defer Session.freeDrags(gpa, ds);
        if (ds.len == 0) break;
        ffi.c3d_sleep_ms(5);
    }
    try testing.expect(tries < 500);

    // media: b fetches the take by hash from a
    _ = try b.poll();
    b.syncMedia();
    tries = 0;
    while (b.mediaStatus(mid).state != .local and tries < 2000) : (tries += 1) ffi.c3d_sleep_ms(5);
    try testing.expectEqual(collab.MediaState.local, b.mediaStatus(mid).state);
    const bpath = try std.fmt.allocPrintSentinel(gpa, "{s}/media/take1.wav", .{dir_b}, 0);
    defer gpa.free(bpath);
    const got = try readFile(gpa, bpath, audio.len + 1);
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, audio, got);

    // connection info: direct path on loopback, with a real RTT from iroh's path stats
    {
        const ci = b.connInfo(a.presence.endpoint);
        try testing.expect(ci.path == .direct);
        try testing.expect(ci.rtt_ms > 0 and ci.rtt_ms < 1000);
        try testing.expect(a.connInfo(b.presence.endpoint).path == .direct);
        try testing.expect(a.connInfo(@splat(7)).path == .unknown); // host: not a peer
        try testing.expect(b.connInfo(@splat(7)).path == .via_host); // guest: another guest
    }

    // plugin state as a hashed blob: a stores it, b fetches it by the hash behind the path
    {
        const state = "VST3 state chunk: " ** 1000;
        const blob = try a.addBlob(state);
        const dev = (try a.apply(.{ .add_plugin = .{ .track = t, .format = .clap, .uid = Name.from("org.example.fx") } }, "ana")).created;
        _ = try a.apply(.{ .set_plugin_state = .{ .device = dev, .state_path = blob.path } }, "ana");
        try waitConverged(gpa, a, b);
        b.syncMedia();
        tries = 0;
        while (b.blobStatus(blob.path.slice()).state != .local and tries < 2000) : (tries += 1) ffi.c3d_sleep_ms(5);
        try testing.expectEqual(collab.MediaState.local, b.blobStatus(blob.path.slice()).state);
        const spath = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir_b, blob.path.slice() }, 0);
        defer gpa.free(spath);
        const sgot = try readFile(gpa, spath, state.len + 1);
        defer gpa.free(sgot);
        try testing.expectEqualStrings(state, sgot);
    }
    try testing.expectEqual(@as(u64, 0), a.rejectedCount() + b.rejectedCount());
}

pub fn waitConverged(gpa: std.mem.Allocator, a: *Session, b: *Session) !void {
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const ca = try canon(gpa, a);
        defer gpa.free(ca);
        const cb = try canon(gpa, b);
        defer gpa.free(cb);
        if (std.mem.eql(u8, ca, cb)) return;
        ffi.c3d_sleep_ms(5);
    }
    return error.NotConverged;
}

test "save project.loro and reopen" {
    const gpa = testing.allocator;
    var buf: [64]u8 = undefined;
    const dir = tmpDir(&buf);
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    const want = blk: {
        const s = try Session.createWith(gpa, dir, .{ .user_id = "ana", .name = "Ana" }, .{ .network = .offline });
        defer s.close();
        try s.seed(&p);
        const t = (try s.apply(.{ .add_track = .{ .name = Name.from("Keep") } }, "ana")).created;
        _ = try s.apply(.{ .add_device = .{ .track = t, .kind = .shaper } }, "ana");
        try s.save();
        break :blk try canon(gpa, s);
    };
    defer gpa.free(want);
    const s = try Session.createWith(gpa, dir, .{ .user_id = "ana", .name = "Ana" }, .{ .network = .offline });
    defer s.close();
    var view: P.Project = .{};
    defer view.deinit(gpa);
    try testing.expect(try s.materialize(&view));
    const got = try schema.canonical(gpa, &view);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
    try testing.expect(!try s.materialize(&view)); // unchanged -> no rebuild
}

test "M3 conflicts: duplicate automation lanes merge, purge cascades, undo" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Syn") } }, "ana")).created;
    const eq = (try a.apply(.{ .add_device = .{ .track = t, .kind = .eq } }, "ana")).created;
    const m = (try a.apply(.{ .add_modulator = .{ .track = t, .kind = .lfo } }, "ana")).created;
    try sync(gpa, a, b);
    const gain: P.ParamAddr = .{ .owner = t, .param = P.params.track_gain };
    const eqf: P.ParamAddr = .{ .owner = eq, .param = P.params.eq(2, P.params.eq_freq) };

    // both add a lane for track gain at once, each with a point: one lane, both points on it
    const la = (try a.apply(.{ .add_auto_lane = .{ .track = t, .addr = gain } }, "ana")).created;
    _ = try a.apply(.{ .add_auto_point = .{ .lane = la, .tick = 0, .value = 0.2 } }, "ana");
    const lb = (try b.apply(.{ .add_auto_lane = .{ .track = t, .addr = gain } }, "ben")).created;
    _ = try b.apply(.{ .add_auto_point = .{ .lane = lb, .tick = 705_600, .value = 0.9 } }, "ben");
    // a removes the EQ while b automates and modulates one of its bands
    _ = try a.apply(.{ .remove_device = .{ .device = eq } }, "ana");
    _ = try b.apply(.{ .add_auto_lane = .{ .track = t, .addr = eqf } }, "ben");
    _ = try b.apply(.{ .add_route = .{ .modulator = m, .addr = eqf } }, "ben");
    try sync(gpa, a, b);
    for ([_]*Session{ a, b }) |s| {
        _ = try s.refresh();
        const tr = s.cur.tracks.items[0];
        try testing.expectEqual(@as(usize, 1), tr.auto_lanes.items.len); // eq lane purged, gain lanes merged
        try testing.expectEqual(@as(usize, 2), tr.auto_points.items.len);
        for (tr.auto_points.items) |pt| try testing.expectEqual(tr.auto_lanes.items[0].id, pt.lane);
        try testing.expectEqual(@as(usize, 0), tr.routes.items.len);
    }
    // removing the visible lane removes the hidden duplicate too (no resurrection)
    const visible = a.cur.tracks.items[0].auto_lanes.items[0].id;
    _ = try a.apply(.{ .remove_auto_lane = .{ .lane = visible } }, "ana");
    try sync(gpa, a, b);
    for ([_]*Session{ a, b }) |s| {
        _ = try s.refresh();
        try testing.expectEqual(@as(usize, 0), s.cur.tracks.items[0].auto_lanes.items.len);
        try testing.expectEqual(@as(usize, 0), s.cur.tracks.items[0].auto_points.items.len);
    }
    // undo brings both back as one merged lane; undoing the EQ removal brings ben's lane + route
    try testing.expect(try a.undo("ana"));
    try testing.expect(try a.undo("ana"));
    try sync(gpa, a, b);
    const ca = try canon(gpa, a);
    defer gpa.free(ca);
    const cb = try canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
    const tr = a.cur.tracks.items[0];
    try testing.expectEqual(@as(usize, 2), tr.auto_lanes.items.len);
    try testing.expectEqual(@as(usize, 2), tr.auto_points.items.len);
    try testing.expectEqual(@as(usize, 1), tr.routes.items.len);
}

/// Raw op batch through a rule-less handle, to forge what a buggy or hostile peer could send.
fn forged(gpa: std.mem.Allocator, base: []const u8, build: *const fn (*schema.Ops) anyerror!void) ![]u8 {
    var buf: [64]u8 = undefined;
    const dir = try std.fmt.allocPrintSentinel(gpa, "{s}/b", .{tmpDir(&buf)}, 0);
    defer gpa.free(dir);
    const h = ffi.c3d_open(2, null, dir) orelse return error.OpenFailed;
    defer ffi.c3d_close(h);
    _ = ffi.c3d_import(h, base.ptr, base.len); // no rules on this handle: accepted as is
    var o: schema.Ops = .{ .gpa = gpa };
    defer o.deinit();
    try build(&o);
    _ = ffi.c3d_apply(h, o.buf.items.ptr, o.buf.items.len, "u:eve\x1f");
    var ptr: [*]u8 = undefined;
    var len: usize = 0;
    _ = ffi.c3d_export(h, 1, &ptr, &len);
    defer ffi.c3d_free(ptr, len);
    return gpa.dupe(u8, ptr[0..len]);
}

test "libcollab rejects invalid remote ops and keeps valid ones" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("T") } }, "ana")).created;
    const base = try a.exportUpdates();
    defer gpa.free(base);
    const before = try canon(gpa, a);
    defer gpa.free(before);

    const Case = struct {
        fn nan(o: *schema.Ops) anyerror!void {
            try o.set("track:" ++ "1", "gain_db", .{ .float = std.math.nan(f64) });
        }
        fn range(o: *schema.Ops) anyerror!void {
            try o.set("project", "tempo_bpm", .{ .float = 5000 });
        }
        fn dangling(o: *schema.Ops) anyerror!void {
            try o.set("idx:clip", "77", .{ .boolean = true });
            try o.set("clip:77", "track", .{ .int = 123456 }); // never existed
            try o.set("clip:77", "length", .{ .int = 100 });
        }
        fn badShape(o: *schema.Ops) anyerror!void {
            var pts: [24]u8 = undefined;
            for (0..6) |i| std.mem.writeInt(u32, pts[i * 4 ..][0..4], @bitCast(@as(f32, if (i == 0) 0.9 else 0.1)), .little);
            try o.set("idx:modulator", "88", .{ .boolean = true });
            try o.set("modulator:88", "shape.pts", .{ .bytes = &pts }); // x goes backwards
        }
        fn unknownMap(o: *schema.Ops) anyerror!void {
            try o.set("evil", "x", .{ .int = 1 });
        }
        fn badEnum(o: *schema.Ops) anyerror!void {
            try o.set("track:" ++ "1", "view_mode", .{ .str = "hologram" });
        }
    };
    _ = t;
    const cases = [_]*const fn (*schema.Ops) anyerror!void{ Case.nan, Case.range, Case.dangling, Case.badShape, Case.unknownMap, Case.badEnum };
    for (cases, 1..) |c, i| {
        const bad = try forged(gpa, base, c);
        defer gpa.free(bad);
        // merged (the causal chain stays intact) but neutralised by a repair op
        try a.importUpdates(bad);
        try testing.expectEqual(@as(u64, i), a.rejectedCount());
        const now = try canon(gpa, a);
        defer gpa.free(now);
        try testing.expectEqualStrings(before, now);
    }
    // a valid forged edit still goes through after the rejections
    const Good = struct {
        fn f(o: *schema.Ops) anyerror!void {
            try o.set("project", "tempo_bpm", .{ .float = 140 });
        }
    };
    // (forged from ana's current state: an edit concurrent with a repair can lose to it, LWW)
    const now_base = try a.exportUpdates();
    defer gpa.free(now_base);
    const good = try forged(gpa, now_base, Good.f);
    defer gpa.free(good);
    try a.importUpdates(good);
    _ = try a.refresh();
    try testing.expectEqual(@as(f64, 140), a.cur.tempo_bpm);
}

test "a rejected op is repaired, not a wall: the sender's later updates still apply on both peers" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("T") } }, "ana")).created;
    try sync(gpa, a, b);
    const before = try canon(gpa, a);
    defer gpa.free(before);

    // eve: one persistent rule-less handle, so her second update depends on her first (bad) one
    var buf: [64]u8 = undefined;
    const dir = try std.fmt.allocPrintSentinel(gpa, "{s}/e", .{tmpDir(&buf)}, 0);
    defer gpa.free(dir);
    const eve = ffi.c3d_open(2, null, dir) orelse return error.OpenFailed;
    defer ffi.c3d_close(eve);
    const base = try a.exportUpdates();
    defer gpa.free(base);
    _ = ffi.c3d_import(eve, base.ptr, base.len);
    var tk: [48]u8 = undefined;
    const tkey = try std.fmt.bufPrint(&tk, "track:{d}", .{t});
    {
        var o: schema.Ops = .{ .gpa = gpa };
        defer o.deinit();
        try o.set(tkey, "gain_db", .{ .float = std.math.nan(f64) }); // bad value on an existing track
        try o.set("idx:clip", "77", .{ .boolean = true }); // a new entity with a dangling ref
        try o.set("clip:77", "track", .{ .int = 123456 });
        try o.set("evil", "x", .{ .int = 1 }); // unknown map
        _ = ffi.c3d_apply(eve, o.buf.items.ptr, o.buf.items.len, "u:eve\x1f");
    }
    const up1 = try exportOf(gpa, eve);
    defer gpa.free(up1);
    {
        var o: schema.Ops = .{ .gpa = gpa };
        defer o.deinit();
        try o.set("project", "tempo_bpm", .{ .float = 133 }); // valid, causally after the bad change
        try o.set(tkey, "pan", .{ .float = 0.25 });
        _ = ffi.c3d_apply(eve, o.buf.items.ptr, o.buf.items.len, "u:eve\x1f");
    }
    const up2 = try exportOf(gpa, eve);
    defer gpa.free(up2);

    try a.importUpdates(up1);
    try testing.expectEqual(@as(u64, 1), a.rejectedCount());
    _ = try a.refresh();
    const after_bad = try canon(gpa, a);
    defer gpa.free(after_bad);
    try testing.expectEqualStrings(before, after_bad); // repaired: nothing of it shows

    try a.importUpdates(up2); // previously dropped forever (missing dependency)
    try testing.expectEqual(@as(u64, 1), a.rejectedCount());
    _ = try a.refresh();
    try testing.expectEqual(@as(f64, 133), a.cur.tempo_bpm);
    try testing.expectEqual(@as(f32, 0.25), a.cur.tracks.items[a.cur.trackIndex(t).?].pan);

    // the honest peer gets eve's changes and ana's repair; both end byte-identical
    try sync(gpa, a, b);
    _ = try a.refresh();
    _ = try b.refresh();
    const ca = try canon(gpa, a);
    defer gpa.free(ca);
    const cb = try canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
    try testing.expectEqual(@as(f64, 133), b.cur.tempo_bpm);
    try testing.expect(std.math.isFinite(b.cur.tracks.items[b.cur.trackIndex(t).?].gain_db));
}

fn exportOf(gpa: std.mem.Allocator, h: *ffi.Handle) ![]u8 {
    var ptr: [*]u8 = undefined;
    var len: usize = 0;
    if (ffi.c3d_export(h, 1, &ptr, &len) < 0) return error.Doc;
    defer ffi.c3d_free(ptr, len);
    return gpa.dupe(u8, ptr[0..len]);
}

test "Tune (D87): a learned voicing curve and graph notes reach the other peer; concurrent note edits converge" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    try sync(gpa, a, b);
    const q = core.time.ticks_per_quarter;
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Vox") } }, "ana")).created;
    const c = (try a.apply(.{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * q } }, "ana")).created;
    const d = (try a.apply(.{ .add_device = .{ .track = t, .kind = .tune } }, "ana")).created;
    // ana learned a curve for this singer (D87)
    _ = try a.apply(.{ .set_fx_param = .{ .device = d, .param = core.fx.tune.cal_learned, .value = 1 } }, "ana");
    for (0..16) |i| _ = try a.apply(.{ .set_fx_param = .{ .device = d, .param = @intCast(core.fx.tune.cal0 + i), .value = @min(1, @as(f32, @floatFromInt(i)) / 10) } }, "ana");
    const n1 = (try a.apply(.{ .add_tune_note = .{ .device = d, .clip = c, .start = 0, .end = 24_000, .centre = 57.2 } }, "ana")).created;
    try sync(gpa, a, b);
    _ = try b.refresh();
    const bt = &b.cur.tracks.items[b.cur.trackIndex(t).?];
    try testing.expectEqual(@as(f32, 1), bt.devices.items[0].fx[core.fx.tune.cal_learned]);
    for (0..16) |i| try testing.expectEqual(@min(1, @as(f32, @floatFromInt(i)) / 10), bt.devices.items[0].fx[core.fx.tune.cal0 + i]);
    try testing.expectEqual(@as(usize, 1), bt.tune_notes.items.len);
    // concurrently: ana drags the note to C4, ben splits it
    _ = try a.apply(.{ .set_tune_note = .{ .note = n1, .start = 0, .end = 24_000, .target = 60 } }, "ana");
    _ = try b.apply(.{ .split_tune_note = .{ .note = n1, .at = 12_000 } }, "ben");
    try sync(gpa, a, b);
    _ = try a.refresh();
    _ = try b.refresh();
    const ca = try canon(gpa, a);
    defer gpa.free(ca);
    const cb = try canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
    try testing.expectEqual(@as(usize, 2), a.cur.tracks.items[a.cur.trackIndex(t).?].tune_notes.items.len);
}

test "D69: concurrent edits of shared content through different linked instances converge" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    try sync(gpa, a, b);
    const q = core.time.ticks_per_quarter;
    const t = (try a.apply(.{ .add_track = .{ .name = Name.from("Vox") } }, "ana")).created;
    const c1 = (try a.apply(.{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * q } }, "ana")).created;
    const c2 = (try a.apply(.{ .duplicate_clip = .{ .clip = c1, .start = 8 * q } }, "ana")).created;
    const m = (try a.apply(.{ .add_midi_clip = .{ .track = t, .start = 16 * q, .length = 4 * q } }, "ana")).created;
    const m2 = (try a.apply(.{ .duplicate_clip = .{ .clip = m, .start = 20 * q } }, "ana")).created;
    try sync(gpa, a, b);
    // concurrently: ana fades through c1, ben through c2; both add notes through different instances
    _ = try a.apply(.{ .set_clip_fades = .{ .clip = c1, .fade_in = q, .fade_out = 0 } }, "ana");
    _ = try b.apply(.{ .set_clip_fades = .{ .clip = c2, .fade_in = 0, .fade_out = q / 2, .shape = .linear } }, "ben");
    _ = try a.apply(.{ .add_note = .{ .clip = m, .tick = 0, .length = q, .key = 60 } }, "ana");
    _ = try b.apply(.{ .add_note = .{ .clip = m2, .tick = q, .length = q, .key = 64 } }, "ben");
    _ = try b.apply(.{ .add_gain_point = .{ .clip = c2, .frame = 1000, .db = -6 } }, "ben");
    try sync(gpa, a, b);
    const ca = try canon(gpa, a);
    defer gpa.free(ca);
    const cb = try canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
    // the instances agree with each other (one winner for the shared fields), both notes are shared
    _ = try a.refresh();
    const tr = a.cur.tracks.items[0];
    try testing.expectEqual(tr.clips.items[0].fade_in, tr.clips.items[1].fade_in);
    try testing.expectEqual(tr.clips.items[0].fade_out, tr.clips.items[1].fade_out);
    try testing.expectEqual(tr.clips.items[0].fade_shape, tr.clips.items[1].fade_shape);
    try testing.expectEqual(@as(usize, 2), tr.notes.items.len);
    for (tr.notes.items) |n| try testing.expectEqual(m, n.clip);
    try testing.expectEqual(@as(usize, 1), tr.gain_points.items.len);
    try testing.expectEqual(c1, tr.gain_points.items[0].clip);
    // ana makes c2 unique; both peers agree after the sync
    _ = try a.apply(.{ .make_clip_unique = .{ .clip = c2 } }, "ana");
    try sync(gpa, a, b);
    const ca2 = try canon(gpa, a);
    defer gpa.free(ca2);
    const cb2 = try canon(gpa, b);
    defer gpa.free(cb2);
    try testing.expectEqualStrings(ca2, cb2);
    // undo of a link edit is the user's own step
    try testing.expect(try a.undo("ana"));
    try sync(gpa, a, b);
    _ = try a.refresh();
    try testing.expectEqual(@as(usize, 2), P.linkCount(&a.cur, c2));
}

/// A clip that sits in a session slot, if any (capture_session only accepts those).
fn slottedClip(r: std.Random, p: *const P.Project) ?P.Id {
    var ids: [64]P.Id = undefined;
    var n: usize = 0;
    for (p.tracks.items) |t| {
        for (t.clips.items) |c| if (n < ids.len and P.session.slotOf(p, c.id) != null) {
            ids[n] = c.id;
            n += 1;
        };
        for (t.midi_clips.items) |c| if (n < ids.len and P.session.slotOf(p, c.id) != null) {
            ids[n] = c.id;
            n += 1;
        };
    }
    return if (n == 0) null else ids[r.uintLessThan(usize, n)];
}

fn leastApplied(seen: *const std.EnumArray(std.meta.Tag(Command), usize), applied: *const std.EnumArray(std.meta.Tag(Command), usize)) std.meta.Tag(Command) {
    var best = std.enums.values(std.meta.Tag(Command))[0];
    var best_n: usize = std.math.maxInt(usize);
    for (std.enums.values(std.meta.Tag(Command))) |t| {
        const n = seen.get(t) + applied.get(t);
        if (n < best_n) {
            best = t;
            best_n = n;
        }
    }
    return best;
}

/// docs/live-workflow.md: a Live-style arrangement edit (core.arrange) runs as several plain
/// commands inside one per-user undo group, reading the shared model back between them.
const ArrangeOnSession = struct {
    s: *Session,
    user: []const u8,
    pub fn apply(x: ArrangeOnSession, cmd: core.Command) !P.Applied {
        const r = try x.s.apply(cmd, x.user);
        _ = try x.s.refresh();
        return r;
    }
    pub fn project(x: ArrangeOnSession) *const P.Project {
        return &x.s.cur;
    }
};

fn arrangeAs(s: *Session, user: []const u8, req: core.arrange.Request) !core.arrange.Outcome {
    try s.beginGroup(user);
    defer s.endGroup(user);
    _ = try s.refresh();
    return core.arrange.run(ArrangeOnSession{ .s = s, .user = user }, testing.allocator, req);
}

test "live workflow: concurrent arrange edits (split, delete time, duplicate, paste) converge; undo is one step per user" {
    const gpa = testing.allocator;
    const a = try openOffline(gpa, "ana");
    defer a.close();
    const b = try openOffline(gpa, "ben");
    defer b.close();
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    try a.seed(&p);
    try sync(gpa, a, b);
    const q = core.time.ticks_per_quarter;
    const t1 = (try a.apply(.{ .add_track = .{ .name = Name.from("Drums") } }, "ana")).created;
    const t2 = (try a.apply(.{ .add_track = .{ .name = Name.from("Bass") } }, "ana")).created;
    _ = try a.apply(.{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = 8 * q } }, "ana");
    _ = try a.apply(.{ .add_clip = .{ .track = t2, .media = 1, .start = 0, .length = 8 * q } }, "ana");
    try sync(gpa, a, b);
    // concurrently: ana splits + duplicates on Drums, ben deletes time and pastes on Bass
    _ = try arrangeAs(a, "ana", .{ .op = .split, .tracks = &.{t1}, .range = .{ .start = 2 * q, .end = 6 * q } });
    _ = try arrangeAs(a, "ana", .{ .op = .duplicate, .tracks = &.{t1}, .range = .{ .start = 2 * q, .end = 6 * q } });
    _ = try arrangeAs(b, "ben", .{ .op = .delete_time, .tracks = &.{t2}, .range = .{ .start = 0, .end = 2 * q } });
    _ = try arrangeAs(b, "ben", .{ .op = .paste_range, .tracks = &.{t2}, .range = .{ .start = 0, .end = 2 * q }, .track = t2, .at = 10 * q });
    try sync(gpa, a, b);
    const ca = try canon(gpa, a);
    defer gpa.free(ca);
    const cb = try canon(gpa, b);
    defer gpa.free(cb);
    try testing.expectEqualStrings(ca, cb);
    _ = try a.refresh();
    const ti1 = a.cur.trackIndex(t1).?;
    const ti2 = a.cur.trackIndex(t2).?;
    try testing.expectEqual(@as(usize, 3), a.cur.tracks.items[ti1].clips.items.len); // 0..2 2..6 6..10 (the copy replaced 6..8)
    try testing.expectEqual(10 * q, endOf(&a.cur.tracks.items[ti1]));
    try testing.expectEqual(@as(usize, 2), a.cur.tracks.items[ti2].clips.items.len); // 0..6 + 10..12
    // ana's undo takes back her duplicate only (one step), ben's edits stay
    try testing.expect(try a.undo("ana"));
    try sync(gpa, a, b);
    _ = try a.refresh();
    _ = try b.refresh();
    try testing.expectEqual(@as(usize, 3), a.cur.tracks.items[ti1].clips.items.len); // split pieces 0..2 2..6 6..8
    try testing.expectEqual(8 * q, endOf(&a.cur.tracks.items[ti1]));
    try testing.expectEqual(@as(usize, 2), b.cur.tracks.items[ti2].clips.items.len);
}

fn endOf(t: *const P.Track) core.Tick {
    var e: core.Tick = 0;
    for (t.clips.items) |c| e = @max(e, c.start + c.length);
    return e;
}
