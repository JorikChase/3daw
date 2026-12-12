//! D100 live-devices: Live's racks and Simpler in an `.als` → 3DAW's sampler + the chain's effects.
//!
//! Clean-room (D2, D25): only the XML the set stores is read (the device's own element, kept in
//! `DevX.raw`); the meaning of each value follows Live's manual and was calibrated black-box on
//! renders of our own test notes and signals (docs/tests/render-parity/report.md §3e).
//!
//! - A tiny DOM (`Node`) over one device element: tag, `Value` attribute, raw byte range.
//! - `flatten`: an Instrument Rack whose chains hold only Simplers (any nesting, any key/velocity
//!   zones, chain volumes) becomes one list of Simpler voices with their zones; a rack with one
//!   active chain also yields the chain's MIDI and audio effects in order, and the chain's
//!   volume/pan. Anything else (several chains with effects, other instruments) is refused and
//!   stays a `live` placeholder.
const std = @import("std");
const Xml = @import("als.zig").Xml;

fn parseVal(v: ?[]const u8) ?f64 {
    const s = v orelse return null;
    if (std.mem.eql(u8, s, "true")) return 1;
    if (std.mem.eql(u8, s, "false")) return 0;
    const x = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

pub const Node = struct {
    tag: []const u8,
    value: ?[]const u8 = null,
    /// The element's own XML, from its `<` to the end of its closing tag.
    raw: []const u8 = "",
    kids: []Node = &.{},

    pub fn child(n: *const Node, tag: []const u8) ?*const Node {
        for (n.kids) |*k| if (std.mem.eql(u8, k.tag, tag)) return k;
        return null;
    }
    /// `a/b/c` below this node.
    pub fn at(n: *const Node, path: []const u8) ?*const Node {
        var cur = n;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |seg| cur = cur.child(seg) orelse return null;
        return cur;
    }
    pub fn num(n: *const Node, path: []const u8) ?f64 {
        return parseVal((n.at(path) orelse return null).value);
    }
    /// `path/Manual` (a Live parameter's own value), or `path` itself for plain values.
    pub fn manual(n: *const Node, path: []const u8, def: f64) f64 {
        const p = n.at(path) orelse return def;
        if (p.child("Manual")) |m| return parseVal(m.value) orelse def;
        return parseVal(p.value) orelse def;
    }
    pub fn str(n: *const Node, path: []const u8) []const u8 {
        return (n.at(path) orelse return "").value orelse "";
    }
    pub fn on(n: *const Node) bool {
        return n.manual("On", 1) >= 0.5;
    }
};

/// Parse one element (a device's `raw` XML) into a tree (allocations in `ar`).
pub fn parse(ar: std.mem.Allocator, raw: []const u8) !Node {
    var x: Xml = .{ .src = raw };
    const Frame = struct { tag: []const u8, value: ?[]const u8, start: usize, kids: std.ArrayList(Node) };
    var stack: std.ArrayList(Frame) = .empty;
    var root: ?Node = null;
    while (true) {
        const before = x.pos;
        switch (try x.next()) {
            .eof => break,
            .open => |t| {
                const lt = std.mem.lastIndexOfScalar(u8, raw[0..x.pos], '<') orelse before;
                try stack.append(ar, .{ .tag = t.name, .value = t.attr("Value"), .start = lt, .kids = .empty });
            },
            .close => |name| {
                if (stack.items.len == 0) return error.BadXml;
                var f = stack.pop().?;
                if (!std.mem.eql(u8, f.tag, name)) return error.BadXml;
                const node: Node = .{ .tag = f.tag, .value = f.value, .raw = raw[f.start..x.pos], .kids = try f.kids.toOwnedSlice(ar) };
                if (stack.items.len == 0) {
                    root = node;
                    break;
                }
                try stack.items[stack.items.len - 1].kids.append(ar, node);
            },
        }
    }
    return root orelse error.BadXml;
}

// ------------------------------------------------------------------ rack macros

const rack_tags = [_][]const u8{ "InstrumentGroupDevice", "AudioEffectGroupDevice", "DrumGroupDevice", "MidiEffectGroupDevice" };

fn isRack(tag: []const u8) bool {
    for (rack_tags) |t| if (std.mem.eql(u8, t, tag)) return true;
    return false;
}

/// Live's mixer fader: position (0..1) → dB, read from Live 12.2.7's own display of a chain
/// volume (0.05 steps; above 0.4 it is 40 dB per unit, 0 dB at 0.85). Position 0 = −70 dB here
/// (the mapping range's floor).
const fader_db = [_]f64{ -70, -57.2, -48.6, -41.0, -34.4, -28.8, -24.2, -20.6, -18.0, -16.0, -14.0, -12.0, -10.0, -8.0, -6.0, -4.0, -2.0, 0.0, 2.0, 4.0, 6.0 };

fn faderDb(x: f64) f64 {
    const u = std.math.clamp(x, 0, 1) * 20;
    const i: usize = @min(@as(usize, @intFromFloat(@floor(u))), 19);
    return fader_db[i] + (fader_db[i + 1] - fader_db[i]) * (u - @as(f64, @floatFromInt(i)));
}
fn faderPos(db: f64) f64 {
    if (db <= fader_db[0]) return 0;
    for (0..20) |i| if (db <= fader_db[i + 1]) {
        return (@as(f64, @floatFromInt(i)) + (db - fader_db[i]) / (fader_db[i + 1] - fader_db[i])) / 20;
    };
    return 1;
}

/// How a macro sweeps a parameter between its mapping's Min and Max (Live maps in the control's
/// own display space): measured on Live 12.2.7 (§3e) — envelope/time controls geometrically
/// (Release 50 … 8000 ms at 60/127 → 550 ms), mixer volumes along the fader, the rest linearly.
const Curve = enum { linear, geometric, fader };

fn curveOf(tag: []const u8, parent: []const u8) Curve {
    if (std.mem.eql(u8, tag, "Volume") and std.mem.eql(u8, parent, "MixerDevice")) return .fader;
    if (std.mem.endsWith(u8, tag, "Time") or std.mem.eql(u8, tag, "Freq") or std.mem.eql(u8, tag, "Frequency") or std.mem.eql(u8, tag, "Cutoff")) return .geometric;
    return .linear;
}

/// Resolve rack macro mappings in place: every parameter mapped to a macro (`KeyMidi` with
/// Channel 16, controller = macro index) of its enclosing rack gets the value that macro gives
/// it, written into its `Manual`. A rack's own macros may be mapped to the outer rack's, so racks
/// resolve outside in. Switches use the mapping's `MidiCCOnOffThresholds` (Min ≤ Max: on inside
/// [Min, Max]; Min > Max: off inside [Max, Min]) — measured on Live 12.2.7 (§3e).
pub fn applyMacros(ar: std.mem.Allocator, root: *Node) !void {
    try macroWalk(ar, root, null, "");
}

fn macroWalk(ar: std.mem.Allocator, n: *Node, macros: ?*const [16]f64, parent: []const u8) !void {
    if (macros) |m| try mapOne(ar, n, m, parent);
    var mine: [16]f64 = undefined;
    var inner = macros;
    if (isRack(n.tag)) {
        // the rack's macro knobs first (they may be mapped to the outer rack's macros)
        for (n.kids) |*k| if (std.mem.startsWith(u8, k.tag, "MacroControls.")) {
            if (macros) |m| try mapOne(ar, k, m, n.tag);
        };
        for (0..16) |i| {
            var buf: [24]u8 = undefined;
            const nm = std.fmt.bufPrint(&buf, "MacroControls.{d}", .{i}) catch unreachable;
            mine[i] = n.manual(nm, 0);
        }
        inner = &mine;
    }
    for (n.kids) |*k| {
        if (isRack(n.tag) and std.mem.startsWith(u8, k.tag, "MacroControls.")) continue;
        try macroWalk(ar, k, inner, n.tag);
    }
}

fn mapOne(ar: std.mem.Allocator, n: *Node, macros: *const [16]f64, parent: []const u8) !void {
    const km = n.child("KeyMidi") orelse return;
    if ((km.num("Channel") orelse 0) != 16) return;
    const k: usize = @intFromFloat(std.math.clamp(km.num("NoteOrController") orelse return, 0, 15));
    const mv = std.math.clamp(macros[k], 0, 127);
    var val: ?f64 = null;
    var flag: ?bool = null;
    if (n.child("MidiControllerRange")) |r| {
        const lo = r.num("Min") orelse return;
        const hi = r.num("Max") orelse return;
        const t = mv / 127;
        val = switch (curveOf(n.tag, parent)) {
            .linear => lo + (hi - lo) * t,
            .geometric => if (lo > 0 and hi > 0) lo * std.math.pow(f64, hi / lo, t) else lo + (hi - lo) * t,
            .fader => blk: {
                const a = faderPos(20 * std.math.log10(@max(lo, 1e-7)));
                const b = faderPos(20 * std.math.log10(@max(hi, 1e-7)));
                const db = faderDb(a + (b - a) * t);
                break :blk if (db <= -70) 0 else std.math.pow(f64, 10, db / 20);
            },
        };
    } else if (n.child("MidiCCOnOffThresholds")) |th| {
        const lo = th.num("Min") orelse 64;
        const hi = th.num("Max") orelse 127;
        flag = if (lo <= hi) (mv >= lo and mv <= hi) else !(mv >= hi and mv <= lo);
    } else return;
    for (n.kids) |*c| if (std.mem.eql(u8, c.tag, "Manual")) {
        c.value = if (flag) |f| (if (f) "true" else "false") else try std.fmt.allocPrint(ar, "{d}", .{val.?});
        return;
    };
}

// ------------------------------------------------------------------ racks

pub const Range = struct {
    lo: u8 = 0,
    hi: u8 = 127,
    fn of(n: ?*const Node, def_lo: u8) Range {
        const r = n orelse return .{ .lo = def_lo };
        const clamp = struct {
            fn f(x: ?f64, d: u8) u8 {
                return @intFromFloat(std.math.clamp(x orelse @as(f64, @floatFromInt(d)), 0, 127));
            }
        }.f;
        return .{ .lo = clamp(r.num("Min"), def_lo), .hi = clamp(r.num("Max"), 127) };
    }
    pub fn meet(a: Range, b: Range) ?Range {
        const r: Range = .{ .lo = @max(a.lo, b.lo), .hi = @min(a.hi, b.hi) };
        return if (r.lo <= r.hi) r else null;
    }
    /// Crossfade ranges set (Live fades the zone in/out over them): not modelled.
    fn fades(n: ?*const Node) bool {
        const r = n orelse return false;
        return r.num("CrossfadeMin") != r.num("Min") or r.num("CrossfadeMax") != r.num("Max");
    }
};

/// One Simpler reached through the rack, with the zone ranges and gain of the chains above it.
pub const Voice = struct {
    simpler: *const Node,
    key: Range = .{},
    vel: Range = .{ .lo = 1 },
    /// Product of the chain volumes above it (linear) and the pan they add.
    gain: f64 = 1,
    pan: f64 = 0,
};

pub const Flat = struct {
    voices: std.ArrayList(Voice) = .empty,
    /// Devices before the instrument (MIDI effects) and after it (audio effects), in order, when
    /// every rack on the way had exactly one active chain.
    midi_fx: std.ArrayList(*const Node) = .empty,
    audio_fx: std.ArrayList(*const Node) = .empty,
    /// Volume/pan of the single chains on the way (applied after `audio_fx`).
    post_gain: f64 = 1,
    post_pan: f64 = 0,
    /// What was approximated (crossfades, chain pans in a merged rack), for the import report.
    notes: std.ArrayList([]const u8) = .empty,
};

pub const FlattenError = error{ NotFlat, OutOfMemory };

fn isMidiFx(tag: []const u8) bool {
    return std.mem.startsWith(u8, tag, "Midi") or std.mem.eql(u8, tag, "MxDeviceMidiEffect");
}

fn chainDevices(branch: *const Node) ?*const Node {
    return branch.at("DeviceChain/MidiToAudioDeviceChain/Devices") orelse branch.at("DeviceChain/AudioToAudioDeviceChain/Devices");
}

fn activeChains(ar: std.mem.Allocator, rack: *const Node) ![]*const Node {
    var out: std.ArrayList(*const Node) = .empty;
    const bs = rack.child("Branches") orelse return out.items;
    var soloed = false;
    for (bs.kids) |*b| if (b.num("IsSoloed") == 1) {
        soloed = true;
    };
    for (bs.kids) |*b| {
        if (b.manual("MixerDevice/Speaker", 1) < 0.5) continue;
        if (soloed and b.num("IsSoloed") != 1) continue;
        try out.append(ar, b);
    }
    return out.items;
}

/// Flatten the instrument `dev` (an `OriginalSimpler` or an `InstrumentGroupDevice`).
pub fn flatten(ar: std.mem.Allocator, dev: *const Node) FlattenError!Flat {
    var f: Flat = .{};
    try walk(ar, dev, .{}, .{ .lo = 1 }, 1, 0, &f, true);
    if (f.voices.items.len == 0) return error.NotFlat;
    return f;
}

fn walk(ar: std.mem.Allocator, dev: *const Node, key: Range, vel: Range, gain: f64, pan: f64, f: *Flat, single: bool) FlattenError!void {
    if (!dev.on()) return; // a switched-off instrument is silent
    if (std.mem.eql(u8, dev.tag, "OriginalSimpler")) {
        try f.voices.append(ar, .{ .simpler = dev, .key = key, .vel = vel, .gain = gain, .pan = pan });
        return;
    }
    if (!std.mem.eql(u8, dev.tag, "InstrumentGroupDevice")) return error.NotFlat;
    const chains = try activeChains(ar, dev);
    const one = single and chains.len == 1;
    for (chains) |b| {
        const z = b.child("ZoneSettings");
        const kz = Range.of(if (z) |zz| zz.child("KeyRange") else null, 0);
        const vz = Range.of(if (z) |zz| zz.child("VelocityRange") else null, 1);
        if (z) |zz| if (Range.fades(zz.child("KeyRange")) or Range.fades(zz.child("VelocityRange"))) try f.notes.append(ar, "rack zone crossfades");
        const k = Range.meet(key, kz) orelse continue;
        const v = Range.meet(vel, vz) orelse continue;
        const cv = b.manual("MixerDevice/Volume", 1);
        const cp = b.manual("MixerDevice/Panorama", 0);
        const devs = chainDevices(b) orelse continue;
        var seen_inst = false;
        for (devs.kids) |*d| {
            if (!seen_inst and isMidiFx(d.tag)) {
                if (!one) return error.NotFlat;
                if (d.on()) try f.midi_fx.append(ar, d);
                continue;
            }
            if (!seen_inst) {
                seen_inst = true;
                if (one) {
                    try walk(ar, d, k, v, gain, pan, f, true);
                } else {
                    try walk(ar, d, k, v, gain * cv, pan + cp, f, false);
                }
                continue;
            }
            // an audio effect after the instrument: only on a single-chain path
            if (!one) return error.NotFlat;
            try f.audio_fx.append(ar, d);
        }
        if (one) {
            f.post_gain *= cv;
            f.post_pan += cp;
        } else if (cp != 0) try f.notes.append(ar, "chain pan in a multi-chain rack");
    }
}

// ------------------------------------------------------------------ Simpler

/// One `MultiSamplePart` of a Simpler: a sample zone.
pub const Part = struct {
    abs_path: []const u8,
    rel_path: []const u8,
    rate: f64,
    frames: u64,
    root: u8,
    /// cents
    detune: f64,
    /// linear
    volume: f64,
    pan: f64,
    key: Range,
    vel: Range,
    start: u64,
    end: u64,
    fades: bool,
};

pub fn parts(ar: std.mem.Allocator, simpler: *const Node) ![]Part {
    var out: std.ArrayList(Part) = .empty;
    const map = simpler.at("Player/MultiSampleMap/SampleParts") orelse return out.items;
    for (map.kids) |*p| {
        if (!std.mem.eql(u8, p.tag, "MultiSamplePart")) continue;
        if (p.num("IsActive") == 0) continue;
        const sr = p.child("SampleRef") orelse continue;
        const fr = sr.child("FileRef") orelse continue;
        const rate = sr.num("DefaultSampleRate") orelse 44100;
        const dur = sr.num("DefaultDuration") orelse 0;
        try out.append(ar, .{
            .abs_path = fr.str("Path"),
            .rel_path = fr.str("RelativePath"),
            .rate = rate,
            .frames = @intFromFloat(@max(dur, 0)),
            .root = @intFromFloat(std.math.clamp(p.num("RootKey") orelse 60, 0, 127)),
            .detune = p.num("Detune") orelse 0,
            .volume = p.num("Volume") orelse 1,
            .pan = p.num("Panorama") orelse 0,
            .key = Range.of(p.child("KeyRange"), 0),
            .vel = Range.of(p.child("VelocityRange"), 1),
            .start = @intFromFloat(@max(p.num("SampleStart") orelse 0, 0)),
            .end = @intFromFloat(@max(p.num("SampleEnd") orelse 0, 0)),
            .fades = Range.fades(p.child("KeyRange")) or Range.fades(p.child("VelocityRange")),
        });
    }
    return out.items;
}

/// Simpler's sound settings (the device-level controls; `parts` holds the zones). Units as the
/// set stores them: times in ms, levels linear 0..1, volume in dB, transposition in st / ct.
pub const Simpler = struct {
    volume_db: f64 = 0,
    pan: f64 = 0,
    vel_vol: f64 = 0.35,
    transpose: f64 = 0,
    fine: f64 = 0,
    att_ms: f64 = 0.1,
    att_slope: f64 = 0,
    dec_ms: f64 = 600,
    dec_slope: f64 = 1,
    sustain: f64 = 1,
    rel_ms: f64 = 50,
    rel_slope: f64 = 1,
    filter_on: bool = false,
    /// 0 low-pass, 1 high-pass, 2 band-pass, 3 notch, 4 morph (Live 11+ order)
    ftype: i64 = 0,
    slope24: bool = false,
    freq: f64 = 20000,
    res: f64 = 0,
    morph: f64 = 0,
    drive: f64 = 0,
    mod_vel: f64 = 0,
    mod_key: f64 = 0,
    fenv_on: bool = false,
    fenv_amount: f64 = 0,
    voices: f64 = 0,
    glide_ms: f64 = 0,
    /// Time < Key (%), Globals/EnvTimeKeyScale
    time_key: f64 = 0,
    /// Things the sampler has no counterpart for (LFO, aux envelope, pitch envelope, shaper,
    /// warping, loop, reverse …), for the import report.
    lost: std.ArrayList([]const u8) = .empty,

    pub fn of(ar: std.mem.Allocator, s: *const Node) !Simpler {
        var r: Simpler = .{
            .volume_db = s.manual("VolumeAndPan/Volume", 0),
            .pan = s.manual("VolumeAndPan/Panorama", 0),
            .vel_vol = s.manual("VolumeAndPan/VolumeVelScale", 0.35),
            .transpose = s.manual("Pitch/TransposeKey", 0),
            .fine = s.manual("Pitch/TransposeFine", 0),
            .att_ms = s.manual("VolumeAndPan/Envelope/AttackTime", 0.1),
            .att_slope = s.manual("VolumeAndPan/Envelope/AttackSlope", 0),
            .dec_ms = s.manual("VolumeAndPan/Envelope/DecayTime", 600),
            .dec_slope = s.manual("VolumeAndPan/Envelope/DecaySlope", 1),
            .sustain = s.manual("VolumeAndPan/Envelope/SustainLevel", 1),
            .rel_ms = s.manual("VolumeAndPan/Envelope/ReleaseTime", 50),
            .rel_slope = s.manual("VolumeAndPan/Envelope/ReleaseSlope", 1),
            .filter_on = s.manual("Filter/IsOn", 0) >= 0.5,
            .glide_ms = if (s.manual("Globals/PortamentoMode", 0) >= 0.5) s.manual("Globals/PortamentoTime", 0) else 0,
            .time_key = s.manual("Globals/EnvScale/EnvTimeKeyScale", 0),
        };
        if (s.manual("Globals/EnvScale/EnvTime", 0) != 0) try r.lost.append(ar, "envelope Time scaling");
        if (s.at("Filter/Slot/Value/SimplerFilter")) |fl| {
            r.ftype = @intFromFloat(fl.manual("Type", 0));
            r.slope24 = fl.manual("Slope", 0) >= 0.5;
            r.freq = fl.manual("Freq", 20000);
            r.res = fl.manual("Res", 0);
            r.morph = fl.manual("X", 0);
            r.drive = fl.manual("Drive", 0);
            r.mod_vel = fl.manual("ModByVelocity", 0);
            r.mod_key = fl.manual("ModByPitch", 0);
            r.fenv_on = fl.manual("Envelope/IsOn", 0) >= 0.5;
            r.fenv_amount = fl.manual("Envelope/Amount", 0);
            if (fl.manual("ModByLfo", 0) != 0) try r.lost.append(ar, "filter LFO");
        if (r.filter_on and r.ftype == 4) try r.lost.append(ar, "Morph filter (imported open)");
        if (r.filter_on and r.ftype == 3) try r.lost.append(ar, "notch filter (imported open)");
        }
        if (s.manual("Lfo/IsOn", 0) >= 0.5) try r.lost.append(ar, "LFO");
        if (s.manual("AuxEnv/IsOn", 0) >= 0.5) try r.lost.append(ar, "aux envelope");
        if (s.manual("Pitch/Envelope/IsOn", 0) >= 0.5) try r.lost.append(ar, "pitch envelope");
        if (s.manual("Shaper/IsOn", 0) >= 0.5) try r.lost.append(ar, "shaper");
        if (s.manual("Player/Reverse", 0) >= 0.5) try r.lost.append(ar, "reverse");
        if (s.manual("Player/LoopModulators/LoopOn", 0) >= 0.5) try r.lost.append(ar, "loop");
        if (s.manual("VolumeAndPan/Envelope/LoopMode", 0) >= 0.5) try r.lost.append(ar, "envelope loop");
        if (s.manual("Player/SubOsc/IsOn", 0) >= 0.5) try r.lost.append(ar, "sub oscillator");
        if (s.manual("Globals/PlaybackMode", 0) >= 0.5) try r.lost.append(ar, "one-shot/slicing mode");
        return r;
    }

    /// Same sound settings (so several Simplers can share one sampler); volume and pan may differ
    /// (they go into the zones), and so may the amp envelope (`sameEnv`: the zones carry it).
    pub fn sameSound(a: *const Simpler, b: *const Simpler) bool {
        inline for (.{ "vel_vol", "transpose", "fine", "ftype", "freq", "res", "morph", "drive", "mod_vel", "mod_key", "fenv_amount", "glide_ms" }) |name| {
            const x = @field(a, name);
            const y = @field(b, name);
            if (@TypeOf(x) == f64) {
                if (@abs(x - y) > 1e-6 * @max(1, @abs(x))) return false;
            } else if (x != y) return false;
        }
        return a.filter_on == b.filter_on and a.slope24 == b.slope24 and a.fenv_on == b.fenv_on;
    }
    /// Same amp envelope (times, levels, slopes, Time < Key).
    pub fn sameEnv(a: *const Simpler, b: *const Simpler) bool {
        inline for (.{ "att_ms", "att_slope", "dec_ms", "dec_slope", "sustain", "rel_ms", "rel_slope", "time_key" }) |name| {
            const x = @field(a, name);
            const y = @field(b, name);
            if (@abs(x - y) > 1e-6 * @max(1, @abs(x))) return false;
        }
        return true;
    }
    /// The amp envelope as a zone carries it.
    pub fn zoneEnv(s: *const Simpler) @import("core").project.ZoneEnv {
        return .{ .on = true, .a_ms = @floatCast(s.att_ms), .d_ms = @floatCast(s.dec_ms), .sus = @floatCast(s.sustain), .r_ms = @floatCast(s.rel_ms), .a_slope = @floatCast(s.att_slope), .d_slope = @floatCast(s.dec_slope), .r_slope = @floatCast(s.rel_slope), .time_key = @floatCast(s.time_key) };
    }
};

/// Live MidiVelocity with its default curve (Drive, Compand 0) and no randomness: a linear map of
/// velocity [Lowest, Lowest+Range] → [MinOut, MaxOut]. Returns null when the device does more.
pub const VelMap = struct {
    lo_in: f64 = 1,
    range: f64 = 127,
    lo_out: f64 = 1,
    hi_out: f64 = 127,

    pub fn of(d: *const Node) ?VelMap {
        if (d.manual("Drive", 0) != 0 or d.manual("Compand", 0) != 0 or d.manual("Random", 0) != 0) return null;
        // Operation 0 = velocity, 2 = both (note-on and note-off velocity); 1 = release only
        if (d.manual("Operation", 0) == 1) return .{};
        return .{
            .lo_in = d.manual("Lowest", 1),
            .range = d.manual("Range", 127),
            .lo_out = d.manual("MinOut", 1),
            .hi_out = d.manual("MaxOut", 127),
        };
    }
    pub fn identity(m: VelMap) bool {
        return m.lo_in <= 1 and m.lo_in + m.range >= 127 and m.lo_out <= 1 and m.hi_out >= 127;
    }
    pub fn map(m: VelMap, v: u8) u8 {
        const x = std.math.clamp(@as(f64, @floatFromInt(v)), m.lo_in, m.lo_in + @max(m.range, 1));
        const y = m.lo_out + (x - m.lo_in) / @max(m.range, 1) * (m.hi_out - m.lo_out);
        return @intFromFloat(std.math.clamp(@round(y), 1, 127));
    }
    /// The incoming velocities that land in `r` after the map (it is monotonic), or null.
    pub fn inverse(m: VelMap, r: Range) ?Range {
        var lo: u8 = 0;
        var hi: u8 = 0;
        var v: u8 = 1;
        while (v <= 127) : (v += 1) {
            const o = m.map(v);
            if (o < r.lo or o > r.hi) continue;
            if (lo == 0) lo = v;
            hi = v;
        }
        return if (lo == 0) null else .{ .lo = lo, .hi = hi };
    }
};

/// Live MidiVelocity with Drive = Compand = −0.165 (the Grand Piano preset's default "Soft /
/// Hard" macro), no randomness, full ranges: velocity 1 … 127 → the velocity Live plays (float),
/// recorded from Live 12.2.7's output on our own notes (§3e). Other curves are not modelled yet.
const gp_velocity_curve = [127]f32{
    1.992, 1.992, 1.992, 1.992, 2.074, 2.497, 2.965, 3.471, 4.013, 4.588,
    5.193, 5.827, 6.488, 7.175, 7.885, 8.617, 9.372, 10.146, 10.939, 11.750,
    12.579, 13.424, 14.284, 15.159, 16.048, 16.950, 17.864, 18.790, 19.726, 20.672,
    21.628, 22.593, 23.566, 24.546, 25.533, 26.526, 27.525, 28.528, 29.535, 30.546,
    31.560, 32.576, 33.594, 34.612, 35.631, 36.649, 37.667, 38.682, 39.695, 40.705,
    41.710, 42.711, 43.707, 44.696, 45.678, 46.653, 47.618, 48.574, 49.520, 50.454,
    51.375, 52.283, 53.176, 54.053, 54.913, 55.755, 56.576, 57.377, 58.154, 58.906,
    59.631, 60.326, 60.990, 61.618, 62.208, 62.754, 63.252, 63.693, 64.067, 64.355,
    64.501, 64.687, 65.001, 65.406, 65.885, 66.430, 67.036, 67.698, 68.413, 69.179,
    69.993, 70.855, 71.762, 72.713, 73.709, 74.746, 75.826, 76.946, 78.107, 79.308,
    80.549, 81.828, 83.146, 84.503, 85.897, 87.330, 88.799, 90.306, 91.850, 93.430,
    95.047, 96.701, 98.391, 100.117, 101.878, 103.676, 105.509, 107.378, 109.283, 111.223,
    113.198, 115.209, 117.255, 119.336, 121.452, 123.603, 125.789,
};

/// The velocity map of a MidiVelocity device we model as a table, or null.
pub fn velCurve(d: *const Node) ?*const [127]f32 {
    const near = struct {
        fn f(x: f64, y: f64) bool {
            return @abs(x - y) < 0.004;
        }
    }.f;
    if (!near(d.manual("Drive", 0), -0.165354) or !near(d.manual("Compand", 0), -0.165354)) return null;
    if (d.manual("Random", 0) != 0 or d.manual("Operation", 0) == 1 or d.manual("Mode", 0) != 0) return null;
    if (d.manual("Lowest", 1) > 1 or d.manual("Range", 127) < 126 or d.manual("MinOut", 1) > 1 or d.manual("MaxOut", 127) < 127) return null;
    return &gp_velocity_curve;
}

/// Simpler's settings → 3DAW sampler params (`core.fx.sampler`), as (param, real value) pairs.
/// With `live` = 1 the sampler runs Live's envelope, velocity and filter-modulation laws.
pub fn samplerParams(s: *const Simpler, out: *[32][2]f32) []const [2]f32 {
    const F = @import("core").fx.sampler;
    var n: usize = 0;
    const put = struct {
        fn f(o: *[32][2]f32, k: *usize, p: u32, v: f64) void {
            if (k.* == o.len or !std.math.isFinite(v)) return;
            o[k.*] = .{ @floatFromInt(p), @floatCast(v) };
            k.* += 1;
        }
    }.f;
    put(out, &n, F.live, 1);
    put(out, &n, F.volume, s.volume_db);
    put(out, &n, F.pan, s.pan);
    put(out, &n, F.transpose, s.transpose);
    put(out, &n, F.fine, s.fine);
    put(out, &n, F.amp_a, s.att_ms);
    put(out, &n, F.amp_d, s.dec_ms);
    put(out, &n, F.amp_s, s.sustain);
    put(out, &n, F.amp_r, s.rel_ms);
    put(out, &n, F.a_slope, s.att_slope);
    put(out, &n, F.d_slope, s.dec_slope);
    put(out, &n, F.r_slope, s.rel_slope);
    put(out, &n, F.time_key, s.time_key);
    put(out, &n, F.vel_amp, s.vel_vol);
    put(out, &n, F.glide, s.glide_ms);
    put(out, &n, F.rr, 0);
    // filter: 0 off, 1 LP 12, 2 LP 24, 3 HP 12, 4 BP 12. Live's Morph filter (type 4) at X 0,
    // 230 Hz, Vel 100 % measured transparent (the Grand Piano rack with the filter on and off
    // differs by 0.08 LU, §3e), so Morph imports open until its law is measured
    var ft: f64 = 0;
    if (s.filter_on and s.ftype != 4) {
        // 24 dB/oct: Live's two-stage modes (5–7), not our ladder (D100 round 6)
        ft = switch (s.ftype) {
            0 => if (s.slope24) 5 else 1,
            1 => if (s.slope24) 6 else 3,
            2 => if (s.slope24) 7 else 4,
            else => 0, // notch: no counterpart
        };
    }
    put(out, &n, F.filter, ft);
    put(out, &n, F.cutoff, s.freq);
    put(out, &n, F.reso, std.math.clamp(s.res, 0, 1));
    put(out, &n, F.vel_flt, std.math.clamp(s.mod_vel, 0, 4));
    put(out, &n, F.keytrack, std.math.clamp(s.mod_key, 0, 1));
    put(out, &n, F.fenv, if (s.fenv_on) s.fenv_amount else 0);
    return out[0..n];
}

// ------------------------------------------------------------------ Operator

/// Live Operator → the 3DAW FM synth (`core.fx.fm`) as (param, real value) pairs; `lost` gets
/// what has no counterpart yet (reported by the importer).
pub fn operatorParams(ar: std.mem.Allocator, op: *const Node, out: *[64][2]f32, lost: *std.ArrayList([]const u8)) ![]const [2]f32 {
    const F = @import("core").fx.fm;
    var n: usize = 0;
    const put = struct {
        fn f(o: *[64][2]f32, k: *usize, p: u32, v: f64) void {
            if (k.* == o.len or !std.math.isFinite(v)) return;
            o[k.*] = .{ @floatFromInt(p), @floatCast(v) };
            k.* += 1;
        }
    }.f;
    // Live's envelopes floor at −70 dB (0.000316): a level at the floor is silence
    const lvl = struct {
        fn f(x: f64) f64 {
            return if (x <= 0.000317) 0 else x;
        }
    }.f;
    var names: [4][16]u8 = undefined;
    for (0..4) |i| {
        const nm = try std.fmt.bufPrint(&names[i], "Operator.{d}", .{i});
        const o = op.child(nm) orelse return error.NotFlat;
        const coarse = o.manual("Tune/Coarse", 1);
        const fine = o.manual("Tune/Fine", 0);
        // Coarse 0 is the 0.5 ratio; Fine scales it by 1 + Fine/1000 (measured, §3e: Coarse 2
        // Fine 370 plays at 2.74 × the note)
        const ratio = (if (coarse < 0.5) 0.5 else coarse) * (1 + fine / 1000);
        put(out, &n, F.op(i, F.on), o.manual("IsOn", 1));
        put(out, &n, F.op(i, F.ratio), ratio);
        put(out, &n, F.op(i, F.fixed), o.manual("Tune/FixedFrequencyOn", 0));
        put(out, &n, F.op(i, F.fixed_hz), o.manual("Tune/FixedFrequency", 100));
        put(out, &n, F.op(i, F.level), o.manual("Volume", 1));
        put(out, &n, F.op(i, F.initial), lvl(o.manual("Envelope/AttackLevel", 0)));
        put(out, &n, F.op(i, F.peak), lvl(o.manual("Envelope/DecayLevel", 1)));
        put(out, &n, F.op(i, F.sustain), lvl(o.manual("Envelope/SustainLevel", 1)));
        put(out, &n, F.op(i, F.attack), o.manual("Envelope/AttackTime", 0.1));
        put(out, &n, F.op(i, F.decay), o.manual("Envelope/DecayTime", 600));
        put(out, &n, F.op(i, F.release), o.manual("Envelope/ReleaseTime", 50));
        put(out, &n, F.op(i, F.vel), o.manual("VelScale", 0) / 100);
        put(out, &n, F.feedback + @as(u32, @intCast(i)), o.manual("Feedback", 0) / 100);
        if (o.manual("IsOn", 1) >= 0.5) {
            if (o.manual("WaveForm", 0) != 0) try lost.append(ar, "oscillator waveforms other than sine");
            if (o.manual("KeyScale", 0) != 0) try lost.append(ar, "level key scaling");
            if (o.manual("Tune/FixedFrequencyOn", 0) >= 0.5 and o.manual("Tune/FixedFrequencyMulti", 0) != 0) try lost.append(ar, "fixed-frequency multiplier");
            if (o.manual("Envelope/LoopMode", 0) != 0) try lost.append(ar, "envelope loop");
            if (o.manual("Phase", 0) != 0) try lost.append(ar, "oscillator phase");
        }
    }
    const g = op.child("Globals") orelse return error.NotFlat;
    const vol = g.manual("Volume", 0.25);
    const alg: usize = @intFromFloat(std.math.clamp(g.manual("Algorithm", 0), 0, 10));
    if (!@import("dsp").inst.fm.known[alg]) try lost.append(ar, "exact routing of this algorithm (approximated)");
    put(out, &n, F.algorithm, g.manual("Algorithm", 0));
    put(out, &n, F.volume, if (vol <= 1e-7) -70 else 20 * std.math.log10(vol));
    put(out, &n, F.pan, g.manual("Panorama", 0));
    put(out, &n, F.tone, g.manual("Tone", 0.7));
    put(out, &n, F.spread, g.manual("SpreadAmount", 0) / 100);
    put(out, &n, F.transpose, g.manual("Transpose", 0));
    put(out, &n, F.retrigger, g.manual("RetriggerMode", 0));
    put(out, &n, F.voices, std.math.clamp(g.manual("NumVoices", 16), 1, 16));
    // D100 round 6: Time scales every envelope time by 2^(0.03·Time%) (Live 12.2.7, R5lab
    // O30–O32: ×0.352 at −50 %, ×2.83 at +50 %, attack and decay alike, any key)
    const et = op.manual("EnvScale/EnvTime", 0);
    if (et != 0) put(out, &n, F.time, std.math.clamp(std.math.exp2(0.03 * et), 0.01, 100));
    if (op.manual("EnvScale/EnvTimeKeyScale", 0) != 0) try lost.append(ar, "envelope Time < Key");
    var mask: f64 = 0;
    for (0..4) |i| {
        const nm = try std.fmt.bufPrint(&names[i], "Operator.{d}", .{i});
        if (op.child(nm)) |o| if (o.manual("Retrigger", 1) >= 0.5) {
            mask += @floatFromInt(@as(u8, 1) << @intCast(i));
        };
    }
    put(out, &n, F.retrig_mask, mask);
    if (op.manual("Filter/OnOff", 0) >= 0.5) try lost.append(ar, "filter");
    if (op.manual("PitchEnv/PitchEnvOn", 0) >= 0.5) try lost.append(ar, "pitch envelope");
    if (op.manual("Shaper/Type", 0) != 0) try lost.append(ar, "shaper");
    var lfo_used = false;
    for (0..4) |i| {
        const nm = try std.fmt.bufPrint(&names[i], "Operator.{d}", .{i});
        if (op.child(nm)) |o| if (o.manual("LfoOn", 0) >= 0.5) {
            lfo_used = true;
        };
    }
    if (op.manual("Lfo/LfoOn", 0) >= 0.5 and lfo_used) try lost.append(ar, "LFO");
    return out[0..n];
}

const testing = std.testing;

test "D100 rack macros: linear, geometric, fader and switch mappings (Live 12.2.7 values)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const xml =
        \\<InstrumentGroupDevice><MacroControls.0><Manual Value="0" /></MacroControls.0><MacroControls.1><Manual Value="56" /></MacroControls.1><MacroControls.2><Manual Value="60" /></MacroControls.2><MacroControls.3><Manual Value="107.950005" /></MacroControls.3><MacroControls.4><Manual Value="65" /></MacroControls.4>
        \\<Branches><InstrumentBranch><DeviceChain><MidiToAudioDeviceChain><Devices>
        \\ <GlueCompressor><On><KeyMidi><Channel Value="16" /><NoteOrController Value="0" /></KeyMidi><Manual Value="true" /><MidiCCOnOffThresholds><Min Value="1" /><Max Value="0" /></MidiCCOnOffThresholds></On></GlueCompressor>
        \\ <Eq8><Gain><KeyMidi><Channel Value="16" /><NoteOrController Value="1" /></KeyMidi><Manual Value="0" /><MidiControllerRange><Min Value="12" /><Max Value="-12" /></MidiControllerRange></Gain>
        \\  <IsOn><KeyMidi><Channel Value="16" /><NoteOrController Value="4" /></KeyMidi><Manual Value="true" /><MidiCCOnOffThresholds><Min Value="65" /><Max Value="63" /></MidiCCOnOffThresholds></IsOn></Eq8>
        \\ <InstrumentGroupDevice><MacroControls.5><KeyMidi><Channel Value="16" /><NoteOrController Value="2" /></KeyMidi><Manual Value="0" /><MidiControllerRange><Min Value="0" /><Max Value="127" /></MidiControllerRange></MacroControls.5>
        \\  <Branches><InstrumentBranch><DeviceChain><MidiToAudioDeviceChain><Devices><OriginalSimpler><ReleaseTime><KeyMidi><Channel Value="16" /><NoteOrController Value="5" /></KeyMidi><Manual Value="50" /><MidiControllerRange><Min Value="50" /><Max Value="8000" /></MidiControllerRange></ReleaseTime></OriginalSimpler></Devices></MidiToAudioDeviceChain></DeviceChain></InstrumentBranch></Branches></InstrumentGroupDevice>
        \\</Devices></MidiToAudioDeviceChain></DeviceChain>
        \\<MixerDevice><Volume><KeyMidi><Channel Value="16" /><NoteOrController Value="3" /></KeyMidi><Manual Value="1" /><MidiControllerRange><Min Value="0.0003162277571" /><Max Value="1.99526238" /></MidiControllerRange></Volume></MixerDevice>
        \\</InstrumentBranch></Branches></InstrumentGroupDevice>
    ;
    var root = try parse(ar, xml);
    try applyMacros(ar, &root);
    const br = root.at("Branches/InstrumentBranch").?;
    const devs = br.at("DeviceChain/MidiToAudioDeviceChain/Devices").?;
    try testing.expect(!devs.kids[0].on()); // Glue at macro 0: off (off inside [0, 1])
    try testing.expectApproxEqAbs(@as(f64, 1.417), devs.kids[1].manual("Gain", 9), 1e-3); // 12 → −12 at 56
    try testing.expect(devs.kids[1].manual("IsOn", 1) == 0); // 65 lies in [63, 65]: off
    // inner macro 5 follows outer macro 2 (60); release 50 … 8000 ms geometric → 550 ms (Live shows 550)
    try testing.expectApproxEqAbs(@as(f64, 550), devs.kids[2].at("Branches/InstrumentBranch/DeviceChain/MidiToAudioDeviceChain/Devices/OriginalSimpler").?.manual("ReleaseTime", 0), 1);
    // chain volume at macro 107.95 = fader 0.85 = 0 dB
    try testing.expectApproxEqAbs(@as(f64, 1), br.manual("MixerDevice/Volume", 0), 0.01);
}

test "D100 rack: DOM, chains, Simpler zones and settings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const xml =
        \\<InstrumentGroupDevice Id="1"><On><Manual Value="true" /></On><Branches>
        \\ <InstrumentBranch Id="0"><DeviceChain><MidiToAudioDeviceChain Id="0"><Devices>
        \\  <MidiVelocity Id="1"><On><Manual Value="true" /></On><Drive><Manual Value="0" /></Drive><Compand><Manual Value="0" /></Compand><Random><Manual Value="0" /></Random><Operation><Manual Value="2" /></Operation><MaxOut><Manual Value="127" /></MaxOut><MinOut><Manual Value="1" /></MinOut><Range><Manual Value="127" /></Range><Lowest><Manual Value="1" /></Lowest></MidiVelocity>
        \\  <InstrumentGroupDevice Id="2"><On><Manual Value="true" /></On><Branches>
        \\   <InstrumentBranch Id="0"><DeviceChain><MidiToAudioDeviceChain Id="0"><Devices>
        \\    <OriginalSimpler Id="3"><On><Manual Value="true" /></On><Player><MultiSampleMap><SampleParts>
        \\     <MultiSamplePart Id="0"><IsActive Value="true" /><KeyRange><Min Value="21" /><Max Value="23" /><CrossfadeMin Value="21" /><CrossfadeMax Value="23" /></KeyRange><VelocityRange><Min Value="125" /><Max Value="127" /><CrossfadeMin Value="125" /><CrossfadeMax Value="127" /></VelocityRange><RootKey Value="22" /><Detune Value="9" /><Panorama Value="0" /><Volume Value="1" /><SampleStart Value="0" /><SampleEnd Value="574019" />
        \\      <SampleRef><FileRef><RelativePath Value="Samples/a.aif" /><Path Value="/x/Samples/a.aif" /></FileRef><DefaultDuration Value="574020" /><DefaultSampleRate Value="44100" /></SampleRef></MultiSamplePart>
        \\    </SampleParts></MultiSampleMap></Player>
        \\    <VolumeAndPan><Volume><Manual Value="-8" /></Volume><VolumeVelScale><Manual Value="0.35" /></VolumeVelScale><Envelope><ReleaseTime><Manual Value="50" /></ReleaseTime></Envelope></VolumeAndPan>
        \\    <Filter><IsOn><Manual Value="true" /></IsOn><Slot><Value><SimplerFilter Id="0"><Type><Manual Value="4" /></Type><Freq><Manual Value="230" /></Freq><ModByVelocity><Manual Value="1" /></ModByVelocity></SimplerFilter></Value></Slot></Filter>
        \\    </OriginalSimpler>
        \\   </Devices></MidiToAudioDeviceChain></DeviceChain><MixerDevice><Speaker><Manual Value="true" /></Speaker><Volume><Manual Value="0.5" /></Volume></MixerDevice>
        \\   <ZoneSettings><KeyRange><Min Value="0" /><Max Value="60" /><CrossfadeMin Value="0" /><CrossfadeMax Value="60" /></KeyRange></ZoneSettings></InstrumentBranch>
        \\   <InstrumentBranch Id="1"><DeviceChain><MidiToAudioDeviceChain Id="0"><Devices><OriginalSimpler Id="4"><On><Manual Value="true" /></On></OriginalSimpler></Devices></MidiToAudioDeviceChain></DeviceChain><MixerDevice><Speaker><Manual Value="false" /></Speaker></MixerDevice></InstrumentBranch>
        \\  </Branches></InstrumentGroupDevice>
        \\  <Eq8 Id="5"><On><Manual Value="true" /></On></Eq8>
        \\ </Devices></MidiToAudioDeviceChain></DeviceChain><MixerDevice><Speaker><Manual Value="true" /></Speaker><Volume><Manual Value="2" /></Volume><Panorama><Manual Value="0.25" /></Panorama></MixerDevice></InstrumentBranch>
        \\</Branches></InstrumentGroupDevice>
    ;
    const root = try parse(ar, xml);
    try testing.expectEqualStrings("InstrumentGroupDevice", root.tag);
    try testing.expect(std.mem.endsWith(u8, root.kids[1].raw, "</Branches>"));
    const f = try flatten(ar, &root);
    try testing.expectEqual(@as(usize, 1), f.voices.items.len); // the muted chain is skipped
    const v = f.voices.items[0];
    try testing.expectEqual(@as(u8, 60), v.key.hi);
    try testing.expectEqual(@as(f64, 1), v.gain); // single outer chain: its volume is post_gain
    try testing.expectEqual(@as(f64, 1), f.post_gain); // outer chain 2 × inner single chain 0.5
    try testing.expectEqual(@as(f64, 0.25), f.post_pan);
    try testing.expectEqual(@as(usize, 1), f.midi_fx.items.len);
    try testing.expect(VelMap.of(f.midi_fx.items[0]).?.identity());
    try testing.expectEqual(@as(usize, 1), f.audio_fx.items.len);
    try testing.expectEqualStrings("Eq8", f.audio_fx.items[0].tag);
    // the inner rack has two chains (one muted): the single active one is still "one"
    const ps = try parts(ar, v.simpler);
    try testing.expectEqual(@as(usize, 1), ps.len);
    try testing.expectEqual(@as(u8, 22), ps[0].root);
    try testing.expectEqual(@as(u8, 125), ps[0].vel.lo);
    try testing.expectEqual(@as(f64, 44100), ps[0].rate);
    try testing.expectEqualStrings("/x/Samples/a.aif", ps[0].abs_path);
    const s = try Simpler.of(ar, v.simpler);
    try testing.expectEqual(@as(f64, -8), s.volume_db);
    try testing.expect(s.filter_on);
    try testing.expectEqual(@as(i64, 4), s.ftype);
    try testing.expectEqual(@as(f64, 230), s.freq);
    try testing.expectEqual(@as(f64, 50), s.rel_ms);
    try testing.expect(s.sameSound(&s));
}

test "D100 render parity R5: Simplers that differ only in their envelopes, Time < Key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    // the Grand Piano rack's Lower and Upper Simplers (their macro-set values)
    const lower =
        \\<OriginalSimpler><VolumeAndPan><Volume><Manual Value="-8" /></Volume><Envelope><DecayTime><Manual Value="6000" /></DecayTime><DecaySlope><Manual Value="0.3" /></DecaySlope><ReleaseTime><Manual Value="549.9" /></ReleaseTime><ReleaseSlope><Manual Value="1" /></ReleaseSlope></Envelope></VolumeAndPan>
        \\<Globals><EnvScale><EnvTime><Manual Value="0" /></EnvTime><EnvTimeKeyScale><Manual Value="30" /></EnvTimeKeyScale></EnvScale></Globals></OriginalSimpler>
    ;
    const upper =
        \\<OriginalSimpler><VolumeAndPan><Volume><Manual Value="-10" /></Volume><Envelope><DecayTime><Manual Value="8000" /></DecayTime><DecaySlope><Manual Value="-1" /></DecaySlope><ReleaseTime><Manual Value="1424.6" /></ReleaseTime><ReleaseSlope><Manual Value="0" /></ReleaseSlope></Envelope></VolumeAndPan>
        \\<Globals><EnvScale><EnvTimeKeyScale><Manual Value="0" /></EnvTimeKeyScale></EnvScale></Globals></OriginalSimpler>
    ;
    const a = try Simpler.of(ar, &try parse(ar, lower));
    const b = try Simpler.of(ar, &try parse(ar, upper));
    try testing.expectEqual(@as(f64, 30), a.time_key);
    try testing.expect(a.sameSound(&b)); // one sampler …
    try testing.expect(!a.sameEnv(&b)); // … whose zones carry their own envelopes
    const e = b.zoneEnv();
    try testing.expect(e.on);
    try testing.expectApproxEqAbs(@as(f32, 1424.6), e.r_ms, 0.01);
    try testing.expectEqual(@as(f32, 0), e.r_slope);
    try testing.expectEqual(@as(f32, 30), a.zoneEnv().time_key);
}

test "D100 round 6: Operator's Time scales envelope times by 2^(0.03·Time)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var ops: [4][]const u8 = undefined;
    for (&ops, 0..) |*o, i| o.* = try std.fmt.allocPrint(ar, "<Operator.{d}><IsOn><Manual Value=\"true\" /></IsOn></Operator.{d}>", .{ i, i });
    const xml = try std.mem.concat(ar, u8, &.{ "<Operator>", ops[0], ops[1], ops[2], ops[3], "<Globals><Algorithm><Manual Value=\"1\" /></Algorithm></Globals><EnvScale><EnvTime><Manual Value=\"50\" /></EnvTime></EnvScale></Operator>" });
    const root = try parse(ar, xml);
    var lost: std.ArrayList([]const u8) = .empty;
    var buf: [64][2]f32 = undefined;
    const ps = try operatorParams(ar, &root, &buf, &lost);
    const F = @import("core").fx.fm;
    const t = for (ps) |pv| {
        if (@as(u32, @intFromFloat(pv[0])) == F.time) break pv[1];
    } else return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 2.828), t, 0.01); // Live: ×2.83 at +50 %
}
