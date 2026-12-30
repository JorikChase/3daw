//! M1 project model and the single edit path.
//!
//! Every change, from the mouse or from MCP, is a `Command` applied with `Project.apply` on the
//! UI thread. Commands are plain data (no pointers, no allocations inside) so they can be queued,
//! logged, sent over MCP and, in M2, mapped onto Loro operations (D38). `History` keeps undo as
//! whole-project snapshots: M1 projects are small, and Loro replaces this in M2.
const std = @import("std");
const time = @import("time.zig");
const Tick = time.Tick;
pub const fx = @import("fx.zig");
pub const station = @import("station.zig");
/// Loop-recorded takes, flatten, automation batches and segment shapes (D31, D69).
pub const auto_takes = @import("auto_takes.zig");
pub const session = @import("session.zig");
pub const render_cmd = @import("render_cmd.zig");
/// D192: tools as rows of blocks on the timeline.
pub const blocks = @import("blocks.zig");
pub const Block = blocks.Block;
/// D201: Effect Layer system (track-owned FX chain + timeline Effect Regions + fast tagging).
pub const fx_layer = @import("fx_layer.zig");
pub const FxClip = fx_layer.FxClip;
/// D198: segment types, sources (LFO, envelope, random) and edits of curves.
pub const curves = @import("curves.zig");
pub const station_curves = @import("station_curves.zig");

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

// ---- EQ v2 (D61): up to 24 bands, Pro-Q-class shapes, per-band placement and dynamics.
// Band slots are fixed (a band keeps its index, so ParamAddr automation stays put); `on` = the
// slot holds a band, `bypass` = the band exists but is switched off (Pro-Q's Alt-click).

pub const EqBandKind = enum { bell, low_shelf, high_shelf, low_cut, high_cut, notch, band_pass, tilt_shelf, flat_tilt };
/// Which channel(s) a band acts on.
pub const EqPlace = enum { stereo, left, right, mid, side };

pub const EqBand = struct {
    on: bool = false,
    kind: EqBandKind = .bell,
    freq_hz: f32 = 1000,
    gain_db: f32 = 0,
    q: f32 = 0.707,
    /// Cut slope in dB/oct for low/high cut (6..96, multiple of 6).
    slope_db: u8 = 12,
    // ---- EQ v2
    bypass: bool = false,
    place: EqPlace = .stereo,
    /// Dynamic band: the gain moves from `gain_db` toward `gain_db + dyn_range_db` as the band's
    /// detector level rises over `dyn_thresh_db` (1:1 above a 6 dB soft knee, capped by the range).
    /// Range < 0 compresses, > 0 expands. Bell, shelves, tilt shelf and flat tilt only.
    dyn: bool = false,
    dyn_thresh_db: f32 = -30,
    dyn_range_db: f32 = -6,
    dyn_attack_ms: f32 = 10,
    dyn_release_ms: f32 = 120,
    /// Detector input: the device's external key track (`Device.sidechain`) instead of its own input.
    dyn_ext: bool = false,
};

pub const eq_bands = 24; // EQ v2; M1–M5 projects had 8 (they load into bands 0..7)

pub fn eqHasGain(k: EqBandKind) bool {
    return switch (k) {
        .bell, .low_shelf, .high_shelf, .tilt_shelf, .flat_tilt => true,
        else => false,
    };
}

pub fn eqIsCut(k: EqBandKind) bool {
    return k == .low_cut or k == .high_cut;
}

pub const EqPhase = enum { zero_latency, natural, linear };
pub const EqLinQuality = enum { low, medium, high };
pub const EqAnaSpeed = enum { very_slow, slow, medium, fast, very_fast };

/// Device-level EQ settings (Pro-Q's bottom bar).
pub const EqConfig = struct {
    phase: EqPhase = .zero_latency,
    lin_quality: EqLinQuality = .medium,
    auto_gain: bool = false,
    out_gain_db: f32 = 0,
    /// -1..1 balance.
    out_pan: f32 = 0,
    /// Scales every band's gain, 0..2 (Pro-Q's Gain Scale).
    gain_scale: f32 = 1,
    // analyzer (stored with the device, like a plug-in's state)
    ana_pre: bool = true,
    ana_post: bool = true,
    ana_range_db: u8 = 90,
    ana_speed: EqAnaSpeed = .medium,
    /// dB/oct around 1 kHz.
    ana_tilt: f32 = 4.5,
    /// Collision view against this track's output (`none` = off).
    collide: Id = none,
    /// Display range of the curve: ±3, 6, 12 or 30 dB.
    display_db: u8 = 12,
    /// Panel width in the rack (it may be wider than other devices), px at 100 %.
    width: u16 = 900,
};

pub fn validEqBand(v: EqBand) bool {
    if (!(v.freq_hz >= 10 and v.freq_hz <= 30_000 and v.gain_db >= -30 and v.gain_db <= 30 and v.q > 0.01 and v.q <= 40)) return false;
    if (v.slope_db < 6 or v.slope_db > 96 or v.slope_db % 6 != 0) return false;
    if (!(v.dyn_thresh_db >= -80 and v.dyn_thresh_db <= 0 and v.dyn_range_db >= -30 and v.dyn_range_db <= 30)) return false;
    if (!(v.dyn_attack_ms >= 0.1 and v.dyn_attack_ms <= 500 and v.dyn_release_ms >= 1 and v.dyn_release_ms <= 5000)) return false;
    return true;
}

pub fn validEqConfig(c: EqConfig) bool {
    if (!(c.out_gain_db >= -36 and c.out_gain_db <= 36 and c.out_pan >= -1 and c.out_pan <= 1 and c.gain_scale >= 0 and c.gain_scale <= 2)) return false;
    if (!(c.ana_range_db == 60 or c.ana_range_db == 90 or c.ana_range_db == 120)) return false;
    if (!(c.ana_tilt >= -9 and c.ana_tilt <= 9)) return false;
    if (!(c.display_db == 3 or c.display_db == 6 or c.display_db == 12 or c.display_db == 30)) return false;
    if (c.width < 400 or c.width > 2400) return false;
    return true;
}

/// The real-valued settings table of a device (`Device.fx`): a native FX kind's, or (D100) a
/// Live MIDI effect placeholder's that the engine plays; null for the rest.
pub fn deviceSpecs(d: *const Device) ?[]const fx.Spec {
    if (fxKind(d.kind)) |k| return fx.specs(k);
    if (d.kind == .plugin and d.plugin.format == .live and !d.instrument) return fx.liveMidiSpecs(d.plugin.uid.slice());
    return null;
}

/// M5 FX: the param table kind of a native FX device, or null for eq / shaper / plugin.
pub fn fxKind(k: DeviceKind) ?fx.Kind {
    return switch (k) {
        .compressor => .compressor,
        .delay => .delay,
        .saturator => .saturator,
        .limiter => .limiter,
        .multiband => .multiband,
        .tune => .tune,
        .reverb => .reverb,
        .utility => .utility,
        .modfx => .modfx,
        .autofilter => .autofilter,
        .deesser => .deesser,
        .gate_trans => .gate_trans,
        .lofi => .lofi,
        .arpeggiator => .arpeggiator,
        .chord => .chord,
        .scale_lock => .scale_lock,
        .scope => .scope,
        .correlation => .correlation,
        .spectrum => .spectrum,
        .loudness => .loudness,
        .width => .width,
        .sampler => .sampler,
        .drums => .drums,
        .specimen => .specimen,
        .fm => .fm,
        .station => .station,
        .eq, .shaper, .plugin => null,
    };
}

pub const DeviceKind = enum {
    eq,
    shaper,
    plugin,
    // ---- M5 FX (D16): native devices, params in `fx` (see core/fx.zig)
    compressor,
    delay,
    saturator,
    limiter,
    multiband,
    // ---- M5 pitch: hard-tune pitch correction, params in `fx` (`fx.tune`)
    tune,
    // ---- Reverb (D61): params in `fx` (`fx.reverb`)
    reverb,
    // ---- Wave 3 SOTA Native FX (R37 §3)
    utility,
    modfx,
    autofilter,
    deesser,
    gate_trans,
    lofi,
    // ---- Wave 3 Native MIDI FX (R37 §3 Priority 6)
    arpeggiator,
    chord,
    scale_lock,
    // ---- D79 analysis devices (vectorscope, phase correlation, spectrum + spectrogram,
    // loudness, stereo width): audio passes through, params in `fx`
    scope,
    correlation,
    spectrum,
    loudness,
    width,
    // ---- Native instruments (docs/instruments.md): params in `fx`, zones/pads on the track
    sampler,
    drums,
    specimen,
    // ---- D100 live-devices: FM synth (Live Operator imports), params in `fx.fm`
    fm,
    // ---- D194 Synth Station: modular synth on an open-source engine (core/station.zig)
    station,
};

/// A native instrument kind (sampler, drums, specimen).
pub fn isInstrumentKind(k: DeviceKind) bool {
    return if (fxKind(k)) |f| fx.isInstrument(f) else false;
}

// ---- Shaper (D17): one curve engine used by timeline lanes and by the rack device (R7 §7.5).

/// What a shape (one shaper *module*) moves. The first four are the M2 targets; the rest are the
/// D62 shaper modules (see the `---- Shaper modules` block and docs/shaper-modules.md).
pub const ShapeTarget = enum { volume, pan, filter_cutoff, time, width, drive, crush, liquid, pitch, noise };

/// Cycle length of a shape. `free` uses `Shape.free_hz` instead of the tempo.
pub const ShapeRate = enum { bars_4, bars_2, bar_1, half, quarter, eighth, sixteenth, thirtysecond, eighth_triplet, sixteenth_triplet, eighth_dotted, sixteenth_dotted, free };

/// One breakpoint. x = position in the cycle 0..1, y = value 0..1, bend = curve of the
/// segment that ends at this point (-1..1, 0 = straight). D198: `seg` = type of that segment,
/// `tan` = slope of the smooth curve here (-1..1 = -90..90 degrees in a square cycle, 2 = automatic).
pub const ShapePoint = struct { x: f32 = 0, y: f32 = 1, bend: f32 = 0, seg: curves.Seg = .curve, tan: f32 = curves.auto_tan };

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
    /// D62 module parameters, real values in the units of `moduleSpecs(target)` (unused slots 0).
    p: [module_params]f32 = @splat(0),
    /// D63: the curve comes from another source instead of `points` (`none` = own curve): a
    /// shaper lane / module, an LFO modulator (its own drawn curve, on its own clock) or an
    /// automation lane (its value 0..1 over the timeline). See `set_shape_input`.
    input: Id = none,
    /// D198: where `points` came from. LFO, envelope and random keep their settings here
    /// (`curves.params`) and always write their points too.
    src: curves.Source = .drawn,
    wave: curves.Wave = .sine,
    sp: [4]f32 = @splat(0),

    /// The resting shape of a module kind: flat at the value that leaves the audio unchanged,
    /// module params at their defaults (D62).
    pub const forTarget = shapeForTarget;

    pub fn valid(s: *const Shape) bool {
        if (s.n < 2 or s.n > max_shape_points) return false;
        if (!(s.depth >= 0 and s.depth <= 1 and s.phase >= 0 and s.phase < 1 and s.free_hz > 0 and s.free_hz <= 200)) return false;
        for (moduleSpecs(s.target), 0..) |sp, i| if (!(s.p[i] >= sp.min and s.p[i] <= sp.max)) return false;
        for (s.sp) |x| if (!std.math.isFinite(x)) return false;
        var prev: f32 = -1;
        for (s.points[0..s.n]) |p| {
            if (!(p.x >= 0 and p.x <= 1 and p.y >= 0 and p.y <= 1 and p.bend >= -1 and p.bend <= 1 and p.tan >= -1 and p.tan <= 2)) return false;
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
    /// D62: a module of shaper device `host` (processed in that device's slot, after the device's
    /// own first module, in lane order). `none` = a timeline lane (track, or `clip`-pinned).
    host: Id = none,
    /// D194: the curve of LFO `slot` of Synth Station `host` (`station_curves.slotOf`); 0 = a shaper.
    slot: u8 = 0,
};

// ---- Plugins (D11, D41, D46)

/// `live` (D100): one of Ableton Live's built-in devices with no 3DAW counterpart, kept from an
/// imported set as a placeholder: `uid` = Live's device tag (e.g. "Corpus"), the state file =
/// the device's own `.als` XML. Never loaded: it passes audio through like a plug-in that is
/// not installed, and `.als` export writes the XML back so Live gets the device as it was.
pub const PluginFormat = enum { vst3, au, clap, live };

pub const PluginRef = struct {
    format: PluginFormat = .clap,
    /// Format-specific id: VST3 class id (hex), AU "type:subtype:manufacturer", CLAP plugin id.
    uid: Name = .{},
    name: Name = .{},
    /// Saved plugin state blob, relative to the project folder ("plugins/<hash>.bin"); empty = none.
    state_path: Name = .{},
    /// Run out of process (D46: opt-in, or set automatically after a crash).
    sandbox: bool = false,
    /// D130: the Live device element this plug-in was imported from (`.als`), kept relative to
    /// the project folder ("plugins/<hash>.als.xml"), so `.als` export writes it back as Live
    /// stored it. Empty = not from a Live set.
    origin: Name = .{},
};

pub const Device = struct {
    id: Id,
    kind: DeviceKind,
    bypass: bool = false,
    eq: [eq_bands]EqBand = @splat(.{}),
    /// EQ v2 device settings (kind == .eq).
    eq_cfg: EqConfig = .{},
    /// Used when kind == .shaper: the device's first module (more modules are `Lane`s with
    /// `host` = this device, D62).
    shape: Shape = .{},
    /// kind == .shaper: the first module is on (off = skipped, the other modules still run).
    shape_on: bool = true,
    /// Used when kind == .plugin.
    plugin: PluginRef = .{},
    /// M4: the track's instrument (receives the MIDI clips' notes); always chain index 0.
    instrument: bool = false,
    // ---- M5 FX
    /// Real parameter values of an M5 FX kind (index = `ParamAddr.param`, see `fx.specs`).
    fx: [fx.max_params]f32 = @splat(0),
    /// Compressor / EQ dynamic bands: the track whose signal keys the detector (`none` = its own input).
    sidechain: Id = none,
    /// D142 Specimen Lab: six snapshot slots (the device's params as stored), saved with the
    /// project and undone like any edit (`specimen_slot`).
    slots: [n_slots]SpecimenSlot = @splat(.{}),
};

pub const n_slots = 6;
/// One D142 snapshot slot: `fx` when it was stored (one value in the collab doc).
pub const SpecimenSlot = struct {
    used: bool = false,
    fx: [fx.common_params]f32 = @splat(0),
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
    /// D100 render parity: Live's clip-edge declick (its arrangement clips' `Fade` switch). The
    /// engine fades every edge of the clip that no other clip abuts, with Live's measured 4 ms
    /// ramp (`engine.graph.liveDeclick`). Off for 3DAW's own clips.
    declick: bool = false,
    /// M4 stretch: warp on/off, mode, transpose/detune (markers live in `Track.warp_markers`).
    warp: Warp = .{},
    /// Linked clips (D69): content key. `none` = the clip's own id. A key with a `ClipSource`
    /// is shared by every clip carrying it (see the Linked clips + playlists block).
    link: Id = none,
    /// Playlists (D69): the alternate playlist (take lane) holding the clip; `none` = main.
    /// Session view (D75): a scene id = the clip sits in that scene's slot (`session.zig`).
    lane: Id = none,
    /// Session view (D75): how the clip launches from its slot.
    launch: session.Launch = .{},
    /// Live's clip loop, in media frames (like `offset`). Off by default; on when warp is
    /// switched on (Live: warped audio loops, unwarped does not).
    loop: ClipLoop = .{},
};

/// Live's clip loop: the clip plays from its start marker (`offset`) and, once it reaches
/// `end`, repeats [start, end) until the clip ends on the timeline. Audio: media frames; MIDI:
/// content ticks. Off, or an empty region (e.g. after a concurrent edit): plays straight through.
pub const ClipLoop = struct {
    on: bool = false,
    start: i64 = 0,
    end: i64 = 0,
    pub fn active(l: ClipLoop) bool {
        return l.on and l.end > l.start and l.start >= 0;
    }
};

/// One pass of a looped clip on the timeline: `offset` in the clip's own units.
pub const LoopPass = struct { start: Tick, length: Tick, offset: i64 };

/// The passes of a clip span: the first from `offset` to the loop end, then the loop region
/// again and again. `tau_*` are the content ticks of the offset, loop start and loop end (MIDI:
/// the values themselves; audio: through the warp map or the tempo). Not looping (or a start
/// marker past the loop end): one pass. At most `out.len` passes.
pub fn loopPasses(out: []LoopPass, start: Tick, length: Tick, offset: i64, lp: ClipLoop, tau_off: f64, tau_ls: f64, tau_le: f64) []LoopPass {
    if (out.len == 0) return out[0..0];
    out[0] = .{ .start = start, .length = length, .offset = offset };
    if (!lp.active() or tau_off >= tau_le or tau_le - tau_ls < 1) return out[0..1];
    const first: Tick = @intFromFloat(@round(tau_le - tau_off));
    const each: Tick = @max(1, @as(Tick, @intFromFloat(@round(tau_le - tau_ls))));
    if (first >= length) return out[0..1];
    out[0].length = @max(1, first);
    var n: usize = 1;
    var t = start + out[0].length;
    const end = start + length;
    while (t < end and n < out.len) : (n += 1) {
        out[n] = .{ .start = t, .length = @min(each, end - t), .offset = lp.start };
        t += out[n].length;
    }
    return out[0..n];
}

/// A MIDI clip's passes (content ticks map 1:1).
pub fn midiPasses(out: []LoopPass, c: *const MidiClip) []LoopPass {
    return loopPasses(out, c.start, c.length, c.offset, c.loop, @floatFromInt(c.offset), @floatFromInt(c.loop.start), @floatFromInt(c.loop.end));
}

/// An audio clip's passes: frames → content ticks through its warp markers (≥ 2), else at the
/// media's own speed at the project tempo.
pub fn audioPasses(gpa: std.mem.Allocator, p: *const Project, c: *const Clip, out: []LoopPass) []LoopPass {
    if (!c.loop.active()) return loopPasses(out, c.start, c.length, @intCast(c.offset), c.loop, 0, 0, 0);
    const sr = if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
    const tpf = p.tempo_bpm / 60 * @as(f64, @floatFromInt(time.ticks_per_quarter)) / @max(1, sr);
    var tau = [3]f64{ @as(f64, @floatFromInt(c.offset)) * tpf, @as(f64, @floatFromInt(c.loop.start)) * tpf, @as(f64, @floatFromInt(c.loop.end)) * tpf };
    if (c.warp.on) if (contentMarkers(gpa, p, c)) |ms| {
        defer gpa.free(ms);
        if (ms.len >= 2) tau = .{ warpTickAt(ms, @floatFromInt(c.offset)), warpTickAt(ms, @floatFromInt(c.loop.start)), warpTickAt(ms, @floatFromInt(c.loop.end)) };
    } else |_| {};
    return loopPasses(out, c.start, c.length, @intCast(c.offset), c.loop, tau[0], tau[1], tau[2]);
}

// ---- M3 (D51, D52): parameters as first-class targets, automation, modulators.

/// A parameter anywhere in the project. `owner` is a track id (track params) or a device id.
/// Plugin params use the plugin's own param id; built-in params use the constants below.
pub const ParamAddr = struct {
    owner: Id,
    param: u32,

    pub fn eql(a: ParamAddr, b: ParamAddr) bool {
        return a.owner == b.owner and a.param == b.param;
    }
};

/// Built-in parameter numbers. Values everywhere are normalised 0..1 (like VST3); the engine maps
/// them to each parameter's real range.
pub const params = struct {
    pub const track_gain: u32 = 0;
    pub const track_pan: u32 = 1;
    /// D155: the track's stereo Width (0..2 real, 1 = 100 %), under Pan in every header.
    pub const track_width: u32 = 2;
    /// EQ band `b` field `f`: b * 8 + f, f = eq_on / eq_freq / eq_gain / eq_q.
    pub const eq_on: u32 = 0;
    pub const eq_freq: u32 = 1;
    pub const eq_gain: u32 = 2;
    pub const eq_q: u32 = 3;
    pub fn eq(band: u32, field: u32) u32 {
        return band * 8 + field;
    }
    pub const shaper_depth: u32 = 0;
    pub const shaper_phase: u32 = 1;
    /// D62 module parameter i (`Shape.p[i]`) of a shaper device or a device-hosted module lane.
    pub fn shaperParam(i: u32) u32 {
        return 2 + i;
    }
    /// MIDI depth: MIDI CC `n` (0..127) of a MIDI track, owner = the track. Its automation lane
    /// is the piano roll's CC lane; the engine sends the value to the instrument as MIDI CC.
    pub const midi_cc_base: u32 = 0x4D00;
    pub fn midiCc(n: u7) u32 {
        return midi_cc_base + n;
    }
    pub fn isMidiCc(param: u32) ?u7 {
        return if (param >= midi_cc_base and param < midi_cc_base + 128) @intCast(param - midi_cc_base) else null;
    }
    /// D130: a plug-in device's on/off switch (Live's device activator), owner = the device;
    /// automated values ≥ 0.5 = on. Outside the VST3 ParamID range (≤ 0x7fffffff) and far above
    /// any AU parameter id, so it never collides with a plug-in's own parameters.
    pub const device_on: u32 = 0xFFFF_FF00;
};

pub const AutoLane = struct {
    id: Id,
    addr: ParamAddr,
    on: bool = true,
};

pub const AutoPoint = struct {
    id: Id,
    lane: Id,
    tick: Tick,
    /// 0..1 normalised.
    value: f32,
    /// Curve of the segment that ends at this point (-1..1), same maths as shapes.
    bend: f32 = 0,
    /// D31: shape of that segment (curve uses `bend` as its tension).
    shape: auto_takes.AutoShape = .curve,
};

pub const ModulatorKind = enum { lfo, envelope_follower, random, macro };

pub const Modulator = struct {
    id: Id,
    kind: ModulatorKind,
    name: Name = .{},
    on: bool = true,
    /// LFO / random cycle (shape.rate, free_hz, phase); `shape.depth` is unused (routes carry depth).
    shape: Shape = .{},
    /// Macro knob position 0..1 (kind == .macro).
    value: f32 = 0,
    /// Smoothing for random / envelope follower, ms.
    smooth_ms: f32 = 10,
    /// Envelope follower source track (none = own track).
    source: Id = none,
};

pub const Route = struct {
    id: Id,
    modulator: Id,
    addr: ParamAddr,
    /// -1..1 of the parameter's full range.
    depth: f32 = 0.25,
    /// Bipolar: modulator 0..1 maps to -depth..+depth; unipolar: 0..+depth.
    bipolar: bool = true,
};

// ---- M4 mixer: group tracks (buses), return tracks, sends
/// Live's crossfader assign of a track (mixer A/B switches).
pub const XfadeSide = enum { none, a, b };

/// How Main's crossfader maps its position to the A and B gains (`xfadeGains`).
///  * `dipless` (default): both sides at full in the centre; each side fades out over the
///    far half (moving the fader off-centre only turns one side down).
///  * `constant_power`: sin/cos law, −3 dB each in the centre (sum power constant).
///  * `linear`: −6 dB each in the centre (sum amplitude constant).
pub const XfadeCurve = enum { dipless, constant_power, linear };

/// Gains of side A and side B for crossfader position `x` (−1 all A … +1 all B).
pub fn xfadeGains(x: f32, curve: XfadeCurve) [2]f32 {
    const u = (std.math.clamp(x, -1, 1) + 1) / 2; // 0 = all A, 1 = all B
    return switch (curve) {
        .dipless => .{ @min(1, 2 * (1 - u)), @min(1, 2 * u) },
        .constant_power => .{ @cos(u * std.math.pi / 2), @sin(u * std.math.pi / 2) },
        .linear => .{ 1 - u, u },
    };
}

/// The crossfader gain applied to a track assigned to `side`.
pub fn xfadeGain(p: *const Project, side: XfadeSide) f32 {
    const g = xfadeGains(p.crossfader, p.xfade_curve);
    return switch (side) {
        .none => 1,
        .a => g[0],
        .b => g[1],
    };
}

test "crossfader: curves, assign, bad values" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    _ = try p.apply(gpa, .{ .set_track_xfade = .{ .track = t, .side = .a } });
    try testing.expectEqual(XfadeSide.a, p.tracks.items[0].xfade);
    // dipless: centre leaves both at full; all the way to B silences A
    try testing.expectEqual(@as(f32, 1), xfadeGain(&p, .a));
    _ = try p.apply(gpa, .{ .set_crossfader = .{ .value = 1 } });
    try testing.expectEqual(@as(f32, 0), xfadeGain(&p, .a));
    try testing.expectEqual(@as(f32, 1), xfadeGain(&p, .b));
    try testing.expectEqual(@as(f32, 1), xfadeGain(&p, .none));
    _ = try p.apply(gpa, .{ .set_crossfader = .{ .value = 0, .curve = .constant_power } });
    try testing.expectApproxEqAbs(@as(f32, 0.70710678), xfadeGain(&p, .b), 1e-5);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_crossfader = .{ .value = 1.5 } }));
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .set_track_xfade = .{ .track = 999, .side = .b } }));
}

pub const TrackRole = enum {
    /// Clips, devices, output to its parent group (or the master).
    normal,
    /// A bus: the sum of its child tracks (`Track.parent`), plus its own clips, through its devices.
    group,
    /// A return: the sum of every send aimed at it, through its devices, to the master.
    ret,
    /// The main track (one per project, kept last): every top-level track and return sums into
    /// it, through its devices and fader, to the output. It cannot be removed, re-roled, grouped
    /// or send.
    main,
    /// D201 Effect Layer: owns a device chain and timeline Effect Regions (`fx_clips`),
    /// processing targeted tracks (below-in-group, all, or tagged via `fx_tags`) with dry/wet mix
    /// and phase-aligned PDC. Appended at the end for R32 compatibility.
    fx_layer,
};

/// Index of the main track, if the project has one.
pub fn mainIndex(p: *const Project) ?usize {
    for (p.tracks.items, 0..) |t, i| if (t.role == .main) return i;
    return null;
}

/// The project's main track, added at the end when missing (opening an older project, a new
/// project). Not a command: callers do it before the project is shown or shared.
pub fn ensureMain(p: *Project, gpa: std.mem.Allocator) !Id {
    if (mainIndex(p)) |i| return p.tracks.items[i].id;
    const t: Track = .{ .id = p.newId(), .name = Name.from("Main"), .color = 0x8f9aa3, .role = .main };
    try p.tracks.append(gpa, t);
    return t.id;
}

/// D116: a new file starts with one MIDI track and one audio track (then Main). Not a command:
/// callers do it on a fresh project before it is shown.
/// D178: a new set starts with empty lanes, as Live's default set does: two MIDI tracks and two
/// audio tracks, named and numbered as Live names them (the number counts the ordinary tracks,
/// F3), nothing on them. Main comes from `ensureMain`. No factory samples.
/// D189: and 8 empty scenes, so the Session view has slots to fill, as in Live.
pub fn addStarterTracks(p: *Project, gpa: std.mem.Allocator) !void {
    const tracks = [_]struct { name: []const u8, kind: TrackKind, color: u32 }{
        .{ .name = "1 MIDI", .kind = .midi, .color = 0x9b7bff },
        .{ .name = "2 MIDI", .kind = .midi, .color = 0x7bb0ff },
        .{ .name = "3 Audio", .kind = .audio, .color = 0xf2a33a },
        .{ .name = "4 Audio", .kind = .audio, .color = 0x4cc2d6 },
    };
    for (tracks) |t| _ = try p.apply(gpa, .{ .add_track = .{ .name = Name.from(t.name), .color = t.color, .kind = t.kind } });
    for (0..starter_scenes) |_| _ = try p.apply(gpa, .{ .add_scene = .{} });
}

/// D189: scenes in a new set (Live's default set has 8).
pub const starter_scenes = 8;

test "D178 / D189 a new set: two empty MIDI tracks and two empty audio tracks, Live's names, then Main; 8 empty scenes" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    try addStarterTracks(&p, gpa);
    _ = try ensureMain(&p, gpa);
    const want = [_]struct { []const u8, TrackKind }{ .{ "1 MIDI", .midi }, .{ "2 MIDI", .midi }, .{ "3 Audio", .audio }, .{ "4 Audio", .audio } };
    var n: usize = 0;
    for (p.tracks.items) |t| if (t.role == .normal) {
        try std.testing.expectEqualStrings(want[n][0], t.name.slice());
        try std.testing.expectEqual(want[n][1], t.kind);
        try std.testing.expectEqual(@as(usize, 0), t.clips.items.len + t.midi_clips.items.len + t.devices.items.len);
        n += 1;
    };
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expect(mainIndex(&p) != null);
    // D189: 8 empty scenes, numbered 1..8
    try std.testing.expectEqual(@as(usize, 8), p.scenes.items.len);
    try std.testing.expectEqualStrings("1", p.scenes.items[0].name.slice());
    try std.testing.expectEqualStrings("8", p.scenes.items[7].name.slice());
}

/// Sends per track (Live allows 12 returns).
pub const max_sends = 12;

/// One send from a track to a return track. Slot unused while `target == none`.
pub const Send = struct {
    target: Id = none,
    gain_db: f32 = 0,
    /// Tapped before the track's fader (else after the fader, before pan).
    pre: bool = false,
};
// ---- end M4 mixer

/// D117 Live's locator: a named arrangement position (Set, ← →, click to jump).
pub const Locator = struct { id: Id, tick: Tick, name: Name = .{} };

/// D117 Live's track Monitor switch: In (always hear the input), Auto (while armed), Off.
pub const Monitor = enum(u8) { in, auto, off };

pub const Track = struct {
    id: Id,
    name: Name = .{},
    color: u32 = 0x8f9aa3,
    gain_db: f32 = 0,
    pan: f32 = 0, // -1 .. 1
    /// D155: stereo width at the fader, 0 (mono) .. 1 (as recorded, default) .. 2 (200 %): the
    /// side signal (L − R) / 2 is scaled by it. 3DAW-only (Live's mixer has no width).
    width: f32 = 1,
    mute: bool = false,
    solo: bool = false,
    arm: bool = false,
    /// Input channel recorded when armed (0-based, mono in M1).
    input: u8 = 0,
    /// D117 Live's Monitor switch (MIDI tracks: In always plays live input through the
    /// instrument, Auto while armed, Off never).
    monitor: Monitor = .auto,
    view_mode: ?ViewMode = null,
    clips: std.ArrayList(Clip) = .empty,
    devices: std.ArrayList(Device) = .empty,
    lanes: std.ArrayList(Lane) = .empty,
    /// D192: placed blocks of this track's lanes, modules and automation lanes (`Block.lane`).
    blocks: std.ArrayList(Block) = .empty,
    auto_lanes: std.ArrayList(AutoLane) = .empty,
    auto_points: std.ArrayList(AutoPoint) = .empty,
    modulators: std.ArrayList(Modulator) = .empty,
    routes: std.ArrayList(Route) = .empty,
    /// M4 MIDI (see the M4 MIDI block below).
    kind: TrackKind = .audio,
    /// Send MPE (member channel per note + expression) to VST3/AU instruments (A16).
    mpe: bool = false,
    /// M5 MIDI: live input source (CoreMIDI display name; empty = all sources) and channel
    /// (1..16, 0 = all) an armed MIDI track listens to.
    midi_in_device: Name = .{},
    midi_in_channel: u8 = 0,
    midi_clips: std.ArrayList(MidiClip) = .empty,
    notes: std.ArrayList(Note) = .empty,
    /// M4 stretch: warp markers of this track's clips (any order; `WarpMarker.clip` = parent).
    warp_markers: std.ArrayList(WarpMarker) = .empty,
    // ---- M4 mixer
    role: TrackRole = .normal,
    /// The group track this one sums into (`none` = the master).
    parent: Id = none,
    sends: [max_sends]Send = @splat(.{}),
    // ---- Linked clips + playlists (D69, A54)
    /// Alternate playlists (Pro Tools) = take lanes (Live); the main playlist is implicit.
    playlists: std.ArrayList(Playlist) = .empty,
    /// Show the alternate playlists as lanes under the track.
    show_lanes: bool = false,
    /// Clip gain envelope breakpoints (A54), keyed by clip content key.
    gain_points: std.ArrayList(GainPoint) = .empty,
    /// Clip view transient edits (Live's Insert / Delete Transient), keyed by clip content key.
    transients: std.ArrayList(Transient) = .empty,
    // ---- Native instruments (docs/instruments.md)
    /// Sample zones of this track's sampler / drum rack devices (`Zone.device`).
    zones: std.ArrayList(Zone) = .empty,
    /// Drum pads of this track's drum rack devices (`Pad.device`).
    pads: std.ArrayList(Pad) = .empty,
    /// Freeze (docs/export.md): plays this rendered audio instead of the clips and devices.
    freeze: render_cmd.Freeze = .{},
    /// D200 cross-version audio proxy stem: rendered by a newer peer over iroh-blobs and played
    /// automatically ONLY by older peers that have foreign/unknown devices or roles on this track.
    compat_proxy: render_cmd.Freeze = .{},
    /// Tune graph notes (D82 graph path): per-note edits of this track's Tune devices.
    tune_notes: std.ArrayList(TuneNote) = .empty,
    /// Live's crossfader assign (A / none / B): an assigned track's output follows the
    /// crossfader on Main (`Project.crossfader`).
    xfade: XfadeSide = .none,
    /// D201 Effect Layer configuration (used when `role == .fx_layer`).
    fx_layer: fx_layer.Config = .{},
    /// D201 Effect Layer tag bitmask: bit `b` set means this track is targeted by layers with `tag_bit == b`.
    fx_tags: u32 = 0,
    /// D201 timeline Effect Regions (on `.fx_layer` tracks).
    fx_clips: std.ArrayList(FxClip) = .empty,

    pub fn deinitLists(t: *Track, gpa: std.mem.Allocator) void {
        t.clips.deinit(gpa);
        t.devices.deinit(gpa);
        t.lanes.deinit(gpa);
        t.blocks.deinit(gpa);
        t.auto_lanes.deinit(gpa);
        t.auto_points.deinit(gpa);
        t.modulators.deinit(gpa);
        t.routes.deinit(gpa);
        t.midi_clips.deinit(gpa);
        t.notes.deinit(gpa);
        t.warp_markers.deinit(gpa);
        t.playlists.deinit(gpa);
        t.gain_points.deinit(gpa);
        t.transients.deinit(gpa);
        t.zones.deinit(gpa);
        t.pads.deinit(gpa);
        t.tune_notes.deinit(gpa);
        t.fx_clips.deinit(gpa);
    }

    /// Deep copy of every list.
    pub fn cloneLists(t: *const Track, gpa: std.mem.Allocator) !Track {
        var n = t.*;
        n.clips = .empty;
        n.devices = .empty;
        n.lanes = .empty;
        n.blocks = .empty;
        n.auto_lanes = .empty;
        n.auto_points = .empty;
        n.modulators = .empty;
        n.routes = .empty;
        n.midi_clips = .empty;
        n.notes = .empty;
        n.warp_markers = .empty;
        n.playlists = .empty;
        n.gain_points = .empty;
        n.transients = .empty;
        n.zones = .empty;
        n.pads = .empty;
        n.tune_notes = .empty;
        n.fx_clips = .empty;
        errdefer n.deinitLists(gpa);
        n.clips = try t.clips.clone(gpa);
        n.devices = try t.devices.clone(gpa);
        n.lanes = try t.lanes.clone(gpa);
        n.blocks = try t.blocks.clone(gpa);
        n.auto_lanes = try t.auto_lanes.clone(gpa);
        n.auto_points = try t.auto_points.clone(gpa);
        n.modulators = try t.modulators.clone(gpa);
        n.routes = try t.routes.clone(gpa);
        n.midi_clips = try t.midi_clips.clone(gpa);
        n.notes = try t.notes.clone(gpa);
        n.warp_markers = try t.warp_markers.clone(gpa);
        n.playlists = try t.playlists.clone(gpa);
        n.gain_points = try t.gain_points.clone(gpa);
        n.transients = try t.transients.clone(gpa);
        n.zones = try t.zones.clone(gpa);
        n.pads = try t.pads.clone(gpa);
        n.tune_notes = try t.tune_notes.clone(gpa);
        n.fx_clips = try t.fx_clips.clone(gpa);
        return n;
    }
};

/// Media is registered by `io` (not a command; not undoable). Samples live in `io.MediaStore`.
pub const Media = struct {
    id: MediaId,
    /// Path relative to the project folder, e.g. "media/0001-vox.wav".
    path: Name,
    sample_rate: f64,
    channels: u8,
    frames: u64,
    /// D120 fingerprint of the file for finding it again when it goes missing (0 = unknown):
    /// its size and a quick hash (io/media_search.zig: size + first and last 256 KiB).
    bytes: u64 = 0,
    hash: u64 = 0,
};

pub const Command = union(enum) {
    add_track: struct { name: Name, color: u32 = 0x8f9aa3, index: ?u32 = null, kind: TrackKind = .audio },
    remove_track: struct { track: Id },
    rename_track: struct { track: Id, name: Name },
    set_track_color: struct { track: Id, color: u32 },
    set_track_gain: struct { track: Id, db: f32 },
    set_track_pan: struct { track: Id, pan: f32 },
    /// D155: stereo width 0..2 (1 = 100 %, 0 = mono).
    set_track_width: struct { track: Id, width: f32 },
    set_track_mute: struct { track: Id, on: bool },
    set_track_solo: struct { track: Id, on: bool },
    /// Live's crossfader assign: the track's output follows side A or B of Main's crossfader.
    set_track_xfade: struct { track: Id, side: XfadeSide },
    /// Main's crossfader: −1 (all A) … 0 … +1 (all B), and optionally its curve.
    set_crossfader: struct { value: f32, curve: ?XfadeCurve = null },
    set_track_arm: struct { track: Id, on: bool },
    set_track_input: struct { track: Id, input: u8 },
    move_track: struct { track: Id, index: u32 },

    add_clip: struct { track: Id, media: MediaId, start: Tick, length: Tick, offset: u64 = 0, name: Name = .{}, color: ?u32 = null },
    move_clip: struct { clip: Id, track: Id, start: Tick },
    trim_clip: struct { clip: Id, start: Tick, length: Tick, offset: u64 },
    set_clip_gain: struct { clip: Id, db: f32 },
    rename_clip: struct { clip: Id, name: Name },
    /// Live workflow (clip context menu): an audio or MIDI clip's colour (0xRRGGBB).
    set_clip_color: struct {
        clip: Id,
        color: u32,
        pub const docs = .{ .clip = "Audio or MIDI clip id.", .color = "0xRRGGBB." };
    },
    remove_clip: struct { clip: Id },
    /// Live's clip Loop switch and region (audio: media frames; MIDI: content ticks).
    set_clip_loop: struct {
        clip: Id,
        on: bool,
        start: i64,
        end: i64,
        pub const docs = .{ .clip = "Audio or MIDI clip id.", .on = "Loop switch.", .start = "Loop start (audio: media frames, MIDI: content ticks, as the clip's offset).", .end = "Loop end, after start." };
    },
    set_clip_fades: struct { clip: Id, fade_in: Tick, fade_out: Tick, shape: FadeShape = .equal_power, declick: ?bool = null },

    add_device: struct { track: Id, kind: DeviceKind, index: ?u32 = null },
    add_plugin: struct { track: Id, format: PluginFormat, uid: Name, name: Name = .{}, index: ?u32 = null, sandbox: bool = false, origin: Name = .{} },
    set_plugin_state: struct { device: Id, state_path: Name },
    set_plugin_sandbox: struct { device: Id, on: bool },
    /// Sets the shape of a shaper device or a shaper lane (`target` = device id or lane id).
    /// D62: a shape whose module params `p` are all 0 gets its target's defaults.
    set_shape: struct { target: Id, shape: Shape },
    add_shaper_lane: struct { track: Id, clip: Id = none, target: ShapeTarget = .volume },
    // ---- Shaper modules (D62)
    /// Add a module to shaper device `device` (a lane hosted by it), at module position `index`
    /// among its hosted modules (null = last). `created` = the module (lane) id.
    add_shaper_module: struct { device: Id, target: ShapeTarget = .volume, index: ?u32 = null },
    /// Reorder a hosted module among its device's hosted modules.
    move_shaper_module: struct { lane: Id, index: u32 },
    /// One module parameter (real value in `moduleSpecs` units, clamped; choices/toggles round)
    /// of a shaper device's first module or of a lane (`target` = device id or lane id).
    set_shaper_param: struct { target: Id, param: u8, value: f32 },
    /// D63: replace a shape's curve and rate with preset curve `preset` (`curve_presets`); kind,
    /// params, depth and phase stay. `target` = shaper device, lane or LFO / random modulator.
    set_shape_preset: struct { target: Id, preset: u16 },
    /// D63: drive a shape's curve from `input` (lane, LFO modulator or automation lane on the same
    /// track; `none` = its own curve again). `target` = shaper device or lane.
    set_shape_input: struct { target: Id, input: Id = none },
    set_lane_on: struct { lane: Id, on: bool },
    remove_lane: struct { lane: Id },
    remove_device: struct { device: Id },
    set_device_bypass: struct { device: Id, on: bool },
    set_eq_band: struct { device: Id, band: u8, value: EqBand },
    // ---- EQ v2
    set_eq_config: struct { device: Id, value: EqConfig },

    set_tempo: struct { bpm: f64 },
    /// D117 control bar: time signature numerator (quarter-note beats per bar, 1..32).
    set_signature: struct { beats: u8 },
    /// D162: Live's loop brace and Loop switch (song state: saved, undone, shared). `end` ≥
    /// `start` ≥ 0; on needs a brace (`end` > `start`).
    set_loop: struct { start: Tick, end: Tick, on: bool },
    /// D117 Live's locators (arrangement markers). `add_locator` keeps the list sorted by tick.
    add_locator: struct { tick: Tick, name: Name = .{} },
    move_locator: struct { locator: Id, tick: Tick },
    rename_locator: struct { locator: Id, name: Name },
    remove_locator: struct { locator: Id },
    /// D117 Live's Monitor switch (In / Auto / Off) in the track's I/O column.
    set_track_monitor: struct { track: Id, monitor: Monitor },
    set_view_mode: struct { target: enum { global, track, clip }, id: Id = none, mode: ?ViewMode },

    // M3: automation (D51) and modulation (D52)
    add_auto_lane: struct { track: Id, addr: ParamAddr },
    set_auto_lane_on: struct { lane: Id, on: bool },
    remove_auto_lane: struct { lane: Id },
    add_auto_point: struct { lane: Id, tick: Tick, value: f32, bend: f32 = 0 },
    move_auto_point: struct { point: Id, tick: Tick, value: f32 },
    set_auto_bend: struct { point: Id, bend: f32 },
    remove_auto_point: struct { point: Id },
    add_modulator: struct { track: Id, kind: ModulatorKind, name: Name = .{} },
    set_modulator_shape: struct { modulator: Id, shape: Shape },
    set_macro_value: struct { modulator: Id, value: f32 },
    set_modulator_on: struct { modulator: Id, on: bool },
    set_modulator_source: struct { modulator: Id, source: Id, smooth_ms: f32 = 10 },
    remove_modulator: struct { modulator: Id },
    add_route: struct { modulator: Id, addr: ParamAddr, depth: f32 = 0.25, bipolar: bool = true },
    set_route: struct { route: Id, depth: f32, bipolar: bool = true },
    remove_route: struct { route: Id },

    // M4 MIDI (payloads in the M4 MIDI block below)
    set_track_kind: midi_cmd.SetTrackKind,
    set_track_mpe: midi_cmd.SetTrackMpe,
    set_instrument: midi_cmd.SetInstrument,
    add_midi_clip: midi_cmd.AddMidiClip,
    move_midi_clip: midi_cmd.MoveMidiClip,
    trim_midi_clip: midi_cmd.TrimMidiClip,
    rename_midi_clip: midi_cmd.RenameMidiClip,
    set_midi_clip_mute: midi_cmd.SetMidiClipMute,
    remove_midi_clip: midi_cmd.RemoveMidiClip,
    add_note: midi_cmd.AddNote,
    move_note: midi_cmd.MoveNote,
    resize_note: midi_cmd.ResizeNote,
    set_note_velocity: midi_cmd.SetNoteVelocity,
    set_note_expression: midi_cmd.SetNoteExpression,
    set_note_mute: midi_cmd.SetNoteMute,
    remove_note: midi_cmd.RemoveNote,
    // M5 MIDI (payloads in the M5 MIDI block below): batch note edits, one command = one undo
    // step and one shared-session op.
    add_notes: m5_cmd.AddNotes,
    edit_notes: m5_cmd.EditNotes,
    remove_notes: m5_cmd.RemoveNotes,
    quantize_notes: m5_cmd.QuantizeNotes,
    legato_notes: m5_cmd.LegatoNotes,
    set_track_midi_input: m5_cmd.SetTrackMidiInput,
    // MIDI depth (payloads in the MIDI depth block below; docs/ux/midi-depth.md)
    humanize_notes: depth_cmd.HumanizeNotes,
    glue_notes: depth_cmd.GlueNotes,
    split_notes: depth_cmd.SplitNotes,
    strum_notes: depth_cmd.StrumNotes,
    arpeggiate_notes: depth_cmd.ArpeggiateNotes,
    set_note_curve: depth_cmd.SetNoteCurve,
    set_notes_mute: depth_cmd.SetNotesMute,
    // ---- D93 playful notes: selection transforms and drum-pattern edits
    transform_notes: depth_cmd.TransformNotes,
    pattern_edit: depth_cmd.PatternEdit,
    // ---- M4 stretch
    /// Warp on/off + mode. Turning warp on for a clip with fewer than 2 markers first adds two
    /// markers that keep it sounding as it does now (source at its own speed at the set tempo).
    set_clip_warp: struct { clip: Id, on: bool, mode: WarpMode = .complex },
    /// Transpose in semitones (−48..48) and detune in cents (−50..50), independent of tempo.
    set_clip_pitch: struct { clip: Id, transpose: i8, detune: f32 = 0 },
    /// Beats mode settings (Live's Preserve, Transient Loop Mode, Transient Envelope 0–100).
    set_clip_beats: struct { clip: Id, preserve: BeatsPreserve = .transients, loop: TransientLoop = .back_forth, envelope: f32 = 100 },
    /// A marker pins source frame `frame` to content tick `tick` (musical time from the media's
    /// beat 0). A clip's markers must stay strictly increasing in both.
    add_warp_marker: struct { clip: Id, frame: i64, tick: Tick },
    move_warp_marker: struct { marker: Id, frame: i64, tick: Tick },
    remove_warp_marker: struct { marker: Id },
    // ---- M4 mixer
    /// normal → group/ret and back. A group losing its role hands its children to its own parent;
    /// a return losing its role drops the sends aimed at it; a return has no parent and no sends.
    set_track_role: struct { track: Id, role: TrackRole },
    /// Put `track` into group `parent` (`none` = top level). No cycles, returns stay top level.
    set_track_parent: struct { track: Id, parent: Id },
    /// Create or change the send from `track` to return `target`.
    set_send: struct { track: Id, target: Id, db: f32, pre: bool = false },
    remove_send: struct { track: Id, target: Id },
    // ---- M5 FX
    /// Real value (units of `fx.specs`), clamped into range; choices/toggles round.
    set_fx_param: fx_cmd.SetFxParam,
    /// Key a compressor from another track's post-chain signal (`none` = its own input).
    set_sidechain: fx_cmd.SetSidechain,
    /// D19 sound-goodizer: Multiband → Saturator → EQ (air) → Limiter + an "Amount" macro routed
    /// to them, one undo step. `created` = the macro modulator.
    add_goodizer: fx_cmd.AddGoodizer,
    // ---- Linked clips + playlists (D69, A54); payloads in `link_cmd`
    duplicate_clip: link_cmd.DuplicateClip,
    make_clip_unique: link_cmd.MakeClipUnique,
    add_playlist: link_cmd.AddPlaylist,
    remove_playlist: link_cmd.RemovePlaylist,
    rename_playlist: link_cmd.RenamePlaylist,
    rate_playlist: link_cmd.RatePlaylist,
    swap_playlist: link_cmd.SwapPlaylist,
    comp_playlist: link_cmd.CompPlaylist,
    set_clip_lane: link_cmd.SetClipLane,
    set_track_lanes_shown: link_cmd.SetTrackLanesShown,
    // ---- Tune graph notes (D82; docs/tune.md)
    add_tune_note: tune_cmd.Add,
    set_tune_note: tune_cmd.Set,
    remove_tune_note: tune_cmd.Remove,
    split_tune_note: tune_cmd.Split,
    clear_tune_notes: tune_cmd.Clear,
    add_gain_point: link_cmd.AddGainPoint,
    move_gain_point: link_cmd.MoveGainPoint,
    remove_gain_point: link_cmd.RemoveGainPoint,
    clear_gain_points: link_cmd.ClearGainPoints,
    /// Clip view: Live's Insert Transient (`on`) / Delete Transient (`on = false` hides the
    /// detected transient at `frame`).
    add_transient: link_cmd.AddTransient,
    move_transient: link_cmd.MoveTransient,
    remove_transient: link_cmd.RemoveTransient,
    // ---- D192 tool blocks (blocks.zig)
    add_block: blocks.cmd.AddBlock,
    set_block: blocks.cmd.SetBlock,
    set_block_shape: blocks.cmd.SetBlockShape,
    set_block_on: blocks.cmd.SetBlockOn,
    split_block: blocks.cmd.SplitBlock,
    duplicate_block: blocks.cmd.DuplicateBlock,
    remove_block: blocks.cmd.RemoveBlock,
    loop_blocks: blocks.cmd.LoopBlocks,
    blocks_range: blocks.cmd.BlocksRange,
    // ---- D198 curves (curves.zig)
    edit_curve: curves.cmd.EditCurve,
    // ---- D194 the drawn curves of a Synth Station (station_curves.zig)
    set_station_curve: station_curves.cmd.SetStationCurve,
    // ---- Native instruments (inst_cmd)
    add_zone: inst_cmd.AddZone,
    edit_zone: inst_cmd.EditZone,
    remove_zone: inst_cmd.RemoveZone,
    add_pad: inst_cmd.AddPad,
    set_pad: inst_cmd.SetPad,
    set_pad_param: inst_cmd.SetPadParam,
    remove_pad: inst_cmd.RemovePad,
    swap_pads: inst_cmd.SwapPads,
    clear_pad: inst_cmd.ClearPad,
    specimen_slot: inst_cmd.SpecimenSlotCmd,
    // ---- takes + automation polish (auto_takes.zig)
    add_auto_points: auto_takes.cmd.AddAutoPoints,
    edit_auto_points: auto_takes.cmd.EditAutoPoints,
    remove_auto_points: auto_takes.cmd.RemoveAutoPoints,
    set_auto_shape: auto_takes.cmd.SetAutoShape,
    add_loop_takes: auto_takes.cmd.AddLoopTakes,
    flatten_takes: auto_takes.cmd.FlattenTakes,
    // ---- Session view (D75, session.zig)
    add_scene: session.cmd.AddScene,
    remove_scene: session.cmd.RemoveScene,
    set_scene: session.cmd.SetScene,
    duplicate_scene: session.cmd.DuplicateScene,
    add_session_clip: session.cmd.AddSessionClip,
    set_clip_slot: session.cmd.SetClipSlot,
    set_clip_launch: session.cmd.SetClipLaunch,
    set_launch_quant: session.cmd.SetLaunchQuant,
    capture_session: session.cmd.CaptureSession,
    // ---- Freeze / flatten / bounce in place (render_cmd.zig, docs/export.md)
    set_track_freeze: render_cmd.cmd.SetTrackFreeze,
    unfreeze_track: render_cmd.cmd.UnfreezeTrack,
    flatten_track: render_cmd.cmd.FlattenTrack,
    apply_bounce: render_cmd.cmd.ApplyBounce,
    /// D200: publish or clear a cross-version audio proxy stem without freezing for newer peers.
    set_compat_proxy: struct { track: Id, proxy: render_cmd.Freeze },
    // ---- D201 Effect Layer system (fx_layer.zig)
    add_fx_layer: fx_layer.cmd.AddFxLayer,
    set_fx_layer_cfg: fx_layer.cmd.SetFxLayerCfg,
    toggle_track_fx_tag: fx_layer.cmd.ToggleTrackFxTag,
    add_fx_clip: fx_layer.cmd.AddFxClip,
    set_fx_clip: fx_layer.cmd.SetFxClip,
    split_fx_clip: fx_layer.cmd.SplitFxClip,
    duplicate_fx_clip: fx_layer.cmd.DuplicateFxClip,
    remove_fx_clip: fx_layer.cmd.RemoveFxClip,
};

/// `Foreign`: the edit would change something a newer 3DAW made that this build does not
/// understand (R32 placeholders: they can only be moved or deleted).
pub const ApplyError = error{ NotFound, BadValue, OutOfMemory, Foreign };

/// R32 (docs/SPEC.md §9 "Compatibility"): what this build did not understand in a project that a
/// newer 3DAW wrote or shares. Built once (by `schema.materialize` or `project_file.fromJson`),
/// then immutable and shared by every clone (refcounted), so edits never copy it.
pub const Compat = struct {
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// Placeholders: entity id (track, clip, MIDI clip, device) -> the value it needs, e.g. the
    /// unknown device kind. They play silence / pass audio through and cannot be edited.
    foreign: std.AutoHashMapUnmanaged(Id, []const u8) = .empty,
    /// Entity id (0 = the project) -> JSON object of its document keys this build does not know
    /// (every key, for a placeholder); saved as `"loro"` in project.json so nothing is dropped.
    flat: std.AutoHashMapUnmanaged(Id, []const u8) = .empty,
    /// project.json object path -> the object as read, when it had keys or values this build does
    /// not know (`placeholder` = it is restored whole on save, except where it was moved).
    json: std.StringHashMapUnmanaged(JsonExtra) = .empty,
    /// D200: unknown entity kinds (`"<kind>:<id>"` -> flat JSON) kept across project.json saves.
    extra_ents: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub const JsonExtra = struct { text: []const u8, placeholder: bool };

    pub fn create(gpa: std.mem.Allocator) !*Compat {
        const c = try gpa.create(Compat);
        c.* = .{ .gpa = gpa, .arena = .init(gpa) };
        return c;
    }

    pub fn alloc(c: *Compat) std.mem.Allocator {
        return c.arena.allocator();
    }

    pub fn retain(c: *Compat) *Compat {
        _ = c.refs.fetchAdd(1, .monotonic);
        return c;
    }

    pub fn release(c: *Compat) void {
        if (c.refs.fetchSub(1, .acq_rel) != 1) return;
        c.arena.deinit();
        c.gpa.destroy(c);
    }

    /// Never serialised as such (MCP dumps of a project): project_file writes what it keeps.
    pub fn jsonStringify(_: *const Compat, jw: anytype) !void {
        try jw.write(null);
    }

    pub fn isEmpty(c: *const Compat) bool {
        return c.foreign.count() == 0 and c.flat.count() == 0 and c.json.count() == 0 and c.extra_ents.count() == 0;
    }
};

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
    /// Linked clips (D69): the pool of shared clip content (one entry per link group).
    sources: std.ArrayList(ClipSource) = .empty,
    /// Session view (D75): scene rows, top to bottom, and the global launch quantisation.
    scenes: std.ArrayList(session.Scene) = .empty,
    launch_quant: session.Quant = .bar_1,
    /// Live's crossfader on Main: −1 = all A, 0 = centre, +1 = all B; and its curve.
    crossfader: f32 = 0,
    xfade_curve: XfadeCurve = .dipless,
    next_id: Id = 1,
    /// D162: Live's loop brace and Loop switch (the transport follows these).
    loop_start: Tick = 0,
    loop_end: Tick = 0,
    loop_on: bool = false,
    /// Bumped on every successful apply; the engine and UI use it to see staleness.
    revision: u64 = 0,
    /// D117 Live's locators (arrangement markers), sorted by tick.
    locators: std.ArrayList(Locator) = .empty,
    /// R32: what a newer 3DAW put in this project that this build does not understand (shared by
    /// clones; never synced or saved as such: see `Compat`).
    compat: ?*Compat = null,

    /// R32: a "needs a newer 3DAW" placeholder (plays silence / passes audio, not editable).
    pub fn isForeign(p: *const Project, id: Id) bool {
        const c = p.compat orelse return false;
        return c.foreign.contains(id);
    }

    /// D200: true when this track itself or any device/clip on it is a foreign placeholder, so
    /// an older build should play `Track.compat_proxy` if a newer peer supplied one.
    pub fn hasForeignTrackContent(p: *const Project, t: *const Track) bool {
        const c = p.compat orelse return false;
        if (c.foreign.contains(t.id)) return true;
        for (t.devices.items) |d| if (c.foreign.contains(d.id)) return true;
        for (t.clips.items) |cl| if (c.foreign.contains(cl.id)) return true;
        for (t.midi_clips.items) |mc| if (c.foreign.contains(mc.id)) return true;
        return false;
    }

    /// What a placeholder needs (e.g. an unknown device kind), for the UI.
    pub fn foreignWhat(p: *const Project, id: Id) ?[]const u8 {
        const c = p.compat orelse return null;
        return c.foreign.get(id);
    }

    /// Where a locator at `tick` with `id` goes: ordered by tick, then id (peers agree, D117).
    pub fn locatorSlot(p: *const Project, tick: Tick, id: Id) usize {
        var k: usize = 0;
        while (k < p.locators.items.len) : (k += 1) {
            const l = p.locators.items[k];
            if (l.tick > tick or (l.tick == tick and l.id > id)) break;
        }
        return k;
    }

    pub fn locatorIndex(p: *const Project, id: Id) ?usize {
        for (p.locators.items, 0..) |l, k| if (l.id == id) return k;
        return null;
    }

    pub fn deinit(p: *Project, gpa: std.mem.Allocator) void {
        for (p.tracks.items) |*t| t.deinitLists(gpa);
        p.tracks.deinit(gpa);
        p.media.deinit(gpa);
        p.sources.deinit(gpa);
        p.scenes.deinit(gpa);
        p.locators.deinit(gpa);
        if (p.compat) |c| c.release();
        p.* = undefined;
    }

    pub fn clone(p: *const Project, gpa: std.mem.Allocator) !Project {
        var c = p.*;
        if (c.compat) |x| _ = x.retain();
        c.tracks = .empty;
        c.media = .empty;
        c.sources = .empty;
        c.scenes = .empty;
        c.locators = .empty;
        errdefer c.deinit(gpa);
        c.locators = try p.locators.clone(gpa);
        c.media = try p.media.clone(gpa);
        c.sources = try p.sources.clone(gpa);
        c.scenes = try p.scenes.clone(gpa);
        try c.tracks.ensureTotalCapacity(gpa, p.tracks.items.len);
        for (p.tracks.items) |*t| c.tracks.appendAssumeCapacity(try t.cloneLists(gpa));
        return c;
    }

    pub fn newId(p: *Project) Id {
        defer p.next_id += 1;
        return p.next_id;
    }

    pub fn addMedia(p: *Project, gpa: std.mem.Allocator, path: []const u8, sample_rate: f64, channels: u8, frames: u64) !MediaId {
        const id: MediaId = @intCast(p.media.items.len + 1);
        try p.media.append(gpa, .{ .id = id, .path = Name.from(path), .sample_rate = sample_rate, .channels = channels, .frames = frames });
        return id;
    }

    /// D120: point media `id` at another file (found again, or replaced). Not undoable, like
    /// `addMedia`: clips keep their positions; the revision moves so the change is saved.
    pub fn relinkMedia(p: *Project, id: MediaId, path: []const u8, sample_rate: f64, channels: u8, frames: u64, bytes: u64, hash: u64) !void {
        for (p.media.items) |*m| if (m.id == id) {
            if (path.len > m.path.buf.len) return error.NameTooLong;
            m.* = .{ .id = id, .path = Name.from(path), .sample_rate = sample_rate, .channels = channels, .frames = frames, .bytes = bytes, .hash = hash };
            p.revision += 1;
            return;
        };
        return error.NotFound;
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

    pub const ItemLoc = struct { track: usize, index: usize };

    fn findIn(p: *const Project, comptime field: []const u8, id: Id) ?ItemLoc {
        for (p.tracks.items, 0..) |t, ti| for (@field(t, field).items, 0..) |x, i| if (x.id == id) return .{ .track = ti, .index = i };
        return null;
    }
    pub fn findAutoLane(p: *const Project, id: Id) ?ItemLoc {
        return p.findIn("auto_lanes", id);
    }
    pub fn findAutoPoint(p: *const Project, id: Id) ?ItemLoc {
        return p.findIn("auto_points", id);
    }
    pub fn findModulator(p: *const Project, id: Id) ?ItemLoc {
        return p.findIn("modulators", id);
    }
    pub fn findRoute(p: *const Project, id: Id) ?ItemLoc {
        return p.findIn("routes", id);
    }

    /// D63: whether `id` can feed a shape's curve: a shaper lane, an LFO modulator or an
    /// automation lane.
    pub fn isCurveInput(p: *const Project, id: Id) bool {
        if (p.findLane(id)) |l| return p.tracks.items[l.track].lanes.items[l.lane].slot == 0;
        if (p.findAutoLane(id) != null) return true;
        if (p.findModulator(id)) |loc| return p.tracks.items[loc.track].modulators.items[loc.index].kind == .lfo;
        return false;
    }

    /// D62: the shape (module) of a shaper device (its first module) or of a lane.
    pub fn shapeOf(p: *Project, id: Id) ApplyError!*Shape {
        if (p.findDevice(id)) |loc| {
            const d = &p.tracks.items[loc.track].devices.items[loc.device];
            if (d.kind != .shaper) return error.BadValue;
            return &d.shape;
        }
        const loc = p.findLane(id) orelse return error.NotFound;
        return &p.tracks.items[loc.track].lanes.items[loc.lane].shape;
    }

    /// True if `addr` names something that exists: a track param or a param on an existing device.
    pub fn paramExists(p: *const Project, addr: ParamAddr) bool {
        // MIDI CC lanes are valid on any track (the engine only sends them to an instrument), so a
        // track switching kind never orphans a lane differently in core and in collab.
        if (p.trackIndex(addr.owner) != null) return addr.param == params.track_gain or addr.param == params.track_pan or addr.param == params.track_width or params.isMidiCc(addr.param) != null;
        if (findPad(p, addr.owner) != null) return addr.param < fx.pad_specs.len; // drum pad params
        if (p.findLane(addr.owner)) |ll| { // D62: only device-hosted modules are param owners
            const l = &p.tracks.items[ll.track].lanes.items[ll.lane];
            return l.host != none and l.slot == 0 and shaperParamExists(&l.shape, addr.param);
        }
        const loc = p.findDevice(addr.owner) orelse return false;
        const d = p.tracks.items[loc.track].devices.items[loc.device];
        return switch (d.kind) {
            .eq => addr.param / 8 < eq_bands and addr.param % 8 <= params.eq_q,
            .shaper => shaperParamExists(&d.shape, addr.param),
            .plugin => true, // the plugin's own ids; checked by the host at runtime
            else => addr.param < fx.specs(fxKind(d.kind).?).len,
        };
    }

    // ---- M5 FX
    /// D19: the goodizer chain (see `Command.add_goodizer`). At Amount = 0 every device sits at a
    /// transparent setting (thresholds 0 dB, drive 0 dB / mix 0, shelf 0 dB, limiter +0 dB at
    /// −1 dBFS); the macro's routes are offsets on the normalised values (M3), so turning Amount up
    /// lowers the band thresholds to −24 dB, drives the saturator +12 dB at 60 % mix, lifts the
    /// air shelf +3 dB and pushes the limiter +8 dB.
    fn addGoodizer(p: *Project, gpa: std.mem.Allocator, track: Id, index: ?u32) ApplyError!Id {
        const t = p.findTrack(track) orelse return error.NotFound;
        var at: u32 = @intCast(if (index) |i| @min(i, t.devices.items.len) else t.devices.items.len);
        const kinds = [_]DeviceKind{ .multiband, .saturator, .eq, .limiter };
        var ids: [kinds.len]Id = undefined;
        for (kinds, &ids) |k, *id| {
            id.* = (try p.apply(gpa, .{ .add_device = .{ .track = track, .kind = k, .index = at } })).created;
            at += 1;
        }
        const mbd = ids[0];
        const sat = ids[1];
        const eq = ids[2];
        const lim = ids[3];
        const set = struct {
            fn f(pp: *Project, g: std.mem.Allocator, dev: Id, param: u32, v: f32) ApplyError!void {
                _ = try pp.apply(g, .{ .set_fx_param = .{ .device = dev, .param = param, .value = v } });
            }
        }.f;
        const ratios = [3]f32{ 2, 3, 2.5 };
        for (0..3) |b| {
            try set(p, gpa, mbd, fx.mb.band(@intCast(b), fx.mb.threshold), 0);
            try set(p, gpa, mbd, fx.mb.band(@intCast(b), fx.mb.ratio), ratios[b]);
        }
        try set(p, gpa, sat, fx.sat.drive, 0);
        try set(p, gpa, sat, fx.sat.mix, 0);
        try set(p, gpa, lim, fx.lim.input, 0);
        try set(p, gpa, lim, fx.lim.ceiling, -1);
        _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 7, .value = .{ .on = true, .kind = .high_shelf, .freq_hz = 10_000, .gain_db = 0, .q = 0.707 } } });
        const mac = (try p.apply(gpa, .{ .add_modulator = .{ .track = track, .kind = .macro, .name = Name.from("Goodizer Amount") } })).created;
        const R = struct { dev: Id, param: u32, depth: f32 };
        const routes = [_]R{
            .{ .dev = mbd, .param = fx.mb.band(0, fx.mb.threshold), .depth = -0.4 },
            .{ .dev = mbd, .param = fx.mb.band(1, fx.mb.threshold), .depth = -0.4 },
            .{ .dev = mbd, .param = fx.mb.band(2, fx.mb.threshold), .depth = -0.4 },
            .{ .dev = sat, .param = fx.sat.drive, .depth = 12.0 / 36.0 },
            .{ .dev = sat, .param = fx.sat.mix, .depth = 0.6 },
            .{ .dev = eq, .param = params.eq(7, params.eq_gain), .depth = 3.0 / 60.0 },
            .{ .dev = lim, .param = fx.lim.input, .depth = 8.0 / 24.0 },
        };
        for (routes) |r| _ = try p.apply(gpa, .{ .add_route = .{ .modulator = mac, .addr = .{ .owner = r.dev, .param = r.param }, .depth = r.depth, .bipolar = false } });
        return mac;
    }

    // ---- M4 mixer
    /// `id` stops being a bus: its children move to `up` (its own parent), sends to it go.
    fn detachMixer(p: *Project, id: Id, up: Id) void {
        for (p.tracks.items) |*t| {
            if (t.parent == id) t.parent = up;
            for (&t.sends) |*sd| if (sd.target == id) {
                sd.* = .{};
            };
        }
    }

    /// Nesting depth of `id` (0 = top level). Cycles (possible only in merged collab state)
    /// count as top level.
    pub fn trackDepth(p: *const Project, id: Id) usize {
        var d: usize = 0;
        var up = if (p.trackIndex(id)) |i| p.tracks.items[i].parent else return 0;
        while (up != none) : (d += 1) {
            if (d > p.tracks.items.len) return 0;
            const i = p.trackIndex(up) orelse break;
            up = p.tracks.items[i].parent;
        }
        return d;
    }
    // ---- end M4 mixer

    /// Removes every automation lane (with its points) and route aimed at `owner`.
    fn purgeTargets(p: *Project, owner: Id) void {
        for (p.tracks.items) |*t| {
            var i: usize = 0;
            while (i < t.auto_lanes.items.len) {
                if (t.auto_lanes.items[i].addr.owner == owner) {
                    removePointsOf(t, t.auto_lanes.items[i].id);
                    _ = t.auto_lanes.orderedRemove(i);
                } else i += 1;
            }
            i = 0;
            while (i < t.routes.items.len) {
                if (t.routes.items[i].addr.owner == owner) _ = t.routes.orderedRemove(i) else i += 1;
            }
        }
    }

    /// Native instruments: the zones and pads of `device` (and lanes aimed at the pads).
    fn removeInstData(p: *Project, t: *Track, device: Id) void {
        var i: usize = 0;
        while (i < t.zones.items.len) {
            if (t.zones.items[i].device == device) _ = t.zones.orderedRemove(i) else i += 1;
        }
        i = 0;
        while (i < t.pads.items.len) {
            if (t.pads.items[i].device == device) {
                p.purgeTargets(t.pads.items[i].id);
                _ = t.pads.orderedRemove(i);
            } else i += 1;
        }
    }

    fn removePointsOf(t: *Track, lane: Id) void {
        var i: usize = 0;
        while (i < t.auto_points.items.len) {
            if (t.auto_points.items[i].lane == lane) _ = t.auto_points.orderedRemove(i) else i += 1;
        }
    }

    fn unit(v: f32) bool {
        return v >= 0 and v <= 1;
    }

    /// The effective D49 view mode for a clip: clip override, else track override, else global.
    pub fn effectiveViewMode(p: *const Project, track: *const Track, clip: *const Clip) ViewMode {
        return clip.view_mode orelse track.view_mode orelse p.view_mode;
    }

    pub fn apply(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
        // R32: with placeholders present, apply to a copy and keep it only if every placeholder
        // is unchanged (it may be moved, reordered or deleted, never edited or duplicated).
        if (p.compat) |c| if (c.foreign.count() > 0) {
            var next = try p.clone(gpa);
            errdefer next.deinit(gpa);
            const r = try next.applyRaw(gpa, cmd);
            if (!foreignKept(p, &next)) return error.Foreign;
            std.mem.swap(Project, p, &next);
            next.deinit(gpa);
            return r;
        };
        return p.applyRaw(gpa, cmd);
    }

    fn applyRaw(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
        var out: Applied = .{};
        switch (cmd) {
            .add_track => |a| {
                const t: Track = .{ .id = p.newId(), .name = a.name, .color = a.color, .kind = a.kind };
                const end = mainIndex(p) orelse p.tracks.items.len; // the main track stays last
                const at = if (a.index) |i| @min(i, end) else end;
                try p.tracks.insert(gpa, at, t);
                out.created = t.id;
            },
            .remove_track => |a| {
                const i = p.trackIndex(a.track) orelse return error.NotFound;
                if (p.tracks.items[i].role == .main) return error.BadValue;
                // Linked clips: content homed here whose key has instances elsewhere moves first
                p.tracks.items[i].clips.clearRetainingCapacity();
                p.tracks.items[i].midi_clips.clearRetainingCapacity();
                try normalizeLinks(p, gpa);
                var t = p.tracks.orderedRemove(i);
                p.detachMixer(t.id, t.parent);
                p.purgeTargets(t.id);
                // M5 FX: compressors keyed by this track go back to their own input
                for (p.tracks.items) |*o| for (o.devices.items) |*d| {
                    if (d.sidechain == t.id) d.sidechain = none;
                    if (d.eq_cfg.collide == t.id) d.eq_cfg.collide = none; // EQ v2
                };
                for (t.devices.items) |d| p.purgeTargets(d.id);
                for (t.pads.items) |pd| p.purgeTargets(pd.id); // lanes on other tracks aimed at its drum pads
                t.deinitLists(gpa);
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
            .set_track_width => |a| {
                if (!(a.width >= 0 and a.width <= 2)) return error.BadValue;
                (p.findTrack(a.track) orelse return error.NotFound).width = a.width;
            },
            .set_track_mute => |a| (p.findTrack(a.track) orelse return error.NotFound).mute = a.on,
            .set_track_solo => |a| (p.findTrack(a.track) orelse return error.NotFound).solo = a.on,
            .set_track_xfade => |a| (p.findTrack(a.track) orelse return error.NotFound).xfade = a.side,
            .set_crossfader => |a| {
                if (!(a.value >= -1 and a.value <= 1)) return error.BadValue;
                p.crossfader = a.value;
                if (a.curve) |c| p.xfade_curve = c;
            },
            .set_track_arm => |a| (p.findTrack(a.track) orelse return error.NotFound).arm = a.on,
            .set_track_input => |a| (p.findTrack(a.track) orelse return error.NotFound).input = a.input,
            .move_track => |a| {
                const i = p.trackIndex(a.track) orelse return error.NotFound;
                if (p.tracks.items[i].role == .main) return error.BadValue;
                const t = p.tracks.orderedRemove(i);
                p.tracks.insertAssumeCapacity(@min(a.index, mainIndex(p) orelse p.tracks.items.len), t);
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
                if (dst != loc.track) c.lane = none; // playlists are per track
                if (dst == loc.track) {
                    p.tracks.items[dst].clips.items[loc.clip] = c;
                } else {
                    const src = &p.tracks.items[loc.track];
                    const d = &p.tracks.items[dst];
                    var pinned: usize = 0;
                    for (src.lanes.items) |l| pinned += @intFromBool(l.clip == a.clip);
                    var marks: usize = 0; // M4 stretch: markers move with their clip
                    for (src.warp_markers.items) |m| marks += @intFromBool(m.clip == a.clip);
                    try d.clips.ensureUnusedCapacity(gpa, 1);
                    try d.lanes.ensureUnusedCapacity(gpa, pinned);
                    try d.warp_markers.ensureUnusedCapacity(gpa, marks);
                    _ = src.clips.orderedRemove(loc.clip);
                    d.clips.appendAssumeCapacity(c);
                    var li: usize = 0;
                    while (li < src.lanes.items.len) {
                        if (src.lanes.items[li].clip == a.clip) d.lanes.appendAssumeCapacity(src.lanes.orderedRemove(li)) else li += 1;
                    }
                    var mi: usize = 0;
                    while (mi < src.warp_markers.items.len) {
                        if (src.warp_markers.items[mi].clip == a.clip) d.warp_markers.appendAssumeCapacity(src.warp_markers.orderedRemove(mi)) else mi += 1;
                    }
                    var gi: usize = 0; // A54: gain points too
                    while (gi < src.gain_points.items.len) {
                        if (src.gain_points.items[gi].clip == a.clip) try d.gain_points.append(gpa, src.gain_points.orderedRemove(gi)) else gi += 1;
                    }
                    var ti_: usize = 0; // clip view: transient edits too
                    while (ti_ < src.transients.items.len) {
                        if (src.transients.items[ti_].clip == a.clip) try d.transients.append(gpa, src.transients.orderedRemove(ti_)) else ti_ += 1;
                    }
                }
            },
            .trim_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const c = &p.tracks.items[loc.track].clips.items[loc.clip];
                const m = p.findMedia(c.media) orelse return error.NotFound;
                if (a.length <= 0 or a.offset > m.frames) return error.BadValue;
                // a loop that starts at the start marker moves with it (importers and splits
                // set the offset after creating the clip); a right-edge drag keeps it: repeats
                if (c.loop.start == @as(i64, @intCast(c.offset)) and a.offset != c.offset) {
                    const d = @as(i64, @intCast(a.offset)) - c.loop.start;
                    c.loop.start += d;
                    c.loop.end += d;
                }
                // D192: a left trim keeps pinned blocks on their audio
                if (a.offset != c.offset) blocks.shiftPinned(&p.tracks.items[loc.track], a.clip, a.start - c.start);
                c.start = a.start;
                c.length = a.length;
                c.offset = a.offset;
            },
            .set_clip_gain => |a| {
                if (!(a.db >= -150 and a.db <= 24)) return error.BadValue;
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                p.tracks.items[loc.track].clips.items[loc.clip].gain_db = a.db;
                pushShared(p, &p.tracks.items[loc.track].clips.items[loc.clip]);
            },
            .set_clip_loop => |a| {
                if (a.start < 0 or a.end <= a.start) return error.BadValue;
                const l: ClipLoop = .{ .on = a.on, .start = a.start, .end = a.end };
                switch (findAnyClip(p, a.clip) orelse return error.NotFound) {
                    .audio => |x| p.tracks.items[x.track].clips.items[x.clip].loop = l,
                    .midi => |x| p.tracks.items[x.track].midi_clips.items[x.index].loop = l,
                }
            },
            .set_clip_color => |a| {
                if (a.color > 0xffffff) return error.BadValue;
                switch (findAnyClip(p, a.clip) orelse return error.NotFound) {
                    .audio => |l| p.tracks.items[l.track].clips.items[l.clip].color = a.color,
                    .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].color = a.color,
                }
            },
            .rename_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                p.tracks.items[loc.track].clips.items[loc.clip].name = a.name;
            },
            .remove_clip => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const t = &p.tracks.items[loc.track];
                const rc = t.clips.orderedRemove(loc.clip);
                var li: usize = 0;
                while (li < t.lanes.items.len) {
                    if (t.lanes.items[li].clip == a.clip) _ = t.lanes.orderedRemove(li) else li += 1;
                }
                dropIfOrphan(p, contentKey(rc.link, rc.id)); // M4 stretch markers, A54 gain points
            },
            .set_clip_fades => |a| {
                const loc = p.findClip(a.clip) orelse return error.NotFound;
                const c = &p.tracks.items[loc.track].clips.items[loc.clip];
                if (a.fade_in < 0 or a.fade_out < 0 or a.fade_in + a.fade_out > c.length) return error.BadValue;
                c.fade_in = a.fade_in;
                c.fade_out = a.fade_out;
                c.fade_shape = a.shape;
                if (a.declick) |on| c.declick = on;
                pushShared(p, c);
            },

            .add_device => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                var d: Device = .{ .id = p.next_id, .kind = a.kind };
                if (fxKind(a.kind)) |k| d.fx = fx.defaults(k);
                // ---- Reverb: send-friendly on a return track (wet only, mix 100 %)
                if (a.kind == .reverb and t.role == .ret) {
                    d.fx[fx.reverb.wet_only] = 1;
                    d.fx[fx.reverb.mix] = 1;
                }
                // an instrument kind on a track without an instrument becomes its instrument (as
                // set_instrument does): before, MCP device_add "drums" made a Sampler Rack that
                // showed and loaded pads but never received notes
                const as_inst = isInstrumentKind(a.kind) and t.kind == .midi and instrumentIndex(t) == null;
                d.instrument = as_inst;
                const at = if (a.index) |i| @min(i, t.devices.items.len) else if (as_inst) 0 else t.devices.items.len;
                try t.devices.insert(gpa, at, d);
                p.next_id += 1;
                out.created = d.id;
                if (a.kind == .drums) try addDefaultPads(p, gpa, t, d.id);
            },
            .add_plugin => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                if (a.uid.len == 0) return error.BadValue;
                var d: Device = .{ .id = p.next_id, .kind = .plugin, .plugin = .{ .format = a.format, .uid = a.uid, .name = a.name, .sandbox = a.sandbox, .origin = a.origin } };
                if (deviceSpecs(&d)) |ss| for (ss, 0..) |sp, i| { // D100: a Live MIDI effect starts at Live's defaults
                    d.fx[i] = sp.def;
                };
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
                var sh = a.shape;
                fillModuleDefaults(&sh);
                if (!sh.valid()) return error.BadValue;
                if (sh.input != none and (sh.input == a.target or !p.isCurveInput(sh.input))) return error.BadValue;
                const dst = try p.shapeOf(a.target);
                curves.settle(&sh);
                dst.* = sh;
                blocks.retarget(p, a.target, sh.target);
            },
            .add_shaper_lane => |a| {
                const ti = p.trackIndex(a.track) orelse return error.NotFound;
                if (a.clip != none) {
                    const cl = p.findClip(a.clip) orelse return error.NotFound;
                    if (cl.track != ti) return error.BadValue;
                }
                const l: Lane = .{ .id = p.next_id, .clip = a.clip, .shape = Shape.forTarget(a.target) };
                try p.tracks.items[ti].lanes.append(gpa, l);
                p.next_id += 1;
                out.created = l.id;
            },
            .add_shaper_module, .move_shaper_module, .set_shaper_param, .set_shape_preset, .set_shape_input => out = try applyShaperModule(p, gpa, cmd),
            .set_lane_on => |a| {
                if (p.findLane(a.lane)) |loc| {
                    p.tracks.items[loc.track].lanes.items[loc.lane].on = a.on;
                } else if (p.findDevice(a.lane)) |loc| { // D62: a shaper device's first module
                    const d = &p.tracks.items[loc.track].devices.items[loc.device];
                    if (d.kind != .shaper) return error.BadValue;
                    d.shape_on = a.on;
                } else return error.NotFound;
            },
            .remove_lane => |a| {
                const loc = p.findLane(a.lane) orelse return error.NotFound;
                _ = p.tracks.items[loc.track].lanes.orderedRemove(loc.lane);
                p.purgeTargets(a.lane);
            },
            .remove_device => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                const t = &p.tracks.items[loc.track];
                _ = t.devices.orderedRemove(loc.device);
                p.purgeTargets(a.device);
                p.removeInstData(t, a.device);
                // Tune: its graph notes go with it
                var ti_: usize = 0;
                while (ti_ < t.tune_notes.items.len) {
                    if (t.tune_notes.items[ti_].device == a.device) _ = t.tune_notes.orderedRemove(ti_) else ti_ += 1;
                }
                // D62: its hosted modules go with it
                var li: usize = 0;
                while (li < t.lanes.items.len) {
                    if (t.lanes.items[li].host == a.device) {
                        const lid = t.lanes.items[li].id;
                        _ = t.lanes.orderedRemove(li);
                        p.purgeTargets(lid);
                    } else li += 1;
                }
            },
            .set_device_bypass => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                p.tracks.items[loc.track].devices.items[loc.device].bypass = a.on;
            },
            .set_eq_band => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                if (a.band >= eq_bands) return error.BadValue;
                if (!validEqBand(a.value)) return error.BadValue;
                p.tracks.items[loc.track].devices.items[loc.device].eq[a.band] = a.value;
            },
            .set_eq_config => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                const d = &p.tracks.items[loc.track].devices.items[loc.device];
                if (d.kind != .eq or !validEqConfig(a.value)) return error.BadValue;
                if (a.value.collide != none and (p.trackIndex(a.value.collide) == null)) return error.NotFound;
                d.eq_cfg = a.value;
            },

            .set_tempo => |a| {
                if (!(a.bpm >= 20 and a.bpm <= 999)) return error.BadValue;
                p.tempo_bpm = a.bpm;
            },
            .set_loop => |a| {
                if (a.start < 0 or a.end < a.start or (a.on and a.end == a.start)) return error.BadValue;
                p.loop_start = a.start;
                p.loop_end = a.end;
                p.loop_on = a.on;
            },
            .set_signature => |a| {
                if (a.beats < 1 or a.beats > 32) return error.BadValue;
                p.beats_per_bar = a.beats;
            },
            .add_locator => |a| {
                if (a.tick < 0) return error.BadValue;
                try p.locators.insert(gpa, p.locatorSlot(a.tick, p.next_id), .{ .id = p.next_id, .tick = a.tick, .name = a.name });
                out.created = p.next_id;
                p.next_id += 1;
            },
            .move_locator => |a| {
                if (a.tick < 0) return error.BadValue;
                const k = p.locatorIndex(a.locator) orelse return error.NotFound;
                var l = p.locators.orderedRemove(k);
                l.tick = a.tick;
                p.locators.insertAssumeCapacity(p.locatorSlot(a.tick, l.id), l);
            },
            .rename_locator => |a| p.locators.items[p.locatorIndex(a.locator) orelse return error.NotFound].name = a.name,
            .remove_locator => |a| _ = p.locators.orderedRemove(p.locatorIndex(a.locator) orelse return error.NotFound),
            .set_track_monitor => |a| (p.findTrack(a.track) orelse return error.NotFound).monitor = a.monitor,
            .add_auto_lane => |a| {
                const ti = p.trackIndex(a.track) orelse return error.NotFound;
                if (!p.paramExists(a.addr)) return error.NotFound;
                for (p.tracks.items) |t| for (t.auto_lanes.items) |l| if (l.addr.eql(a.addr)) return error.BadValue; // one lane per param
                const l: AutoLane = .{ .id = p.next_id, .addr = a.addr };
                try p.tracks.items[ti].auto_lanes.append(gpa, l);
                p.next_id += 1;
                out.created = l.id;
            },
            .set_auto_lane_on => |a| {
                const loc = p.findAutoLane(a.lane) orelse return error.NotFound;
                p.tracks.items[loc.track].auto_lanes.items[loc.index].on = a.on;
            },
            .remove_auto_lane => |a| {
                const loc = p.findAutoLane(a.lane) orelse return error.NotFound;
                const t = &p.tracks.items[loc.track];
                removePointsOf(t, a.lane);
                _ = t.auto_lanes.orderedRemove(loc.index);
            },
            .add_auto_point => |a| {
                const loc = p.findAutoLane(a.lane) orelse return error.NotFound;
                if (!unit(a.value) or !(a.bend >= -1 and a.bend <= 1) or a.tick < 0) return error.BadValue;
                const pt: AutoPoint = .{ .id = p.next_id, .lane = a.lane, .tick = a.tick, .value = a.value, .bend = a.bend };
                try p.tracks.items[loc.track].auto_points.append(gpa, pt);
                p.next_id += 1;
                out.created = pt.id;
            },
            .move_auto_point => |a| {
                const loc = p.findAutoPoint(a.point) orelse return error.NotFound;
                if (!unit(a.value) or a.tick < 0) return error.BadValue;
                const pt = &p.tracks.items[loc.track].auto_points.items[loc.index];
                pt.tick = a.tick;
                pt.value = a.value;
            },
            .set_auto_bend => |a| {
                const loc = p.findAutoPoint(a.point) orelse return error.NotFound;
                if (!(a.bend >= -1 and a.bend <= 1)) return error.BadValue;
                p.tracks.items[loc.track].auto_points.items[loc.index].bend = a.bend;
            },
            .remove_auto_point => |a| {
                const loc = p.findAutoPoint(a.point) orelse return error.NotFound;
                _ = p.tracks.items[loc.track].auto_points.orderedRemove(loc.index);
            },
            .add_modulator => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                const m: Modulator = .{ .id = p.next_id, .kind = a.kind, .name = a.name };
                try t.modulators.append(gpa, m);
                p.next_id += 1;
                out.created = m.id;
            },
            .set_modulator_shape => |a| {
                const loc = p.findModulator(a.modulator) orelse return error.NotFound;
                if (!a.shape.valid()) return error.BadValue;
                const dst = &p.tracks.items[loc.track].modulators.items[loc.index].shape;
                var sh = a.shape;
                curves.settle(&sh);
                dst.* = sh;
            },
            .set_macro_value => |a| {
                const loc = p.findModulator(a.modulator) orelse return error.NotFound;
                const m = &p.tracks.items[loc.track].modulators.items[loc.index];
                if (m.kind != .macro or !unit(a.value)) return error.BadValue;
                m.value = a.value;
            },
            .set_modulator_on => |a| {
                const loc = p.findModulator(a.modulator) orelse return error.NotFound;
                p.tracks.items[loc.track].modulators.items[loc.index].on = a.on;
            },
            .set_modulator_source => |a| {
                const loc = p.findModulator(a.modulator) orelse return error.NotFound;
                if (a.source != none and p.trackIndex(a.source) == null) return error.NotFound;
                if (!(a.smooth_ms >= 0 and a.smooth_ms <= 5000)) return error.BadValue;
                const m = &p.tracks.items[loc.track].modulators.items[loc.index];
                m.source = a.source;
                m.smooth_ms = a.smooth_ms;
            },
            .remove_modulator => |a| {
                const loc = p.findModulator(a.modulator) orelse return error.NotFound;
                _ = p.tracks.items[loc.track].modulators.orderedRemove(loc.index);
                for (p.tracks.items) |*t| {
                    var i: usize = 0;
                    while (i < t.routes.items.len) {
                        if (t.routes.items[i].modulator == a.modulator) _ = t.routes.orderedRemove(i) else i += 1;
                    }
                }
            },
            .add_route => |a| {
                const loc = p.findModulator(a.modulator) orelse return error.NotFound;
                if (!p.paramExists(a.addr)) return error.NotFound;
                if (!(a.depth >= -1 and a.depth <= 1)) return error.BadValue;
                const r: Route = .{ .id = p.next_id, .modulator = a.modulator, .addr = a.addr, .depth = a.depth, .bipolar = a.bipolar };
                try p.tracks.items[loc.track].routes.append(gpa, r);
                p.next_id += 1;
                out.created = r.id;
            },
            .set_route => |a| {
                const loc = p.findRoute(a.route) orelse return error.NotFound;
                if (!(a.depth >= -1 and a.depth <= 1)) return error.BadValue;
                const r = &p.tracks.items[loc.track].routes.items[loc.index];
                r.depth = a.depth;
                r.bipolar = a.bipolar;
            },
            .remove_route => |a| {
                const loc = p.findRoute(a.route) orelse return error.NotFound;
                _ = p.tracks.items[loc.track].routes.orderedRemove(loc.index);
            },
            .set_track_kind, .set_track_mpe, .set_instrument, .add_midi_clip, .move_midi_clip, .trim_midi_clip, .rename_midi_clip, .set_midi_clip_mute, .remove_midi_clip, .add_note, .move_note, .resize_note, .set_note_velocity, .set_note_expression, .set_note_mute, .remove_note => out = try applyMidi(p, gpa, cmd),
            .add_notes, .edit_notes, .remove_notes, .quantize_notes, .legato_notes, .set_track_midi_input => out = try applyM5Midi(p, gpa, cmd),
            .humanize_notes, .glue_notes, .split_notes, .strum_notes, .arpeggiate_notes, .set_note_curve, .set_notes_mute, .transform_notes, .pattern_edit => out = try applyDepth(p, gpa, cmd),
            .set_clip_warp, .set_clip_pitch, .set_clip_beats, .add_warp_marker, .move_warp_marker, .remove_warp_marker => out = try applyStretch(p, gpa, cmd),
            .set_track_role => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                if (t.role == a.role) {} else {
                    if (t.role == .main) return error.BadValue;
                    if (a.role == .main and mainIndex(p) != null) return error.BadValue;
                    const old = t.role;
                    t.role = a.role;
                    if (old != .normal) p.detachMixer(t.id, t.parent); // children up, sends to it gone
                    if (a.role == .ret or a.role == .main) {
                        const tt = p.findTrack(a.track).?;
                        tt.parent = none;
                        tt.sends = @splat(.{});
                    }
                    if (a.role == .main) { // kept last
                        const i = p.trackIndex(a.track).?;
                        const mt = p.tracks.orderedRemove(i);
                        p.tracks.appendAssumeCapacity(mt);
                    }
                }
            },
            .set_track_parent => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                if (a.parent != none) {
                    if (t.role == .ret or t.role == .main or a.parent == a.track) return error.BadValue;
                    const g = p.findTrack(a.parent) orelse return error.NotFound;
                    if (g.role != .group) return error.BadValue;
                    // no cycles: the new parent must not sit inside `track`
                    var up = a.parent;
                    var hops: usize = 0;
                    while (up != none) : (hops += 1) {
                        if (up == a.track or hops > p.tracks.items.len) return error.BadValue;
                        up = (p.findTrack(up) orelse break).parent;
                    }
                }
                p.findTrack(a.track).?.parent = a.parent;
            },
            .set_send => |a| {
                if (!(a.db >= -150 and a.db <= 24)) return error.BadValue;
                const tgt = p.findTrack(a.target) orelse return error.NotFound;
                if (tgt.role != .ret) return error.BadValue;
                const t = p.findTrack(a.track) orelse return error.NotFound;
                if (t.role == .ret or t.role == .main) return error.BadValue;
                var slot: ?*Send = null;
                for (&t.sends) |*sd| if (sd.target == a.target) {
                    slot = sd;
                    break;
                };
                if (slot == null) for (&t.sends) |*sd| if (sd.target == none) {
                    slot = sd;
                    break;
                };
                const sd = slot orelse return error.BadValue; // all send slots in use
                sd.* = .{ .target = a.target, .gain_db = a.db, .pre = a.pre };
            },
            .remove_send => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                for (&t.sends) |*sd| if (sd.target == a.target) {
                    sd.* = .{};
                };
            },
            // ---- M5 FX
            .set_fx_param => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                const d = &p.tracks.items[loc.track].devices.items[loc.device];
                const ss = deviceSpecs(d) orelse return error.BadValue;
                if (a.param >= ss.len or !std.math.isFinite(a.value)) return error.BadValue;
                const before = d.fx[a.param];
                d.fx[a.param] = fx.clampReal(ss[a.param], a.value);
                if (d.kind == .station) station.edited(&d.fx, a.param, before);
            },
            .set_sidechain => |a| {
                const loc = p.findDevice(a.device) orelse return error.NotFound;
                const t = &p.tracks.items[loc.track];
                const d = &t.devices.items[loc.device];
                if (d.kind != .compressor and d.kind != .eq) return error.BadValue;
                if (a.track != none) {
                    if (p.trackIndex(a.track) == null) return error.NotFound;
                    if (a.track == t.id) return error.BadValue;
                }
                d.sidechain = a.track;
            },
            .add_goodizer => |a| out.created = try p.addGoodizer(gpa, a.track, a.index),
            .add_auto_points, .edit_auto_points, .remove_auto_points, .set_auto_shape, .add_loop_takes, .flatten_takes => out = try auto_takes.apply(p, gpa, cmd),
            .add_scene, .remove_scene, .set_scene, .duplicate_scene, .add_session_clip, .set_clip_slot, .set_clip_launch, .set_launch_quant, .capture_session => out = try session.apply(p, gpa, cmd),
            .add_zone, .edit_zone, .remove_zone, .add_pad, .set_pad, .set_pad_param, .remove_pad, .swap_pads, .clear_pad, .specimen_slot => out = try applyInst(p, gpa, cmd),
            .set_track_freeze, .unfreeze_track, .flatten_track, .apply_bounce => out = try render_cmd.apply(p, gpa, cmd),
            .set_compat_proxy => |a| {
                const t = p.findTrack(a.track) orelse return error.NotFound;
                if (a.proxy.media != 0 and p.findMedia(a.proxy.media) == null) return error.NotFound;
                t.compat_proxy = a.proxy;
            },
            .add_fx_layer, .set_fx_layer_cfg, .toggle_track_fx_tag, .add_fx_clip, .set_fx_clip, .split_fx_clip, .duplicate_fx_clip, .remove_fx_clip => out = try fx_layer.apply(p, gpa, cmd),
            .add_tune_note, .set_tune_note, .remove_tune_note, .split_tune_note, .clear_tune_notes => out = try applyTune(p, gpa, cmd),
            .duplicate_clip, .make_clip_unique, .add_playlist, .remove_playlist, .rename_playlist, .rate_playlist, .swap_playlist, .comp_playlist, .set_clip_lane, .set_track_lanes_shown, .add_gain_point, .move_gain_point, .remove_gain_point, .clear_gain_points, .add_transient, .move_transient, .remove_transient => out = try applyLinks(p, gpa, cmd),
            .add_block, .set_block, .set_block_shape, .set_block_on, .split_block, .duplicate_block, .remove_block, .loop_blocks, .blocks_range => out = try blocks.apply(p, gpa, cmd),
            .edit_curve => |a| try curves.applyEdit(p, a),
            .set_station_curve => |a| out = try station_curves.apply(p, gpa, a),
            .set_view_mode => |a| switch (a.target) {
                .global => p.view_mode = a.mode orelse return error.BadValue,
                .track => (p.findTrack(a.id) orelse return error.NotFound).view_mode = a.mode,
                .clip => {
                    const loc = p.findClip(a.id) orelse return error.NotFound;
                    p.tracks.items[loc.track].clips.items[loc.clip].view_mode = a.mode;
                },
            },
        }
        try blocks.normalize(p, gpa); // D192: blocks live with their lane
        try normalizeLinks(p, gpa); // Linked clips + playlists: GC, fan-out, content homes
        p.revision += 1;
        return out;
    }
};

/// Undo/redo (R27 H1): an operations DAG behind the API the snapshot History had (`do` with a
/// coalesce key, `undo`, `redo`). See history/root.zig.
pub const History = @import("history/root.zig").History;

// ---- M4 MIDI ------------------------------------------------------------------------------
// MIDI clips, notes with per-note expression (A13), the instrument slot (A14) and their commands.
// Kept in one block so the integrator can merge it next to other sessions' core additions.

pub const TrackKind = enum { audio, midi };

pub const MidiClip = struct {
    id: Id,
    name: Name = .{},
    color: u32 = 0,
    /// Position and length on the timeline.
    start: Tick,
    length: Tick,
    /// Ticks into the note content that play at `start` (left trim keeps notes in place).
    offset: Tick = 0,
    mute: bool = false,
    /// Linked clips (D69): content key for `Note.clip` (`none` = the clip's own id).
    link: Id = none,
    /// Playlists (D69): alternate playlist (take lane) holding the clip; `none` = main.
    /// Session view (D75): a scene id = the clip sits in that scene's slot (`session.zig`).
    lane: Id = none,
    /// Session view (D75): how the clip launches from its slot.
    launch: session.Launch = .{},
    /// Live's clip loop (content ticks). New MIDI clips loop over their own length (Live).
    loop: ClipLoop = .{},
};

pub const max_bend_st: f32 = 48;

/// One note. `tick` is relative to its clip's content origin (content tick `offset` plays at the
/// clip's `start`). Values are plain data so a note maps 1:1 onto a CRDT map.
pub const Note = struct {
    id: Id,
    clip: Id,
    tick: Tick,
    length: Tick,
    key: u8 = 60,
    /// 0 < velocity ≤ 1 (MIDI 1..127, CLAP 0..1).
    velocity: f32 = 0.8,
    /// Per-note expression, one value per note (A13). Pitch offset in semitones (±48, MPE range).
    bend: f32 = 0,
    /// 0..1 (MPE channel pressure, CLAP pressure).
    pressure: f32 = 0,
    /// 0..1, rest 0.5 (MPE CC74, CLAP brightness).
    timbre: f32 = 0.5,
    /// -1..1 (CC10 on the member channel, CLAP pan).
    pan: f32 = 0,
    mute: bool = false,
    /// MIDI depth: note-off velocity 0..1 (MIDI 0..127, CLAP note-off velocity).
    release: f32 = 0.5,
    /// Live's per-note Chance (MIDI Clip View, Notes box): probability 0..1 the note plays on a
    /// pass. The engine decides per note and pass from a hash of the note id and the pass
    /// position, so realtime and offline renders play the same notes.
    chance: f32 = 1,
    /// Live's Velocity Range (deviation): each pass plays a velocity between `velocity` and
    /// `velocity + vel_range` (-1..1, clamped to 1/127..1), from the same hash.
    vel_range: f32 = 0,
    /// MIDI depth: per-note MPE curves over the note's length; a curve with points replaces the
    /// static `bend` / `pressure` / `timbre` value (docs/ux/midi-depth.md).
    pitch_curve: ExprCurve = .{},
    pressure_curve: ExprCurve = .{},
    slide_curve: ExprCurve = .{},

    pub fn hasExpression(n: *const Note) bool {
        return n.bend != 0 or n.pressure != 0 or n.timbre != 0.5 or n.pan != 0 or n.pitch_curve.n > 0 or n.pressure_curve.n > 0 or n.slide_curve.n > 0;
    }

    pub fn curve(n: *const Note, k: CurveKind) *const ExprCurve {
        return switch (k) {
            .pitch => &n.pitch_curve,
            .pressure => &n.pressure_curve,
            .slide => &n.slide_curve,
        };
    }

    /// The expression of kind `k` at fraction `u` (0..1) of the note: the curve if it has
    /// points, else the static value.
    pub fn exprAt(n: *const Note, k: CurveKind, u: f32) f32 {
        const c = n.curve(k);
        if (c.n > 0) return c.at(k, u);
        return switch (k) {
            .pitch => n.bend,
            .pressure => n.pressure,
            .slide => n.timbre,
        };
    }
};

// ---- M5 FX: command payloads (MCP reads `docs`)
pub const fx_cmd = struct {
    pub const SetFxParam = struct {
        device: Id,
        param: u32,
        value: f32,
        pub const docs = .{ .device = "Device id (compressor, delay, saturator, limiter or multiband).", .param = fx.mcp_doc, .value = "Real value in the param's unit; clamped to its range. Choices: index; toggles: 0/1." };
    };
    pub const SetSidechain = struct {
        device: Id,
        track: Id = none,
        pub const docs = .{ .device = "Compressor or EQ device id (EQ: keys the dynamic bands set to external).", .track = "Track whose post-chain (pre-fader) signal keys the detector; 0 = the compressor's own input." };
    };
    pub const AddGoodizer = struct {
        track: Id,
        index: ?u32 = null,
        pub const docs = .{ .track = "Track id.", .index = "Chain position (default: end). Adds Multiband, Saturator, EQ (air shelf), Limiter and a macro modulator 'Goodizer Amount' (set it with set_macro_value 0..1)." };
    };
};

pub const midi_cmd = struct {
    pub const SetTrackKind = struct { track: Id, kind: TrackKind };
    pub const SetTrackMpe = struct { track: Id, on: bool };
    /// Puts an instrument plugin at chain index 0 (replacing the current one); empty uid removes it.
    pub const SetInstrument = struct {
        track: Id,
        format: PluginFormat = .clap,
        uid: Name = .{},
        name: Name = .{},
        sandbox: bool = false,
        /// D130: the Live device element the plug-in came from (see `PluginRef.origin`).
        origin: Name = .{},
        /// A native instrument (sampler, drums, specimen) instead of a plug-in (`uid` unused).
        kind: DeviceKind = .plugin,
        pub const docs = .{ .kind = "plugin (default) or a native instrument: sampler, drums (16 pads), specimen (Alien Studio synth)." };
    };
    pub const AddMidiClip = struct { track: Id, start: Tick, length: Tick, name: Name = .{}, color: ?u32 = null };
    pub const MoveMidiClip = struct { clip: Id, track: Id, start: Tick };
    pub const TrimMidiClip = struct { clip: Id, start: Tick, length: Tick, offset: Tick };
    pub const RenameMidiClip = struct { clip: Id, name: Name };
    pub const SetMidiClipMute = struct { clip: Id, on: bool };
    pub const RemoveMidiClip = struct { clip: Id };
    pub const AddNote = struct { clip: Id, tick: Tick, length: Tick, key: u8, velocity: f32 = 0.8 };
    pub const MoveNote = struct { note: Id, tick: Tick, key: u8 };
    pub const ResizeNote = struct { note: Id, tick: Tick, length: Tick };
    pub const SetNoteVelocity = struct { note: Id, velocity: f32 };
    pub const SetNoteExpression = struct { note: Id, bend: f32 = 0, pressure: f32 = 0, timbre: f32 = 0.5, pan: f32 = 0 };
    pub const SetNoteMute = struct { note: Id, on: bool };
    pub const RemoveNote = struct { note: Id };
};

/// `a` equals `b` except its id and the fields a move may change (R32 placeholders).
fn sameMoved(comptime T: type, b: *const T, a: *const T) bool {
    var z = a.*;
    z.id = b.id;
    inline for (.{ "start", "lane" }) |f| if (@hasField(T, f)) {
        @field(z, f) = @field(b.*, f);
    };
    if (T == Track) inline for (std.meta.fields(Track)) |f| {
        if (comptime isList(f.type)) {
            @field(z, f.name) = .empty;
        }
    };
    var y = b.*;
    if (T == Track) inline for (std.meta.fields(Track)) |f| {
        if (comptime isList(f.type)) {
            @field(y, f.name) = .empty;
        }
    };
    return std.meta.eql(y, z);
}

fn isList(comptime F: type) bool {
    return @typeInfo(F) == .@"struct" and @hasField(F, "items") and @hasField(F, "capacity");
}

/// Every placeholder of `b` is unchanged in `a` (or deleted), and no new entity in `a` is a copy
/// of one (a duplicate would turn it into a default device / silent clip of this build).
fn foreignKept(b: *const Project, a: *const Project) bool {
    const c = b.compat orelse return true;
    for (b.tracks.items) |*bt| {
        if (c.foreign.contains(bt.id)) if (a.trackIndex(bt.id)) |i| if (!sameMoved(Track, bt, &a.tracks.items[i])) return false;
        inline for (.{ "clips", "devices", "midi_clips" }) |field| for (@field(bt, field).items) |*x| if (c.foreign.contains(x.id)) {
            if (a.findIn(field, x.id)) |l| if (!sameMoved(@TypeOf(x.*), x, &@field(a.tracks.items[l.track], field).items[l.index])) return false;
        };
    }
    for (a.tracks.items) |*at| inline for (.{ "clips", "devices", "midi_clips" }) |field| for (@field(at, field).items) |*y| {
        if (b.findIn(field, y.id) != null) continue;
        for (b.tracks.items) |*bt| for (@field(bt, field).items) |*x| if (c.foreign.contains(x.id) and sameMoved(@TypeOf(x.*), x, y)) return false;
    };
    return true;
}

pub fn findMidiClip(p: *const Project, id: Id) ?Project.ItemLoc {
    return p.findIn("midi_clips", id);
}

pub fn findNote(p: *const Project, id: Id) ?Project.ItemLoc {
    return p.findIn("notes", id);
}

/// The chain index of the track's instrument device, if any.
pub fn instrumentIndex(t: *const Track) ?usize {
    for (t.devices.items, 0..) |d, i| if (d.instrument) return i;
    return null;
}

fn validKey(k: u8) bool {
    return k <= 127;
}

fn removeNotesOf(t: *Track, clip: Id) void {
    var i: usize = 0;
    while (i < t.notes.items.len) {
        if (t.notes.items[i].clip == clip) _ = t.notes.orderedRemove(i) else i += 1;
    }
}

fn applyMidi(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .set_track_kind => |a| (p.findTrack(a.track) orelse return error.NotFound).kind = a.kind,
        .set_track_mpe => |a| (p.findTrack(a.track) orelse return error.NotFound).mpe = a.on,
        .set_instrument => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (instrumentIndex(t)) |i| {
                const old = t.devices.orderedRemove(i);
                p.purgeTargets(old.id);
                p.removeInstData(t, old.id);
            }
            if (a.kind != .plugin) {
                if (!isInstrumentKind(a.kind)) return error.BadValue;
                const d: Device = .{ .id = p.next_id, .kind = a.kind, .instrument = true, .fx = fx.defaults(fxKind(a.kind).?) };
                try t.devices.insert(gpa, 0, d);
                t.kind = .midi;
                p.next_id += 1;
                out.created = d.id;
                if (a.kind == .drums) try addDefaultPads(p, gpa, t, d.id);
                return out;
            }
            if (a.uid.len == 0) return out;
            const d: Device = .{ .id = p.next_id, .kind = .plugin, .instrument = true, .plugin = .{ .format = a.format, .uid = a.uid, .name = a.name, .sandbox = a.sandbox, .origin = a.origin } };
            try t.devices.insert(gpa, 0, d);
            t.kind = .midi;
            p.next_id += 1;
            out.created = d.id;
        },
        .add_midi_clip => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (a.length <= 0 or a.start < 0) return error.BadValue;
            const c: MidiClip = .{ .id = p.next_id, .name = a.name, .color = a.color orelse t.color, .start = a.start, .length = a.length, .loop = .{ .on = true, .start = 0, .end = a.length } };
            try t.midi_clips.append(gpa, c);
            t.kind = .midi;
            p.next_id += 1;
            out.created = c.id;
        },
        .move_midi_clip => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            const dst = p.trackIndex(a.track) orelse return error.NotFound;
            if (a.start < 0) return error.BadValue;
            if (dst == loc.track) {
                p.tracks.items[dst].midi_clips.items[loc.index].start = a.start;
            } else {
                const src = &p.tracks.items[loc.track];
                const d = &p.tracks.items[dst];
                var c = src.midi_clips.items[loc.index];
                c.start = a.start;
                c.lane = none; // playlists are per track
                var n: usize = 0;
                for (src.notes.items) |x| n += @intFromBool(x.clip == a.clip);
                try d.midi_clips.ensureUnusedCapacity(gpa, 1);
                try d.notes.ensureUnusedCapacity(gpa, n);
                _ = src.midi_clips.orderedRemove(loc.index);
                d.midi_clips.appendAssumeCapacity(c);
                var i: usize = 0;
                while (i < src.notes.items.len) {
                    if (src.notes.items[i].clip == a.clip) d.notes.appendAssumeCapacity(src.notes.orderedRemove(i)) else i += 1;
                }
                d.kind = .midi;
            }
        },
        .trim_midi_clip => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            if (a.length <= 0 or a.start < 0 or a.offset < 0) return error.BadValue;
            const c = &p.tracks.items[loc.track].midi_clips.items[loc.index];
            if (c.loop.start == c.offset and a.offset != c.offset) { // see trim_clip
                const whole = c.loop.end == c.offset + c.length;
                c.loop.start = a.offset;
                c.loop.end = if (whole) a.offset + a.length else c.loop.end + (a.offset - c.offset);
            }
            c.start = a.start;
            c.length = a.length;
            c.offset = a.offset;
        },
        .rename_midi_clip => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            p.tracks.items[loc.track].midi_clips.items[loc.index].name = a.name;
        },
        .set_midi_clip_mute => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            p.tracks.items[loc.track].midi_clips.items[loc.index].mute = a.on;
        },
        .remove_midi_clip => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const rc = t.midi_clips.orderedRemove(loc.index);
            dropIfOrphan(p, contentKey(rc.link, rc.id)); // linked: notes stay while instances remain
        },
        .add_note => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            if (a.tick < 0 or a.length <= 0 or !validKey(a.key) or !(a.velocity > 0 and a.velocity <= 1)) return error.BadValue;
            const mc = p.tracks.items[loc.track].midi_clips.items[loc.index];
            const key = contentKey(mc.link, mc.id); // linked clips share their notes
            const n: Note = .{ .id = p.next_id, .clip = key, .tick = a.tick, .length = a.length, .key = a.key, .velocity = a.velocity };
            try p.tracks.items[homeTrack(p, key) orelse loc.track].notes.append(gpa, n);
            p.next_id += 1;
            out.created = n.id;
        },
        .move_note => |a| {
            const loc = findNote(p, a.note) orelse return error.NotFound;
            if (a.tick < 0 or !validKey(a.key)) return error.BadValue;
            const n = &p.tracks.items[loc.track].notes.items[loc.index];
            n.tick = a.tick;
            n.key = a.key;
        },
        .resize_note => |a| {
            const loc = findNote(p, a.note) orelse return error.NotFound;
            if (a.tick < 0 or a.length <= 0) return error.BadValue;
            const n = &p.tracks.items[loc.track].notes.items[loc.index];
            n.tick = a.tick;
            n.length = a.length;
        },
        .set_note_velocity => |a| {
            const loc = findNote(p, a.note) orelse return error.NotFound;
            if (!(a.velocity > 0 and a.velocity <= 1)) return error.BadValue;
            p.tracks.items[loc.track].notes.items[loc.index].velocity = a.velocity;
        },
        .set_note_expression => |a| {
            const loc = findNote(p, a.note) orelse return error.NotFound;
            if (!(a.bend >= -max_bend_st and a.bend <= max_bend_st and Project.unit(a.pressure) and Project.unit(a.timbre) and a.pan >= -1 and a.pan <= 1)) return error.BadValue;
            const n = &p.tracks.items[loc.track].notes.items[loc.index];
            n.bend = a.bend;
            n.pressure = a.pressure;
            n.timbre = a.timbre;
            n.pan = a.pan;
        },
        .set_note_mute => |a| {
            const loc = findNote(p, a.note) orelse return error.NotFound;
            p.tracks.items[loc.track].notes.items[loc.index].mute = a.on;
        },
        .remove_note => |a| {
            const loc = findNote(p, a.note) orelse return error.NotFound;
            _ = p.tracks.items[loc.track].notes.orderedRemove(loc.index);
        },
        else => unreachable,
    }
    return out;
}

// ---- M5 MIDI ------------------------------------------------------------------------------
// Batch note commands (docs/m5/midi2.md): paste/duplicate, multi-note drags, delete, quantise
// and legato each apply as ONE command, so they are one undo step and one shared-session op.
// Payloads are slices: they borrow from the caller (UI frame arena, MCP request JSON) until the
// command is applied; anything that keeps a command longer copies it (`CommandStore`).

pub const max_batch_notes = 1 << 16;

pub const NewNote = struct { tick: Tick, length: Tick, key: u8, velocity: f32 = 0.8 };
pub const NoteEdit = struct {
    note: Id,
    tick: Tick,
    length: Tick,
    key: u8,
    velocity: f32,
    /// MIDI depth: optional per-note fields (null = unchanged).
    release: ?f32 = null,
    bend: ?f32 = null,
    pressure: ?f32 = null,
    timbre: ?f32 = null,
    /// MIDI Clip View: Live's per-note Chance (0..1) and Velocity Range (-1..1).
    chance: ?f32 = null,
    vel_range: ?f32 = null,
};

pub const m5_cmd = struct {
    /// New notes in `clip`; ids are consecutive, `created` = the first.
    pub const AddNotes = struct { clip: Id, notes: []const NewNote };
    /// Absolute position/length/key/velocity per note (all checked before any changes).
    pub const EditNotes = struct { edits: []const NoteEdit };
    pub const RemoveNotes = struct { notes: []const Id };
    /// Move note starts (and with `ends` also note ends) toward the song-time grid by
    /// `strength` (0..1).
    pub const QuantizeNotes = struct { notes: []const Id, grid: Tick, strength: f32 = 1, ends: bool = false, swing: f32 = 0 };
    /// Each note lasts until the next later start among the given notes of its clip (the last
    /// keeps its length).
    pub const LegatoNotes = struct { notes: []const Id };
    /// Live input for the track: a CoreMIDI source by display name (empty = all) and a
    /// channel 1..16 (0 = all).
    pub const SetTrackMidiInput = struct { track: Id, device: Name = .{}, channel: u8 = 0 };
};

/// Owns copies of batch payloads so a command can outlive its caller's buffers (App drags).
pub const CommandStore = struct {
    new: std.ArrayList(NewNote) = .empty,
    auto_new: std.ArrayList(auto_takes.NewAutoPoint) = .empty,
    auto_edits: std.ArrayList(auto_takes.AutoEdit) = .empty,
    spans: std.ArrayList(session.cmd.Span) = .empty,
    edits: std.ArrayList(NoteEdit) = .empty,
    ids: std.ArrayList(Id) = .empty,
    curve: std.ArrayList(CurvePoint) = .empty,

    pub fn deinit(s: *CommandStore, gpa: std.mem.Allocator) void {
        s.curve.deinit(gpa);
        s.new.deinit(gpa);
        s.edits.deinit(gpa);
        s.ids.deinit(gpa);
        s.auto_new.deinit(gpa);
        s.auto_edits.deinit(gpa);
        s.spans.deinit(gpa);
    }

    /// `c` with its slices copied into the store (replacing what it held before).
    pub fn keep(s: *CommandStore, gpa: std.mem.Allocator, c: Command) !Command {
        var out = c;
        switch (out) {
            .add_notes => |*a| a.notes = try copyInto(NewNote, &s.new, gpa, a.notes),
            .edit_notes => |*a| a.edits = try copyInto(NoteEdit, &s.edits, gpa, a.edits),
            .remove_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .quantize_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .legato_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .humanize_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .glue_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .split_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .strum_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .arpeggiate_notes => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .set_notes_mute => |*a| a.notes = try copyInto(Id, &s.ids, gpa, a.notes),
            .set_note_curve => |*a| a.points = try copyInto(CurvePoint, &s.curve, gpa, a.points),
            .add_auto_points => |*a| a.points = try copyInto(auto_takes.NewAutoPoint, &s.auto_new, gpa, a.points),
            .edit_auto_points => |*a| a.edits = try copyInto(auto_takes.AutoEdit, &s.auto_edits, gpa, a.edits),
            .capture_session => |*a| a.spans = try copyInto(session.cmd.Span, &s.spans, gpa, a.spans),
            .remove_auto_points => |*a| a.points = try copyInto(Id, &s.ids, gpa, a.points),
            else => {},
        }
        return out;
    }

    fn copyInto(comptime T: type, l: *std.ArrayList(T), gpa: std.mem.Allocator, src: []const T) ![]const T {
        if (src.ptr == l.items.ptr) return src;
        l.clearRetainingCapacity();
        try l.appendSlice(gpa, src);
        return l.items;
    }
};

fn quantizeTick(t: Tick, origin: Tick, grid: Tick, strength: f32) Tick {
    const abs = t + origin;
    const q = @divFloor(abs + @divFloor(grid, 2), grid) * grid;
    const moved: Tick = @intFromFloat(@round(@as(f64, @floatFromInt(q - abs)) * @as(f64, strength)));
    return abs + moved - origin;
}

/// Like `quantizeTick`, with every second grid step pushed late by `swing` × half a step.
fn quantizeSwing(t: Tick, origin: Tick, grid: Tick, strength: f32, swing: f32) Tick {
    const abs = t + origin;
    const step = @divFloor(abs + @divFloor(grid, 2), grid);
    var q = step * grid;
    if (@mod(step, 2) == 1) q += @intFromFloat(@round(@as(f64, @floatFromInt(grid)) * 0.5 * @as(f64, swing)));
    const moved: Tick = @intFromFloat(@round(@as(f64, @floatFromInt(q - abs)) * @as(f64, strength)));
    return abs + moved - origin;
}

fn applyM5Midi(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .add_notes => |a| {
            const loc = findMidiClip(p, a.clip) orelse return error.NotFound;
            if (a.notes.len == 0 or a.notes.len > max_batch_notes) return error.BadValue;
            for (a.notes) |n| if (n.tick < 0 or n.length <= 0 or !validKey(n.key) or !(n.velocity > 0 and n.velocity <= 1)) return error.BadValue;
            const mc = p.tracks.items[loc.track].midi_clips.items[loc.index];
            const key = contentKey(mc.link, mc.id); // linked clips share their notes
            const t = &p.tracks.items[homeTrack(p, key) orelse loc.track];
            try t.notes.ensureUnusedCapacity(gpa, a.notes.len);
            out.created = p.next_id;
            for (a.notes) |n| {
                t.notes.appendAssumeCapacity(.{ .id = p.next_id, .clip = key, .tick = n.tick, .length = n.length, .key = n.key, .velocity = n.velocity });
                p.next_id += 1;
            }
        },
        .edit_notes => |a| {
            if (a.edits.len == 0 or a.edits.len > max_batch_notes) return error.BadValue;
            for (a.edits) |e| {
                _ = findNote(p, e.note) orelse return error.NotFound;
                if (e.tick < 0 or e.length <= 0 or !validKey(e.key) or !(e.velocity > 0 and e.velocity <= 1)) return error.BadValue;
                if (e.release) |r| if (!Project.unit(r)) return error.BadValue;
                if (e.bend) |b| if (!(b >= -max_bend_st and b <= max_bend_st)) return error.BadValue;
                if (e.pressure) |x| if (!Project.unit(x)) return error.BadValue;
                if (e.timbre) |x| if (!Project.unit(x)) return error.BadValue;
                if (e.chance) |x| if (!Project.unit(x)) return error.BadValue;
                if (e.vel_range) |x| if (!(x >= -1 and x <= 1)) return error.BadValue;
            }
            for (a.edits) |e| {
                const loc = findNote(p, e.note).?;
                const n = &p.tracks.items[loc.track].notes.items[loc.index];
                n.tick = e.tick;
                n.length = e.length;
                n.key = e.key;
                n.velocity = e.velocity;
                if (e.release) |r| n.release = r;
                if (e.bend) |b| n.bend = b;
                if (e.pressure) |x| n.pressure = x;
                if (e.timbre) |x| n.timbre = x;
                if (e.chance) |x| n.chance = x;
                if (e.vel_range) |x| n.vel_range = x;
            }
        },
        .remove_notes => |a| {
            if (a.notes.len == 0 or a.notes.len > max_batch_notes) return error.BadValue;
            for (a.notes) |id| _ = findNote(p, id) orelse return error.NotFound;
            for (a.notes) |id| if (findNote(p, id)) |loc| { // a repeated id is removed once
                _ = p.tracks.items[loc.track].notes.orderedRemove(loc.index);
            };
        },
        .quantize_notes => |a| {
            if (a.notes.len == 0 or a.notes.len > max_batch_notes or a.grid <= 0 or !(a.strength >= 0 and a.strength <= 1) or !(a.swing >= 0 and a.swing <= 1)) return error.BadValue;
            for (a.notes) |id| _ = findNote(p, id) orelse return error.NotFound;
            for (a.notes) |id| {
                const loc = findNote(p, id).?;
                const t = &p.tracks.items[loc.track];
                const n = &t.notes.items[loc.index];
                const cl = contentMidiClip(p, n.clip) orelse continue;
                const c = p.tracks.items[cl.track].midi_clips.items[cl.index];
                const origin = c.start - c.offset; // song tick of content tick 0
                const end = n.tick + n.length;
                const start = @max(0, quantizeSwing(n.tick, origin, a.grid, a.strength, a.swing));
                const new_end = if (a.ends) quantizeTick(end, origin, a.grid, a.strength) else end + (start - n.tick);
                n.tick = start;
                n.length = @max(1, new_end - start);
            }
        },
        .legato_notes => |a| {
            if (a.notes.len == 0 or a.notes.len > max_batch_notes) return error.BadValue;
            for (a.notes) |id| _ = findNote(p, id) orelse return error.NotFound;
            for (a.notes) |id| {
                const loc = findNote(p, id).?;
                const t = &p.tracks.items[loc.track];
                const n = t.notes.items[loc.index];
                var next: ?Tick = null;
                for (a.notes) |o| if (findNote(p, o)) |ol| {
                    const m = p.tracks.items[ol.track].notes.items[ol.index];
                    if (m.clip == n.clip and m.tick > n.tick and (next == null or m.tick < next.?)) next = m.tick;
                };
                if (next) |nx| t.notes.items[loc.index].length = nx - n.tick;
            }
        },
        .set_track_midi_input => |a| {
            const t = p.findTrack(a.track) orelse return error.NotFound;
            if (a.channel > 16) return error.BadValue;
            t.midi_in_device = a.device;
            t.midi_in_channel = a.channel;
        },
        else => unreachable,
    }
    return out;
}

// ---- MIDI depth ---------------------------------------------------------------------------
// docs/ux/midi-depth.md: per-note MPE curves, release velocity, humanise / glue / split / strum /
// arpeggiate, multi-note mute. Batch payloads borrow like the M5 ones (CommandStore copies).

pub const CurveKind = enum { pitch, pressure, slide };
pub const max_curve_points = 8;

/// A point as commands carry it: `t` = fraction of the note (0..1), `v` in the kind's unit
/// (pitch semitones −48..48, pressure and slide 0..1).
pub const CurvePoint = struct { t: f32, v: f32 };

/// Per-note expression curve, packed (4 bytes a point) so notes stay small for undo snapshots;
/// linear between points, flat before the first and after the last.
pub const ExprCurve = struct {
    n: u8 = 0,
    pts: [max_curve_points]Packed = @splat(.{}),

    pub const Packed = struct { t: u16 = 0, v: u16 = 0 };

    fn range(k: CurveKind) [2]f32 {
        return switch (k) {
            .pitch => .{ -max_bend_st, max_bend_st },
            .pressure, .slide => .{ 0, 1 },
        };
    }
    pub fn pack(k: CurveKind, pts: []const CurvePoint) ExprCurve {
        var c: ExprCurve = .{ .n = @intCast(@min(pts.len, max_curve_points)) };
        const r = range(k);
        for (pts[0..c.n], 0..) |pt, i| c.pts[i] = .{
            .t = @intFromFloat(@round(std.math.clamp(pt.t, 0, 1) * 65535)),
            .v = @intFromFloat(@round((std.math.clamp(pt.v, r[0], r[1]) - r[0]) / (r[1] - r[0]) * 65535)),
        };
        return c;
    }
    pub fn point(c: *const ExprCurve, k: CurveKind, i: usize) CurvePoint {
        const r = range(k);
        return .{ .t = @as(f32, @floatFromInt(c.pts[i].t)) / 65535, .v = r[0] + (r[1] - r[0]) * @as(f32, @floatFromInt(c.pts[i].v)) / 65535 };
    }
    pub fn at(c: *const ExprCurve, k: CurveKind, u: f32) f32 {
        if (c.n == 0) return 0;
        var prev = c.point(k, 0);
        if (u <= prev.t) return prev.v;
        for (1..c.n) |i| {
            const q = c.point(k, i);
            if (u <= q.t) {
                const span = q.t - prev.t;
                return if (span <= 0) q.v else prev.v + (q.v - prev.v) * (u - prev.t) / span;
            }
            prev = q;
        }
        return prev.v;
    }

    // project file: only the used points, as [[t, v], …] (raw u16)
    pub fn jsonStringify(c: ExprCurve, jws: anytype) !void {
        try jws.beginArray();
        for (c.pts[0..c.n]) |pt| try jws.write([2]u16{ pt.t, pt.v });
        try jws.endArray();
    }
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ExprCurve {
        const raw = try std.json.innerParse([]const [2]u16, allocator, source, options);
        return fromRaw(raw);
    }
    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !ExprCurve {
        const raw = try std.json.innerParseFromValue([]const [2]u16, allocator, source, options);
        return fromRaw(raw);
    }
    fn fromRaw(raw: []const [2]u16) ExprCurve {
        var c: ExprCurve = .{ .n = @intCast(@min(raw.len, max_curve_points)) };
        var last: u16 = 0;
        for (raw[0..c.n], 0..) |x, i| {
            const t = @max(last, x[0]); // keep t non-decreasing
            c.pts[i] = .{ .t = t, .v = x[1] };
            last = t;
        }
        return c;
    }
};

pub const ArpStyle = enum { up, down, up_down, played };

pub const depth_cmd = struct {
    /// Random timing (± `timing` ticks) and velocity (± `velocity`) offsets, seeded per note id so
    /// every peer and every replay gets the same result.
    pub const HumanizeNotes = struct {
        notes: []const Id,
        timing: Tick = 0,
        velocity: f32 = 0,
        seed: u64 = 1,
        pub const docs = .{ .timing = "Max timing offset in ticks (705600 per quarter), >= 0.", .velocity = "Max velocity offset 0..1.", .seed = "Same seed + same notes = same result." };
    };
    /// Same-key notes of the same clip that touch or overlap become one note (the earliest keeps
    /// its id and fields).
    pub const GlueNotes = struct { notes: []const Id };
    /// Split notes at content tick `at` (the notes it crosses), or chop every note into pieces of
    /// `every` ticks from its start. Exactly one of the two.
    pub const SplitNotes = struct {
        notes: []const Id,
        at: Tick = -1,
        every: Tick = 0,
        pub const docs = .{ .at = "Content tick to split at (notes crossing it), or -1.", .every = "Chop each note into pieces of this many ticks, or 0." };
    };
    /// Chords (notes of a clip starting together) spread: the i-th key (low to high, or high to
    /// low with `down`) starts i × `step` later; ends stay.
    pub const StrumNotes = struct { notes: []const Id, step: Tick, down: bool = false };
    /// Each chord becomes a run over its length: one note every `rate` ticks, keys in `style`
    /// order, lasting `gate` × rate. The chord notes are replaced (`created` = first new id).
    pub const ArpeggiateNotes = struct { notes: []const Id, rate: Tick, style: ArpStyle = .up, gate: f32 = 1 };
    /// Replace a note's MPE curve (≤ 8 points, t ascending 0..1; no points clears it).
    pub const SetNoteCurve = struct { note: Id, kind: CurveKind, points: []const CurvePoint = &.{} };
    pub const SetNotesMute = struct { notes: []const Id, on: bool };
    /// D93 quick actions on a selection (per clip): reverse in time, double / halve the timing
    /// (around the earliest note), random velocity (seeded per note id), invert the pitches.
    pub const TransformNotes = struct {
        notes: []const Id,
        op: NoteOp,
        amount: f32 = 1,
        seed: u64 = 1,
        pub const docs = .{ .op = "reverse, double, halve, rand_velocity or invert.", .amount = "rand_velocity: spread 0..1 (1 = up to ±0.5).", .seed = "Same seed + same notes = same result." };
    };
    /// D93 drum-pattern edits on one clip's window, in steps of `step` ticks: rotate the whole
    /// pattern (wraps), shift one row (`key`, wraps), fill a row every `every` steps, a seeded
    /// variation (drops / ghost notes / velocity), or clear a row.
    pub const PatternEdit = struct {
        clip: Id,
        op: PatternOp,
        step: Tick,
        steps: i32 = 1,
        key: u8 = 36,
        every: u8 = 4,
        velocity: f32 = 0.8,
        amount: f32 = 0.3,
        seed: u64 = 1,
        pub const docs = .{ .op = "rotate, shift_row, fill_row, variation or clear_row.", .step = "Step length in ticks (a 1/16 is 176400).", .steps = "rotate / shift_row: steps to move (negative = left).", .key = "The row (shift_row, fill_row, clear_row).", .every = "fill_row: one note every N steps.", .amount = "variation: 0..1." };
    };
};

pub const NoteOp = enum { reverse, double, halve, rand_velocity, invert };
pub const PatternOp = enum { rotate, shift_row, fill_row, variation, clear_row };

/// The notes of MIDI clip `clip` inside its window (content ticks), as ids (home track).
fn windowNotes(gpa: std.mem.Allocator, p: *const Project, clip: Id, key: ?u8) ApplyError!struct { ids: []Id, t0: Tick, len: Tick, ckey: Id, track: usize } {
    const loc = findMidiClip(p, clip) orelse return error.NotFound;
    const mc = p.tracks.items[loc.track].midi_clips.items[loc.index];
    const ck = contentKey(mc.link, mc.id);
    const ti = homeTrack(p, ck) orelse loc.track;
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    for (p.tracks.items[ti].notes.items) |n| {
        if (n.clip != ck or n.tick < mc.offset or n.tick >= mc.offset + mc.length) continue;
        if (key) |k| if (n.key != k) continue;
        try out.append(gpa, n.id);
    }
    return .{ .ids = try out.toOwnedSlice(gpa), .t0 = mc.offset, .len = mc.length, .ckey = ck, .track = ti };
}

fn checkIds(p: *const Project, ids: []const Id) ApplyError!void {
    if (ids.len == 0 or ids.len > max_batch_notes) return error.BadValue;
    for (ids) |id| _ = findNote(p, id) orelse return error.NotFound;
}

fn noteRef(p: *Project, id: Id) *Note {
    const loc = findNote(p, id).?;
    return &p.tracks.items[loc.track].notes.items[loc.index];
}

fn removeNoteId(p: *Project, id: Id) void {
    if (findNote(p, id)) |loc| _ = p.tracks.items[loc.track].notes.orderedRemove(loc.index);
}

/// A copy of `src` as a new note (new id) on the track that holds `src`.
fn addLike(p: *Project, gpa: std.mem.Allocator, src_id: Id, n: Note) ApplyError!Id {
    const loc = findNote(p, src_id) orelse return error.NotFound;
    var c = n;
    c.id = p.next_id;
    try p.tracks.items[loc.track].notes.append(gpa, c);
    p.next_id += 1;
    return c.id;
}

/// The given notes grouped into chords: same clip content and same start (ids sorted by key).
fn chords(gpa: std.mem.Allocator, p: *const Project, ids: []const Id) ApplyError![]std.ArrayList(Id) {
    var out: std.ArrayList(std.ArrayList(Id)) = .empty;
    errdefer {
        for (out.items) |*g| g.deinit(gpa);
        out.deinit(gpa);
    }
    for (ids) |id| {
        const loc = findNote(p, id).?;
        const n = p.tracks.items[loc.track].notes.items[loc.index];
        var found: ?*std.ArrayList(Id) = null;
        for (out.items) |*g| {
            const fl = findNote(p, g.items[0]).?;
            const f = p.tracks.items[fl.track].notes.items[fl.index];
            if (f.clip == n.clip and f.tick == n.tick) found = g;
        }
        var already = false;
        if (found) |g| {
            for (g.items) |x| already = already or x == id;
            if (!already) try g.append(gpa, id);
        } else {
            var g: std.ArrayList(Id) = .empty;
            try g.append(gpa, id);
            try out.append(gpa, g);
        }
    }
    for (out.items) |*g| std.mem.sort(Id, g.items, p, struct {
        fn lt(pp: *const Project, a: Id, b: Id) bool {
            const na = findNote(pp, a).?;
            const nb = findNote(pp, b).?;
            const ka = pp.tracks.items[na.track].notes.items[na.index].key;
            const kb = pp.tracks.items[nb.track].notes.items[nb.index].key;
            return if (ka != kb) ka < kb else a < b;
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

fn freeChords(gpa: std.mem.Allocator, cs: []std.ArrayList(Id)) void {
    for (cs) |*g| g.deinit(gpa);
    gpa.free(cs);
}

fn applyDepth(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .humanize_notes => |a| {
            try checkIds(p, a.notes);
            if (a.timing < 0 or !(a.velocity >= 0 and a.velocity <= 1)) return error.BadValue;
            for (a.notes) |id| {
                const n = noteRef(p, id);
                var prng = std.Random.DefaultPrng.init(a.seed ^ (id *% 0x9E3779B97F4A7C15));
                const r = prng.random();
                const dt: Tick = @intFromFloat(@round((r.float(f64) * 2 - 1) * @as(f64, @floatFromInt(a.timing))));
                const dv = (r.float(f32) * 2 - 1) * a.velocity;
                n.tick = @max(0, n.tick + dt);
                n.velocity = std.math.clamp(@round((n.velocity + dv) * 127) / 127, 1.0 / 127.0, 1);
            }
        },
        .glue_notes => |a| {
            try checkIds(p, a.notes);
            // repeatedly merge the earliest pair that touches
            var ids: std.ArrayList(Id) = .empty;
            defer ids.deinit(gpa);
            for (a.notes) |id| {
                var dup = false;
                for (ids.items) |x| dup = dup or x == id;
                if (!dup) try ids.append(gpa, id);
            }
            std.mem.sort(Id, ids.items, p, struct {
                fn lt(pp: *const Project, x: Id, y: Id) bool {
                    const a_ = findNote(pp, x).?;
                    const b_ = findNote(pp, y).?;
                    const na = pp.tracks.items[a_.track].notes.items[a_.index];
                    const nb = pp.tracks.items[b_.track].notes.items[b_.index];
                    return if (na.tick != nb.tick) na.tick < nb.tick else x < y;
                }
            }.lt);
            var i: usize = 0;
            while (i < ids.items.len) : (i += 1) {
                const keep = findNote(p, ids.items[i]) orelse continue;
                var j = i + 1;
                while (j < ids.items.len) {
                    const kn = p.tracks.items[keep.track].notes.items[(findNote(p, ids.items[i]).?).index];
                    const ol = findNote(p, ids.items[j]) orelse {
                        j += 1;
                        continue;
                    };
                    const o = p.tracks.items[ol.track].notes.items[ol.index];
                    if (o.clip == kn.clip and o.key == kn.key and o.tick <= kn.tick + kn.length) {
                        const k = noteRef(p, ids.items[i]);
                        k.length = @max(k.tick + k.length, o.tick + o.length) - k.tick;
                        removeNoteId(p, ids.items[j]);
                        _ = ids.orderedRemove(j);
                    } else j += 1;
                }
            }
        },
        .split_notes => |a| {
            try checkIds(p, a.notes);
            if ((a.at >= 0) == (a.every > 0)) return error.BadValue;
            for (a.notes) |id| {
                const n = (noteRef(p, id)).*;
                if (a.every > 0) {
                    if (n.length <= a.every) continue;
                    noteRef(p, id).length = a.every;
                    var t = n.tick + a.every;
                    while (t < n.tick + n.length) : (t += a.every) {
                        var piece = n;
                        piece.tick = t;
                        piece.length = @min(a.every, n.tick + n.length - t);
                        const nid = try addLike(p, gpa, id, piece);
                        if (out.created == none) out.created = nid;
                    }
                } else if (a.at > n.tick and a.at < n.tick + n.length) {
                    noteRef(p, id).length = a.at - n.tick;
                    var tail = n;
                    tail.tick = a.at;
                    tail.length = n.tick + n.length - a.at;
                    const nid = try addLike(p, gpa, id, tail);
                    if (out.created == none) out.created = nid;
                }
            }
        },
        .strum_notes => |a| {
            try checkIds(p, a.notes);
            if (a.step < 0) return error.BadValue;
            const cs = try chords(gpa, p, a.notes);
            defer freeChords(gpa, cs);
            for (cs) |g| for (g.items, 0..) |id, i| {
                const k = if (a.down) g.items.len - 1 - i else i;
                const n = noteRef(p, id);
                const d = @min(@as(Tick, @intCast(k)) * a.step, n.length - 1);
                n.tick += d;
                n.length -= d;
            };
        },
        .arpeggiate_notes => |a| {
            try checkIds(p, a.notes);
            if (a.rate <= 0 or !(a.gate > 0 and a.gate <= 1)) return error.BadValue;
            const cs = try chords(gpa, p, a.notes);
            defer freeChords(gpa, cs);
            for (cs) |g| {
                if (g.items.len < 2) continue;
                // the chord's span and its notes (low to high), then the order to play them in
                var notes: [128]Note = undefined;
                const m = @min(g.items.len, notes.len);
                var end: Tick = 0;
                for (g.items[0..m], 0..) |id, i| {
                    notes[i] = noteRef(p, id).*;
                    end = @max(end, notes[i].tick + notes[i].length);
                }
                if (a.style == .played) std.mem.sort(Note, notes[0..m], {}, struct {
                    fn lt(_: void, x: Note, y: Note) bool {
                        return x.id < y.id;
                    }
                }.lt);
                var order: [256]u8 = undefined;
                var olen: usize = 0;
                switch (a.style) {
                    .up, .played => for (0..m) |i| {
                        order[olen] = @intCast(i);
                        olen += 1;
                    },
                    .down => for (0..m) |i| {
                        order[olen] = @intCast(m - 1 - i);
                        olen += 1;
                    },
                    .up_down => {
                        for (0..m) |i| {
                            order[olen] = @intCast(i);
                            olen += 1;
                        }
                        var i: usize = m - 1;
                        while (i > 1) {
                            i -= 1;
                            order[olen] = @intCast(i);
                            olen += 1;
                        }
                    },
                }
                const start = notes[0].tick;
                const anchor = g.items[0];
                const gl: Tick = @max(1, @as(Tick, @intFromFloat(@round(@as(f64, @floatFromInt(a.rate)) * a.gate))));
                var t = start;
                var step: usize = 0;
                var first_new: Id = none;
                while (t < end) : ({
                    t += a.rate;
                    step += 1;
                }) {
                    var nn = notes[order[step % olen]];
                    nn.tick = t;
                    nn.length = @min(gl, end - t);
                    const nid = try addLike(p, gpa, anchor, nn);
                    if (first_new == none) first_new = nid;
                }
                for (g.items) |id| removeNoteId(p, id);
                if (out.created == none) out.created = first_new;
            }
        },
        .set_note_curve => |a| {
            _ = findNote(p, a.note) orelse return error.NotFound;
            if (a.points.len > max_curve_points) return error.BadValue;
            const r = ExprCurve.range(a.kind);
            var last: f32 = 0;
            for (a.points) |pt| {
                if (!(pt.t >= last and pt.t <= 1 and pt.v >= r[0] and pt.v <= r[1])) return error.BadValue;
                last = pt.t;
            }
            const n = noteRef(p, a.note);
            const c = ExprCurve.pack(a.kind, a.points);
            switch (a.kind) {
                .pitch => n.pitch_curve = c,
                .pressure => n.pressure_curve = c,
                .slide => n.slide_curve = c,
            }
        },
        .set_notes_mute => |a| {
            try checkIds(p, a.notes);
            for (a.notes) |id| noteRef(p, id).mute = a.on;
        },
        .transform_notes => |a| {
            try checkIds(p, a.notes);
            if (!(a.amount >= 0 and a.amount <= 1)) return error.BadValue;
            // per clip content: the span (ticks) and key range of its selected notes
            const Span = struct { clip: Id, t0: Tick, t1: Tick, k0: u8, k1: u8 };
            var spans: std.ArrayList(Span) = .empty;
            defer spans.deinit(gpa);
            for (a.notes) |id| {
                const n = noteRef(p, id).*;
                var found = false;
                for (spans.items) |*sp| if (sp.clip == n.clip) {
                    sp.t0 = @min(sp.t0, n.tick);
                    sp.t1 = @max(sp.t1, n.tick + n.length);
                    sp.k0 = @min(sp.k0, n.key);
                    sp.k1 = @max(sp.k1, n.key);
                    found = true;
                };
                if (!found) try spans.append(gpa, .{ .clip = n.clip, .t0 = n.tick, .t1 = n.tick + n.length, .k0 = n.key, .k1 = n.key });
            }
            var done: std.ArrayList(Id) = .empty; // a repeated id is transformed once
            defer done.deinit(gpa);
            for (a.notes) |id| {
                var seen = false;
                for (done.items) |x| seen = seen or x == id;
                if (seen) continue;
                try done.append(gpa, id);
                const n = noteRef(p, id);
                const sp = for (spans.items) |x| {
                    if (x.clip == n.clip) break x;
                } else unreachable;
                switch (a.op) {
                    .reverse => n.tick = sp.t0 + (sp.t1 - (n.tick + n.length)),
                    .double => {
                        n.tick = sp.t0 + (n.tick - sp.t0) * 2;
                        n.length *= 2;
                    },
                    .halve => {
                        n.tick = sp.t0 + @divTrunc(n.tick - sp.t0, 2);
                        n.length = @max(1, @divTrunc(n.length, 2));
                    },
                    .rand_velocity => {
                        var prng = std.Random.DefaultPrng.init(a.seed ^ (id *% 0xD1B54A32D192ED03));
                        const dv = (prng.random().float(f32) * 2 - 1) * 0.5 * a.amount;
                        n.velocity = std.math.clamp(@round((n.velocity + dv) * 127) / 127, 1.0 / 127.0, 1);
                    },
                    .invert => n.key = @intCast(@as(u16, sp.k0) + sp.k1 - n.key),
                }
            }
        },
        .pattern_edit => |a| {
            if (a.step <= 0 or a.every == 0 or !(a.velocity > 0 and a.velocity <= 1) or !(a.amount >= 0 and a.amount <= 1) or !validKey(a.key)) return error.BadValue;
            const row: ?u8 = switch (a.op) {
                .rotate, .variation => null,
                else => a.key,
            };
            const w = try windowNotes(gpa, p, a.clip, row);
            defer gpa.free(w.ids);
            const nsteps: i64 = @divFloor(w.len + a.step - 1, a.step);
            switch (a.op) {
                .rotate, .shift_row => {
                    if (w.len <= 0) return out;
                    const d: Tick = @as(Tick, a.steps) * a.step;
                    for (w.ids) |id| {
                        const n = noteRef(p, id);
                        n.tick = w.t0 + @mod(n.tick - w.t0 + d, w.len);
                    }
                },
                .clear_row => for (w.ids) |id| removeNoteId(p, id),
                .fill_row => {
                    for (w.ids) |id| removeNoteId(p, id);
                    var s: i64 = 0;
                    while (s < nsteps) : (s += a.every) {
                        const t = &p.tracks.items[w.track];
                        try t.notes.append(gpa, .{ .id = p.next_id, .clip = w.ckey, .tick = w.t0 + s * a.step, .length = a.step, .key = a.key, .velocity = a.velocity });
                        if (out.created == none) out.created = p.next_id;
                        p.next_id += 1;
                    }
                },
                .variation => {
                    // rows that have notes; each note may drop (amount/2) or move its velocity;
                    // each empty step of those rows may get a ghost note (amount/4)
                    var rows: [128]bool = @splat(false);
                    for (w.ids) |id| {
                        const n = noteRef(p, id);
                        rows[n.key] = true;
                        var prng = std.Random.DefaultPrng.init(a.seed ^ (id *% 0x9E3779B97F4A7C15));
                        const r = prng.random();
                        if (r.float(f32) < a.amount * 0.5) {
                            removeNoteId(p, id);
                            continue;
                        }
                        n.velocity = std.math.clamp(@round((n.velocity + (r.float(f32) * 2 - 1) * a.amount * 0.4) * 127) / 127, 1.0 / 127.0, 1);
                    }
                    for (rows, 0..) |on, k| if (on) {
                        var s: i64 = 0;
                        while (s < nsteps) : (s += 1) {
                            const t0 = w.t0 + s * a.step;
                            var used = false;
                            for (p.tracks.items[w.track].notes.items) |n| used = used or (n.clip == w.ckey and n.key == k and n.tick >= t0 and n.tick < t0 + a.step);
                            if (used) continue;
                            var prng = std.Random.DefaultPrng.init(a.seed ^ (@as(u64, @intCast(s)) << 8) ^ k ^ 0x5EED);
                            if (prng.random().float(f32) >= a.amount * 0.25) continue;
                            try p.tracks.items[w.track].notes.append(gpa, .{ .id = p.next_id, .clip = w.ckey, .tick = t0, .length = a.step, .key = @intCast(k), .velocity = 0.35 });
                            if (out.created == none) out.created = p.next_id;
                            p.next_id += 1;
                        }
                    };
                },
            }
        },
        else => unreachable,
    }
    return out;
}

test "D93: transform notes (reverse, double, halve, random velocity, invert) and pattern edits (rotate, shift, fill, variation, clear)" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const q = time.ticks_per_quarter;
    const s16 = @divTrunc(q, 4);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("D"), .kind = .midi } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = 4 * q } })).created;
    const a = (try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = s16, .key = 60 } })).created;
    const b = (try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = q, .length = 2 * s16, .key = 64 } })).created;
    const nt = &p.tracks.items[0].notes;
    const ids = [_]Id{ a, b };
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .reverse } });
    try testing.expectEqual(q + 2 * s16 - s16, nt.items[0].tick); // a ends where b ended
    try testing.expectEqual(@as(Tick, 0), nt.items[1].tick);
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .reverse } });
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .double } });
    try testing.expectEqual(2 * q, nt.items[1].tick);
    try testing.expectEqual(4 * s16, nt.items[1].length);
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .halve } });
    try testing.expectEqual(q, nt.items[1].tick);
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .invert } });
    try testing.expectEqual(@as(u8, 64), nt.items[0].key);
    try testing.expectEqual(@as(u8, 60), nt.items[1].key);
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .rand_velocity, .seed = 9 } });
    const v1 = nt.items[0].velocity;
    _ = try p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .rand_velocity, .seed = 9, .amount = 0 } });
    try testing.expectEqual(v1, nt.items[0].velocity);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .transform_notes = .{ .notes = &ids, .op = .rand_velocity, .amount = 2 } }));
    // pattern: fill row 36 every 4 steps (4 notes in a bar of 16 steps), rotate by 1 step,
    // shift row 36 left, clear it; variation is seeded
    _ = try p.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .fill_row, .step = s16, .key = 36, .every = 4 } });
    var n36: usize = 0;
    for (nt.items) |n| n36 += @intFromBool(n.key == 36);
    try testing.expectEqual(@as(usize, 4), n36);
    _ = try p.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .rotate, .step = s16, .steps = -1 } });
    var wrapped = false;
    for (nt.items) |n| wrapped = wrapped or (n.key == 36 and n.tick == 15 * s16);
    try testing.expect(wrapped);
    _ = try p.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .shift_row, .step = s16, .key = 36, .steps = 1 } });
    for (nt.items) |n| if (n.key == 36) try testing.expect(@mod(n.tick, 4 * s16) == 0);
    var p2 = try p.clone(gpa);
    defer p2.deinit(gpa);
    _ = try p.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .variation, .step = s16, .amount = 0.8, .seed = 4 } });
    _ = try p2.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .variation, .step = s16, .amount = 0.8, .seed = 4 } });
    try testing.expectEqual(p.tracks.items[0].notes.items.len, p2.tracks.items[0].notes.items.len);
    _ = try p.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .clear_row, .step = s16, .key = 36 } });
    for (nt.items) |n| try testing.expect(n.key != 36);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .pattern_edit = .{ .clip = c, .op = .fill_row, .step = 0 } }));
}

test "MIDI depth: humanise is seeded, glue, split + chop, strum, arpeggiate, curves, swing, mute, undo" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const q = time.ticks_per_quarter;
    const t = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("K"), .kind = .midi } }, 0)).created;
    const c = (try h.do(gpa, &p, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = 8 * q } }, 0)).created;
    const first = (try h.do(gpa, &p, .{ .add_notes = .{ .clip = c, .notes = &.{
        .{ .tick = 0, .length = 2 * q, .key = 60 },
        .{ .tick = 0, .length = 2 * q, .key = 64 },
        .{ .tick = 0, .length = 2 * q, .key = 67 },
        .{ .tick = 4 * q, .length = q, .key = 72 },
        .{ .tick = 5 * q, .length = q, .key = 72 },
    } } }, 0)).created;
    const ids = [_]Id{ first, first + 1, first + 2, first + 3, first + 4 };
    const tr = &p.tracks.items[0];
    // humanise twice from the same state with the same seed: same result
    _ = try h.do(gpa, &p, .{ .humanize_notes = .{ .notes = &ids, .timing = q / 16, .velocity = 0.2, .seed = 7 } }, 0);
    const after = try gpa.dupe(Note, tr.notes.items);
    defer gpa.free(after);
    _ = try h.undo(gpa, &p);
    _ = try h.do(gpa, &p, .{ .humanize_notes = .{ .notes = &ids, .timing = q / 16, .velocity = 0.2, .seed = 7 } }, 0);
    try testing.expectEqualSlices(Note, after, p.tracks.items[0].notes.items);
    var moved = false;
    const orig_ticks = [_]Tick{ 0, 0, 0, 4 * q, 5 * q };
    for (after, orig_ticks) |n, ot| moved = moved or n.tick != ot;
    try testing.expect(moved);
    _ = try h.undo(gpa, &p);
    // glue the two touching 72s
    _ = try h.do(gpa, &p, .{ .glue_notes = .{ .notes = &.{ ids[3], ids[4] } } }, 0);
    try testing.expectEqual(@as(usize, 4), p.tracks.items[0].notes.items.len);
    try testing.expectEqual(2 * q, p.tracks.items[0].notes.items[3].length);
    // split it at 5q again, then chop the C into quarters
    const tail = (try h.do(gpa, &p, .{ .split_notes = .{ .notes = &.{ids[3]}, .at = 5 * q } }, 0)).created;
    try testing.expectEqual(5 * q, p.tracks.items[0].notes.items[findNote(&p, tail).?.index].tick);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .split_notes = .{ .notes = &.{ids[0]} } }));
    _ = try h.do(gpa, &p, .{ .split_notes = .{ .notes = &.{ids[0]}, .every = q / 2 } }, 0);
    try testing.expectEqual(@as(usize, 8), p.tracks.items[0].notes.items.len);
    _ = try h.undo(gpa, &p);
    // strum up by 1/16: E starts a 16th late, G two
    _ = try h.do(gpa, &p, .{ .strum_notes = .{ .notes = ids[0..3], .step = q / 4 } }, 0);
    try testing.expectEqual(q / 4, p.tracks.items[0].notes.items[1].tick);
    try testing.expectEqual(q / 2, p.tracks.items[0].notes.items[2].tick);
    try testing.expectEqual(2 * q - q / 2, p.tracks.items[0].notes.items[2].length);
    _ = try h.undo(gpa, &p);
    // arpeggiate the chord up-down at 1/8: C E G E C E G E over two quarters... = 4 notes per q
    const arp = (try h.do(gpa, &p, .{ .arpeggiate_notes = .{ .notes = ids[0..3], .rate = q / 2, .style = .up_down, .gate = 0.5 } }, 0)).created;
    var keys: [4]u8 = undefined;
    var k: usize = 0;
    for (p.tracks.items[0].notes.items) |n| if (n.id >= arp and k < 4) {
        keys[k] = n.key;
        try testing.expectEqual(q / 4, n.length);
        k += 1;
    };
    try testing.expectEqualSlices(u8, &.{ 60, 64, 67, 64 }, &keys);
    try testing.expect(findNote(&p, ids[0]) == null);
    _ = try h.undo(gpa, &p);
    // curves: packed, read back within 1/65535 of the range; release velocity via edit_notes
    _ = try h.do(gpa, &p, .{ .set_note_curve = .{ .note = ids[0], .kind = .pitch, .points = &.{ .{ .t = 0, .v = 0 }, .{ .t = 1, .v = 12 } } } }, 0);
    const n0 = p.tracks.items[0].notes.items[0];
    try testing.expectApproxEqAbs(@as(f32, 6), n0.exprAt(.pitch, 0.5), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.5), n0.exprAt(.slide, 0.5), 1e-6); // static timbre
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_note_curve = .{ .note = ids[0], .kind = .pressure, .points = &.{.{ .t = 0, .v = 2 }} } }));
    _ = try h.do(gpa, &p, .{ .edit_notes = .{ .edits = &.{.{ .note = ids[0], .tick = 0, .length = 2 * q, .key = 60, .velocity = 0.8, .release = 0.25 }} } }, 0);
    try testing.expectEqual(@as(f32, 0.25), p.tracks.items[0].notes.items[0].release);
    // swing: the second 8th of a beat moves late by half a swing step
    _ = try h.do(gpa, &p, .{ .edit_notes = .{ .edits = &.{.{ .note = tail, .tick = 5 * q + q / 2 + 100, .length = q / 4, .key = 72, .velocity = 0.8 }} } }, 0);
    _ = try h.do(gpa, &p, .{ .quantize_notes = .{ .notes = &.{tail}, .grid = q / 2, .swing = 0.5 } }, 0);
    try testing.expectEqual(5 * q + q / 2 + q / 8, p.tracks.items[0].notes.items[findNote(&p, tail).?.index].tick);
    _ = try h.do(gpa, &p, .{ .set_notes_mute = .{ .notes = ids[0..2], .on = true } }, 0);
    try testing.expect(p.tracks.items[0].notes.items[0].mute and p.tracks.items[0].notes.items[1].mute);
    // MIDI CC params are automatable on the track
    _ = try h.do(gpa, &p, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = params.midiCc(1) } } }, 0);
    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}

test "MIDI depth: ExprCurve JSON keeps only used points" {
    const c = ExprCurve.pack(.slide, &.{ .{ .t = 0, .v = 0.25 }, .{ .t = 0.5, .v = 1 } });
    const s = try std.json.Stringify.valueAlloc(testing.allocator, c, .{});
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("[[0,16384],[32768,65535]]", s);
    const back = try std.json.parseFromSlice(ExprCurve, testing.allocator, s, .{});
    defer back.deinit();
    try testing.expectEqualDeep(c, back.value);
}

// ---------------------------------------------------------------- M4 stretch
//
// Clip warping (docs/m4/stretch.md, R13). A warped clip plays its media through a piecewise-
// linear map content tick → source frame given by its warp markers. The clip's `offset` (source
// frame at its left edge) still says where it starts, so move/trim/split code needs no change;
// the content tick at the left edge is the map's inverse at `offset`. Tempo changes move nothing
// in tick space, so warped clips follow the tempo by construction.

/// Live-compatible warp modes (R10 `WarpMode` 0 beats, 1 tones, 2 texture, 3 re-pitch,
/// 4 complex, 6 complex pro). The engine maps them onto dsp.stretch algorithms.
/// `complex_pro_hq` (R26) is 3DAW's own sixth mode: the phase vocoder with a window per band
/// (`dsp.stretch` `.hq`) for sustained harmonic, microtonal and pad material. Live has no such
/// mode: `.als` import never picks it and export writes it as Complex Pro.
pub const WarpMode = enum { beats, tones, texture, repitch, complex, complex_pro, complex_pro_hq };

/// Beats mode slicing (Live's Preserve; `.als` TransientResolution 0 … 6, Transients = 6, the
/// default): at transients, or on a note-value grid in content ticks.
pub const BeatsPreserve = enum(u8) {
    bar,
    half,
    quarter,
    eighth,
    sixteenth,
    thirty_second,
    transients,

    /// Grid step in ticks (null: transients).
    pub fn ticks(b: BeatsPreserve, beats_per_bar: u32) ?Tick {
        const q = time.ticks_per_quarter;
        return switch (b) {
            .bar => q * @as(Tick, @max(1, beats_per_bar)),
            .half => q * 2,
            .quarter => q,
            .eighth => @divExact(q, 2),
            .sixteenth => @divExact(q, 4),
            .thirty_second => @divExact(q, 8),
            .transients => null,
        };
    }
};

/// Beats mode, what a slice does when it runs out before the next one starts (Live's Transient
/// Loop Mode; `.als` TransientLoopMode 0 off, 1 forward, 2 back-and-forth, the default).
pub const TransientLoop = enum(u8) { off, forward, back_forth };

pub const Warp = struct {
    on: bool = false,
    mode: WarpMode = .complex,
    /// Semitones, −48..48.
    transpose: i8 = 0,
    /// Cents, −50..50.
    detune: f32 = 0,
    /// Beats mode (Live's defaults): slice at transients, loop back and forth, no slice fade.
    preserve: BeatsPreserve = .transients,
    transient_loop: TransientLoop = .back_forth,
    /// Transient Envelope, 0–100 (100 = no fade).
    transient_env: f32 = 100,

    /// Frequency factor of transpose + detune.
    pub fn pitchFactor(w: Warp) f64 {
        const st = @as(f64, @floatFromInt(w.transpose)) + @as(f64, w.detune) / 100;
        return std.math.pow(f64, 2, st / 12);
    }
};

pub const WarpMarker = struct {
    id: Id,
    clip: Id,
    /// Source frame (media rate). May be negative (a marker before the sample's first frame).
    frame: i64,
    /// Content tick: musical time from the media's beat 0, independent of the clip's position.
    tick: Tick,
};

pub const max_warp_markers = 4096;

/// The markers of `clip` on track `t`, sorted by tick (caller frees).
pub fn clipMarkers(gpa: std.mem.Allocator, t: *const Track, clip: Id) ![]WarpMarker {
    var out: std.ArrayList(WarpMarker) = .empty;
    errdefer out.deinit(gpa);
    for (t.warp_markers.items) |m| if (m.clip == clip) try out.append(gpa, m);
    std.mem.sort(WarpMarker, out.items, {}, struct {
        fn lt(_: void, a: WarpMarker, b: WarpMarker) bool {
            return a.tick < b.tick;
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// Source frame at content tick `tick` (sorted markers, len ≥ 2; extrapolates the end segments).
pub fn warpFrameAt(m: []const WarpMarker, tick: f64) f64 {
    var i: usize = 0;
    while (i + 2 < m.len and tick >= @as(f64, @floatFromInt(m[i + 1].tick))) i += 1;
    const t0: f64 = @floatFromInt(m[i].tick);
    const t1: f64 = @floatFromInt(m[i + 1].tick);
    const f0: f64 = @floatFromInt(m[i].frame);
    const f1: f64 = @floatFromInt(m[i + 1].frame);
    return f0 + (tick - t0) * (f1 - f0) / (t1 - t0);
}

/// Content tick at source frame `frame` (inverse of `warpFrameAt`).
pub fn warpTickAt(m: []const WarpMarker, frame: f64) f64 {
    var i: usize = 0;
    while (i + 2 < m.len and frame >= @as(f64, @floatFromInt(m[i + 1].frame))) i += 1;
    const t0: f64 = @floatFromInt(m[i].tick);
    const t1: f64 = @floatFromInt(m[i + 1].tick);
    const f0: f64 = @floatFromInt(m[i].frame);
    const f1: f64 = @floatFromInt(m[i + 1].frame);
    return t0 + (frame - f0) * (t1 - t0) / (f1 - f0);
}

pub fn findWarpMarker(p: *const Project, id: Id) ?Project.ItemLoc {
    for (p.tracks.items, 0..) |t, ti| for (t.warp_markers.items, 0..) |x, i| if (x.id == id) return .{ .track = ti, .index = i };
    return null;
}

fn removeMarkersOf(t: *Track, clip: Id) void {
    var i: usize = 0;
    while (i < t.warp_markers.items.len) {
        if (t.warp_markers.items[i].clip == clip) _ = t.warp_markers.orderedRemove(i) else i += 1;
    }
}

/// True if a marker (frame, tick) keeps `clip`'s markers strictly increasing in both
/// (ignoring the marker `skip`).
fn markerFits(t: *const Track, clip: Id, skip: Id, frame: i64, tick: Tick) bool {
    var n: usize = 0;
    for (t.warp_markers.items) |m| {
        if (m.clip != clip or m.id == skip) continue;
        n += 1;
        if (m.tick == tick or m.frame == frame) return false;
        if ((m.tick < tick) != (m.frame < frame)) return false;
    }
    return n < max_warp_markers;
}

fn applyStretch(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .set_clip_warp => |a| {
            const loc = p.findClip(a.clip) orelse return error.NotFound;
            const c = &p.tracks.items[loc.track].clips.items[loc.clip];
            const key = contentKey(c.link, c.id); // linked clips share their markers
            const t = &p.tracks.items[homeTrack(p, key) orelse loc.track];
            if (a.on) {
                var n: usize = 0;
                for (t.warp_markers.items) |m| n += @intFromBool(m.clip == key);
                if (n < 2) {
                    // keep the clip sounding as now: the source at its own speed at this tempo
                    const m = p.findMedia(c.media) orelse return error.NotFound;
                    if (m.frames == 0 or !(m.sample_rate > 0)) return error.BadValue;
                    removeMarkersOf(t, key);
                    const secs = @as(f64, @floatFromInt(m.frames)) / m.sample_rate;
                    const end_tick: Tick = @intFromFloat(@round(secs * p.tempo_bpm / 60 * @as(f64, @floatFromInt(time.ticks_per_quarter))));
                    if (end_tick <= 0) return error.BadValue;
                    try t.warp_markers.ensureUnusedCapacity(gpa, 2);
                    t.warp_markers.appendAssumeCapacity(.{ .id = p.newId(), .clip = key, .frame = 0, .tick = 0 });
                    t.warp_markers.appendAssumeCapacity(.{ .id = p.newId(), .clip = key, .frame = @intCast(m.frames), .tick = end_tick });
                }
            }
            // Live's default: warped audio loops (over the clip as it stands), unwarped does not
            if (a.on and !c.warp.on and !c.loop.on) {
                c.warp.on = true;
                const ms = try contentMarkers(gpa, p, c);
                defer gpa.free(ms);
                const end: i64 = if (ms.len >= 2) @intFromFloat(@round(warpFrameAt(ms, warpTickAt(ms, @floatFromInt(c.offset)) + @as(f64, @floatFromInt(c.length))))) else @as(i64, @intCast(c.offset)) + 1;
                if (end > @as(i64, @intCast(c.offset))) c.loop = .{ .on = true, .start = @intCast(c.offset), .end = end };
            } else if (!a.on and c.warp.on) c.loop.on = false;
            c.warp.on = a.on;
            c.warp.mode = a.mode;
            pushShared(p, c);
        },
        .set_clip_pitch => |a| {
            if (a.transpose < -48 or a.transpose > 48 or !(a.detune >= -50 and a.detune <= 50)) return error.BadValue;
            const loc = p.findClip(a.clip) orelse return error.NotFound;
            const c = &p.tracks.items[loc.track].clips.items[loc.clip];
            c.warp.transpose = a.transpose;
            c.warp.detune = a.detune;
            pushShared(p, c);
        },
        .set_clip_beats => |a| {
            if (!(a.envelope >= 0 and a.envelope <= 100)) return error.BadValue;
            const loc = p.findClip(a.clip) orelse return error.NotFound;
            const c = &p.tracks.items[loc.track].clips.items[loc.clip];
            c.warp.preserve = a.preserve;
            c.warp.transient_loop = a.loop;
            c.warp.transient_env = a.envelope;
            pushShared(p, c);
        },
        .add_warp_marker => |a| {
            const loc = p.findClip(a.clip) orelse return error.NotFound;
            const c = &p.tracks.items[loc.track].clips.items[loc.clip];
            const key = contentKey(c.link, c.id);
            const t = &p.tracks.items[homeTrack(p, key) orelse loc.track];
            if (!markerFits(t, key, none, a.frame, a.tick)) return error.BadValue;
            const id = p.newId();
            try t.warp_markers.append(gpa, .{ .id = id, .clip = key, .frame = a.frame, .tick = a.tick });
            out.created = id;
        },
        .move_warp_marker => |a| {
            const loc = findWarpMarker(p, a.marker) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const m = &t.warp_markers.items[loc.index];
            if (!markerFits(t, m.clip, m.id, a.frame, a.tick)) return error.BadValue;
            m.frame = a.frame;
            m.tick = a.tick;
        },
        .remove_warp_marker => |a| {
            const loc = findWarpMarker(p, a.marker) orelse return error.NotFound;
            _ = p.tracks.items[loc.track].warp_markers.orderedRemove(loc.index);
        },
        else => unreachable,
    }
    return out;
}

test "add_device with an instrument kind on a MIDI track without one becomes its instrument (MCP device_add)" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Rack"), .kind = .midi } })).created;
    _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } });
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .drums } })).created;
    const tr = p.findTrack(t).?;
    try testing.expectEqual(@as(?usize, 0), instrumentIndex(tr)); // first in the chain, flagged
    try testing.expectEqual(d, tr.devices.items[0].id);
    try testing.expect(padAtNote(tr, d, 36) != null);
    // a second instrument kind stays a plain device (one instrument per track); audio tracks too
    _ = try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .sampler } });
    try testing.expectEqual(@as(?usize, 0), instrumentIndex(p.findTrack(t).?));
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Audio") } })).created;
    _ = try p.apply(gpa, .{ .add_device = .{ .track = a, .kind = .drums } });
    try testing.expectEqual(@as(?usize, null), instrumentIndex(p.findTrack(a).?));
}

test "sampler rack: pads map C1 upward, swap and copy move content not notes, clear, undo is one step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-k.wav", 48_000, 1, 1000);
    _ = try p.addMedia(gpa, "media/0002-s.wav", 48_000, 1, 1000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Rack"), .kind = .midi } })).created;
    const d = (try p.apply(gpa, .{ .set_instrument = .{ .track = t, .kind = .drums } })).created;
    const tr = &p.tracks.items[0];
    // the note-to-pad map: 16 pads, pad i plays C1 + i
    for (0..16) |i| try testing.expectEqual(@as(u8, @intCast(i)), tr.pads.items[padAtNote(tr, d, @intCast(36 + i)).?].index);
    try testing.expectEqual(@as(?usize, null), padAtNote(tr, d, 35));
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 1, .pad = 0 } });
    _ = try p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 2, .pad = 1 } });
    _ = try p.apply(gpa, .{ .set_pad = .{ .pad = tr.pads.items[0].id, .name = Name.from("Kick"), .choke = 2 } });
    _ = try p.apply(gpa, .{ .set_pad_param = .{ .pad = tr.pads.items[0].id, .param = fx.pad.tune, .value = 5 } });
    _ = try p.apply(gpa, .{ .set_pad = .{ .pad = tr.pads.items[1].id, .name = Name.from("Snare") } });
    const T = struct {
        fn at(q: *const Project, dev: Id, note: u8) Pad {
            const x = &q.tracks.items[0];
            return x.pads.items[padAtNote(x, dev, note).?];
        }
        fn media(q: *const Project, dev: Id, note: u8) ?MediaId {
            const x = &q.tracks.items[0];
            const idx = x.pads.items[padAtNote(x, dev, note) orelse return null].index;
            for (x.zones.items) |z| if (z.device == dev and z.pad == idx) return z.media;
            return null;
        }
    };
    var h: History = .{};
    defer h.deinit(gpa);
    // swap C1 ↔ C#1: names, params, choke and samples change places, the notes stay
    _ = try h.do(gpa, &p, .{ .swap_pads = .{ .device = d, .a = 36, .b = 37 } }, 0);
    try testing.expectEqualStrings("Snare", T.at(&p, d, 36).name.slice());
    try testing.expectEqualStrings("Kick", T.at(&p, d, 37).name.slice());
    try testing.expectEqual(@as(u8, 2), T.at(&p, d, 37).choke);
    try testing.expectEqual(@as(f32, 5), T.at(&p, d, 37).p[fx.pad.tune]);
    try testing.expectEqual(@as(?MediaId, 2), T.media(&p, d, 36));
    try testing.expectEqual(@as(?MediaId, 1), T.media(&p, d, 37));
    try testing.expectEqual(@as(u8, 36), T.at(&p, d, 36).note);
    // undo: one step back
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqualStrings("Kick", T.at(&p, d, 36).name.slice());
    try testing.expectEqual(@as(?MediaId, 1), T.media(&p, d, 36));
    // copy C1 onto a note without a pad yet (C3 = 60): a pad is made there, C1 keeps its sample
    _ = try h.do(gpa, &p, .{ .swap_pads = .{ .device = d, .a = 36, .b = 60, .copy = true } }, 0);
    try testing.expectEqualStrings("Kick", T.at(&p, d, 60).name.slice());
    try testing.expectEqual(@as(?MediaId, 1), T.media(&p, d, 60));
    try testing.expectEqual(@as(?MediaId, 1), T.media(&p, d, 36));
    try testing.expectEqual(@as(usize, 17), p.tracks.items[0].pads.items.len);
    var zn: usize = 0;
    for (p.tracks.items[0].zones.items) |z| zn += @intFromBool(z.media == 1);
    try testing.expectEqual(@as(usize, 2), zn);
    // copy replaces what the target had
    _ = try p.apply(gpa, .{ .swap_pads = .{ .device = d, .a = 37, .b = 60, .copy = true } });
    try testing.expectEqual(@as(?MediaId, 2), T.media(&p, d, 60));
    // clear: sample, name and params go, the note stays
    _ = try h.do(gpa, &p, .{ .clear_pad = .{ .pad = T.at(&p, d, 36).id } }, 0);
    try testing.expectEqual(@as(?MediaId, null), T.media(&p, d, 36));
    try testing.expectEqual(@as(usize, 0), T.at(&p, d, 36).name.len);
    try testing.expectEqual(@as(f32, 0), T.at(&p, d, 36).p[fx.pad.tune]);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(@as(?MediaId, 1), T.media(&p, d, 36));
    // not a drum rack / a bad note
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .swap_pads = .{ .device = d, .a = 36, .b = 200 } }));
}

test "instruments: removing a track purges lanes aimed at its drum pads (on any track)" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("D"), .kind = .midi } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("X") } })).created;
    _ = (try p.apply(gpa, .{ .set_instrument = .{ .track = t1, .kind = .drums } })).created;
    const pad = p.tracks.items[0].pads.items[0].id;
    _ = try p.apply(gpa, .{ .add_auto_lane = .{ .track = t2, .addr = .{ .owner = pad, .param = fx.pad.gain } } });
    try testing.expectEqual(@as(usize, 1), p.tracks.items[1].auto_lanes.items.len);
    _ = try p.apply(gpa, .{ .remove_track = .{ .track = t1 } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].auto_lanes.items.len);
}

test "M4: midi clips, notes, instrument, move across tracks, undo" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } }, 0)).created;
    const t2 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Bass") } }, 0)).created;
    try testing.expectEqual(TrackKind.midi, p.findTrack(t1).?.kind);
    const inst = (try h.do(gpa, &p, .{ .set_instrument = .{ .track = t1, .format = .clap, .uid = Name.from("com.3daw.test.synth"), .name = Name.from("Synth") } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .add_device = .{ .track = t1, .kind = .eq } }, 0);
    try testing.expectEqual(@as(?usize, 0), instrumentIndex(p.findTrack(t1).?));
    // replacing the instrument keeps it at index 0 and drops lanes aimed at the old one
    _ = try h.do(gpa, &p, .{ .add_auto_lane = .{ .track = t1, .addr = .{ .owner = inst, .param = 3 } } }, 0);
    const inst2 = (try h.do(gpa, &p, .{ .set_instrument = .{ .track = t1, .uid = Name.from("other") } }, 0)).created;
    try testing.expect(inst2 != inst);
    try testing.expectEqual(@as(usize, 2), p.findTrack(t1).?.devices.items.len);
    try testing.expect(p.findTrack(t1).?.devices.items[0].instrument);
    try testing.expectEqual(@as(usize, 0), p.findTrack(t1).?.auto_lanes.items.len);

    const q = time.ticks_per_quarter;
    const c = (try h.do(gpa, &p, .{ .add_midi_clip = .{ .track = t1, .start = 4 * q, .length = 4 * q } }, 0)).created;
    const n1 = (try h.do(gpa, &p, .{ .add_note = .{ .clip = c, .tick = 0, .length = q, .key = 60 } }, 0)).created;
    const n2 = (try h.do(gpa, &p, .{ .add_note = .{ .clip = c, .tick = q, .length = q, .key = 64, .velocity = 1 } }, 0)).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = q, .key = 128 } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = 0, .key = 1 } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_note_velocity = .{ .note = n1, .velocity = 0 } }));
    // a drag = several commands with one coalesce key = one undo step
    _ = try h.do(gpa, &p, .{ .move_note = .{ .note = n1, .tick = q / 2, .key = 62 } }, 77);
    _ = try h.do(gpa, &p, .{ .move_note = .{ .note = n2, .tick = q + q / 2, .key = 66 } }, 77);
    _ = try h.do(gpa, &p, .{ .resize_note = .{ .note = n2, .tick = q, .length = 2 * q } }, 0);
    _ = try h.do(gpa, &p, .{ .set_note_expression = .{ .note = n2, .bend = -2, .pressure = 0.5, .timbre = 0.25, .pan = -0.5 } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_note_expression = .{ .note = n2, .bend = 49 } }));
    const nn = p.tracks.items[0].notes.items[1];
    try testing.expect(nn.hasExpression() and nn.bend == -2 and nn.length == 2 * q);
    // move the clip to the other track: notes follow, track becomes a midi track
    _ = try h.do(gpa, &p, .{ .move_midi_clip = .{ .clip = c, .track = t2, .start = 0 } }, 0);
    try testing.expectEqual(@as(usize, 0), p.findTrack(t1).?.notes.items.len);
    try testing.expectEqual(@as(usize, 2), p.findTrack(t2).?.notes.items.len);
    try testing.expectEqual(TrackKind.midi, p.findTrack(t2).?.kind);
    _ = try h.do(gpa, &p, .{ .trim_midi_clip = .{ .clip = c, .start = q, .length = 3 * q, .offset = q } }, 0);
    _ = try h.do(gpa, &p, .{ .remove_note = .{ .note = n1 } }, 0);
    _ = try h.do(gpa, &p, .{ .remove_midi_clip = .{ .clip = c } }, 0);
    try testing.expectEqual(@as(usize, 0), p.findTrack(t2).?.notes.items.len);
    // undo back through: clip and notes come back, then the drag undoes in one step
    _ = try h.undo(gpa, &p);
    _ = try h.undo(gpa, &p);
    try testing.expectEqual(@as(usize, 2), p.findTrack(t2).?.notes.items.len);
    _ = try h.undo(gpa, &p); // trim
    _ = try h.undo(gpa, &p); // move clip
    _ = try h.undo(gpa, &p); // expression
    _ = try h.undo(gpa, &p); // resize
    _ = try h.undo(gpa, &p); // the coalesced drag
    const back = findNote(&p, n1).?;
    try testing.expectEqual(@as(u8, 60), p.tracks.items[back.track].notes.items[back.index].key);
    try testing.expectEqual(@as(u8, 64), p.tracks.items[back.track].notes.items[1].key);
    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}

test "M4 stretch: warp on keeps the sound, markers stay monotonic, follow their clip" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("b") } })).created;
    _ = try p.addMedia(gpa, "media/x.wav", 48_000, 2, 96_000); // 2 s
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = time.quarters(4) } })).created;
    _ = try h.do(gpa, &p, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .beats } }, 0);
    const ms = try clipMarkers(gpa, &p.tracks.items[0], c);
    defer gpa.free(ms);
    try testing.expectEqual(@as(usize, 2), ms.len);
    // 2 s at 120 bpm = 4 quarters
    try testing.expectEqual(time.quarters(4), ms[1].tick);
    try testing.expectEqual(@as(f64, 48_000), warpFrameAt(ms, @floatFromInt(time.quarters(2))));
    try testing.expectEqual(@as(f64, @floatFromInt(time.quarters(1))), warpTickAt(ms, 24_000));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 100_000, .tick = time.quarters(3) } }));
    const mid = (try p.apply(gpa, .{ .add_warp_marker = .{ .clip = c, .frame = 60_000, .tick = time.quarters(2) } })).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .move_warp_marker = .{ .marker = mid, .frame = 97_000, .tick = time.quarters(2) } }));
    _ = try p.apply(gpa, .{ .move_warp_marker = .{ .marker = mid, .frame = 30_000, .tick = time.quarters(2) } });
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_clip_pitch = .{ .clip = c, .transpose = 49 } }));
    _ = try p.apply(gpa, .{ .set_clip_pitch = .{ .clip = c, .transpose = 12, .detune = -50 } });
    try testing.expectApproxEqAbs(@as(f64, 2 * std.math.pow(f64, 2, -0.5 / 12.0)), p.tracks.items[0].clips.items[0].warp.pitchFactor(), 1e-12);
    _ = try p.apply(gpa, .{ .move_clip = .{ .clip = c, .track = t2, .start = 0 } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].warp_markers.items.len);
    try testing.expectEqual(@as(usize, 3), p.tracks.items[1].warp_markers.items.len);
    var cl = try p.clone(gpa);
    defer cl.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), cl.tracks.items[1].warp_markers.items.len);
    _ = try p.apply(gpa, .{ .remove_warp_marker = .{ .marker = mid } });
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = c } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[1].warp_markers.items.len);
    // undo back to before warp: no markers, warp off
    while (try h.undo(gpa, &p)) {}
    try testing.expect(!p.tracks.items[0].clips.items[0].warp.on);
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].warp_markers.items.len);
}

test "Beats settings: set, validated, undone, kept by copies" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    _ = try p.addMedia(gpa, "media/x.wav", 48_000, 1, 96_000);
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = time.quarters(4) } })).created;
    const w0 = p.tracks.items[0].clips.items[0].warp;
    try testing.expectEqual(BeatsPreserve.transients, w0.preserve);
    try testing.expectEqual(TransientLoop.back_forth, w0.transient_loop);
    try testing.expectEqual(@as(f32, 100), w0.transient_env);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_clip_beats = .{ .clip = c, .envelope = 101 } }));
    _ = try h.do(gpa, &p, .{ .set_clip_beats = .{ .clip = c, .preserve = .sixteenth, .loop = .forward, .envelope = 40 } }, 0);
    const w = p.tracks.items[0].clips.items[0].warp;
    try testing.expectEqual(BeatsPreserve.sixteenth, w.preserve);
    try testing.expectEqual(TransientLoop.forward, w.transient_loop);
    try testing.expectEqual(@as(f32, 40), w.transient_env);
    try testing.expectEqual(@as(?Tick, time.ticks_per_quarter / 4), w.preserve.ticks(4));
    try testing.expectEqual(@as(?Tick, null), BeatsPreserve.transients.ticks(4));
    try testing.expectEqual(@as(?Tick, 3 * time.ticks_per_quarter), BeatsPreserve.bar.ticks(3));
    _ = try h.undo(gpa, &p);
    try testing.expectEqual(w0, p.tracks.items[0].clips.items[0].warp);
}

// ---- Shaper modules (D62) -----------------------------------------------------------------
// ShaperBox-class modules on the one shape engine (`dsp.shaper`). A module is a `Shape` (curve +
// target + params `p`). A shaper device's first module is `Device.shape`; further modules are
// lanes hosted by the device (`Lane.host`), run in series in lane order. The same module kinds
// plug into track lanes and clip-pinned lanes. Param addresses: depth 0, phase 1, `p[i]` at
// `params.shaperParam(i)`, owner = the device (first module) or the hosted lane.

/// Module parameters per shape (`Shape.p`).
pub const module_params = 4;

const time_specs = [_]fx.Spec{
    .{ .name = "Range", .min = 0, .max = 4, .def = 0, .scale = .choice, .choices = &.{ "Linked", "2.5 ms", "10 ms", "20 ms", "Look back" } },
    // "Dry", not "Mix": shapes saved before it existed read 0 = fully shaped, as they sounded
    .{ .name = "Dry", .unit = "%", .min = 0, .max = 1, .def = 0 },
};
/// Time module Range "Look back": the curve is the distance back from now, up to one whole cycle
/// (y 1 = now, 0 = a cycle ago), so it reaches into the cycle before ("Linked" stops at its start).
pub const time_look_back: f32 = 4;
const width_specs = [_]fx.Spec{
    .{ .name = "Max width", .unit = "%", .min = 1, .max = 4, .def = 2 },
    .{ .name = "Output", .unit = "dB", .min = -12, .max = 12, .def = 0 },
};
const drive_specs = [_]fx.Spec{
    .{ .name = "Drive", .unit = "dB", .min = 0, .max = 36, .def = 18 },
    .{ .name = "Curve", .min = 0, .max = 3, .def = 0, .scale = .choice, .choices = &.{ "Soft", "Hard", "Tube", "Fold" } },
    .{ .name = "Output", .unit = "dB", .min = -24, .max = 12, .def = 0 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
};
const crush_specs = [_]fx.Spec{
    .{ .name = "Bits", .unit = "bit", .min = 1, .max = 16, .def = 4 },
    .{ .name = "Downsample", .unit = "x", .min = 1, .max = 64, .def = 8, .scale = .log },
    .{ .name = "Anti-alias", .min = 0, .max = 1, .def = 1, .scale = .toggle },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
};
const liquid_specs = [_]fx.Spec{
    .{ .name = "Mode", .min = 0, .max = 2, .def = 1, .scale = .choice, .choices = &.{ "Chorus", "Flanger", "Phaser" } },
    .{ .name = "Feedback", .unit = "%", .min = -0.95, .max = 0.95, .def = 0.5 },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Spread", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
};
const pitch_specs = [_]fx.Spec{
    .{ .name = "Range", .unit = "st", .min = 1, .max = 24, .def = 12 },
    .{ .name = "Snap", .min = 0, .max = 1, .def = 1, .scale = .toggle },
    .{ .name = "Grain", .unit = "ms", .min = 20, .max = 100, .def = 50, .automatable = false },
    .{ .name = "Mix", .unit = "%", .min = 0, .max = 1, .def = 1 },
};
const noise_specs = [_]fx.Spec{
    .{ .name = "Level", .unit = "dB", .min = -60, .max = 12, .def = -12 },
    .{ .name = "Colour", .unit = "%", .min = 0, .max = 1, .def = 0.5 },
    .{ .name = "Stereo", .unit = "%", .min = 0, .max = 1, .def = 1 },
    .{ .name = "Follow", .unit = "%", .min = 0, .max = 1, .def = 0 },
};

/// The module parameter table of a target (empty for volume / pan / filter).
pub fn moduleSpecs(t: ShapeTarget) []const fx.Spec {
    return switch (t) {
        .volume, .pan, .filter_cutoff => &.{},
        .time => &time_specs,
        .width => &width_specs,
        .drive => &drive_specs,
        .crush => &crush_specs,
        .liquid => &liquid_specs,
        .pitch => &pitch_specs,
        .noise => &noise_specs,
    };
}

pub fn moduleDefaults(t: ShapeTarget) [module_params]f32 {
    var v: [module_params]f32 = @splat(0);
    for (moduleSpecs(t), 0..) |sp, i| v[i] = sp.def;
    return v;
}

/// Curve value at which a module leaves the audio unchanged (its flat default).
pub fn restY(t: ShapeTarget) f32 {
    return switch (t) {
        .volume, .filter_cutoff, .time => 1,
        .pan, .width, .liquid, .pitch => 0.5,
        .drive, .crush, .noise => 0,
    };
}

/// Display name of a module kind ("Shaper: Crush" in ⌘K, lane headers).
pub fn moduleName(t: ShapeTarget) []const u8 {
    return switch (t) {
        .volume => "Volume",
        .pan => "Pan",
        .filter_cutoff => "Filter",
        .time => "Time",
        .width => "Width",
        .drive => "Drive",
        .crush => "Crush",
        .liquid => "Liquid",
        .pitch => "Pitch",
        .noise => "Noise",
    };
}

fn shapeForTarget(t: ShapeTarget) Shape {
    var s: Shape = .{ .target = t, .p = moduleDefaults(t) };
    s.points[0].y = restY(t);
    s.points[1].y = restY(t);
    return s;
}

/// D62: params left all-zero (an MCP caller that did not send `p`) take the target's defaults.
pub fn fillModuleDefaults(s: *Shape) void {
    for (s.p) |v| if (v != 0) return;
    s.p = moduleDefaults(s.target);
}

fn shaperParamExists(s: *const Shape, param: u32) bool {
    if (param <= params.shaper_phase) return true;
    const i = param - params.shaperParam(0);
    const ss = moduleSpecs(s.target);
    return i < ss.len and ss[i].automatable;
}

/// Lane-array position for hosted module `index` of `device` on track `t` (null index = last).
fn moduleSlot(t: *const Track, device: Id, index: ?u32) usize {
    var k: u32 = 0;
    var after_last: ?usize = null;
    for (t.lanes.items, 0..) |l, i| if (l.host == device) {
        if (index) |want| if (k == want) return i;
        k += 1;
        after_last = i + 1;
    };
    return after_last orelse t.lanes.items.len;
}

fn applyShaperModule(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .add_shaper_module => |a| {
            const loc = p.findDevice(a.device) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            if (t.devices.items[loc.device].kind != .shaper) return error.BadValue;
            const l: Lane = .{ .id = p.next_id, .host = a.device, .shape = Shape.forTarget(a.target) };
            try t.lanes.insert(gpa, moduleSlot(t, a.device, a.index), l);
            p.next_id += 1;
            out.created = l.id;
        },
        .move_shaper_module => |a| {
            const loc = p.findLane(a.lane) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const l = t.lanes.items[loc.lane];
            if (l.host == none or l.slot != 0) return error.BadValue;
            _ = t.lanes.orderedRemove(loc.lane);
            t.lanes.insertAssumeCapacity(moduleSlot(t, l.host, a.index), l);
        },
        .set_shape_input => |a| {
            const s = try p.shapeOf(a.target);
            if (a.input != none) {
                if (a.input == a.target) return error.BadValue;
                if (!p.isCurveInput(a.input)) return error.BadValue;
            }
            s.input = a.input;
        },
        .set_shape_preset => |a| {
            if (a.preset >= curve_presets.len) return error.BadValue;
            const s = if (p.findModulator(a.target)) |loc| &p.tracks.items[loc.track].modulators.items[loc.index].shape else try p.shapeOf(a.target);
            curve_presets[a.preset].applyTo(s);
        },
        .set_shaper_param => |a| {
            const s = try p.shapeOf(a.target);
            const ss = moduleSpecs(s.target);
            if (a.param >= ss.len or std.math.isNan(a.value)) return error.BadValue;
            s.p[a.param] = fx.clampReal(ss[a.param], a.value);
        },
        else => unreachable,
    }
    return out;
}
// ---- D63 preset curves: a small built-in library by category (gates, pumps, ramps, waves,
// stutters, steps). Applying one keeps the module's kind, params, depth and phase.

pub const CurveCategory = enum { gate, pump, ramp, wave, stutter, step };

pub fn curveCategoryName(c: CurveCategory) []const u8 {
    return switch (c) {
        .gate => "Gates",
        .pump => "Sidechain pumps",
        .ramp => "Ramps",
        .wave => "Waves",
        .stutter => "Stutters (time)",
        .step => "Steps",
    };
}

pub const CurvePreset = struct {
    name: []const u8,
    category: CurveCategory,
    rate: ShapeRate,
    pts: []const ShapePoint,

    pub fn applyTo(c: *const CurvePreset, s: *Shape) void {
        s.rate = c.rate;
        s.src = .drawn;
        s.n = @intCast(c.pts.len);
        for (c.pts, 0..) |pt, i| s.points[i] = pt;
    }
};

fn cpt(x: f32, y: f32, bend: f32) ShapePoint {
    return .{ .x = x, .y = y, .bend = bend };
}

/// A step pattern over one cycle: `levels[i]` held for 1/len of the cycle (vertical steps).
fn steps(comptime levels: []const f32) [2 * levels.len]ShapePoint {
    var o: [2 * levels.len]ShapePoint = undefined;
    const n: f32 = @floatFromInt(levels.len);
    for (levels, 0..) |l, i| {
        o[2 * i] = cpt(@as(f32, @floatFromInt(i)) / n, l, 0);
        o[2 * i + 1] = cpt(@as(f32, @floatFromInt(i + 1)) / n, l, 0);
    }
    return o;
}

/// Time-module repeat of the first 1/k of each cycle (y climbs 0 → 1/k in every slot).
fn repeats(comptime k: usize) [2 * k]ShapePoint {
    var o: [2 * k]ShapePoint = undefined;
    const kf: f32 = @floatFromInt(k);
    for (0..k) |i| {
        o[2 * i] = cpt(@as(f32, @floatFromInt(i)) / kf, 0, 0);
        o[2 * i + 1] = cpt(@as(f32, @floatFromInt(i + 1)) / kf, 1 / kf, 0);
    }
    return o;
}

pub const curve_presets = [_]CurvePreset{
    .{ .name = "Gate 1/2", .category = .gate, .rate = .quarter, .pts = &steps(&.{ 1, 0 }) },
    .{ .name = "Gate offbeat", .category = .gate, .rate = .quarter, .pts = &steps(&.{ 0, 1 }) },
    .{ .name = "Gate short", .category = .gate, .rate = .eighth, .pts = &steps(&.{ 1, 0, 0, 0 }) },
    .{ .name = "Trance gate 3-3-2", .category = .gate, .rate = .half, .pts = &steps(&.{ 1, 1, 0, 1, 1, 0, 1, 0 }) },
    .{ .name = "Gate 16ths", .category = .gate, .rate = .bar_1, .pts = &steps(&.{ 1, 0, 1, 1, 0, 1, 1, 0, 1, 0, 1, 1, 0, 1, 1, 0 }) },
    .{ .name = "Pump", .category = .pump, .rate = .quarter, .pts = &.{ cpt(0, 0, 0), cpt(0.35, 1, -0.6), cpt(1, 1, 0) } },
    .{ .name = "Pump hard", .category = .pump, .rate = .quarter, .pts = &.{ cpt(0, 0, 0), cpt(0.15, 1, -0.8), cpt(1, 1, 0) } },
    .{ .name = "Pump soft", .category = .pump, .rate = .quarter, .pts = &.{ cpt(0, 0.3, 0), cpt(0.6, 1, -0.4), cpt(1, 1, 0) } },
    .{ .name = "Pump half-time", .category = .pump, .rate = .half, .pts = &.{ cpt(0, 0, 0), cpt(0.3, 1, -0.6), cpt(1, 1, 0) } },
    .{ .name = "Ramp up", .category = .ramp, .rate = .bar_1, .pts = &.{ cpt(0, 0, 0), cpt(1, 1, 0) } },
    .{ .name = "Ramp down", .category = .ramp, .rate = .bar_1, .pts = &.{ cpt(0, 1, 0), cpt(1, 0, 0) } },
    .{ .name = "Swell", .category = .ramp, .rate = .bars_2, .pts = &.{ cpt(0, 0, 0), cpt(1, 1, 0.7) } },
    .{ .name = "Decay", .category = .ramp, .rate = .quarter, .pts = &.{ cpt(0, 1, 0), cpt(1, 0, -0.7) } },
    .{ .name = "Triangle", .category = .wave, .rate = .quarter, .pts = &.{ cpt(0, 0, 0), cpt(0.5, 1, 0), cpt(1, 0, 0) } },
    .{ .name = "Sine", .category = .wave, .rate = .quarter, .pts = &.{ cpt(0, 0.5, 0), cpt(0.25, 1, -0.5), cpt(0.5, 0.5, 0.5), cpt(0.75, 0, -0.5), cpt(1, 0.5, 0.5) } },
    .{ .name = "Square", .category = .wave, .rate = .eighth, .pts = &steps(&.{ 1, 0 }) },
    .{ .name = "Saw", .category = .wave, .rate = .eighth, .pts = &.{ cpt(0, 1, 0), cpt(1, 0, 0) } },
    .{ .name = "Stutter 1/2", .category = .stutter, .rate = .quarter, .pts = &.{ cpt(0, 0, 0), cpt(0.5, 0.5, 0), cpt(0.5, 0, 0), cpt(1, 0.5, 0) } },
    .{ .name = "Stutter x4", .category = .stutter, .rate = .half, .pts = &repeats(4) },
    .{ .name = "Stutter x8", .category = .stutter, .rate = .bar_1, .pts = &repeats(8) },
    .{ .name = "Reverse half", .category = .stutter, .rate = .half, .pts = &.{ cpt(0, 1, 0), cpt(1, 0, 0) } },
    .{ .name = "Tape stop", .category = .stutter, .rate = .bar_1, .pts = &.{ cpt(0, 0, 0), cpt(0.5, 0.5, 0), cpt(1, 0.72, -0.6) } },
    .{ .name = "Steps 4 up", .category = .step, .rate = .bar_1, .pts = &steps(&.{ 0.25, 0.5, 0.75, 1 }) },
    .{ .name = "Steps 4 down", .category = .step, .rate = .bar_1, .pts = &steps(&.{ 1, 0.75, 0.5, 0.25 }) },
    .{ .name = "Steps 8 random", .category = .step, .rate = .bar_1, .pts = &steps(&.{ 0.6, 0.1, 0.9, 0.35, 0.75, 0.2, 1, 0.45 }) },
};

/// Index of the preset called `name` (MCP and ⌘K convenience).
pub fn curvePresetIndex(name: []const u8) ?u16 {
    for (curve_presets, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return @intCast(i);
    return null;
}

test "D63 curve presets: every preset makes a valid shape for every kind; command keeps kind and params" {
    for (curve_presets) |c| {
        inline for (@typeInfo(ShapeTarget).@"enum".fields) |f| {
            var s = Shape.forTarget(@enumFromInt(f.value));
            c.applyTo(&s);
            try std.testing.expect(s.valid());
        }
    }
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .shaper } })).created;
    const m = (try p.apply(gpa, .{ .add_shaper_module = .{ .device = d, .target = .crush } })).created;
    _ = try p.apply(gpa, .{ .set_shaper_param = .{ .target = m, .param = 0, .value = 8 } });
    const i = curvePresetIndex("trance gate 3-3-2").?;
    _ = try p.apply(gpa, .{ .set_shape_preset = .{ .target = m, .preset = i } });
    const s = (try p.shapeOf(m)).*;
    try std.testing.expectEqual(ShapeTarget.crush, s.target);
    try std.testing.expectEqual(@as(f32, 8), s.p[0]);
    try std.testing.expectEqual(@as(u8, 16), s.n);
    try std.testing.expectEqual(ShapeRate.half, s.rate);
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shape_preset = .{ .target = m, .preset = curve_presets.len } }));
}
test "D63 curve inputs: lanes, LFOs and automation lanes feed a shape; others are rejected" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .shaper } })).created;
    const lane = (try p.apply(gpa, .{ .add_shaper_lane = .{ .track = t } })).created;
    const lfo = (try p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .lfo } })).created;
    const mac = (try p.apply(gpa, .{ .add_modulator = .{ .track = t, .kind = .macro } })).created;
    const al = (try p.apply(gpa, .{ .add_auto_lane = .{ .track = t, .addr = .{ .owner = t, .param = params.track_gain } } })).created;
    for ([_]Id{ lane, lfo, al }) |src| {
        _ = try p.apply(gpa, .{ .set_shape_input = .{ .target = d, .input = src } });
        try std.testing.expectEqual(src, (try p.shapeOf(d)).input);
    }
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shape_input = .{ .target = d, .input = mac } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shape_input = .{ .target = lane, .input = lane } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shape_input = .{ .target = d, .input = t } }));
    _ = try p.apply(gpa, .{ .set_shape_input = .{ .target = d } });
    try std.testing.expectEqual(none, (try p.shapeOf(d)).input);
}
// ---- end Shaper modules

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
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = eq_bands, .value = .{} } }));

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

test "D62 shaper modules: hosted lanes, order, params, cascades, undo" {
    const gpa = testing.allocator;
    var p = try demo(gpa);
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("A") } }, 0)).created;
    const sh = (try h.do(gpa, &p, .{ .add_device = .{ .track = t1, .kind = .shaper } }, 0)).created;
    const eq = (try h.do(gpa, &p, .{ .add_device = .{ .track = t1, .kind = .eq } }, 0)).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_shaper_module = .{ .device = eq } }));
    const tl = (try h.do(gpa, &p, .{ .add_shaper_lane = .{ .track = t1, .target = .pitch } }, 0)).created;
    const cr = (try h.do(gpa, &p, .{ .add_shaper_module = .{ .device = sh, .target = .crush } }, 0)).created;
    const lq = (try h.do(gpa, &p, .{ .add_shaper_module = .{ .device = sh, .target = .liquid } }, 0)).created;
    const tm = (try h.do(gpa, &p, .{ .add_shaper_module = .{ .device = sh, .target = .time, .index = 0 } }, 0)).created;
    const order = struct {
        fn f(pp: *const Project, dev: Id, buf: []Id) []Id {
            var n: usize = 0;
            for (pp.tracks.items[0].lanes.items) |l| if (l.host == dev) {
                buf[n] = l.id;
                n += 1;
            };
            return buf[0..n];
        }
    }.f;
    var buf: [8]Id = undefined;
    try testing.expectEqualSlices(Id, &.{ tm, cr, lq }, order(&p, sh, &buf));
    _ = try h.do(gpa, &p, .{ .move_shaper_module = .{ .lane = tm, .index = 2 } }, 0);
    try testing.expectEqualSlices(Id, &.{ cr, lq, tm }, order(&p, sh, &buf));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .move_shaper_module = .{ .lane = tl, .index = 0 } }));
    // new modules rest flat with default params
    const crl = p.tracks.items[0].lanes.items[p.findLane(cr).?.lane];
    try testing.expectEqual(moduleDefaults(.crush), crl.shape.p);
    try testing.expectEqual(@as(f32, 0), crl.shape.points[0].y);
    // params: clamped real values; choices round; out-of-table rejected
    _ = try h.do(gpa, &p, .{ .set_shaper_param = .{ .target = cr, .param = 0, .value = 99 } }, 0);
    try testing.expectEqual(@as(f32, 16), (try p.shapeOf(cr)).p[0]);
    _ = try h.do(gpa, &p, .{ .set_shaper_param = .{ .target = lq, .param = 0, .value = 1.6 } }, 0);
    try testing.expectEqual(@as(f32, 2), (try p.shapeOf(lq)).p[0]);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shaper_param = .{ .target = sh, .param = 0, .value = 1 } })); // volume has none
    // set_shape without params fills the target's defaults; bad params are rejected
    var s: Shape = .{ .target = .noise };
    _ = try h.do(gpa, &p, .{ .set_shape = .{ .target = sh, .shape = s } }, 0);
    try testing.expectEqual(moduleDefaults(.noise), p.tracks.items[0].devices.items[0].shape.p);
    s.p = .{ 99, 0, 0, 0 };
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_shape = .{ .target = sh, .shape = s } }));
    // first module on/off rides on set_lane_on
    _ = try h.do(gpa, &p, .{ .set_lane_on = .{ .lane = sh, .on = false } }, 0);
    try testing.expect(!p.tracks.items[0].devices.items[0].shape_on);
    // param addresses: device + hosted modules, not timeline lanes; non-automatable grain
    try testing.expect(p.paramExists(.{ .owner = sh, .param = params.shaperParam(0) }));
    try testing.expect(p.paramExists(.{ .owner = lq, .param = params.shaperParam(3) }));
    try testing.expect(!p.paramExists(.{ .owner = lq, .param = params.shaperParam(4) }));
    try testing.expect(!p.paramExists(.{ .owner = tl, .param = params.shaper_depth }));
    const pt = (try h.do(gpa, &p, .{ .add_shaper_module = .{ .device = sh, .target = .pitch } }, 0)).created;
    try testing.expect(!p.paramExists(.{ .owner = pt, .param = params.shaperParam(2) }));
    // automation on a module dies with it; removing the device removes its modules
    const al = (try h.do(gpa, &p, .{ .add_auto_lane = .{ .track = t1, .addr = .{ .owner = cr, .param = params.shaperParam(0) } } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .remove_lane = .{ .lane = cr } }, 0);
    try testing.expect(p.findAutoLane(al) == null);
    _ = try h.do(gpa, &p, .{ .remove_device = .{ .device = sh } }, 0);
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].lanes.items.len); // the timeline lane
    try testing.expect(p.findLane(lq) == null);
    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}

test "M3: automation lanes, points, modulators, routes, cascades" {
    const gpa = testing.allocator;
    var p = try demo(gpa);
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Synth") } }, 0)).created;
    const t2 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Bus") } }, 0)).created;
    const pl = (try h.do(gpa, &p, .{ .add_plugin = .{ .track = t1, .format = .clap, .uid = Name.from("org.example.synth") } }, 0)).created;
    const eq = (try h.do(gpa, &p, .{ .add_device = .{ .track = t2, .kind = .eq } }, 0)).created;

    // automation on a plugin param and on track gain
    const cutoff: ParamAddr = .{ .owner = pl, .param = 412 };
    const lane = (try h.do(gpa, &p, .{ .add_auto_lane = .{ .track = t1, .addr = cutoff } }, 0)).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_auto_lane = .{ .track = t1, .addr = cutoff } }));
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .add_auto_lane = .{ .track = t1, .addr = .{ .owner = t1, .param = 9 } } }));
    const gain_lane = (try h.do(gpa, &p, .{ .add_auto_lane = .{ .track = t2, .addr = .{ .owner = t2, .param = params.track_gain } } }, 0)).created;
    const pt = (try h.do(gpa, &p, .{ .add_auto_point = .{ .lane = lane, .tick = 0, .value = 0.2 } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .add_auto_point = .{ .lane = lane, .tick = time.bars(1, 4), .value = 0.9, .bend = 0.4 } }, 0);
    _ = try h.do(gpa, &p, .{ .move_auto_point = .{ .point = pt, .tick = time.quarters(1), .value = 0.3 } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .move_auto_point = .{ .point = pt, .tick = 0, .value = 1.5 } }));

    // an LFO on track 2 modulating the plugin on track 1 and an EQ band gain
    const lfo = (try h.do(gpa, &p, .{ .add_modulator = .{ .track = t2, .kind = .lfo, .name = Name.from("LFO 1") } }, 0)).created;
    const r1 = (try h.do(gpa, &p, .{ .add_route = .{ .modulator = lfo, .addr = cutoff, .depth = 0.5 } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = eq, .param = params.eq(2, params.eq_gain) } } }, 0);
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .add_route = .{ .modulator = lfo, .addr = .{ .owner = eq, .param = params.eq(eq_bands, 0) } } }));
    _ = try h.do(gpa, &p, .{ .set_route = .{ .route = r1, .depth = -0.25, .bipolar = false } }, 0);
    const mac = (try h.do(gpa, &p, .{ .add_modulator = .{ .track = t1, .kind = .macro } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .set_macro_value = .{ .modulator = mac, .value = 0.7 } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_macro_value = .{ .modulator = lfo, .value = 0.7 } }));

    // deleting the plugin removes its lane, the lane's points and the route aimed at it (on another track)
    _ = try h.do(gpa, &p, .{ .remove_device = .{ .device = pl } }, 0);
    try testing.expectEqual(@as(?Project.ItemLoc, null), p.findAutoLane(lane));
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].auto_points.items.len);
    try testing.expectEqual(@as(?Project.ItemLoc, null), p.findRoute(r1));
    try testing.expectEqual(@as(usize, 1), p.tracks.items[1].routes.items.len);
    // deleting the modulator removes its remaining routes
    _ = try h.do(gpa, &p, .{ .remove_modulator = .{ .modulator = lfo } }, 0);
    try testing.expectEqual(@as(usize, 0), p.tracks.items[1].routes.items.len);
    try testing.expect(p.findAutoLane(gain_lane) != null);
    // removing a track purges lanes aimed at it
    _ = try h.do(gpa, &p, .{ .remove_track = .{ .track = t2 } }, 0);
    try testing.expectEqual(@as(?Project.ItemLoc, null), p.findAutoLane(gain_lane));

    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}

test "M4 mixer: groups nest without cycles, returns take sends, removal cleans up" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const g1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("G1") } })).created;
    const g2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("G2") } })).created;
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const r = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("R") } })).created;
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_track_parent = .{ .track = a, .parent = g1 } })); // not a group yet
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = g1, .role = .group } });
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = g2, .role = .group } });
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = g2, .parent = g1 } });
    _ = try p.apply(gpa, .{ .set_track_parent = .{ .track = a, .parent = g2 } });
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_track_parent = .{ .track = g1, .parent = g2 } })); // cycle
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_track_parent = .{ .track = r, .parent = g1 } }));
    try std.testing.expectEqual(@as(usize, 2), p.trackDepth(a));
    _ = try p.apply(gpa, .{ .set_send = .{ .track = a, .target = r, .db = -6 } });
    _ = try p.apply(gpa, .{ .set_send = .{ .track = a, .target = r, .db = -3, .pre = true } }); // same slot
    try std.testing.expectEqual(r, p.findTrack(a).?.sends[0].target);
    try std.testing.expectEqual(@as(f32, -3), p.findTrack(a).?.sends[0].gain_db);
    try std.testing.expectEqual(none, p.findTrack(a).?.sends[1].target);
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_send = .{ .track = a, .target = g1, .db = 0 } }));
    // removing the middle group hands its child to the outer group; removing the return clears sends
    _ = try p.apply(gpa, .{ .remove_track = .{ .track = g2 } });
    try std.testing.expectEqual(g1, p.findTrack(a).?.parent);
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .normal } });
    try std.testing.expectEqual(none, p.findTrack(a).?.sends[0].target);
    // clone keeps the mixer fields
    var c = try p.clone(gpa);
    defer c.deinit(gpa);
    try std.testing.expectEqual(TrackRole.group, c.tracks.items[0].role);
}

test "main track: one per project, kept last, cannot be removed, grouped or send" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const m = try ensureMain(&p, gpa);
    try std.testing.expectEqual(m, try ensureMain(&p, gpa));
    const a = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const r = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("R"), .index = 99 } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    try std.testing.expectEqual(a, p.tracks.items[0].id);
    try std.testing.expectEqual(m, p.tracks.items[2].id);
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .remove_track = .{ .track = m } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .move_track = .{ .track = m, .index = 0 } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_track_role = .{ .track = m, .role = .normal } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_track_role = .{ .track = a, .role = .main } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_send = .{ .track = m, .target = r, .db = 0 } }));
    _ = try p.apply(gpa, .{ .move_track = .{ .track = a, .index = 9 } });
    try std.testing.expectEqual(m, p.tracks.items[2].id);
    // devices and gain like any track
    _ = try p.apply(gpa, .{ .add_device = .{ .track = m, .kind = .eq } });
    _ = try p.apply(gpa, .{ .set_track_gain = .{ .track = m, .db = -3 } });
    try std.testing.expectEqual(@as(usize, 1), p.tracks.items[2].devices.items.len);
}

// ---- M5 FX
test "M5 FX: add with defaults, set params (clamped), sidechain, goodizer is one undo step" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t1 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Bass") } }, 0)).created;
    const t2 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Kick") } }, 0)).created;
    const c = (try h.do(gpa, &p, .{ .add_device = .{ .track = t1, .kind = .compressor } }, 0)).created;
    const d = p.tracks.items[0].devices.items[0];
    try testing.expectEqual(@as(f32, -18), d.fx[fx.comp.threshold]);
    _ = try h.do(gpa, &p, .{ .set_fx_param = .{ .device = c, .param = fx.comp.ratio, .value = 1000 } }, 0);
    try testing.expectEqual(@as(f32, 100), p.tracks.items[0].devices.items[0].fx[fx.comp.ratio]);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_fx_param = .{ .device = c, .param = @intCast(fx.specs(.compressor).len), .value = 0 } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_fx_param = .{ .device = c, .param = 0, .value = std.math.nan(f32) } }));
    try testing.expect(p.paramExists(.{ .owner = c, .param = fx.comp.mix }));
    try testing.expect(!p.paramExists(.{ .owner = c, .param = @intCast(fx.specs(.compressor).len) }));
    _ = try h.do(gpa, &p, .{ .set_sidechain = .{ .device = c, .track = t2 } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_sidechain = .{ .device = c, .track = t1 } }));
    _ = try h.do(gpa, &p, .{ .remove_track = .{ .track = t2 } }, 0);
    try testing.expectEqual(none, p.tracks.items[0].devices.items[0].sidechain);
    const n_undo = h.undo_stack.items.len;
    const mac = (try h.do(gpa, &p, .{ .add_goodizer = .{ .track = t1 } }, 0)).created;
    try testing.expectEqual(n_undo + 1, h.undo_stack.items.len);
    const t = &p.tracks.items[0];
    try testing.expectEqual(@as(usize, 5), t.devices.items.len);
    try testing.expectEqual(DeviceKind.multiband, t.devices.items[1].kind);
    try testing.expectEqual(DeviceKind.limiter, t.devices.items[4].kind);
    try testing.expectEqual(@as(usize, 7), t.routes.items.len);
    try testing.expectEqual(mac, t.modulators.items[0].id);
    try testing.expect(try h.undo(gpa, &p));
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].devices.items.len);
}

test "M5 MIDI: batch note commands are one undo step; quantise, legato, validation" {
    const gpa = testing.allocator;
    const q = time.ticks_per_quarter;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("K"), .kind = .midi } }, 0)).created;
    const c = (try h.do(gpa, &p, .{ .add_midi_clip = .{ .track = t, .start = 4 * q, .length = 8 * q } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .trim_midi_clip = .{ .clip = c, .start = 4 * q, .length = 8 * q, .offset = q / 8 } }, 0); // content origin off the grid
    const news = [_]NewNote{
        .{ .tick = q / 8 + q / 10, .length = q / 2, .key = 60 },
        .{ .tick = q / 8 + q + q / 3, .length = q / 4, .key = 64, .velocity = 1 },
        .{ .tick = q / 8 + 3 * q, .length = q / 4, .key = 67 },
    };
    const first = (try h.do(gpa, &p, .{ .add_notes = .{ .clip = c, .notes = &news } }, 0)).created;
    const tr = &p.tracks.items[0];
    try testing.expectEqual(@as(usize, 3), tr.notes.items.len);
    const ids = [_]Id{ first, first + 1, first + 2 };
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_notes = .{ .clip = c, .notes = &.{.{ .tick = 0, .length = q, .key = 200 }} } }));
    try testing.expectError(error.NotFound, p.apply(gpa, .{ .remove_notes = .{ .notes = &.{ first, 999_999 } } }));
    try testing.expectEqual(@as(usize, 3), p.tracks.items[0].notes.items.len); // nothing removed

    // quantise to 1/4 at 100 %: song ticks 4q + q/10 → 4q; 5q + q/3 → 5q; 7q stays
    _ = try h.do(gpa, &p, .{ .quantize_notes = .{ .notes = &ids, .grid = q } }, 0);
    try testing.expectEqual(q / 8, p.tracks.items[0].notes.items[0].tick);
    try testing.expectEqual(q / 8 + q, p.tracks.items[0].notes.items[1].tick);
    try testing.expectEqual(@as(Tick, q / 2), p.tracks.items[0].notes.items[0].length); // length kept
    _ = try h.undo(gpa, &p);
    // 50 %: half way
    _ = try h.do(gpa, &p, .{ .quantize_notes = .{ .notes = &ids, .grid = q, .strength = 0.5 } }, 0);
    try testing.expectEqual(q / 8 + q / 20, p.tracks.items[0].notes.items[0].tick);
    _ = try h.undo(gpa, &p);

    // legato: each lasts until the next start; the last keeps its length
    _ = try h.do(gpa, &p, .{ .legato_notes = .{ .notes = &ids } }, 0);
    try testing.expectEqual(news[1].tick - news[0].tick, p.tracks.items[0].notes.items[0].length);
    try testing.expectEqual(news[2].tick - news[1].tick, p.tracks.items[0].notes.items[1].length);
    try testing.expectEqual(q / 4, p.tracks.items[0].notes.items[2].length);

    // a drag of the whole selection: one edit_notes
    const edits = [_]NoteEdit{
        .{ .note = first, .tick = 0, .length = q, .key = 61, .velocity = 0.5 },
        .{ .note = first + 2, .tick = 2 * q, .length = q, .key = 68, .velocity = 0.25 },
    };
    _ = try h.do(gpa, &p, .{ .edit_notes = .{ .edits = &edits } }, 0);
    try testing.expectEqual(@as(u8, 61), p.tracks.items[0].notes.items[0].key);
    try testing.expectEqual(@as(f32, 0.25), p.tracks.items[0].notes.items[2].velocity);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .edit_notes = .{ .edits = &.{.{ .note = first, .tick = -1, .length = q, .key = 1, .velocity = 1 }} } }));
    _ = try h.do(gpa, &p, .{ .remove_notes = .{ .notes = &ids } }, 0);
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].notes.items.len);
    for (0..4) |_| try testing.expect(try h.undo(gpa, &p)); // remove, edit, legato, add
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].notes.items.len);

    // the store keeps a copy that outlives the caller's buffer
    var st: CommandStore = .{};
    defer st.deinit(gpa);
    var buf = [_]Id{ 1, 2 };
    const kept = try st.keep(gpa, .{ .remove_notes = .{ .notes = &buf } });
    buf[0] = 9;
    try testing.expectEqual(@as(Id, 1), kept.remove_notes.notes[0]);
}

// ---- Reverb
test "Reverb: added to a return track it is send-ready (wet only, mix 100 %); elsewhere defaults" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox") } })).created;
    const r = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Return A") } })).created;
    _ = try p.apply(gpa, .{ .set_track_role = .{ .track = r, .role = .ret } });
    const a = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .reverb } })).created;
    const b = (try p.apply(gpa, .{ .add_device = .{ .track = r, .kind = .reverb } })).created;
    const da = p.tracks.items[p.findDevice(a).?.track].devices.items[p.findDevice(a).?.device];
    const db = p.tracks.items[p.findDevice(b).?.track].devices.items[p.findDevice(b).?.device];
    try testing.expectEqual(@as(f32, 0), da.fx[fx.reverb.wet_only]);
    try testing.expectEqual(@as(f32, 0.25), da.fx[fx.reverb.mix]);
    try testing.expectEqual(@as(f32, 1), db.fx[fx.reverb.wet_only]);
    try testing.expectEqual(@as(f32, 1), db.fx[fx.reverb.mix]);
    // every param is addressable (set_fx_param clamps to the spec)
    _ = try p.apply(gpa, .{ .set_fx_param = .{ .device = a, .param = fx.reverb.space, .value = 99 } });
    try testing.expectEqual(@as(f32, 10), p.tracks.items[0].devices.items[0].fx[fx.reverb.space]);
}

test "EQ v2: 24 bands, dynamic fields, config, external key and collision cleanup" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t1, .kind = .eq } })).created;
    _ = try p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 23, .value = .{ .on = true, .kind = .tilt_shelf, .freq_hz = 900, .gain_db = 3, .place = .side, .dyn = true, .dyn_range_db = 6 } } });
    try testing.expectEqual(EqPlace.side, p.tracks.items[0].devices.items[0].eq[23].place);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 1, .value = .{ .on = true, .dyn_range_db = 40 } } }));
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_eq_config = .{ .device = d, .value = .{ .ana_range_db = 70 } } }));
    _ = try p.apply(gpa, .{ .set_eq_config = .{ .device = d, .value = .{ .phase = .linear, .collide = t2, .out_gain_db = -3 } } });
    _ = try p.apply(gpa, .{ .set_sidechain = .{ .device = d, .track = t2 } });
    try testing.expectEqual(t2, p.tracks.items[0].devices.items[0].sidechain);
    _ = try p.apply(gpa, .{ .remove_track = .{ .track = t2 } });
    try testing.expectEqual(none, p.tracks.items[0].devices.items[0].sidechain);
    try testing.expectEqual(none, p.tracks.items[0].devices.items[0].eq_cfg.collide);
    try testing.expectEqual(EqPhase.linear, p.tracks.items[0].devices.items[0].eq_cfg.phase);
}

// ---- Linked clips + playlists -------------------------------------------------------------
// D69 linked clips, playlists / take lanes and comping; A54 clip gain envelope.
//
// Linked clips. Every clip has a *content key*: `link` if set, else its own id. Notes
// (`Note.clip`), warp markers (`WarpMarker.clip`) and gain breakpoints (`GainPoint.clip`) are
// keyed by it, so clips with the same key play the same content and an edit through any of them
// is an edit of all. A key with a `ClipSource` (the pool, `Project.sources`) is a link group; for
// audio the source also holds the shared scalar fields (media, gain, fades, warp settings), which
// are mirrored onto every instance (`normalizeLinks`) so the engine and UI read clips as before.
// The key of the first linked clip is its own id, so linking never rewrites notes or markers, and
// the key survives the removal of that clip. Instance fields: start, length, offset, name, colour,
// mute, view mode, lane, pinned shaper lanes.
//
// Content lives on one *home* track per key: the track of the instance with the smallest id
// (`normalizeLinks` moves it there after every command; collab's materialize uses the same rule).
//
// Playlists. A track's clips with `lane == none` are the main playlist (the one that plays).
// `Track.playlists` are the alternates; their clips carry the playlist id in `lane`. Live take
// lanes and Pro Tools playlists are the same thing here: alternates shown as lanes under the
// track (`show_lanes`). Comping copies a range of a lane into the main playlist (one command).

pub const ClipSource = struct {
    id: Id,
    kind: TrackKind = .audio,
    /// Pool name (FL pattern name); informational.
    name: Name = .{},
    // shared audio content (mirrored onto every audio instance)
    media: MediaId = 0,
    gain_db: f32 = 0,
    fade_in: Tick = 0,
    fade_out: Tick = 0,
    fade_shape: FadeShape = .equal_power,
    warp: Warp = .{},
};

pub const Playlist = struct {
    id: Id,
    name: Name = .{},
    /// Take rating, 0 = unrated, 1..5 (Pro Tools clip rating scale).
    rating: u8 = 0,
};

/// A54: one breakpoint of a clip's gain envelope. `frame` is a source frame of the clip's media
/// (so the envelope sticks to the audio through trims, tempo changes, warping and linking);
/// `db` is added to the clip's static `gain_db` (the offset). Linear in dB between points; flat
/// outside the first/last point; no points = static gain only.
pub const GainPoint = struct {
    id: Id,
    clip: Id,
    frame: i64,
    db: f32,
};

/// Clip view (Live's transient editing): one user edit of a clip's transients. `frame` is a
/// source frame of the clip's media. `on`: a transient the user inserted; off: the detected
/// transient nearest `frame` (within `transient_snap` frames) is deleted. The engine (Beats
/// slices, transient-anchored modes) and the clip view use `mergeTransients`.
pub const Transient = struct {
    id: Id,
    clip: Id,
    frame: i64,
    on: bool = true,
};

/// A deleted transient hides detected onsets this close (frames; ~10 ms at 48 kHz).
pub const transient_snap: f64 = 480;

/// Detected onsets (sorted frames) with the user's edits applied, sorted, into `out` (first
/// `out.len`). Deleted marks hide detected onsets within `transient_snap`; inserted marks add.
pub fn mergeTransients(detected: []const f64, marks: []const Transient, out: []f64) []f64 {
    var n: usize = 0;
    for (detected) |d| {
        if (n == out.len) break;
        var hidden = false;
        for (marks) |m| if (!m.on and @abs(@as(f64, @floatFromInt(m.frame)) - d) <= transient_snap) {
            hidden = true;
            break;
        };
        if (hidden) continue;
        out[n] = d;
        n += 1;
    }
    for (marks) |m| {
        if (!m.on or n == out.len) continue;
        const f: f64 = @floatFromInt(@max(0, m.frame));
        var i = n;
        while (i > 0 and out[i - 1] > f) : (i -= 1) out[i] = out[i - 1];
        out[i] = f;
        n += 1;
    }
    // drop exact duplicates (an inserted transient on a detected one)
    var k: usize = 0;
    for (out[0..n]) |x| {
        if (k > 0 and out[k - 1] == x) continue;
        out[k] = x;
        k += 1;
    }
    return out[0..k];
}

pub fn findTransient(p: *const Project, id: Id) ?Project.ItemLoc {
    return p.findIn("transients", id);
}

/// Transient edits of audio clip `c` (wherever its content lives), sorted by frame. Caller frees.
pub fn contentTransients(gpa: std.mem.Allocator, p: *const Project, c: *const Clip) ![]Transient {
    var out: std.ArrayList(Transient) = .empty;
    errdefer out.deinit(gpa);
    const key = contentKey(c.link, c.id);
    if (homeTrack(p, key)) |ti| for (p.tracks.items[ti].transients.items) |m| if (m.clip == key) try out.append(gpa, m);
    std.mem.sort(Transient, out.items, {}, struct {
        fn lt(_: void, a: Transient, b: Transient) bool {
            return a.frame < b.frame or (a.frame == b.frame and a.id < b.id);
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

pub const gain_point_min_db: f32 = -144;
pub const gain_point_max_db: f32 = 36;

pub const link_cmd = struct {
    pub const DuplicateClip = struct {
        clip: Id,
        start: Tick,
        track: Id = none,
        linked: bool = true,
        pub const docs = .{ .clip = "Audio or MIDI clip id.", .start = "Timeline position of the new clip (ticks).", .track = "Destination track (0 = same track).", .linked = "true: a linked instance sharing notes/warp/fades/gain with the original (edit one, edit all); false: an independent copy." };
    };
    pub const MakeClipUnique = struct {
        clip: Id,
        pub const docs = .{ .clip = "Linked audio or MIDI clip: gets its own copy of the shared content and leaves its link group." };
    };
    pub const AddPlaylist = struct {
        track: Id,
        name: Name = .{},
        duplicate: bool = false,
        pub const docs = .{ .track = "Track id.", .name = "Playlist / take lane name (default: '<track>.NN').", .duplicate = "Fill the new playlist with copies of the main playlist's clips (Pro Tools 'duplicate playlist'); else empty (Live 'add take lane')." };
    };
    pub const RemovePlaylist = struct { playlist: Id };
    pub const RenamePlaylist = struct { playlist: Id, name: Name };
    pub const RatePlaylist = struct {
        playlist: Id,
        rating: u8,
        pub const docs = .{ .rating = "0 = unrated, 1..5." };
    };
    pub const SwapPlaylist = struct {
        playlist: Id,
        pub const docs = .{ .playlist = "Alternate playlist that becomes the main (playing) one; the current main material moves into it." };
    };
    pub const CompPlaylist = struct {
        playlist: Id,
        start: Tick,
        end: Tick,
        pub const docs = .{ .playlist = "Take lane / alternate playlist to comp from.", .start = "Range start (ticks).", .end = "Range end (ticks, > start). The main playlist's material in [start, end) is replaced by the lane's (copies; linked clips stay linked)." };
    };
    pub const SetClipLane = struct {
        clip: Id,
        lane: Id = none,
        pub const docs = .{ .clip = "Audio or MIDI clip id.", .lane = "Playlist id on the clip's track (0 = main)." };
    };
    pub const SetTrackLanesShown = struct { track: Id, on: bool };
    pub const AddGainPoint = struct {
        clip: Id,
        frame: i64,
        db: f32,
        pub const docs = .{ .clip = "Audio clip id.", .frame = "Source frame in the clip's media.", .db = "Envelope gain in dB (-144..36), added to the clip's static gain." };
    };
    pub const MoveGainPoint = struct { point: Id, frame: i64, db: f32 };
    pub const RemoveGainPoint = struct { point: Id };
    pub const ClearGainPoints = struct { clip: Id };
    pub const AddTransient = struct {
        clip: Id,
        frame: i64,
        on: bool = true,
        pub const docs = .{ .clip = "Audio clip id.", .frame = "Source frame in the clip's media.", .on = "true: insert a transient there; false: delete the detected transient nearest the frame." };
    };
    pub const MoveTransient = struct { mark: Id, frame: i64 };
    pub const RemoveTransient = struct { mark: Id };
};

pub fn contentKey(link: Id, id: Id) Id {
    return if (link != none) link else id;
}

pub fn findSource(p: *const Project, id: Id) ?usize {
    if (id == none) return null;
    for (p.sources.items, 0..) |s, i| if (s.id == id) return i;
    return null;
}

pub fn findPlaylist(p: *const Project, id: Id) ?Project.ItemLoc {
    return p.findIn("playlists", id);
}

pub fn findGainPoint(p: *const Project, id: Id) ?Project.ItemLoc {
    return p.findIn("gain_points", id);
}

/// An audio or MIDI clip by id.
pub const AnyClip = union(enum) { audio: Project.ClipLoc, midi: Project.ItemLoc };

pub fn findAnyClip(p: *const Project, id: Id) ?AnyClip {
    if (p.findClip(id)) |l| return .{ .audio = l };
    if (findMidiClip(p, id)) |l| return .{ .midi = l };
    return null;
}

/// Number of clips (audio + MIDI) whose content key is `key`.
pub fn instanceCount(p: *const Project, key: Id) usize {
    var n: usize = 0;
    for (p.tracks.items) |t| {
        for (t.clips.items) |c| n += @intFromBool(contentKey(c.link, c.id) == key);
        for (t.midi_clips.items) |c| n += @intFromBool(contentKey(c.link, c.id) == key);
    }
    return n;
}

/// The link group size of clip `id` (audio or MIDI): 0 if the clip is not in a link group.
/// The UI shows a link badge for 2 and more.
pub fn linkCount(p: *const Project, id: Id) usize {
    const link = switch (findAnyClip(p, id) orelse return 0) {
        .audio => |l| p.tracks.items[l.track].clips.items[l.clip].link,
        .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].link,
    };
    if (findSource(p, link) == null) return 0;
    return instanceCount(p, link);
}

/// Track index holding the content (notes, markers, gain points) of key `key`: the track of the
/// instance with the smallest id. Null if no clip has that key.
pub fn homeTrack(p: *const Project, key: Id) ?usize {
    var best: ?struct { id: Id, t: usize } = null;
    for (p.tracks.items, 0..) |t, ti| {
        for (t.clips.items) |c| if (contentKey(c.link, c.id) == key and (best == null or c.id < best.?.id)) {
            best = .{ .id = c.id, .t = ti };
        };
        for (t.midi_clips.items) |c| if (contentKey(c.link, c.id) == key and (best == null or c.id < best.?.id)) {
            best = .{ .id = c.id, .t = ti };
        };
    }
    return if (best) |b| b.t else null;
}

/// The MIDI clip whose position defines content key `key` for song-time operations (quantise):
/// the instance with the smallest id.
pub fn contentMidiClip(p: *const Project, key: Id) ?Project.ItemLoc {
    var best: ?Project.ItemLoc = null;
    var best_id: Id = 0;
    for (p.tracks.items, 0..) |t, ti| for (t.midi_clips.items, 0..) |c, ci| {
        if (contentKey(c.link, c.id) == key and (best == null or c.id < best_id)) {
            best = .{ .track = ti, .index = ci };
            best_id = c.id;
        }
    };
    return best;
}

/// Warp markers of audio clip `c` (wherever its content lives), sorted by tick. Caller frees.
pub fn contentMarkers(gpa: std.mem.Allocator, p: *const Project, c: *const Clip) ![]WarpMarker {
    const key = contentKey(c.link, c.id);
    const ti = homeTrack(p, key) orelse return gpa.alloc(WarpMarker, 0);
    return clipMarkers(gpa, &p.tracks.items[ti], key);
}

/// Gain breakpoints of audio clip `c`, sorted by frame. Caller frees.
pub fn contentGainPoints(gpa: std.mem.Allocator, p: *const Project, c: *const Clip) ![]GainPoint {
    var out: std.ArrayList(GainPoint) = .empty;
    errdefer out.deinit(gpa);
    const key = contentKey(c.link, c.id);
    if (homeTrack(p, key)) |ti| for (p.tracks.items[ti].gain_points.items) |g| if (g.clip == key) try out.append(gpa, g);
    std.mem.sort(GainPoint, out.items, {}, struct {
        fn lt(_: void, a: GainPoint, b: GainPoint) bool {
            return a.frame < b.frame or (a.frame == b.frame and a.id < b.id);
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// Envelope gain in dB at source frame `frame` (sorted points; 0 with no points).
pub fn gainEnvAt(pts: []const GainPoint, frame: f64) f32 {
    if (pts.len == 0) return 0;
    if (frame <= @as(f64, @floatFromInt(pts[0].frame))) return pts[0].db;
    var i: usize = 0;
    while (i + 1 < pts.len) : (i += 1) {
        const f1: f64 = @floatFromInt(pts[i + 1].frame);
        if (frame < f1) {
            const f0: f64 = @floatFromInt(pts[i].frame);
            if (f1 <= f0) return pts[i + 1].db;
            const x = (frame - f0) / (f1 - f0);
            return @floatCast(@as(f64, pts[i].db) + (@as(f64, pts[i + 1].db) - pts[i].db) * x);
        }
    }
    return pts[pts.len - 1].db;
}

/// Content of key `key` (notes, markers, gain points) on every track.
fn dropContent(p: *Project, key: Id) void {
    for (p.tracks.items) |*t| {
        removeNotesOf(t, key);
        removeMarkersOf(t, key);
        var i: usize = 0;
        while (i < t.gain_points.items.len) {
            if (t.gain_points.items[i].clip == key) _ = t.gain_points.orderedRemove(i) else i += 1;
        }
        i = 0;
        while (i < t.transients.items.len) {
            if (t.transients.items[i].clip == key) _ = t.transients.orderedRemove(i) else i += 1;
        }
    }
}

/// After a clip with key `key` went away: drop the content if no clip uses the key any more.
fn dropIfOrphan(p: *Project, key: Id) void {
    if (instanceCount(p, key) == 0) dropContent(p, key);
}

/// Copy the content of key `from` to key `to` (new ids), onto track `ti`.
fn copyContent(p: *Project, gpa: std.mem.Allocator, from: Id, to: Id, ti: usize) !void {
    const home = homeTrack(p, from) orelse ti;
    var notes: std.ArrayList(Note) = .empty;
    defer notes.deinit(gpa);
    var marks: std.ArrayList(WarpMarker) = .empty;
    defer marks.deinit(gpa);
    var gains: std.ArrayList(GainPoint) = .empty;
    defer gains.deinit(gpa);
    var trs: std.ArrayList(Transient) = .empty;
    defer trs.deinit(gpa);
    const h = &p.tracks.items[home];
    for (h.transients.items) |m| if (m.clip == from) try trs.append(gpa, m);
    for (h.notes.items) |n| if (n.clip == from) try notes.append(gpa, n);
    for (h.warp_markers.items) |m| if (m.clip == from) try marks.append(gpa, m);
    for (h.gain_points.items) |g| if (g.clip == from) try gains.append(gpa, g);
    const t = &p.tracks.items[ti];
    try t.notes.ensureUnusedCapacity(gpa, notes.items.len);
    try t.warp_markers.ensureUnusedCapacity(gpa, marks.items.len);
    try t.gain_points.ensureUnusedCapacity(gpa, gains.items.len);
    try t.transients.ensureUnusedCapacity(gpa, trs.items.len);
    for (notes.items) |n| {
        var x = n;
        x.id = p.newId();
        x.clip = to;
        t.notes.appendAssumeCapacity(x);
    }
    for (marks.items) |m| {
        var x = m;
        x.id = p.newId();
        x.clip = to;
        t.warp_markers.appendAssumeCapacity(x);
    }
    for (gains.items) |g| {
        var x = g;
        x.id = p.newId();
        x.clip = to;
        t.gain_points.appendAssumeCapacity(x);
    }
    for (trs.items) |m| {
        var x = m;
        x.id = p.newId();
        x.clip = to;
        t.transients.appendAssumeCapacity(x);
    }
}

fn sourceFromClip(c: *const Clip) ClipSource {
    return .{ .id = contentKey(c.link, c.id), .kind = .audio, .name = c.name, .media = c.media, .gain_db = c.gain_db, .fade_in = c.fade_in, .fade_out = c.fade_out, .fade_shape = c.fade_shape, .warp = c.warp };
}

/// An edit of shared fields through instance `c`: write them to its source (the fan-out in
/// `normalizeLinks` then updates the other instances).
fn pushShared(p: *Project, c: *const Clip) void {
    const si = findSource(p, c.link) orelse return;
    const s = &p.sources.items[si];
    if (s.kind != .audio) return;
    const name = s.name;
    s.* = sourceFromClip(c);
    s.name = name;
}

fn mirror(c: *Clip, s: *const ClipSource) void {
    c.media = s.media;
    c.gain_db = s.gain_db;
    c.fade_in = s.fade_in;
    c.fade_out = s.fade_out;
    c.fade_shape = s.fade_shape;
    c.warp = s.warp;
}

/// The invariants of linked content, restored after every command (and by collab's
/// materialize / the project loader): sources without instances go, audio sources' shared fields
/// are mirrored onto their instances, and the content of every linked key lives on its home
/// track. Deterministic: depends only on the project state.
pub fn normalizeLinks(p: *Project, gpa: std.mem.Allocator) !void {
    var any = p.sources.items.len > 0;
    if (!any) outer: for (p.tracks.items) |t| {
        for (t.clips.items) |c| if (c.link != none) {
            any = true;
            break :outer;
        };
        for (t.midi_clips.items) |c| if (c.link != none) {
            any = true;
            break :outer;
        };
    };
    if (!any) return;
    const Home = struct { id: Id, track: usize };
    var homes: std.AutoHashMapUnmanaged(Id, Home) = .empty;
    defer homes.deinit(gpa);
    for (p.tracks.items, 0..) |t, ti| {
        for (t.clips.items) |c| if (c.link != none) {
            const g = try homes.getOrPut(gpa, c.link);
            if (!g.found_existing or c.id < g.value_ptr.id) g.value_ptr.* = .{ .id = c.id, .track = ti };
        };
        for (t.midi_clips.items) |c| if (c.link != none) {
            const g = try homes.getOrPut(gpa, c.link);
            if (!g.found_existing or c.id < g.value_ptr.id) g.value_ptr.* = .{ .id = c.id, .track = ti };
        };
    }
    // an unlinked clip whose id is a key of others (cannot happen through commands; possible
    // after a concurrent edit) competes for the home like any instance
    if (homes.count() > 0) for (p.tracks.items, 0..) |t, ti| {
        for (t.clips.items) |c| if (c.link == none) if (homes.getPtr(c.id)) |h| if (c.id < h.id) {
            h.* = .{ .id = c.id, .track = ti };
        };
        for (t.midi_clips.items) |c| if (c.link == none) if (homes.getPtr(c.id)) |h| if (c.id < h.id) {
            h.* = .{ .id = c.id, .track = ti };
        };
    };
    var si: usize = 0;
    while (si < p.sources.items.len) {
        if (!homes.contains(p.sources.items[si].id)) _ = p.sources.orderedRemove(si) else si += 1;
    }
    for (p.sources.items) |*s| if (s.kind == .audio) for (p.tracks.items) |*t| for (t.clips.items) |*c| if (c.link == s.id) mirror(c, s);
    for (p.tracks.items, 0..) |*t, ti| {
        inline for (.{ "notes", "warp_markers", "gain_points", "transients" }) |field| {
            var i: usize = 0;
            while (i < @field(t, field).items.len) {
                const x = @field(t, field).items[i];
                if (homes.get(x.clip)) |h| if (h.track != ti) {
                    try @field(p.tracks.items[h.track], field).append(gpa, x);
                    _ = @field(t, field).orderedRemove(i);
                    continue;
                };
                i += 1;
            }
        }
    }
}

/// Source frame at clip-relative tick `dt` of audio clip `c` (its left edge read through its
/// warp markers when warped, else at the media's own speed at the project tempo).
pub fn clipFrameAt(p: *const Project, gpa: std.mem.Allocator, c: *const Clip, dt: Tick) !u64 {
    const m = p.findMedia(c.media) orelse return c.offset;
    var f = @as(f64, @floatFromInt(c.offset)) + time.tickToSample(dt, p.tempo_bpm, m.sample_rate);
    if (c.warp.on) {
        const ms = try contentMarkers(gpa, p, c);
        defer gpa.free(ms);
        if (ms.len >= 2) f = warpFrameAt(ms, warpTickAt(ms, @floatFromInt(c.offset)) + @as(f64, @floatFromInt(dt)));
    }
    return @intFromFloat(std.math.clamp(@round(f), 0, @as(f64, @floatFromInt(m.frames))));
}

fn newClipLike(p: *Project, gpa: std.mem.Allocator, c: Clip, ti: usize, linked: bool) !Id {
    var n = c;
    n.id = p.newId();
    if (linked) {
        const key = contentKey(c.link, c.id);
        if (findSource(p, key) == null) try p.sources.append(gpa, sourceFromClip(&c));
        n.link = key;
        // the original joins its own group
        if (p.findClip(c.id)) |l| p.tracks.items[l.track].clips.items[l.clip].link = key;
    } else {
        n.link = none;
        try copyContent(p, gpa, contentKey(c.link, c.id), n.id, ti);
    }
    try p.tracks.items[ti].clips.append(gpa, n);
    // D192: the copy keeps the clip's pinned tools and blocks (a piece: on their audio)
    try blocks.copyPinned(p, gpa, c.id, n.id, ti);
    if (p.findClip(c.id)) |l| {
        const o = p.tracks.items[l.track].clips.items[l.clip];
        if (o.offset != n.offset) blocks.shiftPinned(&p.tracks.items[ti], n.id, n.start - o.start);
    }
    return n.id;
}

fn newMidiClipLike(p: *Project, gpa: std.mem.Allocator, c: MidiClip, ti: usize, linked: bool) !Id {
    var n = c;
    n.id = p.newId();
    if (linked) {
        const key = contentKey(c.link, c.id);
        if (findSource(p, key) == null) try p.sources.append(gpa, .{ .id = key, .kind = .midi, .name = c.name });
        n.link = key;
        if (findMidiClip(p, c.id)) |l| p.tracks.items[l.track].midi_clips.items[l.index].link = key;
    } else {
        n.link = none;
        try copyContent(p, gpa, contentKey(c.link, c.id), n.id, ti);
    }
    try p.tracks.items[ti].midi_clips.append(gpa, n);
    p.tracks.items[ti].kind = .midi;
    return n.id;
}

/// Remove the main-playlist material of track `ti` in [s, e): clips inside go, clips across an
/// edge are trimmed, a clip across the whole range is split (the right part is a new clip with
/// the same content: a linked instance if the clip is linked, else a copy).
fn clearRange(p: *Project, gpa: std.mem.Allocator, ti: usize, lane: Id, s: Tick, e: Tick) !void {
    var i: usize = 0;
    while (i < p.tracks.items[ti].clips.items.len) {
        const c = p.tracks.items[ti].clips.items[i];
        const ce = c.start + c.length;
        if (c.lane != lane or ce <= s or c.start >= e) {
            i += 1;
            continue;
        }
        const key = contentKey(c.link, c.id);
        if (c.start >= s and ce <= e) {
            _ = p.tracks.items[ti].clips.orderedRemove(i);
            var li: usize = 0;
            const t = &p.tracks.items[ti];
            while (li < t.lanes.items.len) {
                if (t.lanes.items[li].clip == c.id) _ = t.lanes.orderedRemove(li) else li += 1;
            }
            dropIfOrphan(p, key);
            continue;
        }
        if (c.start < s and ce > e) {
            var right = c;
            right.start = e;
            right.length = ce - e;
            right.offset = try clipFrameAt(p, gpa, &c, e - c.start);
            right.fade_in = 0;
            _ = try newClipLike(p, gpa, right, ti, findSource(p, c.link) != null);
            const cc = &p.tracks.items[ti].clips.items[i];
            cc.length = s - c.start;
            cc.fade_out = 0;
            cc.fade_in = @min(cc.fade_in, cc.length);
        } else if (c.start < s) {
            const cc = &p.tracks.items[ti].clips.items[i];
            cc.length = s - c.start;
            cc.fade_in = @min(cc.fade_in, cc.length);
            cc.fade_out = @min(cc.fade_out, cc.length - cc.fade_in);
        } else {
            const off = try clipFrameAt(p, gpa, &c, e - c.start);
            const cc = &p.tracks.items[ti].clips.items[i];
            cc.offset = off;
            blocks.shiftPinned(&p.tracks.items[ti], c.id, e - c.start);
            cc.start = e;
            cc.length = ce - e;
            cc.fade_in = @min(cc.fade_in, cc.length);
            cc.fade_out = @min(cc.fade_out, cc.length - cc.fade_in);
        }
        i += 1;
    }
    i = 0;
    while (i < p.tracks.items[ti].midi_clips.items.len) {
        const c = p.tracks.items[ti].midi_clips.items[i];
        const ce = c.start + c.length;
        if (c.lane != lane or ce <= s or c.start >= e) {
            i += 1;
            continue;
        }
        const key = contentKey(c.link, c.id);
        if (c.start >= s and ce <= e) {
            _ = p.tracks.items[ti].midi_clips.orderedRemove(i);
            dropIfOrphan(p, key);
            continue;
        }
        if (c.start < s and ce > e) {
            var right = c;
            right.start = e;
            right.length = ce - e;
            right.offset = c.offset + (e - c.start);
            _ = try newMidiClipLike(p, gpa, right, ti, findSource(p, c.link) != null);
            p.tracks.items[ti].midi_clips.items[i].length = s - c.start;
        } else if (c.start < s) {
            p.tracks.items[ti].midi_clips.items[i].length = s - c.start;
        } else {
            const cc = &p.tracks.items[ti].midi_clips.items[i];
            cc.offset = c.offset + (e - c.start);
            cc.start = e;
            cc.length = ce - e;
        }
        i += 1;
    }
}

/// Copy the part in [s, e) of every clip of playlist `lane` on track `ti` into the main playlist.
fn copyRangeToMain(p: *Project, gpa: std.mem.Allocator, ti: usize, lane: Id, s: Tick, e: Tick) !void {
    // snapshot first: new clips are appended to the lists being read
    var audio: std.ArrayList(Clip) = .empty;
    defer audio.deinit(gpa);
    var midi: std.ArrayList(MidiClip) = .empty;
    defer midi.deinit(gpa);
    for (p.tracks.items[ti].clips.items) |c| if (c.lane == lane and c.start < e and c.start + c.length > s) try audio.append(gpa, c);
    for (p.tracks.items[ti].midi_clips.items) |c| if (c.lane == lane and c.start < e and c.start + c.length > s) try midi.append(gpa, c);
    for (audio.items) |c| {
        var n = c;
        const a = @max(s, c.start);
        const b = @min(e, c.start + c.length);
        n.offset = try clipFrameAt(p, gpa, &c, a - c.start);
        n.start = a;
        n.length = b - a;
        n.lane = none;
        if (a > c.start) n.fade_in = 0;
        if (b < c.start + c.length) n.fade_out = 0;
        n.fade_in = @min(n.fade_in, n.length);
        n.fade_out = @min(n.fade_out, n.length - n.fade_in);
        const linked = findSource(p, c.link) != null;
        if (linked and (n.fade_in != c.fade_in or n.fade_out != c.fade_out)) {
            // fades are shared in a link group: a comp piece with cut fades is a copy
            _ = try newClipLike(p, gpa, n, ti, false);
        } else _ = try newClipLike(p, gpa, n, ti, linked);
    }
    for (midi.items) |c| {
        var n = c;
        const a = @max(s, c.start);
        const b = @min(e, c.start + c.length);
        n.offset = c.offset + (a - c.start);
        n.start = a;
        n.length = b - a;
        n.lane = none;
        _ = try newMidiClipLike(p, gpa, n, ti, findSource(p, c.link) != null);
    }
}

fn playlistName(p: *const Project, t: *const Track) Name {
    var buf: [48]u8 = undefined;
    var n: usize = t.playlists.items.len + 2;
    while (true) : (n += 1) {
        const s = std.fmt.bufPrint(&buf, "{s}.{d:0>2}", .{ t.name.slice(), n - 1 }) catch return Name.from("Playlist");
        var taken = false;
        for (t.playlists.items) |pl| taken = taken or std.mem.eql(u8, pl.name.slice(), s);
        if (!taken) return Name.from(s);
    }
    _ = p;
}

fn applyLinks(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .duplicate_clip => |a| {
            const any = findAnyClip(p, a.clip) orelse return error.NotFound;
            switch (any) {
                .audio => |l| {
                    const ti = if (a.track == none) l.track else p.trackIndex(a.track) orelse return error.NotFound;
                    var c = p.tracks.items[l.track].clips.items[l.clip];
                    c.start = a.start;
                    if (ti != l.track) c.lane = none;
                    out.created = try newClipLike(p, gpa, c, ti, a.linked);
                },
                .midi => |l| {
                    if (a.start < 0) return error.BadValue;
                    const ti = if (a.track == none) l.track else p.trackIndex(a.track) orelse return error.NotFound;
                    var c = p.tracks.items[l.track].midi_clips.items[l.index];
                    c.start = a.start;
                    if (ti != l.track) c.lane = none;
                    out.created = try newMidiClipLike(p, gpa, c, ti, a.linked);
                },
            }
        },
        .make_clip_unique => |a| {
            const any = findAnyClip(p, a.clip) orelse return error.NotFound;
            const link, const ti = switch (any) {
                .audio => |l| .{ p.tracks.items[l.track].clips.items[l.clip].link, l.track },
                .midi => |l| .{ p.tracks.items[l.track].midi_clips.items[l.index].link, l.track },
            };
            const si = findSource(p, link) orelse return error.BadValue; // not linked
            if (instanceCount(p, link) <= 1) {
                _ = p.sources.orderedRemove(si); // a group of one: just leave it
            } else if (a.clip != link) {
                try copyContent(p, gpa, link, a.clip, ti); // own id = own content key
                switch (any) {
                    .audio => |l| p.tracks.items[l.track].clips.items[l.clip].link = none,
                    .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].link = none,
                }
            } else {
                // the clip whose id is the group's key: its new content gets a new key with a
                // source of its own (a group of one), so the key is a known entity for collab
                const nk = p.newId();
                var src = p.sources.items[si];
                src.id = nk;
                try p.sources.append(gpa, src);
                try copyContent(p, gpa, link, nk, ti);
                switch (any) {
                    .audio => |l| p.tracks.items[l.track].clips.items[l.clip].link = nk,
                    .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].link = nk,
                }
            }
        },
        .add_playlist => |a| {
            const ti = p.trackIndex(a.track) orelse return error.NotFound;
            const t = &p.tracks.items[ti];
            const pl: Playlist = .{ .id = p.newId(), .name = if (a.name.len == 0) playlistName(p, t) else a.name };
            try t.playlists.append(gpa, pl);
            out.created = pl.id;
            if (a.duplicate) {
                var audio: std.ArrayList(Clip) = .empty;
                defer audio.deinit(gpa);
                var midi: std.ArrayList(MidiClip) = .empty;
                defer midi.deinit(gpa);
                for (p.tracks.items[ti].clips.items) |c| if (c.lane == none) try audio.append(gpa, c);
                for (p.tracks.items[ti].midi_clips.items) |c| if (c.lane == none) try midi.append(gpa, c);
                for (audio.items) |c| {
                    var n = c;
                    n.lane = pl.id;
                    _ = try newClipLike(p, gpa, n, ti, findSource(p, c.link) != null);
                }
                for (midi.items) |c| {
                    var n = c;
                    n.lane = pl.id;
                    _ = try newMidiClipLike(p, gpa, n, ti, findSource(p, c.link) != null);
                }
            }
        },
        .remove_playlist => |a| {
            const loc = findPlaylist(p, a.playlist) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            _ = t.playlists.orderedRemove(loc.index);
            var keys: std.ArrayList(Id) = .empty;
            defer keys.deinit(gpa);
            var i: usize = 0;
            while (i < t.clips.items.len) {
                const c = t.clips.items[i];
                if (c.lane == a.playlist) {
                    try keys.append(gpa, contentKey(c.link, c.id));
                    var li: usize = 0;
                    while (li < t.lanes.items.len) {
                        if (t.lanes.items[li].clip == c.id) _ = t.lanes.orderedRemove(li) else li += 1;
                    }
                    _ = t.clips.orderedRemove(i);
                } else i += 1;
            }
            i = 0;
            while (i < t.midi_clips.items.len) {
                const c = t.midi_clips.items[i];
                if (c.lane == a.playlist) {
                    try keys.append(gpa, contentKey(c.link, c.id));
                    _ = t.midi_clips.orderedRemove(i);
                } else i += 1;
            }
            for (keys.items) |k| dropIfOrphan(p, k);
        },
        .rename_playlist => |a| {
            const loc = findPlaylist(p, a.playlist) orelse return error.NotFound;
            p.tracks.items[loc.track].playlists.items[loc.index].name = a.name;
        },
        .rate_playlist => |a| {
            if (a.rating > 5) return error.BadValue;
            const loc = findPlaylist(p, a.playlist) orelse return error.NotFound;
            p.tracks.items[loc.track].playlists.items[loc.index].rating = a.rating;
        },
        .swap_playlist => |a| {
            const loc = findPlaylist(p, a.playlist) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            for (t.clips.items) |*c| {
                if (c.lane == none) c.lane = a.playlist else if (c.lane == a.playlist) c.lane = none;
            }
            for (t.midi_clips.items) |*c| {
                if (c.lane == none) c.lane = a.playlist else if (c.lane == a.playlist) c.lane = none;
            }
        },
        .comp_playlist => |a| {
            if (a.end <= a.start) return error.BadValue;
            const loc = findPlaylist(p, a.playlist) orelse return error.NotFound;
            try clearRange(p, gpa, loc.track, none, a.start, a.end);
            try copyRangeToMain(p, gpa, loc.track, a.playlist, a.start, a.end);
        },
        .set_clip_lane => |a| {
            const any = findAnyClip(p, a.clip) orelse return error.NotFound;
            const ti = switch (any) {
                .audio => |l| l.track,
                .midi => |l| l.track,
            };
            if (a.lane != none) {
                const pl = findPlaylist(p, a.lane) orelse return error.NotFound;
                if (pl.track != ti) return error.BadValue;
            }
            switch (any) {
                .audio => |l| p.tracks.items[l.track].clips.items[l.clip].lane = a.lane,
                .midi => |l| p.tracks.items[l.track].midi_clips.items[l.index].lane = a.lane,
            }
        },
        .set_track_lanes_shown => |a| (p.findTrack(a.track) orelse return error.NotFound).show_lanes = a.on,
        .add_gain_point => |a| {
            const l = p.findClip(a.clip) orelse return error.NotFound;
            if (!(a.db >= gain_point_min_db and a.db <= gain_point_max_db)) return error.BadValue;
            const c = p.tracks.items[l.track].clips.items[l.clip];
            const key = contentKey(c.link, c.id);
            const ti = homeTrack(p, key) orelse l.track;
            const id = p.newId();
            try p.tracks.items[ti].gain_points.append(gpa, .{ .id = id, .clip = key, .frame = a.frame, .db = a.db });
            out.created = id;
        },
        .move_gain_point => |a| {
            const l = findGainPoint(p, a.point) orelse return error.NotFound;
            if (!(a.db >= gain_point_min_db and a.db <= gain_point_max_db)) return error.BadValue;
            const g = &p.tracks.items[l.track].gain_points.items[l.index];
            g.frame = a.frame;
            g.db = a.db;
        },
        .remove_gain_point => |a| {
            const l = findGainPoint(p, a.point) orelse return error.NotFound;
            _ = p.tracks.items[l.track].gain_points.orderedRemove(l.index);
        },
        .add_transient => |a| {
            const l = p.findClip(a.clip) orelse return error.NotFound;
            const c = p.tracks.items[l.track].clips.items[l.clip];
            if (a.frame < 0) return error.BadValue;
            const key = contentKey(c.link, c.id);
            const ti = homeTrack(p, key) orelse l.track;
            const id = p.newId();
            try p.tracks.items[ti].transients.append(gpa, .{ .id = id, .clip = key, .frame = a.frame, .on = a.on });
            out.created = id;
        },
        .move_transient => |a| {
            const l = findTransient(p, a.mark) orelse return error.NotFound;
            if (a.frame < 0) return error.BadValue;
            p.tracks.items[l.track].transients.items[l.index].frame = a.frame;
        },
        .remove_transient => |a| {
            const l = findTransient(p, a.mark) orelse return error.NotFound;
            _ = p.tracks.items[l.track].transients.orderedRemove(l.index);
        },
        .clear_gain_points => |a| {
            const l = p.findClip(a.clip) orelse return error.NotFound;
            const c = p.tracks.items[l.track].clips.items[l.clip];
            const key = contentKey(c.link, c.id);
            for (p.tracks.items) |*t| {
                var i: usize = 0;
                while (i < t.gain_points.items.len) {
                    if (t.gain_points.items[i].clip == key) _ = t.gain_points.orderedRemove(i) else i += 1;
                }
            }
        },
        else => unreachable,
    }
    return out;
}

fn notesOfKey(p: *const Project, key: Id) usize {
    var n: usize = 0;
    for (p.tracks.items) |t| for (t.notes.items) |x| {
        n += @intFromBool(x.clip == key);
    };
    return n;
}

test "linked clips: MIDI notes shared across tracks, make unique, removal keeps content, undo" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const q = time.ticks_per_quarter;
    const t1 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("a"), .kind = .midi } }, 0)).created;
    const t2 = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("b"), .kind = .midi } }, 0)).created;
    const a = (try h.do(gpa, &p, .{ .add_midi_clip = .{ .track = t1, .start = 0, .length = 4 * q } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .add_note = .{ .clip = a, .tick = 0, .length = q, .key = 60 } }, 0);
    const b = (try h.do(gpa, &p, .{ .duplicate_clip = .{ .clip = a, .start = 8 * q, .track = t2 } }, 0)).created;
    try testing.expectEqual(@as(usize, 2), linkCount(&p, a));
    try testing.expectEqual(@as(usize, 2), linkCount(&p, b));
    try testing.expectEqual(@as(usize, 1), p.sources.items.len);
    // a note added through b is a note of a (content key = a's id, home = a's track)
    _ = try h.do(gpa, &p, .{ .add_notes = .{ .clip = b, .notes = &.{.{ .tick = q, .length = q, .key = 64 }} } }, 0);
    try testing.expectEqual(@as(usize, 2), notesOfKey(&p, a));
    try testing.expectEqual(@as(usize, 2), p.findTrack(t1).?.notes.items.len);
    // a plain copy is independent
    const c = (try h.do(gpa, &p, .{ .duplicate_clip = .{ .clip = b, .start = 16 * q, .linked = false } }, 0)).created;
    try testing.expectEqual(@as(usize, 0), linkCount(&p, c));
    try testing.expectEqual(@as(usize, 2), notesOfKey(&p, c));
    // removing a (the key's original) keeps the notes for b; they move to b's track
    _ = try h.do(gpa, &p, .{ .remove_midi_clip = .{ .clip = a } }, 0);
    try testing.expectEqual(@as(usize, 2), notesOfKey(&p, a));
    try testing.expectEqual(@as(usize, 0), p.findTrack(t1).?.notes.items.len);
    try testing.expectEqual(@as(usize, 1), linkCount(&p, b)); // group of one
    // a third instance, then make b unique: b gets its own notes, the group keeps the old ones
    const d = (try h.do(gpa, &p, .{ .duplicate_clip = .{ .clip = b, .start = 24 * q } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .make_clip_unique = .{ .clip = b } }, 0);
    try testing.expectEqual(@as(usize, 0), linkCount(&p, b));
    try testing.expectEqual(@as(usize, 2), notesOfKey(&p, b));
    try testing.expectEqual(@as(usize, 2), notesOfKey(&p, a)); // d still plays them
    try testing.expectEqual(a, p.findTrack(t2).?.midi_clips.items[findMidiClip(&p, d).?.index].link);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .make_clip_unique = .{ .clip = b } }));
    // quantise through the group's content (its clip a is gone) still works
    const nid = p.findTrack(t2).?.notes.items[0].id;
    _ = try h.do(gpa, &p, .{ .quantize_notes = .{ .notes = &.{nid}, .grid = q } }, 0);
    // last instance gone: content and source go too
    _ = try h.do(gpa, &p, .{ .remove_midi_clip = .{ .clip = d } }, 0);
    try testing.expectEqual(@as(usize, 0), notesOfKey(&p, a));
    try testing.expectEqual(@as(usize, 0), p.sources.items.len);
    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}

test "linked clips: audio fades, gain, warp and markers are shared; track removal rehomes" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t1 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    const t2 = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("b") } })).created;
    _ = try p.addMedia(gpa, "media/x.wav", 48_000, 2, 96_000);
    const a = (try p.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = 0, .length = time.quarters(4) } })).created;
    const b = (try p.apply(gpa, .{ .duplicate_clip = .{ .clip = a, .start = time.quarters(8), .track = t2 } })).created;
    _ = try p.apply(gpa, .{ .set_clip_fades = .{ .clip = b, .fade_in = 100, .fade_out = 200, .shape = .s_curve } });
    _ = try p.apply(gpa, .{ .set_clip_gain = .{ .clip = b, .db = -6 } });
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = b, .on = true, .mode = .beats } });
    const ca = p.tracks.items[0].clips.items[0];
    try testing.expectEqual(@as(Tick, 100), ca.fade_in);
    try testing.expectEqual(FadeShape.s_curve, ca.fade_shape);
    try testing.expectEqual(@as(f32, -6), ca.gain_db);
    try testing.expect(ca.warp.on and ca.warp.mode == .beats);
    // markers live on a's track (smallest id) keyed by a
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].warp_markers.items.len);
    const mb = try contentMarkers(gpa, &p, &p.tracks.items[1].clips.items[0]);
    defer gpa.free(mb);
    try testing.expectEqual(@as(usize, 2), mb.len);
    _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = b, .frame = 48_000, .tick = time.quarters(2) } });
    try testing.expectEqual(@as(usize, 3), p.tracks.items[0].warp_markers.items.len);
    // instance fields stay per clip
    _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = b, .start = time.quarters(8), .length = time.quarters(2), .offset = 0 } });
    try testing.expectEqual(time.quarters(4), p.tracks.items[0].clips.items[0].length);
    // removing a's track moves the shared markers to b's track
    _ = try p.apply(gpa, .{ .remove_track = .{ .track = t1 } });
    try testing.expectEqual(@as(usize, 3), p.tracks.items[0].warp_markers.items.len);
    try testing.expectEqual(@as(usize, 1), p.sources.items.len);
    _ = try p.apply(gpa, .{ .make_clip_unique = .{ .clip = b } }); // group of one: just unlinked
    try testing.expectEqual(@as(usize, 0), p.sources.items.len);
    try testing.expectEqual(@as(usize, 3), p.tracks.items[0].warp_markers.items.len);
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = b } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].warp_markers.items.len);
}

test "playlists: duplicate, comp a range from a take lane, swap, rate, remove" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const q = time.ticks_per_quarter;
    const t = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Vox") } }, 0)).created;
    _ = try p.addMedia(gpa, "media/x.wav", 48_000, 1, 48_000 * 60);
    const m = (try h.do(gpa, &p, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 8 * q } }, 0)).created;
    const pl = (try h.do(gpa, &p, .{ .add_playlist = .{ .track = t } }, 0)).created;
    try testing.expectEqualStrings("Vox.01", p.tracks.items[0].playlists.items[0].name.slice());
    // a take on the lane over beats 2..6
    const take = (try h.do(gpa, &p, .{ .add_clip = .{ .track = t, .media = 1, .start = 2 * q, .length = 4 * q, .offset = 1000 } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .set_clip_lane = .{ .clip = take, .lane = pl } }, 0);
    // comp beats 3..4 from the lane: main splits around it
    _ = try h.do(gpa, &p, .{ .comp_playlist = .{ .playlist = pl, .start = 3 * q, .end = 4 * q } }, 0);
    var main_n: usize = 0;
    for (p.tracks.items[0].clips.items) |c| main_n += @intFromBool(c.lane == none);
    try testing.expectEqual(@as(usize, 3), main_n);
    const left = p.tracks.items[0].clips.items[p.findClip(m).?.clip];
    try testing.expectEqual(3 * q, left.length);
    // the comp piece reads the take one beat in: 1000 + 0.5 s at 120 bpm
    var piece: ?Clip = null;
    var right: ?Clip = null;
    for (p.tracks.items[0].clips.items) |c| if (c.lane == none and c.id != m) {
        if (c.start == 3 * q) piece = c else right = c;
    };
    try testing.expectEqual(@as(u64, 1000 + 24_000), piece.?.offset);
    try testing.expectEqual(q, piece.?.length);
    try testing.expectEqual(4 * q, right.?.start);
    try testing.expectEqual(@as(u64, 4 * 24_000), right.?.offset);
    // the lane is untouched
    try testing.expectEqual(pl, p.tracks.items[0].clips.items[p.findClip(take).?.clip].lane);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .comp_playlist = .{ .playlist = pl, .start = q, .end = q } }));
    _ = try h.do(gpa, &p, .{ .rate_playlist = .{ .playlist = pl, .rating = 4 } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .rate_playlist = .{ .playlist = pl, .rating = 6 } }));
    // swap: the take becomes main, the comp moves into the lane
    _ = try h.do(gpa, &p, .{ .swap_playlist = .{ .playlist = pl } }, 0);
    try testing.expectEqual(none, p.tracks.items[0].clips.items[p.findClip(take).?.clip].lane);
    try testing.expectEqual(pl, p.tracks.items[0].clips.items[p.findClip(m).?.clip].lane);
    // duplicate playlist copies the main material
    const dup = (try h.do(gpa, &p, .{ .add_playlist = .{ .track = t, .duplicate = true, .name = Name.from("dup") } }, 0)).created;
    var dn: usize = 0;
    for (p.tracks.items[0].clips.items) |c| dn += @intFromBool(c.lane == dup);
    try testing.expectEqual(@as(usize, 1), dn);
    _ = try h.do(gpa, &p, .{ .remove_playlist = .{ .playlist = pl } }, 0);
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].clips.items.len);
    while (try h.undo(gpa, &p)) {}
    try testing.expectEqual(@as(usize, 0), p.tracks.items.len);
}

test "playlists: comping a MIDI take keeps linked content linked" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const q = time.ticks_per_quarter;
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    const pl = (try p.apply(gpa, .{ .add_playlist = .{ .track = t } })).created;
    const c = (try p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 0, .length = 4 * q } })).created;
    _ = try p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 2 * q, .length = q, .key = 60 } });
    const d = (try p.apply(gpa, .{ .duplicate_clip = .{ .clip = c, .start = 0 } })).created;
    _ = try p.apply(gpa, .{ .set_clip_lane = .{ .clip = d, .lane = pl } });
    _ = try p.apply(gpa, .{ .comp_playlist = .{ .playlist = pl, .start = q, .end = 3 * q } });
    // main: [0,1) of c, [1,3) linked piece, [3,4) linked right part of c
    var n: usize = 0;
    for (p.tracks.items[0].midi_clips.items) |x| if (x.lane == none) {
        n += 1;
        try testing.expectEqual(c, x.link);
        if (x.start == q) try testing.expectEqual(q, x.offset);
    };
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].notes.items.len);
    try testing.expectEqual(@as(usize, 4), linkCount(&p, c));
}

test "clip view transients: insert / delete edits, shared by links, merged with detection" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    _ = try p.addMedia(gpa, "media/x.wav", 48_000, 1, 96_000);
    const a = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = time.quarters(4) } })).created;
    const b = (try p.apply(gpa, .{ .duplicate_clip = .{ .clip = a, .start = time.quarters(4) } })).created;
    var h: History = .{};
    defer h.deinit(gpa);
    const ins = (try h.do(gpa, &p, .{ .add_transient = .{ .clip = b, .frame = 30_000 } }, 0)).created;
    _ = try h.do(gpa, &p, .{ .add_transient = .{ .clip = a, .frame = 12_100, .on = false } }, 0);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_transient = .{ .clip = a, .frame = -1 } }));
    const ms = try contentTransients(gpa, &p, &p.tracks.items[0].clips.items[0]);
    defer gpa.free(ms);
    try testing.expectEqual(@as(usize, 2), ms.len); // both edits through either linked instance
    var buf: [16]f64 = undefined;
    const merged = mergeTransients(&.{ 0, 12_000, 24_000 }, ms, &buf);
    try testing.expectEqualSlices(f64, &.{ 0, 24_000, 30_000 }, merged);
    _ = try h.do(gpa, &p, .{ .move_transient = .{ .mark = ins, .frame = 6_000 } }, 0);
    const ms2 = try contentTransients(gpa, &p, &p.tracks.items[0].clips.items[0]);
    defer gpa.free(ms2);
    try testing.expectEqualSlices(f64, &.{ 0, 6_000, 24_000 }, mergeTransients(&.{ 0, 12_000, 24_000 }, ms2, &buf));
    // an inserted transient on a detected one is not doubled
    try testing.expectEqualSlices(f64, &.{ 0, 24_000 }, mergeTransients(&.{ 0, 24_000 }, &.{.{ .id = 9, .clip = a, .frame = 24_000 }}, &buf));
    _ = try h.do(gpa, &p, .{ .remove_transient = .{ .mark = ins } }, 0);
    try testing.expectEqual(@as(usize, 1), p.tracks.items[0].transients.items.len);
    // undo restores; removing the last instance drops the content
    _ = try h.undo(gpa, &p);
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].transients.items.len);
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = a } });
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = b } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].transients.items.len);
}

test "A54 gain envelope: points by source frame, shared by links, interpolation" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("a") } })).created;
    _ = try p.addMedia(gpa, "media/x.wav", 48_000, 1, 96_000);
    const a = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = time.quarters(4) } })).created;
    const b = (try p.apply(gpa, .{ .duplicate_clip = .{ .clip = a, .start = time.quarters(4) } })).created;
    _ = try p.apply(gpa, .{ .add_gain_point = .{ .clip = b, .frame = 48_000, .db = -12 } });
    const g0 = (try p.apply(gpa, .{ .add_gain_point = .{ .clip = a, .frame = 0, .db = 0 } })).created;
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .add_gain_point = .{ .clip = a, .frame = 0, .db = 40 } }));
    const pts = try contentGainPoints(gpa, &p, &p.tracks.items[0].clips.items[1]);
    defer gpa.free(pts);
    try testing.expectEqual(@as(usize, 2), pts.len);
    try testing.expectEqual(@as(f32, -6), gainEnvAt(pts, 24_000));
    try testing.expectEqual(@as(f32, -12), gainEnvAt(pts, 90_000));
    try testing.expectEqual(@as(f32, 0), gainEnvAt(pts, -5));
    _ = try p.apply(gpa, .{ .move_gain_point = .{ .point = g0, .frame = 0, .db = 6 } });
    _ = try p.apply(gpa, .{ .make_clip_unique = .{ .clip = b } });
    try testing.expectEqual(@as(usize, 4), p.tracks.items[0].gain_points.items.len);
    _ = try p.apply(gpa, .{ .clear_gain_points = .{ .clip = b } });
    try testing.expectEqual(@as(usize, 2), p.tracks.items[0].gain_points.items.len);
    _ = try p.apply(gpa, .{ .remove_clip = .{ .clip = a } });
    try testing.expectEqual(@as(usize, 0), p.tracks.items[0].gain_points.items.len);
}

// ------------------------------------------------------------------ Native instruments
// Sampler zones and drum pads (docs/instruments.md). A zone maps a key/velocity range of a
// sampler (or one pad of a drum rack) to a media sample, with loop points and a crossfade; a pad
// is a drum rack slot with its own note, choke group and chain params (`fx.pad`).

pub const no_pad: u8 = 255;
pub const max_pads = 128;

pub const Zone = struct {
    id: Id,
    device: Id = none,
    /// Drum rack pad index; `no_pad` = a sampler zone.
    pad: u8 = no_pad,
    media: MediaId = 0,
    /// The key the sample plays at its own pitch.
    root: u8 = 60,
    lo_key: u8 = 0,
    hi_key: u8 = 127,
    lo_vel: u8 = 1,
    hi_vel: u8 = 127,
    /// Round robin: zones covering the same note with rr > 0 take turns (1, 2, 3 …).
    rr: u8 = 0,
    gain_db: f32 = 0,
    /// Fine tune in cents.
    tune: f32 = 0,
    /// Sample range in media frames; `end` 0 = to the end of the media.
    start: u64 = 0,
    end: u64 = 0,
    loop: bool = false,
    loop_start: u64 = 0,
    loop_end: u64 = 0,
    /// Loop crossfade length in media frames (equal power).
    xfade: u32 = 0,
    /// D100: this zone's own amp envelope (an imported Live rack whose Simplers differ in their
    /// envelopes); `on` false = the device's envelope.
    env: ZoneEnv = .{},
};

/// D100 render parity: a Live Simpler's amp envelope carried by the zones it brought in (times in
/// ms, sustain linear, slopes −1 … 1, `time_key` = Simpler's Time < Key in %, as Live stores it).
/// Only used with the sampler's "Live laws".
pub const ZoneEnv = struct {
    on: bool = false,
    a_ms: f32 = 0.1,
    d_ms: f32 = 600,
    sus: f32 = 1,
    r_ms: f32 = 50,
    a_slope: f32 = 0,
    d_slope: f32 = 1,
    r_slope: f32 = 1,
    time_key: f32 = 0,
};

pub const Pad = struct {
    id: Id,
    device: Id = none,
    index: u8 = 0,
    /// MIDI key that triggers the pad (default C1 + index).
    note: u8 = 36,
    name: Name = .{},
    /// Choke group 1..16; a pad cuts every other sounding pad of the same group. 0 = none.
    choke: u8 = 0,
    mute: bool = false,
    solo: bool = false,
    /// Real values of the pad chain (`fx.pad`, `fx.pad_specs`).
    p: [fx.max_pad_params]f32 = fx.padDefaults(),
};

pub const inst_cmd = struct {
    pub const AddZone = struct {
        device: Id,
        media: MediaId,
        pad: ?u8 = null,
        root: u8 = 60,
        lo_key: u8 = 0,
        hi_key: u8 = 127,
        lo_vel: u8 = 1,
        hi_vel: u8 = 127,
        rr: u8 = 0,
        gain_db: f32 = 0,
        tune: f32 = 0,
        start: u64 = 0,
        end: u64 = 0,
        loop: bool = false,
        loop_start: u64 = 0,
        loop_end: u64 = 0,
        xfade: u32 = 0,
        env: ZoneEnv = .{},
        pub const docs = .{ .device = "Sampler or drum rack device id.", .media = "Media id of the sample (import it first, or use instrument_sample_add with a path).", .pad = "Drum rack pad index (drums only).", .root = "Key at which the sample plays unpitched.", .rr = "Round-robin position (0 = always plays).", .end = "End frame (0 = media end).", .xfade = "Loop crossfade in media frames." };
    };
    pub const EditZone = struct {
        zone: Id,
        root: ?u8 = null,
        lo_key: ?u8 = null,
        hi_key: ?u8 = null,
        lo_vel: ?u8 = null,
        hi_vel: ?u8 = null,
        rr: ?u8 = null,
        gain_db: ?f32 = null,
        tune: ?f32 = null,
        start: ?u64 = null,
        end: ?u64 = null,
        loop: ?bool = null,
        loop_start: ?u64 = null,
        loop_end: ?u64 = null,
        xfade: ?u32 = null,
        media: ?MediaId = null,
        env: ?ZoneEnv = null,
    };
    pub const RemoveZone = struct { zone: Id };
    pub const AddPad = struct {
        device: Id,
        note: ?u8 = null,
        name: Name = .{},
        pub const docs = .{ .note = "Trigger key (default: the next free key above the last pad)." };
    };
    pub const SetPad = struct { pad: Id, note: ?u8 = null, name: ?Name = null, choke: ?u8 = null, mute: ?bool = null, solo: ?bool = null };
    pub const SetPadParam = struct {
        pad: Id,
        param: u32,
        value: f32,
        pub const docs = .{ .param = "0 gain dB, 1 pan, 2 tune st, 3 attack ms, 4 decay ms, 5 release ms, 6 filter (0 off, 1 LP, 2 HP, 3 BP), 7 cutoff Hz, 8 resonance, 9 drive, 10 crush bits, 11 send A, 12 send B, 13 start, 14 reverse, 15 vel > amp, 16 fine ct, 17 end, 18 mode (0 one-shot, 1 gate).", .value = "Real value; clamped to the range." };
    };
    pub const RemovePad = struct { pad: Id };
    /// D142 Specimen Lab: store the Specimen's params in a snapshot slot, recall a stored slot
    /// (every param comes back, one undo step), or clear it.
    pub const SpecimenSlotCmd = struct {
        device: Id,
        slot: u8,
        op: enum { store, recall, clear },
        pub const docs = .{ .slot = "0..5.", .op = "store | recall | clear (recalling an empty slot is refused)." };
    };
    /// Sampler Rack: swap (or copy a → b) the content of the pads at two notes — samples, name,
    /// choke group, mute/solo and chain params. The notes stay where they are; a missing pad at
    /// either note is created first.
    pub const SwapPads = struct {
        device: Id,
        a: u8,
        b: u8,
        copy: bool = false,
        pub const docs = .{ .a = "Note of the first pad (36 = C1).", .b = "Note of the second pad.", .copy = "Copy a onto b instead of swapping." };
    };
    /// Sampler Rack: empty a pad (samples, name, choke, params back to defaults); it keeps its note.
    pub const ClearPad = struct { pad: Id };
};

/// The pad a drum rack plays for `note` (the lowest index when several share it), as an index
/// into `t.pads.items`.
pub fn padAtNote(t: *const Track, device: Id, note: u8) ?usize {
    var best: ?usize = null;
    for (t.pads.items, 0..) |x, i| if (x.device == device and x.note == note) {
        if (best == null or x.index < t.pads.items[best.?].index) best = i;
    };
    return best;
}

/// `padAtNote`, creating the pad if there is none.
fn ensurePadAt(p: *Project, gpa: std.mem.Allocator, t: *Track, device: Id, note: u8) !usize {
    if (padAtNote(t, device, note)) |i| return i;
    var n: usize = 0;
    for (t.pads.items) |x| if (x.device == device) {
        n = @max(n, @as(usize, x.index) + 1);
    };
    if (n >= max_pads or note > 127) return error.BadValue;
    try t.pads.append(gpa, .{ .id = p.next_id, .device = device, .index = @intCast(n), .note = note });
    p.next_id += 1;
    return t.pads.items.len - 1;
}

pub fn findZone(p: *const Project, id: Id) ?Project.ItemLoc {
    for (p.tracks.items, 0..) |t, ti| for (t.zones.items, 0..) |x, i| if (x.id == id) return .{ .track = ti, .index = i };
    return null;
}
pub fn findPad(p: *const Project, id: Id) ?Project.ItemLoc {
    for (p.tracks.items, 0..) |t, ti| for (t.pads.items, 0..) |x, i| if (x.id == id) return .{ .track = ti, .index = i };
    return null;
}

fn addDefaultPads(p: *Project, gpa: std.mem.Allocator, t: *Track, device: Id) !void {
    try t.pads.ensureUnusedCapacity(gpa, 16);
    for (0..16) |i| {
        t.pads.appendAssumeCapacity(.{ .id = p.next_id, .device = device, .index = @intCast(i), .note = @intCast(36 + i) });
        p.next_id += 1;
    }
}

fn validZone(p: *const Project, z: Zone) bool {
    if (z.lo_key > z.hi_key or z.hi_key > 127 or z.root > 127) return false;
    if (z.lo_vel > z.hi_vel or z.hi_vel > 127) return false;
    if (!std.math.isFinite(z.gain_db) or z.gain_db < -96 or z.gain_db > 24) return false;
    if (!std.math.isFinite(z.tune) or @abs(z.tune) > 1200) return false;
    if (z.env.on) inline for (.{ "a_ms", "d_ms", "sus", "r_ms", "a_slope", "d_slope", "r_slope", "time_key" }) |f| {
        if (!std.math.isFinite(@field(z.env, f))) return false;
    };
    const m = for (p.media.items) |m| {
        if (m.id == z.media) break m;
    } else return false;
    const frames = m.frames;
    if (z.start >= frames or (z.end != 0 and (z.end <= z.start or z.end > frames))) return false;
    if (z.loop) {
        const e = if (z.end == 0) frames else z.end;
        if (z.loop_start < z.start or z.loop_end > e or z.loop_end <= z.loop_start) return false;
        if (z.xfade > z.loop_end - z.loop_start or z.xfade > z.loop_start) return false;
    }
    return true;
}

fn applyInst(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    var out: Applied = .{};
    switch (cmd) {
        .add_zone => |a| {
            const loc = p.findDevice(a.device) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const d = t.devices.items[loc.device];
            if (d.kind != .sampler and d.kind != .drums) return error.BadValue;
            const pad: u8 = if (d.kind == .drums) (a.pad orelse return error.BadValue) else no_pad;
            if (d.kind == .drums) {
                for (t.pads.items) |x| {
                    if (x.device == d.id and x.index == pad) break;
                } else return error.NotFound;
            }
            const z: Zone = .{ .id = p.next_id, .device = d.id, .pad = pad, .media = a.media, .root = a.root, .lo_key = a.lo_key, .hi_key = a.hi_key, .lo_vel = a.lo_vel, .hi_vel = a.hi_vel, .rr = a.rr, .gain_db = a.gain_db, .tune = a.tune, .start = a.start, .end = a.end, .loop = a.loop, .loop_start = a.loop_start, .loop_end = a.loop_end, .xfade = a.xfade, .env = a.env };
            if (!validZone(p, z)) return error.BadValue;
            try t.zones.append(gpa, z);
            p.next_id += 1;
            out.created = z.id;
        },
        .edit_zone => |a| {
            const loc = findZone(p, a.zone) orelse return error.NotFound;
            const z = &p.tracks.items[loc.track].zones.items[loc.index];
            var n = z.*;
            inline for (std.meta.fields(inst_cmd.EditZone)) |f| {
                if (comptime std.mem.eql(u8, f.name, "zone")) continue;
                if (@field(a, f.name)) |v| @field(n, f.name) = v;
            }
            if (!validZone(p, n)) return error.BadValue;
            z.* = n;
        },
        .remove_zone => |a| {
            const loc = findZone(p, a.zone) orelse return error.NotFound;
            _ = p.tracks.items[loc.track].zones.orderedRemove(loc.index);
        },
        .add_pad => |a| {
            const loc = p.findDevice(a.device) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            if (t.devices.items[loc.device].kind != .drums) return error.BadValue;
            var n: usize = 0; // next pad index (indices are never reused: zones point at them)
            var top: i32 = 35;
            for (t.pads.items) |x| if (x.device == a.device) {
                n = @max(n, @as(usize, x.index) + 1);
                top = @max(top, x.note);
            };
            if (n >= max_pads) return error.BadValue;
            const note = a.note orelse @as(u8, @intCast(@min(127, top + 1)));
            if (note > 127) return error.BadValue;
            const pd: Pad = .{ .id = p.next_id, .device = a.device, .index = @intCast(n), .note = note, .name = a.name };
            try t.pads.append(gpa, pd);
            p.next_id += 1;
            out.created = pd.id;
        },
        .set_pad => |a| {
            const loc = findPad(p, a.pad) orelse return error.NotFound;
            const pd = &p.tracks.items[loc.track].pads.items[loc.index];
            if (a.note) |v| if (v > 127) return error.BadValue;
            if (a.choke) |v| if (v > 16) return error.BadValue;
            if (a.note) |v| pd.note = v;
            if (a.name) |v| pd.name = v;
            if (a.choke) |v| pd.choke = v;
            if (a.mute) |v| pd.mute = v;
            if (a.solo) |v| pd.solo = v;
        },
        .specimen_slot => |a| {
            const loc = p.findDevice(a.device) orelse return error.NotFound;
            const d = &p.tracks.items[loc.track].devices.items[loc.device];
            if (d.kind != .specimen or a.slot >= n_slots) return error.BadValue;
            const sl = &d.slots[a.slot];
            switch (a.op) {
                .store => sl.* = .{ .used = true, .fx = d.fx[0..fx.common_params].* },
                .clear => sl.* = .{},
                .recall => {
                    if (!sl.used) return error.BadValue;
                    for (fx.specs(.specimen), 0..) |sp, i| d.fx[i] = fx.clampReal(sp, sl.fx[i]);
                },
            }
        },
        .set_pad_param => |a| {
            const loc = findPad(p, a.pad) orelse return error.NotFound;
            if (a.param >= fx.pad_specs.len or !std.math.isFinite(a.value)) return error.BadValue;
            p.tracks.items[loc.track].pads.items[loc.index].p[a.param] = fx.clampReal(fx.pad_specs[a.param], a.value);
        },
        .remove_pad => |a| {
            const loc = findPad(p, a.pad) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const pd = t.pads.orderedRemove(loc.index);
            p.purgeTargets(pd.id);
            var i: usize = 0;
            while (i < t.zones.items.len) {
                if (t.zones.items[i].device == pd.device and t.zones.items[i].pad == pd.index) _ = t.zones.orderedRemove(i) else i += 1;
            }
        },
        .swap_pads => |a| {
            const loc = p.findDevice(a.device) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            if (t.devices.items[loc.device].kind != .drums or a.a > 127 or a.b > 127) return error.BadValue;
            if (a.a == a.b) return out;
            const ia = try ensurePadAt(p, gpa, t, a.device, a.a);
            const ib = try ensurePadAt(p, gpa, t, a.device, a.b);
            const pa = t.pads.items[ia];
            const pb = t.pads.items[ib];
            const Content = struct {
                fn put(dst: *Pad, src: Pad) void {
                    dst.name = src.name;
                    dst.choke = src.choke;
                    dst.mute = src.mute;
                    dst.solo = src.solo;
                    dst.p = src.p;
                }
            };
            Content.put(&t.pads.items[ib], pa);
            if (a.copy) {
                var i: usize = 0;
                while (i < t.zones.items.len) {
                    if (t.zones.items[i].device == a.device and t.zones.items[i].pad == pb.index) _ = t.zones.orderedRemove(i) else i += 1;
                }
                const n = t.zones.items.len;
                for (0..n) |k| {
                    const z = t.zones.items[k];
                    if (z.device != a.device or z.pad != pa.index) continue;
                    var c = z;
                    c.id = p.next_id;
                    c.pad = pb.index;
                    p.next_id += 1;
                    try t.zones.append(gpa, c);
                }
            } else {
                Content.put(&t.pads.items[ia], pb);
                for (t.zones.items) |*z| if (z.device == a.device) {
                    if (z.pad == pa.index) z.pad = pb.index else if (z.pad == pb.index) z.pad = pa.index;
                };
            }
        },
        .clear_pad => |a| {
            const loc = findPad(p, a.pad) orelse return error.NotFound;
            const t = &p.tracks.items[loc.track];
            const pd = &t.pads.items[loc.index];
            pd.name = .{};
            pd.choke = 0;
            pd.mute = false;
            pd.solo = false;
            pd.p = fx.padDefaults();
            var i: usize = 0;
            while (i < t.zones.items.len) {
                if (t.zones.items[i].device == pd.device and t.zones.items[i].pad == pd.index) _ = t.zones.orderedRemove(i) else i += 1;
            }
        },
        else => unreachable,
    }
    return out;
}


// ---------------------------------------------------------------- Tune graph notes (D82)

/// One note ("blob") of Tune's graph editor: a span of a clip's media (source frames, so the note
/// moves with the clip) with the pitch the segmenter found and the user's edit. Lives on the
/// track of its Tune `device`.
pub const TuneNote = struct {
    id: Id,
    /// The Tune device that applies it.
    device: Id,
    clip: Id,
    /// Source frames [start, end) of the clip's media.
    start: i64,
    end: i64,
    /// Detected pitch centre, MIDI (analysis; the editor draws the blob here).
    centre: f32,
    /// Target pitch, MIDI (cents allowed); −1 = the device's key/scale decides.
    target: f32 = -1,
    /// How far the note moves toward its target: 0 = as sung, 1 = all the way.
    amount: f32 = 1,
    /// Per-note retune speed (ms); −1 = the device's.
    speed_ms: f32 = -1,
    /// Per-note drift/vibrato keep (0..1); −1 = the device's.
    keep: f32 = -1,
};

pub const max_tune_notes = 8192;

pub const tune_cmd = struct {
    pub const Add = struct { device: Id, clip: Id, start: i64, end: i64, centre: f32, target: f32 = -1, amount: f32 = 1, speed_ms: f32 = -1, keep: f32 = -1 };
    /// Replace a note's span and edit (move: start/end; drag: target; per-note retune: amount …).
    pub const Set = struct { note: Id, start: i64, end: i64, target: f32 = -1, amount: f32 = 1, speed_ms: f32 = -1, keep: f32 = -1 };
    pub const Remove = struct { note: Id };
    /// Split at source frame `at`: the note keeps [start, at), a new one (returned) gets [at, end).
    pub const Split = struct { note: Id, at: i64 };
    /// Remove every note of a device (optionally only those of one clip; `none` = all clips).
    pub const Clear = struct { device: Id, clip: Id = none };
};

pub fn findTuneNote(p: *const Project, id: Id) ?Project.ItemLoc {
    return p.findIn("tune_notes", id);
}

fn tuneEditOk(target: f32, amount: f32, speed_ms: f32, keep: f32) bool {
    if (!(target == -1 or (target >= 0 and target <= 127))) return false;
    if (!(amount >= 0 and amount <= 1)) return false;
    if (!(speed_ms == -1 or (speed_ms >= 0 and speed_ms <= 400))) return false;
    if (!(keep == -1 or (keep >= 0 and keep <= 1))) return false;
    return true;
}

fn applyTune(p: *Project, gpa: std.mem.Allocator, cmd: Command) ApplyError!Applied {
    switch (cmd) {
        .add_tune_note => |a| {
            const dl = p.findDevice(a.device) orelse return error.NotFound;
            if (p.tracks.items[dl.track].devices.items[dl.device].kind != .tune) return error.BadValue;
            if (p.findClip(a.clip) == null) return error.NotFound;
            if (a.end <= a.start or !(a.centre >= 0 and a.centre <= 127)) return error.BadValue;
            if (!tuneEditOk(a.target, a.amount, a.speed_ms, a.keep)) return error.BadValue;
            const t = &p.tracks.items[dl.track];
            if (t.tune_notes.items.len >= max_tune_notes) return error.BadValue;
            const id = p.newId();
            try t.tune_notes.append(gpa, .{ .id = id, .device = a.device, .clip = a.clip, .start = a.start, .end = a.end, .centre = a.centre, .target = a.target, .amount = a.amount, .speed_ms = a.speed_ms, .keep = a.keep });
            return .{ .created = id };
        },
        .set_tune_note => |a| {
            const l = findTuneNote(p, a.note) orelse return error.NotFound;
            if (a.end <= a.start or !tuneEditOk(a.target, a.amount, a.speed_ms, a.keep)) return error.BadValue;
            const n = &p.tracks.items[l.track].tune_notes.items[l.index];
            n.start = a.start;
            n.end = a.end;
            n.target = a.target;
            n.amount = a.amount;
            n.speed_ms = a.speed_ms;
            n.keep = a.keep;
        },
        .remove_tune_note => |a| {
            const l = findTuneNote(p, a.note) orelse return error.NotFound;
            _ = p.tracks.items[l.track].tune_notes.orderedRemove(l.index);
        },
        .split_tune_note => |a| {
            const l = findTuneNote(p, a.note) orelse return error.NotFound;
            const t = &p.tracks.items[l.track];
            const n = t.tune_notes.items[l.index];
            if (a.at <= n.start or a.at >= n.end) return error.BadValue;
            if (t.tune_notes.items.len >= max_tune_notes) return error.BadValue;
            t.tune_notes.items[l.index].end = a.at;
            var m = n;
            m.id = p.newId();
            m.start = a.at;
            try t.tune_notes.insert(gpa, l.index + 1, m);
            return .{ .created = m.id };
        },
        .clear_tune_notes => |a| {
            const dl = p.findDevice(a.device) orelse return error.NotFound;
            const t = &p.tracks.items[dl.track];
            var i: usize = 0;
            while (i < t.tune_notes.items.len) {
                const n = t.tune_notes.items[i];
                if (n.device == a.device and (a.clip == none or n.clip == a.clip)) _ = t.tune_notes.orderedRemove(i) else i += 1;
            }
        },
        else => unreachable,
    }
    return .{};
}

test "tune notes: add, edit, split, remove, clear; removing the device removes its notes; undo" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/0001-v.wav", 48_000, 1, 96_000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * time.ticks_per_quarter } })).created;
    const d = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .tune } })).created;
    const eq = (try p.apply(gpa, .{ .add_device = .{ .track = t, .kind = .eq } })).created;
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .add_tune_note = .{ .device = eq, .clip = c, .start = 0, .end = 10, .centre = 60 } }));
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .add_tune_note = .{ .device = d, .clip = c, .start = 10, .end = 10, .centre = 60 } }));
    const n = (try p.apply(gpa, .{ .add_tune_note = .{ .device = d, .clip = c, .start = 1000, .end = 9000, .centre = 59.7 } })).created;
    _ = try p.apply(gpa, .{ .set_tune_note = .{ .note = n, .start = 1000, .end = 9000, .target = 62, .amount = 0.5 } });
    const m = (try p.apply(gpa, .{ .split_tune_note = .{ .note = n, .at = 4000 } })).created;
    const tr = &p.tracks.items[0];
    try std.testing.expectEqual(@as(usize, 2), tr.tune_notes.items.len);
    try std.testing.expectEqual(@as(i64, 4000), tr.tune_notes.items[0].end);
    try std.testing.expectEqual(@as(i64, 4000), tr.tune_notes.items[1].start);
    try std.testing.expectEqual(@as(f32, 62), tr.tune_notes.items[1].target);
    try std.testing.expectEqual(m, tr.tune_notes.items[1].id);
    _ = try p.apply(gpa, .{ .remove_tune_note = .{ .note = m } });
    try std.testing.expectEqual(@as(usize, 1), p.tracks.items[0].tune_notes.items.len);
    _ = try p.apply(gpa, .{ .clear_tune_notes = .{ .device = d } });
    try std.testing.expectEqual(@as(usize, 0), p.tracks.items[0].tune_notes.items.len);
    _ = try p.apply(gpa, .{ .add_tune_note = .{ .device = d, .clip = c, .start = 0, .end = 100, .centre = 60 } });
    _ = try p.apply(gpa, .{ .remove_device = .{ .device = d } });
    try std.testing.expectEqual(@as(usize, 0), p.tracks.items[0].tune_notes.items.len);
}

test "clip loop: passes, Live defaults (MIDI on, audio on when warped), trims carry a loop at the start marker" {
    const gpa = testing.allocator;
    var p: Project = .{ .tempo_bpm = 120 };
    defer p.deinit(gpa);
    const q = time.ticks_per_quarter;
    var buf: [16]LoopPass = undefined;
    // plain passes: from offset 1 q, loop [0, 2 q), over 5 q → 1 q, then 2 q, 2 q
    const ps = loopPasses(&buf, 0, 5 * q, q, .{ .on = true, .start = 0, .end = 2 * q }, q, 0, 2 * q);
    try testing.expectEqual(@as(usize, 3), ps.len);
    try testing.expectEqual(@as(Tick, q), ps[0].length);
    try testing.expectEqual(@as(i64, 0), ps[1].offset);
    try testing.expectEqual(@as(Tick, 3 * q), ps[2].start);
    try testing.expectEqual(@as(usize, 1), loopPasses(&buf, 0, 5 * q, 0, .{}, 0, 0, 0).len);
    // audio: off unwarped, on (over the clip) once warped, off again unwarped
    const media = try p.addMedia(gpa, "x.wav", 48_000, 2, 48_000 * 8);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("A") } })).created;
    const c = (try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = media, .start = 0, .length = 2 * q } })).created;
    try testing.expect(!p.tracks.items[0].clips.items[0].loop.on);
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = true, .mode = .complex } });
    const lp = p.tracks.items[0].clips.items[0].loop;
    try testing.expect(lp.on and lp.start == 0);
    try testing.expectApproxEqAbs(@as(f64, 48_000), @as(f64, @floatFromInt(lp.end)), 2); // 2 beats at 120 bpm = 1 s
    _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = 0, .length = 8 * q, .offset = 0 } }); // drag the right edge
    try testing.expectEqual(@as(usize, 4), audioPasses(gpa, &p, &p.tracks.items[0].clips.items[0], &buf).len);
    // a trim that moves the start marker carries a loop that starts there (splits, importers)
    _ = try p.apply(gpa, .{ .trim_clip = .{ .clip = c, .start = 0, .length = 2 * q, .offset = 1000 } });
    try testing.expectEqual(@as(i64, 1000), p.tracks.items[0].clips.items[0].loop.start);
    _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = c, .on = false, .mode = .complex } });
    try testing.expect(!p.tracks.items[0].clips.items[0].loop.on);
    try testing.expectError(error.BadValue, p.apply(gpa, .{ .set_clip_loop = .{ .clip = c, .on = true, .start = 10, .end = 10 } }));
}

test "D116 / D178: a new file starts with Live's default lanes (two MIDI, two audio), then Main" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    try addStarterTracks(&p, gpa);
    _ = try ensureMain(&p, gpa);
    try std.testing.expectEqual(@as(usize, 5), p.tracks.items.len);
    try std.testing.expectEqual(TrackKind.midi, p.tracks.items[0].kind);
    try std.testing.expectEqualStrings("1 MIDI", p.tracks.items[0].name.slice());
    try std.testing.expect(p.tracks.items[2].kind != .midi);
    try std.testing.expectEqualStrings("3 Audio", p.tracks.items[2].name.slice());
    try std.testing.expectEqual(TrackRole.main, p.tracks.items[4].role);
}

test "D117 locators: add keeps tick order, move re-sorts, rename, remove; signature; monitor" {
    const gpa = std.testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    const q = time.ticks_per_quarter;
    const b = (try p.apply(gpa, .{ .add_locator = .{ .tick = 32 * q, .name = Name.from("verse") } })).created;
    const a = (try p.apply(gpa, .{ .add_locator = .{ .tick = 0, .name = Name.from("intro") } })).created;
    try std.testing.expectEqual(a, p.locators.items[0].id);
    try std.testing.expectEqual(b, p.locators.items[1].id);
    _ = try p.apply(gpa, .{ .move_locator = .{ .locator = a, .tick = 64 * q } });
    try std.testing.expectEqual(b, p.locators.items[0].id);
    _ = try p.apply(gpa, .{ .rename_locator = .{ .locator = b, .name = Name.from("hook") } });
    try std.testing.expectEqualStrings("hook", p.locators.items[0].name.slice());
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .add_locator = .{ .tick = -1 } }));
    _ = try p.apply(gpa, .{ .remove_locator = .{ .locator = a } });
    try std.testing.expectEqual(@as(usize, 1), p.locators.items.len);
    try std.testing.expectError(error.NotFound, p.apply(gpa, .{ .remove_locator = .{ .locator = a } }));
    var c = try p.clone(gpa);
    defer c.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), c.locators.items.len);
    _ = try p.apply(gpa, .{ .set_signature = .{ .beats = 3 } });
    try std.testing.expectEqual(@as(u8, 3), p.beats_per_bar);
    try std.testing.expectError(error.BadValue, p.apply(gpa, .{ .set_signature = .{ .beats = 0 } }));
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    try std.testing.expectEqual(Monitor.auto, p.findTrack(t).?.monitor);
    _ = try p.apply(gpa, .{ .set_track_monitor = .{ .track = t, .monitor = .in } });
    try std.testing.expectEqual(Monitor.in, p.findTrack(t).?.monitor);
}

test "D142 Specimen Lab: snapshot slots store, recall (every param, one undo step) and clear" {
    const gpa = testing.allocator;
    var p: Project = .{};
    defer p.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    const t = (try h.do(gpa, &p, .{ .add_track = .{ .name = Name.from("Alien"), .kind = .midi } }, 0)).created;
    const d = (try h.do(gpa, &p, .{ .set_instrument = .{ .track = t, .kind = .specimen } }, 0)).created;
    const S = fx.specimen;
    _ = try h.do(gpa, &p, .{ .set_fx_param = .{ .device = d, .param = S.atonality, .value = 0.7 } }, 0);
    _ = try h.do(gpa, &p, .{ .set_fx_param = .{ .device = d, .param = S.seed_a, .value = 123 } }, 0);
    _ = try h.do(gpa, &p, .{ .specimen_slot = .{ .device = d, .slot = 2, .op = .store } }, 0);
    _ = try h.do(gpa, &p, .{ .set_fx_param = .{ .device = d, .param = S.atonality, .value = 0.1 } }, 0);
    _ = try h.do(gpa, &p, .{ .set_fx_param = .{ .device = d, .param = S.seed_a, .value = 9 } }, 0);
    const dev = struct {
        fn of(pp: *Project) *Device {
            return &pp.tracks.items[0].devices.items[0];
        }
    };
    try testing.expectError(error.BadValue, h.do(gpa, &p, .{ .specimen_slot = .{ .device = d, .slot = 1, .op = .recall } }, 0));
    try testing.expectError(error.BadValue, h.do(gpa, &p, .{ .specimen_slot = .{ .device = d, .slot = 6, .op = .store } }, 0));
    _ = try h.do(gpa, &p, .{ .specimen_slot = .{ .device = d, .slot = 2, .op = .recall } }, 0);
    try testing.expectEqualStrings("recall_specimen", h.tree.?.nodes.items[h.tree.?.head].labelSlice());
    try testing.expectEqual(@as(f32, 0.7), dev.of(&p).fx[S.atonality]);
    try testing.expectEqual(@as(f32, 123), dev.of(&p).fx[S.seed_a]);
    // the recall is one step: undo brings both params back
    _ = try h.undo(gpa, &p);
    try testing.expectEqual(@as(f32, 0.1), dev.of(&p).fx[S.atonality]);
    try testing.expectEqual(@as(f32, 9), dev.of(&p).fx[S.seed_a]);
    try testing.expect(dev.of(&p).slots[2].used);
    _ = try h.do(gpa, &p, .{ .specimen_slot = .{ .device = d, .slot = 2, .op = .clear } }, 0);
    try testing.expect(!dev.of(&p).slots[2].used);
    _ = try h.undo(gpa, &p);
    try testing.expect(dev.of(&p).slots[2].used);
    try testing.expectEqual(@as(f32, 0.7), dev.of(&p).slots[2].fx[S.atonality]);
    // undo past the store empties the slot again
    for (0..3) |_| _ = try h.undo(gpa, &p);
    try testing.expect(!dev.of(&p).slots[2].used);
    // other device kinds have no slots
    const e = (try h.do(gpa, &p, .{ .add_device = .{ .track = t, .kind = .eq } }, 0)).created;
    try testing.expectError(error.BadValue, h.do(gpa, &p, .{ .specimen_slot = .{ .device = e, .slot = 0, .op = .store } }, 0));
}
