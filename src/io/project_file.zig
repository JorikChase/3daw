//! Project folder I/O: `Name.3daw/project.json` + `Name.3daw/media/`.
//!
//! The JSON is a versioned mirror of `core.Project` (tracks, clips, devices with EQ bands,
//! media table, tempo, D49 view modes, id counter). `revision` is runtime-only and not saved.
//! Media paths in the table are relative to the project folder ("media/0001-vox.wav").
//!
//! Version 2 (M2) adds clip fades, shaper lanes (`Track.lanes`), the shaper device's `Shape` and
//! plugin references (`Device.plugin`, incl. `state_path`). Every new field has a default, so a
//! version-1 (M1) file loads unchanged: no fades, no lanes, default shapes, no plugins.
//! Version 3 (M3) adds per-track automation lanes + points, modulators and routes (D51, D52);
//! v1/v2 files load with none.
//! Version 4 (M4 MIDI) adds track kind + MPE flag, MIDI clips, notes with per-note expression and
//! the instrument flag on devices; older files load as audio tracks without MIDI.
//! Version 4 (M4 stretch) adds `Clip.warp` (on, mode, transpose, detune) and per-track
//! `warp_markers`; older files load with warp off and no markers.
//! Version 5 (D62 shaper modules) adds the module params `Shape.p`, `Lane.host` (a module of a
//! shaper device) and `Device.shape_on`; older files load with default params, no hosted modules.
//! Version 5 (EQ v2, D61) has 24 EQ bands with placement and dynamics, and `eq_cfg` per EQ device;
//! older files load their 8 bands into bands 0..7 with v2 defaults for everything new.
//! Version 6 (D69, A54) adds linked clips (`link` on clips, the `sources` pool), playlists / take
//! lanes (`Track.playlists`, `show_lanes`, `lane` on clips) and clip gain envelopes
//! (`Track.gain_points`); older files load with no links, no playlists, no envelopes.
//! Version 7 (D75 Session view) adds scenes, the global launch quantisation and `launch` on clips
//! (a session clip is a clip whose `lane` is a scene id); older files load with no scenes.
//! Version 8 (Tune, D82/D87) adds per-track `tune_notes` (graph-editor notes); the per-singer
//! voicing curve lives in the Tune device's (hidden) fx params. Older files load with no notes and
//! the default curve.
//! Version 9 (native instruments, docs/instruments.md) adds per-track `zones` and `pads` and the
//! sampler / drums / specimen device kinds; older files load with none.
//! Version 11 (D192) adds per-track `blocks` (placed pieces of a tool's curve); older files load with
//! none, so their lanes loop as before. An older build keeps them unread and plays the lane at rest.
//! `Track.transients` (clip view transient edits) is optional: older files load with none.
//! `Track.freeze` (docs/export.md) is optional, so older files load unfrozen and older readers
//! ignore it.
//! Version 10 (R32, docs/SPEC.md §9 "Compatibility") adds `min_reader`: a build opens any file whose
//! `min_reader` is at most its own `format_version`, whatever the file's `version` (so additive
//! changes no longer lock older builds out). What it does not understand (keys, enum values, a
//! newer build's `"loro"` document keys) is kept and written back on save (project_compat.zig);
//! entities holding unknown values open as "needs a newer 3DAW" placeholders. Version-9 builds
//! refuse version 10, which is what they should do: they would drop the newer data on save.
const std = @import("std");
const core = @import("core");
const compat = @import("project_compat.zig");
const wav = @import("wav.zig");
const media = @import("media.zig");
const Io = std.Io;

pub const format_name = "3daw-project";
pub const format_version: u32 = 11;
/// The oldest `format_version` that can read what this build writes (R32). Raise it only for a
/// change older readers would get wrong even with everything unknown kept (SPEC §9).
pub const min_reader_version: u32 = 10;
pub const json_name = "project.json";
pub const media_dir = "media";

const P = core.project;

// ---- JSON mirror (plain data, slices instead of ArrayLists, strings instead of Name)

const MediaJ = struct { id: core.MediaId, path: []const u8, sample_rate: f64, channels: u8, frames: u64, bytes: u64 = 0, hash: u64 = 0 };
const ClipJ = struct {
    id: core.Id,
    name: []const u8 = "",
    color: u32 = 0,
    media: core.MediaId,
    start: core.Tick,
    length: core.Tick,
    offset: u64 = 0,
    gain_db: f32 = 0,
    view_mode: ?core.ViewMode = null,
    fade_in: core.Tick = 0,
    fade_out: core.Tick = 0,
    fade_shape: P.FadeShape = .equal_power,
    /// D100: Live's clip-edge declick (absent in older files: off)
    declick: bool = false,
    warp: P.Warp = .{},
    // v6 (D69)
    link: core.Id = P.none,
    lane: core.Id = P.none,
    // v7 (D75)
    launch: P.session.Launch = .{},
    // Live clip loop (absent in older files: off)
    loop: P.ClipLoop = .{},
};
/// A point; the segment type and tangent only when set (D198), so older files stay as they were.
const PointJ = struct { x: f32 = 0, y: f32 = 1, bend: f32 = 0, seg: ?P.curves.Seg = null, tan: ?f32 = null };
/// `Shape` with only its `n` used points (the in-memory array is fixed at 32).
const ShapeJ = struct {
    target: P.ShapeTarget = .volume,
    rate: P.ShapeRate = .quarter,
    free_hz: f32 = 1,
    depth: f32 = 1,
    phase: f32 = 0,
    points: []const PointJ = &.{},
    /// D62 module params (real units of `P.moduleSpecs(target)`).
    p: [P.module_params]f32 = @splat(0),
    /// D63 curve input (lane, LFO or automation lane id; 0 = own curve).
    input: core.Id = P.none,
    /// D198 source and its settings; absent = drawn keyframes.
    src: ?P.curves.Source = null,
    wave: ?P.curves.Wave = null,
    sp: ?[4]f32 = null,

    fn of(a: std.mem.Allocator, s: *const P.Shape) !ShapeJ {
        const pts = try a.alloc(PointJ, s.n);
        for (pts, s.points[0..s.n]) |*o, q| o.* = .{ .x = q.x, .y = q.y, .bend = q.bend, .seg = if (q.seg == .curve) null else q.seg, .tan = if (q.tan == P.curves.auto_tan) null else q.tan };
        const src = s.src != .drawn;
        return .{ .target = s.target, .rate = s.rate, .free_hz = s.free_hz, .depth = s.depth, .phase = s.phase, .points = pts, .p = s.p, .input = s.input, .src = if (src) s.src else null, .wave = if (src) s.wave else null, .sp = if (src) s.sp else null };
    }

    /// Back to a core Shape; a malformed shape (bad point count or values) falls back to the
    /// default shape for its target rather than failing the whole load.
    fn toCore(j: ShapeJ) P.Shape {
        var s: P.Shape = .{ .target = j.target, .rate = j.rate, .free_hz = j.free_hz, .depth = j.depth, .phase = j.phase, .p = j.p, .input = j.input };
        P.fillModuleDefaults(&s);
        if (j.points.len >= 2 and j.points.len <= P.max_shape_points) {
            s.n = @intCast(j.points.len);
            for (j.points, 0..) |q, i| s.points[i] = .{ .x = q.x, .y = q.y, .bend = q.bend, .seg = q.seg orelse .curve, .tan = q.tan orelse P.curves.auto_tan };
        }
        s.src = j.src orelse .drawn;
        s.wave = j.wave orelse .sine;
        s.sp = j.sp orelse @splat(0);
        if (!s.valid()) return P.Shape.forTarget(j.target);
        return s;
    }
};
const PluginJ = struct {
    format: P.PluginFormat = .clap,
    uid: []const u8 = "",
    name: []const u8 = "",
    state_path: []const u8 = "",
    sandbox: bool = false,
    origin: []const u8 = "",
};
const DeviceJ = struct {
    id: core.Id,
    kind: P.DeviceKind,
    bypass: bool = false,
    instrument: bool = false,
    eq: []const core.EqBand = &.{},
    /// EQ v2 (version 5): device settings; absent = defaults.
    eq_cfg: ?P.EqConfig = null,
    shape: ?ShapeJ = null,
    shape_on: bool = true,
    plugin: ?PluginJ = null,
    // ---- M5 FX: the kind's own params (real units, `core.fx` order) and the compressor key
    fx: []const f32 = &.{},
    sidechain: core.Id = P.none,
    /// D142 Specimen Lab snapshot slots (null = empty); absent when none is used.
    slots: ?[P.n_slots]?[]const f32 = null,
};
const ModJ = struct {
    id: core.Id,
    kind: P.ModulatorKind,
    name: []const u8 = "",
    on: bool = true,
    shape: ShapeJ = .{},
    value: f32 = 0,
    smooth_ms: f32 = 10,
    source: core.Id = P.none,
};
const LaneJ = struct { id: core.Id, clip: core.Id = P.none, on: bool = true, shape: ShapeJ = .{}, host: core.Id = P.none, slot: u8 = 0 };
/// D192 placed tool blocks (version 11; `core.Block` with only the used curve points).
const BlockJ = struct { id: core.Id, lane: core.Id, start: core.Tick, length: core.Tick, loop: core.Tick = 0, offset: core.Tick = 0, on: bool = true, own: bool = false, shape: ShapeJ = .{} };
/// D201 Effect Layer timeline region (absent in older files).
const FxClipJ = struct { id: core.Id, name: []const u8 = "FX", color: u32 = 0, start: core.Tick = 0, length: core.Tick = 4 * core.time.ticks_per_quarter, fade_in: core.Tick = 0, fade_out: core.Tick = 0, fade_shape: P.FadeShape = .linear, mix: f32 = 1.0, tail: P.fx_layer.TailMode = .insert_mix, mute: bool = false, link: core.Id = P.none };
const TrackJ = struct {
    id: core.Id,
    name: []const u8 = "",
    color: u32 = 0x8f9aa3,
    gain_db: f32 = 0,
    pan: f32 = 0,
    width: f32 = 1, // D155 (absent in older files: 100 %)
    mute: bool = false,
    solo: bool = false,
    arm: bool = false,
    input: u8 = 0,
    view_mode: ?core.ViewMode = null,
    clips: []const ClipJ = &.{},
    devices: []const DeviceJ = &.{},
    lanes: []const LaneJ = &.{},
    // D192 (absent in older files: none, every lane loops as before)
    blocks: []const BlockJ = &.{},
    // D201 Effect Layer (absent in older files)
    fx_layer: P.fx_layer.Config = .{},
    fx_tags: u32 = 0,
    fx_clips: []const FxClipJ = &.{},
    auto_lanes: []const P.AutoLane = &.{},
    auto_points: []const P.AutoPoint = &.{},
    modulators: []const ModJ = &.{},
    routes: []const P.Route = &.{},
    kind: P.TrackKind = .audio,
    mpe: bool = false,
    // M5 MIDI (absent in older files: all sources, all channels)
    midi_in_device: []const u8 = "",
    midi_in_channel: u8 = 0,
    midi_clips: []const MidiClipJ = &.{},
    notes: []const P.Note = &.{},
    warp_markers: []const P.WarpMarker = &.{},
    // M4 mixer (absent in older files: a normal top-level track without sends)
    role: P.TrackRole = .normal,
    parent: core.Id = P.none,
    sends: []const P.Send = &.{},
    // v6 (D69, A54)
    playlists: []const PlaylistJ = &.{},
    show_lanes: bool = false,
    gain_points: []const P.GainPoint = &.{},
    // clip view transient edits (absent in older files: none)
    transients: []const P.Transient = &.{},
    // native instruments (docs/instruments.md; absent in older files)
    zones: []const P.Zone = &.{},
    pads: []const PadJ = &.{},
    // freeze (docs/export.md; absent in older files: not frozen)
    freeze: P.render_cmd.Freeze = .{},
    // D200 cross-version audio proxy stem (absent in older files: none)
    compat_proxy: P.render_cmd.Freeze = .{},
    // v8 (Tune graph notes)
    tune_notes: []const P.TuneNote = &.{},
    // Live's crossfader assign (absent in older files: none)
    xfade: P.XfadeSide = .none,
    monitor: P.Monitor = .auto,
};
const PadJ = struct { id: core.Id, device: core.Id = P.none, index: u8 = 0, note: u8 = 36, name: []const u8 = "", choke: u8 = 0, mute: bool = false, solo: bool = false, p: []const f32 = &.{} };
const MidiClipJ = struct { id: core.Id, name: []const u8 = "", color: u32 = 0, start: core.Tick, length: core.Tick, offset: core.Tick = 0, mute: bool = false, link: core.Id = P.none, lane: core.Id = P.none, launch: P.session.Launch = .{}, loop: P.ClipLoop = .{} };
const SceneJ = struct { id: core.Id, name: []const u8 = "", color: u32 = 0 };
const PlaylistJ = struct { id: core.Id, name: []const u8 = "", rating: u8 = 0 };
const SourceJ = struct {
    id: core.Id,
    kind: P.TrackKind = .audio,
    name: []const u8 = "",
    media: core.MediaId = 0,
    gain_db: f32 = 0,
    fade_in: core.Tick = 0,
    fade_out: core.Tick = 0,
    fade_shape: P.FadeShape = .equal_power,
    warp: P.Warp = .{},
};
const FileJ = struct {
    format: []const u8 = format_name,
    version: u32 = format_version,
    /// R32: readers with an older `format_version` refuse the file (absent before version 10).
    min_reader: u32 = 0,
    name: []const u8 = "Untitled",
    tempo_bpm: f64 = 120,
    beats_per_bar: u8 = 4,
    sample_rate: f64 = 48_000,
    view_mode: core.ViewMode = .rainbow,
    next_id: core.Id = 1,
    media: []const MediaJ = &.{},
    tracks: []const TrackJ = &.{},
    sources: []const SourceJ = &.{},
    // v7 (D75)
    scenes: []const SceneJ = &.{},
    launch_quant: P.session.Quant = .bar_1,
    // Live's crossfader on Main (absent in older files: centre, dipless)
    crossfader: f32 = 0,
    xfade_curve: P.XfadeCurve = .dipless,
    // D117 Live's locators (absent in older files: none)
    locators: []const LocatorJ = &.{},
    // D162 Live's loop brace and switch (absent in older files: none, off)
    loop_start: core.Tick = 0,
    loop_end: core.Tick = 0,
    loop_on: bool = false,
};
const LocatorJ = struct { id: core.Id, tick: core.Tick, name: []const u8 = "" };

/// One device as stored in a project (each kind saves only its own payload).
fn deviceJ(a: std.mem.Allocator, d: *const core.Device) !DeviceJ {
    return .{
        .id = d.id,
        .kind = d.kind,
        .bypass = d.bypass,
        .instrument = d.instrument,
        .eq = if (d.kind == .eq) &d.eq else &.{},
        .eq_cfg = if (d.kind == .eq) d.eq_cfg else null,
        .shape = if (d.kind == .shaper) try ShapeJ.of(a, &d.shape) else null,
        .shape_on = d.shape_on,
        .plugin = if (d.kind == .plugin) .{ .format = d.plugin.format, .uid = d.plugin.uid.slice(), .name = d.plugin.name.slice(), .state_path = d.plugin.state_path.slice(), .sandbox = d.plugin.sandbox, .origin = d.plugin.origin.slice() } else null,
        .fx = if (P.deviceSpecs(d)) |ss| d.fx[0..ss.len] else &.{},
        .sidechain = d.sidechain,
        .slots = slots: {
            if (d.kind != .specimen) break :slots null;
            var o: [P.n_slots]?[]const f32 = @splat(null);
            var any = false;
            for (&d.slots, &o) |*sl, *x| if (sl.used) {
                x.* = sl.fx[0..core.fx.specs(.specimen).len];
                any = true;
            };
            break :slots if (any) o else null;
        },
    };
}

/// A stored device back to a core device (malformed values fall back to defaults).
fn deviceCore(d: DeviceJ) core.Device {
    var nd: core.Device = .{ .id = d.id, .kind = d.kind, .bypass = d.bypass, .instrument = d.instrument and (d.kind == .plugin or core.project.isInstrumentKind(d.kind)) };
    for (d.eq[0..@min(d.eq.len, P.eq_bands)], 0..) |b, i| nd.eq[i] = b;
    if (d.eq_cfg) |cfg| nd.eq_cfg = cfg;
    if (d.shape) |sj| nd.shape = sj.toCore();
    nd.shape_on = d.shape_on;
    if (d.plugin) |pj| nd.plugin = .{ .format = pj.format, .uid = core.Name.from(pj.uid), .name = core.Name.from(pj.name), .state_path = core.Name.from(pj.state_path), .sandbox = pj.sandbox, .origin = core.Name.from(pj.origin) };
    if (P.fxKind(d.kind)) |k| { // M5 FX: defaults, then the saved values (clamped)
        const ss = core.fx.specs(k);
        nd.fx = core.fx.defaults(k);
        for (d.fx[0..@min(d.fx.len, ss.len)], 0..) |x, i| nd.fx[i] = if (std.math.isFinite(x)) core.fx.clampReal(ss[i], x) else ss[i].def;
        if (d.kind == .compressor) nd.sidechain = d.sidechain;
        // D142: snapshot slots, clamped like the params (missing params take their defaults)
        if (d.kind == .specimen) if (d.slots) |sls| for (sls, &nd.slots) |sj, *sl| if (sj) |vals| {
            sl.* = .{ .used = true, .fx = core.fx.defaults(k)[0..core.fx.common_params].* };
            for (vals[0..@min(vals.len, ss.len)], 0..) |x, i| sl.fx[i] = if (std.math.isFinite(x)) core.fx.clampReal(ss[i], x) else ss[i].def;
        };
    } else if (P.deviceSpecs(&nd)) |ss| { // D100: a Live MIDI effect the engine plays
        for (ss, 0..) |sp, i| nd.fx[i] = if (i < d.fx.len and std.math.isFinite(d.fx[i])) core.fx.clampReal(sp, d.fx[i]) else sp.def;
    }
    return nd;
}

// ---- D71: one device as a standalone preset ("3daw-device"). The `device` object is exactly what
// a project stores for that device, so a preset moves between 3DAW and the VST3/AU/CLAP builds of
// our devices (src/fxplug) in both directions. Shaper devices carry their hosted modules (D62).

pub const device_format_name = "3daw-device";
const DeviceFileJ = struct {
    format: []const u8 = device_format_name,
    version: u32 = format_version,
    device: DeviceJ,
    /// kind == .shaper: the modules hosted by the device (`Lane.host` = device id), in order.
    modules: []const LaneJ = &.{},
};

/// A preset: one device (+ its hosted shaper modules). Caller frees.
pub fn deviceToJson(gpa: std.mem.Allocator, d: *const core.Device, modules: []const P.Lane) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const ls = try arena_state.allocator().alloc(LaneJ, modules.len);
    for (modules, ls) |*l, *ol| ol.* = .{ .id = l.id, .clip = l.clip, .on = l.on, .shape = try ShapeJ.of(arena_state.allocator(), &l.shape), .host = l.host, .slot = l.slot };
    const f: DeviceFileJ = .{ .device = try deviceJ(arena_state.allocator(), d), .modules = ls };
    return std.json.Stringify.valueAlloc(gpa, f, .{ .emit_null_optional_fields = false });
}

pub const DevicePreset = struct {
    device: core.Device,
    /// Up to `max_preset_modules` hosted shaper modules (the rest are dropped).
    modules: [max_preset_modules]P.Lane = undefined,
    n_modules: usize = 0,
};
pub const max_preset_modules = 16;

/// Parse a preset written by `deviceToJson` (a newer version is refused, unknown fields ignored).
pub fn deviceFromJson(gpa: std.mem.Allocator, text: []const u8) !DevicePreset {
    const parsed = std.json.parseFromSlice(DeviceFileJ, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadProject;
    defer parsed.deinit();
    const f = parsed.value;
    if (!std.mem.eql(u8, f.format, device_format_name)) return error.NotA3dawProject;
    if (f.version > format_version) return error.UnsupportedVersion;
    var o: DevicePreset = .{ .device = deviceCore(f.device) };
    for (f.modules[0..@min(f.modules.len, max_preset_modules)]) |l| {
        o.modules[o.n_modules] = .{ .id = l.id, .clip = l.clip, .on = l.on, .shape = l.shape.toCore(), .host = l.host, .slot = l.slot };
        o.n_modules += 1;
    }
    return o;
}

test "device preset round-trips (fx, eq, shaper + modules)" {
    const gpa = testing.allocator;
    var d: core.Device = .{ .id = 7, .kind = .reverb, .fx = core.fx.defaults(.reverb) };
    d.fx[core.fx.reverb.space] = 3.5;
    const t1 = try deviceToJson(gpa, &d, &.{});
    defer gpa.free(t1);
    const r1 = try deviceFromJson(gpa, t1);
    try testing.expectEqual(P.DeviceKind.reverb, r1.device.kind);
    try testing.expectEqual(@as(f32, 3.5), r1.device.fx[core.fx.reverb.space]);
    var e: core.Device = .{ .id = 8, .kind = .eq };
    e.eq[3] = .{ .on = true, .kind = .high_shelf, .freq_hz = 6000, .gain_db = -4, .dyn = true };
    e.eq_cfg.phase = .natural;
    const t2 = try deviceToJson(gpa, &e, &.{});
    defer gpa.free(t2);
    const r2 = try deviceFromJson(gpa, t2);
    try testing.expectEqual(e.eq[3], r2.device.eq[3]);
    try testing.expectEqual(P.EqPhase.natural, r2.device.eq_cfg.phase);
    var s: core.Device = .{ .id = 9, .kind = .shaper, .shape = P.Shape.forTarget(.pan) };
    const m = [_]P.Lane{.{ .id = 10, .host = 9, .shape = P.Shape.forTarget(.crush) }};
    const t3 = try deviceToJson(gpa, &s, &m);
    defer gpa.free(t3);
    const r3 = try deviceFromJson(gpa, t3);
    try testing.expectEqual(P.ShapeTarget.pan, r3.device.shape.target);
    try testing.expectEqual(@as(usize, 1), r3.n_modules);
    try testing.expectEqual(P.ShapeTarget.crush, r3.modules[0].shape.target);
    try testing.expectError(error.NotA3dawProject, deviceFromJson(gpa, "{\"format\":\"x\",\"device\":{\"id\":1,\"kind\":\"eq\"}}"));
}

/// Serialize a project to JSON text (caller frees).
pub fn toJson(gpa: std.mem.Allocator, p: *const core.Project) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ms = try a.alloc(MediaJ, p.media.items.len);
    for (p.media.items, ms) |*m, *o| o.* = .{ .id = m.id, .path = m.path.slice(), .sample_rate = m.sample_rate, .channels = m.channels, .frames = m.frames, .bytes = m.bytes, .hash = m.hash };
    const ts = try a.alloc(TrackJ, p.tracks.items.len);
    for (p.tracks.items, ts) |*t, *o| {
        const cs = try a.alloc(ClipJ, t.clips.items.len);
        for (t.clips.items, cs) |*c, *oc| oc.* = .{ .id = c.id, .name = c.name.slice(), .color = c.color, .media = c.media, .start = c.start, .length = c.length, .offset = c.offset, .gain_db = c.gain_db, .view_mode = c.view_mode, .fade_in = c.fade_in, .fade_out = c.fade_out, .fade_shape = c.fade_shape, .declick = c.declick, .warp = c.warp, .link = c.link, .lane = c.lane, .launch = c.launch, .loop = c.loop };
        const ds = try a.alloc(DeviceJ, t.devices.items.len);
        for (t.devices.items, ds) |*d, *od| od.* = try deviceJ(a, d);
        const ls = try a.alloc(LaneJ, t.lanes.items.len);
        for (t.lanes.items, ls) |*l, *ol| ol.* = .{ .id = l.id, .clip = l.clip, .on = l.on, .shape = try ShapeJ.of(arena_state.allocator(), &l.shape), .host = l.host, .slot = l.slot };
        o.* = .{ .id = t.id, .name = t.name.slice(), .color = t.color, .gain_db = t.gain_db, .pan = t.pan, .width = t.width, .mute = t.mute, .solo = t.solo, .arm = t.arm, .input = t.input, .view_mode = t.view_mode, .clips = cs, .devices = ds, .lanes = ls, .blocks = bs_: {
            const bj = try a.alloc(BlockJ, t.blocks.items.len);
            for (t.blocks.items, bj) |*b, *ob| ob.* = .{ .id = b.id, .lane = b.lane, .start = b.start, .length = b.length, .loop = b.loop, .offset = b.offset, .on = b.on, .own = b.own, .shape = try ShapeJ.of(a, &b.shape) };
            break :bs_ bj;
        }, .fx_layer = t.fx_layer, .fx_tags = t.fx_tags, .fx_clips = fcs_: {
            const fj = try a.alloc(FxClipJ, t.fx_clips.items.len);
            for (t.fx_clips.items, fj) |*fc, *ofc| ofc.* = .{ .id = fc.id, .name = fc.name.slice(), .color = fc.color, .start = fc.start, .length = fc.length, .fade_in = fc.fade_in, .fade_out = fc.fade_out, .fade_shape = fc.fade_shape, .mix = fc.mix, .tail = fc.tail, .mute = fc.mute, .link = fc.link };
            break :fcs_ fj;
        }, .auto_lanes = t.auto_lanes.items, .auto_points = t.auto_points.items, .modulators = ms_: {
            const mj = try a.alloc(ModJ, t.modulators.items.len);
            for (t.modulators.items, mj) |*m, *om| om.* = .{ .id = m.id, .kind = m.kind, .name = m.name.slice(), .on = m.on, .shape = try ShapeJ.of(a, &m.shape), .value = m.value, .smooth_ms = m.smooth_ms, .source = m.source };
            break :ms_ mj;
        }, .routes = t.routes.items, .kind = t.kind, .mpe = t.mpe, .midi_in_device = t.midi_in_device.slice(), .midi_in_channel = t.midi_in_channel, .notes = t.notes.items, .midi_clips = mc_: {
            const mj = try a.alloc(MidiClipJ, t.midi_clips.items.len);
            for (t.midi_clips.items, mj) |*c, *oc| oc.* = .{ .id = c.id, .name = c.name.slice(), .color = c.color, .start = c.start, .length = c.length, .offset = c.offset, .mute = c.mute, .link = c.link, .lane = c.lane, .launch = c.launch, .loop = c.loop };
            break :mc_ mj;
        }, .warp_markers = t.warp_markers.items, .role = t.role, .parent = t.parent, .sends = sends_: {
            var n: usize = 0;
            for (t.sends) |sd| n += @intFromBool(sd.target != P.none);
            const sj = try a.alloc(P.Send, n);
            n = 0;
            for (t.sends) |sd| if (sd.target != P.none) {
                sj[n] = sd;
                n += 1;
            };
            break :sends_ sj;
        }, .playlists = pl_: {
            const pj = try a.alloc(PlaylistJ, t.playlists.items.len);
            for (t.playlists.items, pj) |*x, *ox| ox.* = .{ .id = x.id, .name = x.name.slice(), .rating = x.rating };
            break :pl_ pj;
        }, .show_lanes = t.show_lanes, .gain_points = t.gain_points.items, .transients = t.transients.items, .zones = t.zones.items, .pads = pads_: {
            const pj = try a.alloc(PadJ, t.pads.items.len);
            for (t.pads.items, pj) |*x, *ox| ox.* = .{ .id = x.id, .device = x.device, .index = x.index, .note = x.note, .name = x.name.slice(), .choke = x.choke, .mute = x.mute, .solo = x.solo, .p = &x.p };
            break :pads_ pj;
        }, .freeze = t.freeze, .compat_proxy = t.compat_proxy, .tune_notes = t.tune_notes.items, .xfade = t.xfade, .monitor = t.monitor };
    }
    const ss = try a.alloc(SourceJ, p.sources.items.len);
    for (p.sources.items, ss) |*x, *o| o.* = .{ .id = x.id, .kind = x.kind, .name = x.name.slice(), .media = x.media, .gain_db = x.gain_db, .fade_in = x.fade_in, .fade_out = x.fade_out, .fade_shape = x.fade_shape, .warp = x.warp };
    const sc = try a.alloc(SceneJ, p.scenes.items.len);
    for (p.scenes.items, sc) |*x, *o| o.* = .{ .id = x.id, .name = x.name.slice(), .color = x.color };
    const lj = try a.alloc(LocatorJ, p.locators.items.len);
    for (p.locators.items, lj) |*x, *o| o.* = .{ .id = x.id, .tick = x.tick, .name = x.name.slice() };
    const f: FileJ = .{ .min_reader = min_reader_version, .name = p.name.slice(), .tempo_bpm = p.tempo_bpm, .beats_per_bar = p.beats_per_bar, .sample_rate = p.sample_rate, .view_mode = p.view_mode, .next_id = p.next_id, .media = ms, .tracks = ts, .sources = ss, .scenes = sc, .launch_quant = p.launch_quant, .crossfader = p.crossfader, .xfade_curve = p.xfade_curve, .locators = lj, .loop_start = p.loop_start, .loop_end = p.loop_end, .loop_on = p.loop_on };
    const text = try std.json.Stringify.valueAlloc(gpa, f, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    // R32: put back what a newer 3DAW wrote that this build does not understand
    if (p.compat) |c| if (!c.isEmpty()) {
        defer gpa.free(text);
        return compat.merge(gpa, FileJ, c, text);
    };
    return text;
}

pub const LoadError = error{ NotA3dawProject, UnsupportedVersion, BadProject };

/// Parse JSON text into a new project (caller deinits with `Project.deinit(gpa)`).
pub fn fromJson(gpa: std.mem.Allocator, text: []const u8) !core.Project {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var tree = std.json.parseFromSliceLeaky(std.json.Value, sa, text, .{}) catch return error.BadProject;
    if (tree != .object) return error.BadProject;
    if (tree.object.get("format")) |fv| if (fv != .string or !std.mem.eql(u8, fv.string, format_name)) return error.NotA3dawProject;
    if (tree.object.get("min_reader")) |mr| if (mr == .integer and mr.integer > format_version) return error.UnsupportedVersion;
    // R32: remember (and patch) what this build does not know before the typed parse
    var kept = try compat.prepare(gpa, sa, FileJ, &tree);
    errdefer if (kept.compat) |c| c.release();
    const f = std.json.parseFromValueLeaky(FileJ, sa, tree, .{ .ignore_unknown_fields = true }) catch return error.BadProject;
    if (!std.mem.eql(u8, f.format, format_name)) return error.NotA3dawProject;
    if (f.min_reader > format_version) return error.UnsupportedVersion;

    var p: core.Project = .{
        .name = core.Name.from(f.name),
        .tempo_bpm = f.tempo_bpm,
        .beats_per_bar = f.beats_per_bar,
        .sample_rate = f.sample_rate,
        .view_mode = f.view_mode,
        .next_id = f.next_id,
    };
    errdefer p.deinit(gpa);
    try p.media.ensureTotalCapacity(gpa, f.media.len);
    for (f.media) |m| p.media.appendAssumeCapacity(.{ .id = m.id, .path = core.Name.from(m.path), .sample_rate = m.sample_rate, .channels = m.channels, .frames = m.frames, .bytes = m.bytes, .hash = m.hash });
    try p.tracks.ensureTotalCapacity(gpa, f.tracks.len);
    for (f.tracks) |t| {
        var nt: core.Track = .{ .id = t.id, .name = core.Name.from(t.name), .color = t.color, .gain_db = t.gain_db, .pan = t.pan, .width = if (t.width >= 0 and t.width <= 2) t.width else 1, .mute = t.mute, .solo = t.solo, .arm = t.arm, .input = t.input, .view_mode = t.view_mode, .role = t.role, .parent = t.parent, .xfade = t.xfade, .monitor = t.monitor };
        for (t.sends[0..@min(t.sends.len, P.max_sends)], 0..) |sd, k| nt.sends[k] = sd;
        p.tracks.appendAssumeCapacity(nt); // owned by p from here (errdefer frees lists)
        const tp = &p.tracks.items[p.tracks.items.len - 1];
        try tp.clips.ensureTotalCapacity(gpa, t.clips.len);
        for (t.clips) |c| tp.clips.appendAssumeCapacity(.{ .id = c.id, .name = core.Name.from(c.name), .color = c.color, .media = c.media, .start = c.start, .length = c.length, .offset = c.offset, .gain_db = c.gain_db, .view_mode = c.view_mode, .fade_in = c.fade_in, .fade_out = c.fade_out, .fade_shape = c.fade_shape, .declick = c.declick, .warp = c.warp, .link = c.link, .lane = c.lane, .launch = c.launch, .loop = c.loop });
        try tp.devices.ensureTotalCapacity(gpa, t.devices.len);
        for (t.devices) |d| {
            tp.devices.appendAssumeCapacity(deviceCore(d));
        }
        try tp.lanes.ensureTotalCapacity(gpa, t.lanes.len);
        for (t.lanes) |l| tp.lanes.appendAssumeCapacity(.{ .id = l.id, .clip = l.clip, .on = l.on, .shape = l.shape.toCore(), .host = l.host, .slot = l.slot });
        for (t.blocks) |b| if (b.length >= P.blocks.min_len) {
            try tp.blocks.append(gpa, .{ .id = b.id, .lane = b.lane, .start = b.start, .length = b.length, .loop = if (b.loop >= P.blocks.min_len) b.loop else b.length, .offset = @max(0, b.offset), .on = b.on, .own = b.own, .shape = b.shape.toCore() });
        };
        try tp.auto_lanes.appendSlice(gpa, t.auto_lanes);
        try tp.auto_points.appendSlice(gpa, t.auto_points);
        try tp.modulators.ensureTotalCapacity(gpa, t.modulators.len);
        for (t.modulators) |m| tp.modulators.appendAssumeCapacity(.{ .id = m.id, .kind = m.kind, .name = core.Name.from(m.name), .on = m.on, .shape = m.shape.toCore(), .value = m.value, .smooth_ms = m.smooth_ms, .source = m.source });
        try tp.routes.appendSlice(gpa, t.routes);
        tp.kind = t.kind;
        tp.mpe = t.mpe;
        tp.midi_in_device = core.Name.from(t.midi_in_device);
        tp.midi_in_channel = @min(t.midi_in_channel, 16);
        try tp.midi_clips.ensureTotalCapacity(gpa, t.midi_clips.len);
        for (t.midi_clips) |c| tp.midi_clips.appendAssumeCapacity(.{ .id = c.id, .name = core.Name.from(c.name), .color = c.color, .start = c.start, .length = c.length, .offset = c.offset, .mute = c.mute, .link = c.link, .lane = c.lane, .launch = c.launch, .loop = c.loop });
        try tp.notes.appendSlice(gpa, t.notes);
        try tp.warp_markers.appendSlice(gpa, t.warp_markers);
        try tp.playlists.ensureTotalCapacity(gpa, t.playlists.len);
        for (t.playlists) |x| tp.playlists.appendAssumeCapacity(.{ .id = x.id, .name = core.Name.from(x.name), .rating = @min(x.rating, 5) });
        tp.show_lanes = t.show_lanes;
        tp.freeze = t.freeze;
        tp.compat_proxy = t.compat_proxy;
        tp.fx_layer = t.fx_layer;
        tp.fx_tags = t.fx_tags;
        try tp.fx_clips.ensureTotalCapacity(gpa, t.fx_clips.len);
        for (t.fx_clips) |fc| tp.fx_clips.appendAssumeCapacity(.{ .id = fc.id, .name = core.Name.from(fc.name), .color = fc.color, .start = fc.start, .length = fc.length, .fade_in = fc.fade_in, .fade_out = fc.fade_out, .fade_shape = fc.fade_shape, .mix = fc.mix, .tail = fc.tail, .mute = fc.mute, .link = fc.link });
        try tp.gain_points.appendSlice(gpa, t.gain_points);
        try tp.transients.appendSlice(gpa, t.transients);
        try tp.zones.appendSlice(gpa, t.zones);
        try tp.pads.ensureTotalCapacity(gpa, t.pads.len);
        for (t.pads) |x| {
            var pp: P.Pad = .{ .id = x.id, .device = x.device, .index = x.index, .note = @min(x.note, 127), .name = core.Name.from(x.name), .choke = @min(x.choke, 16), .mute = x.mute, .solo = x.solo };
            // older files carry fewer pad params (16 before the Sampler Rack): the rest keep defaults
            for (x.p[0..@min(x.p.len, pp.p.len)], 0..) |v, i| pp.p[i] = if (std.math.isFinite(v)) core.fx.clampReal(core.fx.pad_specs[i], v) else core.fx.pad_specs[i].def;
            tp.pads.appendAssumeCapacity(pp);
        }
        try tp.tune_notes.appendSlice(gpa, t.tune_notes);
        nt = undefined;
    }
    // Keep ids unique even if the file's counter is stale.
    var max_id: core.Id = 0;
    for (p.tracks.items) |t| {
        max_id = @max(max_id, t.id);
        for (t.clips.items) |c| max_id = @max(max_id, c.id);
        for (t.devices.items) |d| max_id = @max(max_id, d.id);
        for (t.lanes.items) |l| max_id = @max(max_id, l.id);
        for (t.blocks.items) |x| max_id = @max(max_id, x.id);
        for (t.auto_lanes.items) |l| max_id = @max(max_id, l.id);
        for (t.auto_points.items) |x| max_id = @max(max_id, x.id);
        for (t.modulators.items) |x| max_id = @max(max_id, x.id);
        for (t.routes.items) |x| max_id = @max(max_id, x.id);
        for (t.midi_clips.items) |x| max_id = @max(max_id, x.id);
        for (t.notes.items) |x| max_id = @max(max_id, x.id);
        for (t.warp_markers.items) |x| max_id = @max(max_id, x.id);
        for (t.playlists.items) |x| max_id = @max(max_id, x.id);
        for (t.gain_points.items) |x| max_id = @max(max_id, x.id);
        for (t.transients.items) |x| max_id = @max(max_id, x.id);
        for (t.zones.items) |x| max_id = @max(max_id, x.id);
        for (t.pads.items) |x| max_id = @max(max_id, x.id);
        for (t.tune_notes.items) |x| max_id = @max(max_id, x.id);
        for (t.clips.items) |x| max_id = @max(max_id, x.link);
        for (t.midi_clips.items) |x| max_id = @max(max_id, x.link);
    }
    try p.sources.ensureTotalCapacity(gpa, f.sources.len);
    for (f.sources) |x| {
        p.sources.appendAssumeCapacity(.{ .id = x.id, .kind = x.kind, .name = core.Name.from(x.name), .media = x.media, .gain_db = x.gain_db, .fade_in = x.fade_in, .fade_out = x.fade_out, .fade_shape = x.fade_shape, .warp = x.warp });
        max_id = @max(max_id, x.id);
    }
    try p.scenes.ensureTotalCapacity(gpa, @min(f.scenes.len, P.session.max_scenes));
    for (f.scenes[0..@min(f.scenes.len, P.session.max_scenes)]) |x| {
        p.scenes.appendAssumeCapacity(.{ .id = x.id, .name = core.Name.from(x.name), .color = x.color });
        max_id = @max(max_id, x.id);
    }
    p.launch_quant = if (f.launch_quant == .global) .bar_1 else f.launch_quant;
    p.crossfader = if (f.crossfader >= -1 and f.crossfader <= 1) f.crossfader else 0;
    if (f.loop_start >= 0 and f.loop_end >= f.loop_start) {
        p.loop_start = f.loop_start;
        p.loop_end = f.loop_end;
        p.loop_on = f.loop_on and f.loop_end > f.loop_start;
    }
    p.xfade_curve = f.xfade_curve;
    try p.locators.ensureTotalCapacity(gpa, f.locators.len);
    for (f.locators) |x| if (x.tick >= 0) {
        p.locators.insertAssumeCapacity(p.locatorSlot(x.tick, x.id), .{ .id = x.id, .tick = x.tick, .name = core.Name.from(x.name) });
        max_id = @max(max_id, x.id);
    };
    p.next_id = @max(p.next_id, max_id + 1);
    // a clip in a playlist that is not on its track (nor in a scene) plays in the main playlist;
    // a second clip in one slot goes to the arrangement too
    for (p.tracks.items) |*t| {
        for (t.clips.items) |*c| if (c.lane != P.none and !hasPlaylist(t, c.lane) and !P.session.isScene(&p, c.lane)) {
            c.lane = P.none;
        };
        for (t.midi_clips.items) |*c| if (c.lane != P.none and !hasPlaylist(t, c.lane) and !P.session.isScene(&p, c.lane)) {
            c.lane = P.none;
        };
    }
    try P.blocks.normalize(&p, gpa); // D192: a block without its lane goes
    try P.normalizeLinks(&p, gpa);
    try compat.finish(gpa, &p, &kept);
    return p;
}

fn hasPlaylist(t: *const core.Track, id: core.Id) bool {
    for (t.playlists.items) |x| if (x.id == id) return true;
    return false;
}

/// Save `p` into the folder `folder` (created if missing, e.g. "Song.3daw") under `dir`.
/// Writes `project.json` via a temp file + rename so a crash never leaves half a project.
pub fn save(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, p: *const core.Project) !void {
    var pd = try dir.createDirPathOpen(io, folder, .{});
    defer pd.close(io);
    try pd.createDirPath(io, media_dir);
    const text = try toJson(gpa, p);
    defer gpa.free(text);
    try pd.writeFile(io, .{ .sub_path = json_name ++ ".tmp", .data = text });
    try pd.rename(json_name ++ ".tmp", pd, json_name, io);
}

/// Load `folder/project.json` (samples are not read; see `loadMedia`).
pub fn load(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8) !core.Project {
    var pd = try dir.openDir(io, folder, .{});
    defer pd.close(io);
    const text = try pd.readFileAlloc(io, json_name, gpa, .limited(256 << 20));
    defer gpa.free(text);
    return fromJson(gpa, text);
}

/// Read every media file of `p` into `store`. Missing or unreadable files are skipped and
/// counted (the engine plays silence for media it does not have).
pub fn loadMedia(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, p: *const core.Project, store: *media.MediaStore) !usize {
    return loadMediaProgress(gpa, io, dir, folder, p, store, null);
}

/// `loadMedia` that counts files handled (loaded or missing) into `done` (e.g. for a status bar
/// while a worker thread opens a project).
pub fn loadMediaProgress(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, p: *const core.Project, store: *media.MediaStore, done: ?*std.atomic.Value(u32)) !usize {
    var pd = try dir.openDir(io, folder, .{});
    defer pd.close(io);
    var missing: usize = 0;
    for (p.media.items) |m| {
        defer if (done) |d| {
            _ = d.fetchAdd(1, .release);
        };
        var a = wav.readFile(gpa, io, pd, m.path.slice()) catch {
            missing += 1;
            continue;
        };
        _ = store.put(m.id, @floatFromInt(a.sample_rate), a.channels) catch |e| {
            a.deinit(gpa);
            return e;
        };
    }
    return missing;
}

/// Import a WAV: copy `src_path` (relative to `src_dir`, or absolute) into
/// `folder/media/NNNN-<basename>`, decode it, register it with `Project.addMedia` and put the
/// samples into `store`. Returns the new MediaId. Media registration is not a Command (core).
pub fn importWav(gpa: std.mem.Allocator, io: Io, src_dir: Io.Dir, src_path: []const u8, dir: Io.Dir, folder: []const u8, p: *core.Project, store: *media.MediaStore) !core.MediaId {
    const bytes = try src_dir.readFileAlloc(io, src_path, gpa, .limited(@min(4 << 30, std.math.maxInt(usize))));
    defer gpa.free(bytes);
    return addMediaWav(gpa, io, dir, folder, p, store, std.fs.path.basename(src_path), bytes);
}

/// Add WAV `bytes` (any format `wav.read` takes; f32 keeps the samples exactly) as project media:
/// written to `<folder>/media/NNNN-<name>`, registered in `p`, decoded into `store`
/// (docs/export.md: freeze / bounce audio).
pub fn addMediaWav(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, p: *core.Project, store: *media.MediaStore, name: []const u8, bytes: []const u8) !core.MediaId {
    const src_path = name;
    var a = try wav.read(gpa, bytes);
    errdefer a.deinit(gpa);

    var pd = try dir.createDirPathOpen(io, folder, .{});
    defer pd.close(io);
    try pd.createDirPath(io, media_dir);
    const next_id: core.MediaId = @intCast(p.media.items.len + 1);
    var base = std.fs.path.basename(src_path);
    if (base.len > 30) base = base[base.len - 30 ..]; // keep the Name (48 bytes) intact
    var buf: [64]u8 = undefined;
    const rel = try std.fmt.bufPrint(&buf, "{s}/{d:0>4}-{s}", .{ media_dir, next_id, base });
    try pd.writeFile(io, .{ .sub_path = rel, .data = bytes });

    const id = try p.addMedia(gpa, rel, @floatFromInt(a.sample_rate), @intCast(@min(a.channels.len, 255)), a.frames());
    std.debug.assert(id == next_id);
    _ = try store.put(id, @floatFromInt(a.sample_rate), a.channels);
    return id;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn demoProject(gpa: std.mem.Allocator) !core.Project {
    var p: core.Project = .{ .name = core.Name.from("Round Trip ✓"), .tempo_bpm = 97.5 };
    errdefer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 44100, 2, 1000);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Drums") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox \"lead\"") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 100, .length = 2000, .offset = 5, .name = core.Name.from("kick") } });
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 3, .value = .{ .on = true, .kind = .high_cut, .freq_hz = 9000, .slope_db = 48 } } });
    _ = try p.apply(gpa, .{ .set_track_pan = .{ .track = t2, .pan = -0.25 } });
    _ = try p.apply(gpa, .{ .set_track_width = .{ .track = t2, .width = 1.5 } }); // D155
    _ = try p.apply(gpa, .{ .set_track_solo = .{ .track = t2, .on = true } });
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .track, .id = t1, .mode = .spectrogram } });
    _ = try p.apply(gpa, .{ .set_view_mode = .{ .target = .global, .mode = .three_band } });
    return p;
}

fn expectSameProject(a: *const core.Project, b: *const core.Project) !void {
    try testing.expectEqualStrings(a.name.slice(), b.name.slice());
    try testing.expectEqual(a.tempo_bpm, b.tempo_bpm);
    try testing.expectEqual(a.view_mode, b.view_mode);
    try testing.expectEqual(a.next_id, b.next_id);
    try testing.expectEqual(a.media.items.len, b.media.items.len);
    for (a.media.items, b.media.items) |x, y| {
        try testing.expectEqualStrings(x.path.slice(), y.path.slice());
        try testing.expectEqual(x.frames, y.frames);
        try testing.expectEqual(x.sample_rate, y.sample_rate);
    }
    try testing.expectEqual(a.tracks.items.len, b.tracks.items.len);
    for (a.tracks.items, b.tracks.items) |x, y| {
        try testing.expectEqualStrings(x.name.slice(), y.name.slice());
        try testing.expectEqual(x.id, y.id);
        try testing.expectEqual(x.pan, y.pan);
        try testing.expectEqual(x.width, y.width);
        try testing.expectEqual(x.solo, y.solo);
        try testing.expectEqual(x.view_mode, y.view_mode);
        try testing.expectEqual(x.clips.items.len, y.clips.items.len);
        for (x.clips.items, y.clips.items) |c, d| {
            try testing.expectEqualStrings(c.name.slice(), d.name.slice());
            try testing.expectEqual(c.start, d.start);
            try testing.expectEqual(c.length, d.length);
            try testing.expectEqual(c.offset, d.offset);
            try testing.expectEqual(c.media, d.media);
            try testing.expectEqual(c.gain_db, d.gain_db);
            try testing.expectEqual(c.view_mode, d.view_mode);
            try testing.expectEqual(c.warp, d.warp);
            try testing.expectEqual(c.fade_in, d.fade_in);
            try testing.expectEqual(c.fade_out, d.fade_out);
            try testing.expectEqual(c.fade_shape, d.fade_shape);
            try testing.expectEqual(c.declick, d.declick);
        }
        try testing.expectEqual(x.devices.items.len, y.devices.items.len);
        for (x.devices.items, y.devices.items) |c, d| {
            try testing.expectEqual(c.id, d.id);
            try testing.expectEqual(c.kind, d.kind);
            try testing.expectEqual(c.bypass, d.bypass);
            switch (c.kind) {
                .eq => try testing.expectEqualDeep(c.eq, d.eq),
                .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => {
                    try testing.expectEqualDeep(c.fx, d.fx);
                    try testing.expectEqual(c.sidechain, d.sidechain);
                },
                .shaper => {
                    try expectSameShape(&c.shape, &d.shape);
                    try testing.expectEqual(c.shape_on, d.shape_on);
                },
                .plugin => {
                    try testing.expectEqual(c.plugin.format, d.plugin.format);
                    try testing.expectEqualStrings(c.plugin.uid.slice(), d.plugin.uid.slice());
                    try testing.expectEqualStrings(c.plugin.name.slice(), d.plugin.name.slice());
                    try testing.expectEqualStrings(c.plugin.state_path.slice(), d.plugin.state_path.slice());
                    try testing.expectEqual(c.plugin.sandbox, d.plugin.sandbox);
                    try testing.expectEqualStrings(c.plugin.origin.slice(), d.plugin.origin.slice());
                },
            }
        }
        try testing.expectEqual(x.lanes.items.len, y.lanes.items.len);
        for (x.lanes.items, y.lanes.items) |c, d| {
            try testing.expectEqual(c.id, d.id);
            try testing.expectEqual(c.clip, d.clip);
            try testing.expectEqual(c.on, d.on);
            try testing.expectEqual(c.host, d.host);
            try testing.expectEqual(c.slot, d.slot);
            try expectSameShape(&c.shape, &d.shape);
        }
        try testing.expectEqual(x.blocks.items.len, y.blocks.items.len);
        for (x.blocks.items, y.blocks.items) |*bx, *by| try testing.expectEqual(bx.*, by.*);
        try testing.expectEqualSlices(P.AutoLane, x.auto_lanes.items, y.auto_lanes.items);
        try testing.expectEqualSlices(P.AutoPoint, x.auto_points.items, y.auto_points.items);
        try testing.expectEqualSlices(P.Route, x.routes.items, y.routes.items);
        try testing.expectEqualSlices(P.WarpMarker, x.warp_markers.items, y.warp_markers.items);
        try testing.expectEqual(x.modulators.items.len, y.modulators.items.len);
        for (x.modulators.items, y.modulators.items) |c, d| {
            try testing.expectEqual(c.id, d.id);
            try testing.expectEqual(c.kind, d.kind);
            try testing.expectEqualStrings(c.name.slice(), d.name.slice());
            try testing.expectEqual(c.on, d.on);
            try testing.expectEqual(c.value, d.value);
            try testing.expectEqual(c.smooth_ms, d.smooth_ms);
            try testing.expectEqual(c.source, d.source);
            try expectSameShape(&c.shape, &d.shape);
        }
    }
}

test "json round trip: M4 clip warp + markers" {
    const gpa = testing.allocator;
    var p = try demoProjectM2(gpa);
    defer p.deinit(gpa);
    const c = p.tracks.items[0].clips.items[0].id;
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .complex_pro } });
    _ = try p.apply(gpa, .{ .set_clip_pitch = .{ .clip = c, .transpose = -7, .detune = 12.5 } });
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 1, .tick = 1234 } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    try testing.expectEqual(@as(usize, 3), q.tracks.items[0].warp_markers.items.len);
    try testing.expect(q.next_id > q.tracks.items[0].warp_markers.items[2].id);
}

test "json round trip: D117 locators and track monitor" {
    const gpa = testing.allocator;
    var p = try demoProjectM2(gpa);
    defer p.deinit(gpa);
    _ = try p.apply(gpa, .{ .add_locator = .{ .tick = 4 * core.time.ticks_per_quarter, .name = core.Name.from("hook \"1\"") } });
    _ = try p.apply(gpa, .{ .add_locator = .{ .tick = 0, .name = core.Name.from("intro") } });
    _ = try p.apply(gpa, .{ .set_track_monitor = .{ .track = p.tracks.items[0].id, .monitor = .off } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), q.locators.items.len);
    try testing.expectEqualStrings("intro", q.locators.items[0].name.slice());
    try testing.expectEqualStrings("hook \"1\"", q.locators.items[1].name.slice());
    try testing.expectEqual(p.locators.items[1].id, q.locators.items[1].id);
    try testing.expectEqual(core.project.Monitor.off, q.tracks.items[0].monitor);
    try testing.expect(q.next_id > q.locators.items[1].id);
}

test "json round trip: M3 automation lanes, points, modulators, routes" {
    const gpa = testing.allocator;
    var p = try demoProjectM2(gpa);
    defer p.deinit(gpa);
    const t1 = p.tracks.items[0].id;
    const t2 = p.tracks.items[1].id;
    const eq = p.tracks.items[1].devices.items[1].id; // demoProject's EQ (after the plugin at index 0)
    try testing.expectEqual(P.DeviceKind.eq, p.tracks.items[1].devices.items[1].kind);
    const lane = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t1, .addr = .{ .owner = t1, .param = P.params.track_gain } } })).created;
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0.2 } });
    _ = try p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 9600, .value = 0.9, .bend = -0.4 } });
    _ = try p.apply(gpa, .{ .set_auto_lane_on = .{ .lane = lane, .on = false } });
    const lfo = (try p.apply(gpa, .{ .add_modulator = .{ .track = t2, .kind = .lfo, .name = core.Name.from("Wobble") } })).created;
    var sh: P.Shape = .{ .rate = .eighth, .phase = 0.5 };
    sh.points[1].y = 0;
    _ = try p.apply(gpa, .{ .set_modulator_shape = .{ .modulator = lfo, .shape = sh } });
    const mac = (try p.apply(gpa, .{ .add_modulator = .{ .track = t2, .kind = .macro } })).created;
    _ = try p.apply(gpa, .{ .set_macro_value = .{ .modulator = mac, .value = 0.7 } });
    const env = (try p.apply(gpa, .{ .add_modulator = .{ .track = t2, .kind = .envelope_follower } })).created;
    _ = try p.apply(gpa, .{ .set_modulator_source = .{ .modulator = env, .source = t1, .smooth_ms = 25 } });
    _ = try p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = eq, .param = P.params.eq(3, P.params.eq_gain) }, .depth = -0.5, .bipolar = false } });
    _ = try p.apply(gpa, .{ .add_route = .{ .modulator = mac, .addr = .{ .owner = t2, .param = P.params.track_pan } } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    try testing.expectEqual(p.next_id, q.next_id);
    const text2 = try toJson(gpa, &q);
    defer gpa.free(text2);
    try testing.expectEqualStrings(text, text2);
}

test "json round trip: M4 MIDI clips, notes, instrument, mpe" {
    const gpa = testing.allocator;
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
    _ = try p.apply(gpa, .{ .set_instrument = .{ .track = t, .format = .vst3, .uid = core.Name.from("ABCDEF"), .name = core.Name.from("Surge XT") } });
    _ = try p.apply(gpa, .{ .set_track_mpe = .{ .track = t, .on = true } });
    _ = try p.apply(gpa, .{ .set_track_midi_input = .{ .track = t, .device = core.Name.from("Keystep"), .channel = 3 } }); // M5
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 960, .length = 705_600 * 4, .name = core.Name.from("riff") } })).created;
    _ = try p.apply(gpa, .{ .trim_midi_clip = .{ .clip = c, .start = 960, .length = 705_600 * 3, .offset = 705_600 } });
    const n = (try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 705_600, .length = 352_800, .key = 67, .velocity = 0.5 } })).created;
    _ = try p.apply(gpa, .{ .set_note_expression = .{ .note = n, .bend = 1.5, .pressure = 0.25, .timbre = 0.75, .pan = -1 } });
    _ = try p.apply(gpa, .{ .set_note_mute = .{ .note = n, .on = true } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    const x = &p.tracks.items[2];
    const y = &q.tracks.items[2];
    try testing.expectEqualStrings("Keystep", y.midi_in_device.slice());
    try testing.expectEqual(@as(u8, 3), y.midi_in_channel);
    try testing.expectEqual(P.TrackKind.midi, y.kind);
    try testing.expect(y.mpe and y.devices.items[0].instrument);
    try testing.expectEqualSlices(P.Note, x.notes.items, y.notes.items);
    try testing.expectEqual(x.midi_clips.items.len, y.midi_clips.items.len);
    try testing.expectEqual(x.midi_clips.items[0].offset, y.midi_clips.items[0].offset);
    try testing.expectEqualStrings("riff", y.midi_clips.items[0].name.slice());
    const text2 = try toJson(gpa, &q);
    defer gpa.free(text2);
    try testing.expectEqualStrings(text, text2);
}

fn expectSameShape(a: *const P.Shape, b: *const P.Shape) !void {
    try testing.expectEqual(a.src, b.src);
    try testing.expectEqual(a.wave, b.wave);
    try testing.expectEqualSlices(f32, &a.sp, &b.sp);
    try testing.expectEqual(a.target, b.target);
    try testing.expectEqual(a.rate, b.rate);
    try testing.expectEqual(a.free_hz, b.free_hz);
    try testing.expectEqual(a.depth, b.depth);
    try testing.expectEqual(a.phase, b.phase);
    try testing.expectEqual(a.n, b.n);
    try testing.expectEqualSlices(P.ShapePoint, a.points[0..a.n], b.points[0..b.n]);
    try testing.expectEqual(a.p, b.p);
    try testing.expectEqual(a.input, b.input);
}

/// demoProject plus every M2 field: fades, a shaper device, shaper lanes (track + clip pinned),
/// plugins with state and sandbox.
fn demoProjectM2(gpa: std.mem.Allocator) !core.Project {
    var p = try demoProject(gpa);
    errdefer p.deinit(gpa);
    const t1 = p.tracks.items[0].id;
    const t2 = p.tracks.items[1].id;
    const clip = p.tracks.items[0].clips.items[0].id;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = clip, .fade_in = 120, .fade_out = 480, .shape = .s_curve, .declick = true } });
    const sh = (try p.apply(gpa, .{ .add_device = .{ .track = t1, .kind = .shaper } })).created;
    var shape: P.Shape = .{ .target = .filter_cutoff, .rate = .sixteenth_triplet, .depth = 0.5, .phase = 0.25, .n = 4 };
    shape.points[0] = .{ .x = 0, .y = 0 };
    shape.points[1] = .{ .x = 0.25, .y = 1, .bend = 0.5 };
    shape.points[2] = .{ .x = 0.75, .y = 0.2, .bend = -1 };
    shape.points[3] = .{ .x = 1, .y = 0, .seg = .smooth, .tan = -0.3 }; // D198
    _ = try p.apply(gpa, .{ .set_shape = .{ .target = sh, .shape = shape } });
    _ = try p.apply(gpa, .{ .set_device_bypass = .{ .device = sh, .on = true } });
    // D62: hosted modules with params, first module off
    const cr = (try p.apply(gpa, .{ .add_shaper_module = .{ .device = sh, .target = .crush } })).created;
    _ = try p.apply(gpa, .{ .set_shaper_param = .{ .target = cr, .param = 1, .value = 16 } });
    _ = try p.apply(gpa, .{ .add_shaper_module = .{ .device = sh, .target = .liquid, .index = 0 } });
    _ = try p.apply(gpa, .{ .set_lane_on = .{ .lane = sh, .on = false } });
    _ = try p.apply(gpa, .{ .set_shape_preset = .{ .target = cr, .preset = 3 } });
    const pl = (try p.apply(gpa, .{ .add_plugin = .{ .track = t2, .format = .vst3, .uid = core.Name.from("ABCDEF0123456789ABCDEF0123456789"), .name = core.Name.from("Pro-Q 4"), .index = 0, .origin = core.Name.from("plugins/0123456789abcdef.als.xml") } })).created;
    _ = try p.apply(gpa, .{ .set_plugin_state = .{ .device = pl, .state_path = core.Name.from("plugins/1f2e3d.bin") } });
    _ = try p.apply(gpa, .{ .set_plugin_sandbox = .{ .device = pl, .on = true } });
    _ = try p.apply(gpa, .{ .add_plugin = .{ .track = t2, .format = .au, .uid = core.Name.from("aufx:dely:appl") } });
    const l1 = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t1, .target = .pan } })).created;
    _ = try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t1, .clip = clip, .target = .time } });
    shape.target = .pan;
    shape.rate = .free;
    shape.free_hz = 3.5;
    _ = try p.apply(gpa, .{ .set_shape = .{ .target = l1, .shape = shape } });
    _ = try p.apply(gpa, .{ .set_lane_on = .{ .lane = l1, .on = false } });
    _ = try p.apply(gpa, .{ .set_shape_input = .{ .target = sh, .input = l1 } }); // D63
    return p;
}

test "json round trip: every M2 field (fades, shaper device, lanes, plugins)" {
    const gpa = testing.allocator;
    var p = try demoProjectM2(gpa);
    defer p.deinit(gpa);
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    // and once more: what we load we save identically
    const text2 = try toJson(gpa, &q);
    defer gpa.free(text2);
    try testing.expectEqualStrings(text, text2);
}

test "json round trip: D192 tool blocks; a version 10 file has none; a block without its lane goes" {
    const gpa = testing.allocator;
    var p = try demoProjectM2(gpa);
    defer p.deinit(gpa);
    const q4 = core.time.ticks_per_quarter;
    const t = p.tracks.items[0].id;
    const lane = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t, .target = .filter_cutoff } })).created;
    var sh = P.Shape.forTarget(.filter_cutoff);
    sh.points[0].y = 0.2;
    sh.p[1] = 0.4;
    const b = (try p.apply(gpa, .{ .add_block = .{ .lane = lane, .start = 4 * q4, .length = 8 * q4, .loop = 3 * q4, .offset = q4, .shape = sh } })).created;
    _ = try p.apply(gpa, .{ .set_block_shape = .{ .block = b, .shape = sh, .own = true } });
    _ = try p.apply(gpa, .{ .set_block_on = .{ .block = b, .on = false } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    try testing.expectEqual(b, q.tracks.items[0].blocks.items[0].id);
    try testing.expect(q.next_id > b);
    var old = try fromJson(gpa,
        \\{"format":"3daw-project","version":10,"min_reader":10,"tracks":[{"id":1,"lanes":[{"id":2,"shape":{"points":[{"x":0,"y":0},{"x":1,"y":1}]}}]}]}
    );
    defer old.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), old.tracks.items[0].blocks.items.len);
    try testing.expectEqual(@as(f32, 0), old.tracks.items[0].lanes.items[0].shape.points[0].y);
    var orphan = try fromJson(gpa,
        \\{"format":"3daw-project","version":11,"min_reader":10,"tracks":[{"id":1,"blocks":[{"id":3,"lane":2,"start":0,"length":705600000}]}]}
    );
    defer orphan.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), orphan.tracks.items[0].blocks.items.len);
}

test "M1 (version 1) project files load with M2 defaults" {
    const gpa = testing.allocator;
    const v1 =
        \\{"format":"3daw-project","version":1,"name":"Old","tempo_bpm":100,"next_id":4,
        \\ "media":[{"id":1,"path":"media/0001-a.wav","sample_rate":48000,"channels":1,"frames":48000}],
        \\ "tracks":[{"id":1,"name":"A","view_mode":null,
        \\   "clips":[{"id":2,"media":1,"start":0,"length":960,"view_mode":null}],
        \\   "devices":[{"id":3,"kind":"eq","bypass":false,"eq":[{"on":true,"kind":"bell","freq_hz":200,"gain_db":3,"q":1,"slope_db":12}]}]}]}
    ;
    var p = try fromJson(gpa, v1);
    defer p.deinit(gpa);
    const t = &p.tracks.items[0];
    try testing.expectEqual(@as(core.Tick, 0), t.clips.items[0].fade_in);
    try testing.expectEqual(@as(core.Tick, 0), t.clips.items[0].fade_out);
    try testing.expectEqual(P.FadeShape.equal_power, t.clips.items[0].fade_shape);
    try testing.expectEqual(@as(usize, 0), t.lanes.items.len);
    try testing.expectEqual(@as(f32, 200), t.devices.items[0].eq[0].freq_hz);
    try testing.expectEqual(@as(u8, 2), t.devices.items[0].shape.n);
    try testing.expectEqual(@as(u8, 0), t.devices.items[0].plugin.uid.len);
    try testing.expectEqual(@as(core.Id, 4), p.next_id);
    // a malformed shape degrades to the default instead of failing the load
    var bad = try fromJson(gpa,
        \\{"format":"3daw-project","version":2,"tracks":[{"id":1,"lanes":[{"id":2,"shape":{"target":"pan","points":[{"x":0.5,"y":2}]}}]}]}
    );
    defer bad.deinit(gpa);
    try testing.expectEqual(P.ShapeTarget.pan, bad.tracks.items[0].lanes.items[0].shape.target);
    try testing.expect(bad.tracks.items[0].lanes.items[0].shape.valid());
    try testing.expectEqual(@as(core.Id, 3), bad.next_id);
    // R32: only `min_reader` decides; a newer `version` alone still opens
    try testing.expectError(error.UnsupportedVersion, fromJson(gpa, "{\"format\":\"3daw-project\",\"version\":13,\"min_reader\":12}"));
    var newer = try fromJson(gpa, "{\"format\":\"3daw-project\",\"version\":12,\"min_reader\":10}");
    newer.deinit(gpa);
}

/// A project.json as a newer 3DAW (format 12) would write it: a new top-level key, a new track
/// field, a device of a new kind with its own payload, a clip with a new fade shape.
const future_json =
    \\{"format":"3daw-project","version":12,"min_reader":10,"name":"Future","future_top":{"a":[1,2]},
    \\ "media":[{"id":1,"path":"media/a.wav","sample_rate":48000,"channels":2,"frames":48000}],
    \\ "tracks":[{"id":5,"name":"Keys","future_field":1.25,
    \\   "clips":[{"id":6,"media":1,"start":0,"length":3840,"fade_shape":"future_curve","warp":{"on":false,"future_warp":7}}],
    \\   "devices":[{"id":7,"kind":"eq","bypass":false},{"id":8,"kind":"future_dev","fx":[0.5],"future_dev":{"colour":"teal"}}]}]}
;

test "R32: a newer project.json opens with placeholders and saves back without losing anything" {
    const gpa = testing.allocator;
    var p = try fromJson(gpa, future_json);
    defer p.deinit(gpa);
    try testing.expect(p.isForeign(8));
    try testing.expectEqualStrings("future_dev", p.foreignWhat(8).?);
    try testing.expect(p.isForeign(6));
    try testing.expect(!p.isForeign(5) and !p.isForeign(7));
    // placeholders: moved yes, edited no; everything else edits normally
    _ = try p.apply(gpa, .{ .move_clip = .{ .clip = 6, .track = 5, .start = 7680 } });
    try testing.expectError(error.Foreign, p.apply(gpa, .{ .set_clip_gain = .{ .clip = 6, .db = -3 } }));
    try testing.expectError(error.Foreign, p.apply(gpa, .{ .set_device_bypass = .{ .device = 8, .on = true } }));
    _ = try p.apply(gpa, .{ .rename_track = .{ .track = 5, .name = core.Name.from("Keys 2") } });
    _ = try p.apply(gpa, .{ .set_device_bypass = .{ .device = 7, .on = true } });

    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer v.deinit();
    const root = v.value.object;
    try testing.expectEqual(@as(i64, 10), root.get("min_reader").?.integer);
    try testing.expect(root.get("future_top") != null);
    const t = root.get("tracks").?.array.items[0].object;
    try testing.expectEqualStrings("Keys 2", t.get("name").?.string);
    try testing.expectEqual(@as(f64, 1.25), t.get("future_field").?.float);
    const c = t.get("clips").?.array.items[0].object;
    try testing.expectEqualStrings("future_curve", c.get("fade_shape").?.string);
    try testing.expectEqual(@as(i64, 7680), c.get("start").?.integer); // the move is kept
    try testing.expectEqual(@as(i64, 7), c.get("warp").?.object.get("future_warp").?.integer);
    const ds = t.get("devices").?.array.items;
    try testing.expect(ds[0].object.get("bypass").?.bool);
    const d = ds[1].object;
    try testing.expectEqualStrings("future_dev", d.get("kind").?.string);
    try testing.expectEqualStrings("teal", d.get("future_dev").?.object.get("colour").?.string);
    try testing.expectEqual(@as(f64, 0.5), d.get("fx").?.array.items[0].float);
    try testing.expect(d.get("eq") == null); // nothing of the stand-in this build plays

    // and again: load + save is stable
    var p2 = try fromJson(gpa, text);
    defer p2.deinit(gpa);
    try testing.expect(p2.isForeign(8) and p2.isForeign(6));
    const text2 = try toJson(gpa, &p2);
    defer gpa.free(text2);
    try testing.expectEqualStrings(text, text2);
}

test "R32: document keys a build does not know travel as \"loro\" and are decoded by a build that does" {
    const gpa = testing.allocator;
    // a project saved by an older build in a session: the track carries a key it did not know
    // (`zzz_new`) and one it did (`gain_db`); a device of an unknown kind carries all its keys
    var p = try fromJson(gpa,
        \\{"format":"3daw-project","version":10,"min_reader":10,
        \\ "tracks":[{"id":5,"loro":{"gain_db":-3.0,"zzz_new":4},
        \\   "devices":[{"id":8,"kind":"eq","loro":{"kind":"future_dev","fx0":0.5}}]}]}
    );
    defer p.deinit(gpa);
    try testing.expectEqual(@as(f32, -3), p.tracks.items[0].gain_db); // decoded by this build
    try testing.expect(p.isForeign(8));
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer v.deinit();
    const t = v.value.object.get("tracks").?.array.items[0].object;
    const tl = t.get("loro").?.object;
    try testing.expect(tl.get("zzz_new") != null);
    try testing.expect(tl.get("gain_db") == null); // known now: in the typed fields only
    const dl = t.get("devices").?.array.items[0].object.get("loro").?.object;
    try testing.expectEqualStrings("future_dev", dl.get("kind").?.string);
}

test "json round trip" {
    const gpa = testing.allocator;
    var p = try demoProject(gpa);
    defer p.deinit(gpa);
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    try testing.expectError(error.BadProject, fromJson(gpa, "{nope"));
    try testing.expectError(error.NotA3dawProject, fromJson(gpa, "{\"format\":\"other\"}"));
}

test "save → load folder round trip, import copies media" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = media.MediaStore.init(gpa, io);
    defer store.deinit();

    var src: [480]f32 = undefined;
    for (&src, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i)) / 480.0 - 0.5;
    try wav.writeFile(gpa, io, tmp.dir, "take one.wav", &.{&src}, 44100, .pcm24);

    var p: core.Project = .{};
    defer p.deinit(gpa);
    const id = try importWav(gpa, io, tmp.dir, "take one.wav", tmp.dir, "Song.3daw", &p, &store);
    try testing.expectEqual(@as(core.MediaId, 1), id);
    try testing.expectEqualStrings("media/0001-take one.wav", p.media.items[0].path.slice());
    try testing.expectEqual(@as(u64, 480), p.media.items[0].frames);
    try testing.expectEqual(@as(f64, 44100), store.get(1).?.sample_rate);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = id, .start = 0, .length = 1000 } });

    try save(gpa, io, tmp.dir, "Song.3daw", &p);
    var q = try load(gpa, io, tmp.dir, "Song.3daw");
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);

    var store2 = media.MediaStore.init(gpa, io);
    defer store2.deinit();
    try testing.expectEqual(@as(usize, 0), try loadMedia(gpa, io, tmp.dir, "Song.3daw", &q, &store2));

    // M2 fields survive the folder round trip too
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = p.tracks.items[0].clips.items[0].id, .fade_in = 10, .fade_out = 20, .shape = .linear } });
    _ = try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t } });
    _ = try p.apply(gpa, .{ .add_plugin = .{ .track = t, .format = .clap, .uid = core.Name.from("org.surge.xt"), .name = core.Name.from("Surge XT") } });
    try save(gpa, io, tmp.dir, "Song.3daw", &p);
    var r = try load(gpa, io, tmp.dir, "Song.3daw");
    defer r.deinit(gpa);
    try expectSameProject(&p, &r);
    try testing.expectEqualSlices(f32, store.get(1).?.channels[0], store2.get(1).?.channels[0]);
}

test "json round trip: M4 groups, returns, sends" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const g = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("G") } })).created;
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    const r = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("R") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = a, .parent = g } });
    _ = try p.apply(gpa, .{ .set_send = .{ .track = a, .target = r, .db = -6, .pre = true } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try testing.expectEqual(P.TrackRole.group, q.tracks.items[0].role);
    try testing.expectEqual(P.TrackRole.ret, q.tracks.items[2].role);
    try testing.expectEqual(g, q.tracks.items[1].parent);
    try testing.expectEqual(r, q.tracks.items[1].sends[0].target);
    try testing.expectEqual(@as(f32, -6), q.tracks.items[1].sends[0].gain_db);
    try testing.expect(q.tracks.items[1].sends[0].pre);
    try testing.expectEqual(P.none, q.tracks.items[1].sends[1].target);
}

// ---- M5 FX
test "json round trip: M5 FX devices, params, sidechain, goodizer routes" {
    const gpa = testing.allocator;
    var p = try demoProjectM2(gpa);
    defer p.deinit(gpa);
    const t1 = p.tracks.items[0].id;
    const t2 = p.tracks.items[1].id;
    const c = (try p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .compressor } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = c, .param = core.fx.comp.ratio, .value = 0.5 } });
    _ = try p.apply(gpa, .{ .set_sidechain = .{ .device = c, .track = t1 } });
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .delay } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = d, .param = core.fx.delay.pingpong, .value = 1 } });
    _ = try p.apply(gpa, .{ .add_goodizer = .{ .track = t1 } });
    // M5 pitch: the tune device is an FX kind (params in `fx`)
    const tu = (try p.apply(gpa, .{ .add_device = .{ .track = t1, .kind = .tune } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = tu, .param = core.fx.tune.scale, .value = 8 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = tu, .param = core.fx.tune.speed, .value = 35 } });
    // ---- Reverb: params incl. decay-rate EQ and post-EQ survive the round trip
    const rv = (try p.apply(gpa, .{ .add_device = .{ .track = t2, .kind = .reverb } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = rv, .param = core.fx.reverb.space, .value = 4.2 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = rv, .param = core.fx.reverb.style, .value = 2 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = rv, .param = core.fx.reverb.eq_high, .value = 0.4 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = rv, .param = core.fx.reverb.post_hc, .value = 7000 } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameProject(&p, &q);
    try testing.expectEqual(p.tracks.items[0].routes.items.len, q.tracks.items[0].routes.items.len);
    const text2 = try toJson(gpa, &q);
    defer gpa.free(text2);
    try testing.expectEqualStrings(text, text2);
    // a file with no fx array loads with the kind's defaults
    try testing.expect(std.mem.indexOf(u8, text, "\"sidechain\"") != null);
}

test "json round trip v6: linked clips, sources, playlists, lanes, gain points" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 1, 96_000);
    const q = core.time.ticks_per_quarter;
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
    const a = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = 4 * q } })).created;
    _ = try p.apply(gpa, .{ .duplicate_clip = .{ .clip = a, .start = 8 * q } });
    _ = try p.apply(gpa, .{ .add_gain_point = .{ .clip = a, .frame = 100, .db = -3 } });
    _ = try p.apply(gpa, .{ .add_transient = .{ .clip = a, .frame = 4_800 } });
    _ = try p.apply(gpa, .{ .add_transient = .{ .clip = a, .frame = 9_600, .on = false } });
    const pl = (try p.apply(gpa, .{ .add_playlist = .{ .track = t1, .duplicate = true } })).created;
    _ = try p.apply(gpa, .{ .rate_playlist = .{ .playlist = pl, .rating = 3 } });
    _ = try p.apply(gpa, .{ .set_track_lanes_shown = .{ .track = t1, .on = true } });
    const m = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t2, .start = 0, .length = 4 * q } }));
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = m.created, .tick = 0, .length = q, .key = 60 } });
    _ = try p.apply(gpa, .{ .duplicate_clip = .{ .clip = m.created, .start = 4 * q } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var r = try fromJson(gpa, text);
    defer r.deinit(gpa);
    try testing.expectEqual(p.sources.items.len, r.sources.items.len);
    try testing.expectEqualSlices(P.ClipSource, p.sources.items, r.sources.items);
    for (p.tracks.items, r.tracks.items) |x, y| {
        try testing.expectEqual(x.show_lanes, y.show_lanes);
        try testing.expectEqual(x.freeze, y.freeze);
        try testing.expectEqual(x.playlists.items.len, y.playlists.items.len);
        for (x.playlists.items, y.playlists.items) |u, v| {
            try testing.expectEqual(u.id, v.id);
            try testing.expectEqual(u.rating, v.rating);
            try testing.expectEqualStrings(u.name.slice(), v.name.slice());
        }
        try testing.expectEqualSlices(P.GainPoint, x.gain_points.items, y.gain_points.items);
        try testing.expectEqualSlices(P.Transient, x.transients.items, y.transients.items);
        try testing.expectEqualSlices(P.Clip, x.clips.items, y.clips.items);
        try testing.expectEqualSlices(P.MidiClip, x.midi_clips.items, y.midi_clips.items);
        try testing.expectEqualSlices(P.Note, x.notes.items, y.notes.items);
    }
    try testing.expectEqual(@as(usize, 4), P.linkCount(&r, a));
}

test "json round trip: native instruments (sampler zones, drum pads, specimen params)" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 1, 96_000);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Drums"), .kind = .midi } })).created;
    const t3 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Alien"), .kind = .midi } })).created;
    const s = (try p.apply(gpa, .{ .set_instrument = .{ .track = t1, .kind = .sampler } })).created;
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = s, .media = 1, .root = 57, .lo_key = 40, .hi_key = 70, .loop = true, .loop_start = 1000, .loop_end = 50_000, .xfade = 800, .rr = 1 } });
    const d = (try p.apply(gpa, .{ .set_instrument = .{ .track = t2, .kind = .drums } })).created;
    const pad = p.tracks.items[1].pads.items[3].id;
    _ = try p.apply(gpa, .{ .set_pad = .{ .pad = pad, .choke = 2, .name = core.Name.from("Hat") } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad, .param = core.fx.pad.cutoff, .value = 3000 } });
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 1, .pad = 3 } });
    const sp = (try p.apply(gpa, .{ .set_instrument = .{ .track = t3, .kind = .specimen } })).created;
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sp, .param = core.fx.specimen.morph, .value = 0.4 } });
    // D142: a stored snapshot slot and a Lab param survive the file
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = sp, .param = core.fx.specimen.atonality, .value = 0.6 } });
    _ = try p.apply(gpa, .{ .specimen_slot = .{ .device = sp, .slot = 4, .op = .store } });
    // D194: a station keeps every one of its params, the last too
    const t4 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Station"), .kind = .midi } })).created;
    const st = (try p.apply(gpa, .{ .set_instrument = .{ .track = t4, .kind = .station } })).created;
    for ([_]struct { usize, f32 }{ .{ core.station.fxType(4), 1 }, .{ core.station.fxParam(4, 2), 0.7 }, .{ core.station.routeSrc(47), 17 }, .{ core.station.mpe, 1 } }) |x|
        _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = st, .param = @intCast(x[0]), .value = x[1] } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var r = try fromJson(gpa, text);
    defer r.deinit(gpa);
    for (p.tracks.items, r.tracks.items) |x, y| {
        try testing.expectEqualSlices(P.Zone, x.zones.items, y.zones.items);
        try testing.expectEqual(x.pads.items.len, y.pads.items.len);
        for (x.pads.items, y.pads.items) |u, v| {
            try testing.expectEqualDeep(u.p, v.p);
            try testing.expectEqual(u.choke, v.choke);
            try testing.expectEqualStrings(u.name.slice(), v.name.slice());
        }
        try testing.expectEqual(x.devices.items.len, y.devices.items.len);
        for (x.devices.items, y.devices.items) |u, v| {
            try testing.expectEqual(u.kind, v.kind);
            try testing.expectEqual(u.instrument, v.instrument);
            try testing.expectEqualDeep(u.fx, v.fx);
            try testing.expectEqualDeep(u.slots, v.slots);
        }
    }
    try testing.expect(r.tracks.items[2].devices.items[0].slots[4].used and !r.tracks.items[2].devices.items[0].slots[3].used);
    try testing.expectEqual(@as(f32, 0.6), r.tracks.items[2].devices.items[0].slots[4].fx[core.fx.specimen.atonality]);
    try testing.expectEqual(@as(usize, 16), r.tracks.items[1].pads.items.len);
    try testing.expectEqual(@as(f32, 0.4), r.tracks.items[2].devices.items[0].fx[core.fx.specimen.morph]);
}

test "json round trip: Sampler Rack pads (fine, end, gate mode, a pad past 16) and older 16-param pads" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 1, 96_000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Rack"), .kind = .midi } })).created;
    const d = (try p.apply(gpa, .{ .set_instrument = .{ .track = t, .kind = .drums } })).created;
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 1, .pad = 0 } });
    _ = try p.apply(gpa, .{ .swap_pads = .{ .device = d, .a = 36, .b = 100, .copy = true } });
    const pad = p.tracks.items[0].pads.items[0].id;
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad, .param = core.fx.pad.fine, .value = -30 } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad, .param = core.fx.pad.end, .value = 0.5 } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = pad, .param = core.fx.pad.mode, .value = 1 } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var r = try fromJson(gpa, text);
    defer r.deinit(gpa);
    try testing.expectEqual(@as(usize, 17), r.tracks.items[0].pads.items.len);
    try testing.expectEqualSlices(P.Zone, p.tracks.items[0].zones.items, r.tracks.items[0].zones.items);
    for (p.tracks.items[0].pads.items, r.tracks.items[0].pads.items) |u, v| try testing.expectEqualDeep(u, v);
    // a pad written before the Sampler Rack (16 params): the new ones load as defaults
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const val = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    var cut: usize = 0;
    for (val.object.get("tracks").?.array.items) |tv| if (tv.object.get("pads")) |pads| for (pads.array.items) |pv| {
        pv.object.getPtr("p").?.array.shrinkRetainingCapacity(16);
        cut += 1;
    };
    try testing.expectEqual(@as(usize, 17), cut);
    const old = try std.json.Stringify.valueAlloc(arena.allocator(), val, .{});
    var r2 = try fromJson(gpa, old);
    defer r2.deinit(gpa);
    const q = r2.tracks.items[0].pads.items[0].p;
    try testing.expectEqual(@as(f32, 0), q[core.fx.pad.fine]);
    try testing.expectEqual(@as(f32, 1), q[core.fx.pad.end]);
    try testing.expectEqual(@as(f32, 0), q[core.fx.pad.mode]);
}

test "json round trip v8: Tune graph notes and the learned voicing curve (D87)" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-v.wav", 48_000, 1, 96_000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * core.time.ticks_per_quarter } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .tune } })).created;
    _ = try p.apply(gpa, .{ .add_tune_note = .{ .device = d, .clip = c, .start = 100, .end = 9000, .centre = 59.6, .target = 60.25, .amount = 0.7, .speed_ms = 30, .keep = 0.4 } });
    _ = try p.apply(gpa, .{ .add_tune_note = .{ .device = d, .clip = c, .start = 9000, .end = 20000, .centre = 62.1 } });
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = d, .param = core.fx.tune.cal_learned, .value = 1 } });
    for (0..16) |i| _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = d, .param = @intCast(core.fx.tune.cal0 + i), .value = @as(f32, @floatFromInt(i)) / 15 } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var r = try fromJson(gpa, text);
    defer r.deinit(gpa);
    try testing.expectEqualSlices(P.TuneNote, p.tracks.items[0].tune_notes.items, r.tracks.items[0].tune_notes.items);
    try testing.expectEqualSlices(f32, &p.tracks.items[0].devices.items[0].fx, &r.tracks.items[0].devices.items[0].fx);
    try testing.expect(r.next_id > r.tracks.items[0].tune_notes.items[1].id);
}

test "json round trip v7: scenes, session clips, launch settings" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-a.wav", 48_000, 1, 960_000);
    const q = core.time.ticks_per_quarter;
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Vox") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Keys"), .kind = .midi } })).created;
    const s1 = (try p.apply(gpa, .{ .add_scene = .{ .name = core.Name.from("Intro") } })).created;
    const s2 = (try p.apply(gpa, .{ .add_scene = .{} })).created;
    _ = try p.apply(gpa, .{ .set_scene = .{ .scene = s2, .color = 0x336699 } });
    const a = (try p.apply(gpa, .{ .add_session_clip = .{ .track = t1, .scene = s1, .media = 1, .length = 8 * q } })).created;
    const m = (try p.apply(gpa, .{ .add_session_clip = .{ .track = t2, .scene = s2 } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = m, .tick = 0, .length = q, .key = 64 } });
    _ = try p.apply(gpa, .{ .set_clip_launch = .{ .clip = m, .launch = .{ .mode = .toggle, .quant = .half, .legato = true, .loop = false, .follow = .{ .on = true, .a = .other, .b = .stop, .chance_a = 70 } } } });
    _ = try p.apply(gpa, .{ .set_launch_quant = .{ .quant = .bars_2 } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var r = try fromJson(gpa, text);
    defer r.deinit(gpa);
    try expectSameProject(&p, &r);
    try testing.expectEqual(@as(usize, 2), r.scenes.items.len);
    try testing.expectEqualStrings("Intro", r.scenes.items[0].name.slice());
    try testing.expectEqual(@as(u32, 0x336699), r.scenes.items[1].color);
    try testing.expectEqual(P.session.Quant.bars_2, r.launch_quant);
    try testing.expectEqual(P.session.Slot{ .track = 0, .scene = 0 }, P.session.slotOf(&r, a).?);
    try testing.expectEqual(P.session.Slot{ .track = 1, .scene = 1 }, P.session.slotOf(&r, m).?);
    try testing.expectEqual(P.session.launchOf(&p, m).?, P.session.launchOf(&r, m).?);
    const text2 = try toJson(gpa, &r);
    defer gpa.free(text2);
    try testing.expectEqualStrings(text, text2);
}

test "D100: a Live Pitch placeholder keeps its settings through save and load" {
    const gpa = testing.allocator;
    var d: core.Device = .{ .id = 9, .kind = .plugin, .plugin = .{ .format = .live, .uid = core.Name.from("MidiPitcher"), .name = core.Name.from("Pitch") } };
    d.fx[core.fx.live_pitch.pitch] = -7;
    d.fx[core.fx.live_pitch.range] = 127;
    const t = try deviceToJson(gpa, &d, &.{});
    defer gpa.free(t);
    const r = try deviceFromJson(gpa, t);
    try testing.expectEqual(@as(f32, -7), r.device.fx[core.fx.live_pitch.pitch]);
    try testing.expectEqual(@as(f32, 127), r.device.fx[core.fx.live_pitch.range]);
    // another Live placeholder stores none
    var o: core.Device = .{ .id = 10, .kind = .plugin, .plugin = .{ .format = .live, .uid = core.Name.from("Corpus"), .name = core.Name.from("Corpus") } };
    o.fx[0] = 5;
    const t2 = try deviceToJson(gpa, &o, &.{});
    defer gpa.free(t2);
    try testing.expect(std.mem.indexOf(u8, t2, "\"fx\":[]") != null or std.mem.indexOf(u8, t2, "\"fx\"") == null);
}

test "D198 a source and segment types survive the project file; plain curves are written as before" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("A") } })).created;
    const l = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t } })).created;
    const plain = try toJson(gpa, &p);
    defer gpa.free(plain);
    for ([_][]const u8{ "\"seg\"", "\"tan\"", "\"src\"", "\"wave\"", "\"sp\"" }) |k| try testing.expect(std.mem.indexOf(u8, plain, k) == null);
    _ = try p.apply(gpa, .{ .set_shape = .{ .target = l, .shape = .{ .src = .lfo, .wave = .sine, .sp = .{ 0.3, 0, 0, 0 } } } });
    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try expectSameShape(&p.tracks.items[0].lanes.items[0].shape, &q.tracks.items[0].lanes.items[0].shape);
    try testing.expectEqual(P.curves.Source.lfo, q.tracks.items[0].lanes.items[0].shape.src);
}

test "D200 compat: unknown entity kinds and compat_proxy round-trip losslessly in project.json" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const tid = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Lead") } })).created;
    try p.media.append(gpa, .{ .id = 5, .path = core.Name.from("media/proxy.wav"), .sample_rate = 48_000, .channels = 2, .frames = 4800 });
    _ = try p.apply(gpa, .{ .set_compat_proxy = .{ .track = tid, .proxy = .{ .media = 5, .start = 960 } } });
    // Attach an unknown entity kind as an older build would after materializing a newer Loro dump
    const c = try P.Compat.create(gpa);
    try c.extra_ents.put(c.alloc(), try c.alloc().dupe(u8, "chord:99"), try c.alloc().dupe(u8, "{\"name\":\"Cmaj7\",\"root\":60}"));
    p.compat = c;

    const text = try toJson(gpa, &p);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"extra_entities\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"chord:99\"") != null);

    var q = try fromJson(gpa, text);
    defer q.deinit(gpa);
    try testing.expectEqual(@as(core.MediaId, 5), q.tracks.items[0].compat_proxy.media);
    try testing.expectEqual(@as(core.Tick, 960), q.tracks.items[0].compat_proxy.start);
    try testing.expect(q.compat != null);
    try testing.expect(q.compat.?.extra_ents.contains("chord:99"));

    // Second save keeps extra_entities intact
    const text2 = try toJson(gpa, &q);
    defer gpa.free(text2);
    try testing.expect(std.mem.indexOf(u8, text2, "\"chord:99\"") != null);
}
