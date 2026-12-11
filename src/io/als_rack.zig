//! D100 live-devices: Live's racks and Simpler in an `.als` → 3DAW's sampler + the chain's effects.
//!
//! Clean-room (D2, D25): only the XML the set stores is read (the device's own element, kept in
//! `DevX.raw`); the meaning of each value follows Live's manual and was calibrated black-box on
//! renders of our own test notes and signals (docs/tests/render-parity/report.md §3d).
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
        };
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
    /// (they go into the zones).
    pub fn sameSound(a: *const Simpler, b: *const Simpler) bool {
        inline for (.{ "vel_vol", "transpose", "fine", "att_ms", "att_slope", "dec_ms", "dec_slope", "sustain", "rel_ms", "rel_slope", "ftype", "freq", "res", "morph", "drive", "mod_vel", "mod_key", "fenv_amount", "glide_ms" }) |name| {
            const x = @field(a, name);
            const y = @field(b, name);
            if (@TypeOf(x) == f64) {
                if (@abs(x - y) > 1e-6 * @max(1, @abs(x))) return false;
            } else if (x != y) return false;
        }
        return a.filter_on == b.filter_on and a.slope24 == b.slope24 and a.fenv_on == b.fenv_on;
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
    put(out, &n, F.vel_amp, s.vel_vol);
    put(out, &n, F.glide, s.glide_ms);
    put(out, &n, F.rr, 0);
    // filter: 0 off, 1 LP 12, 2 LP 24, 3 HP 12, 4 BP 12 (Live's Morph: X 0 = LP, .5 = BP, 1 = HP)
    var ft: f64 = 0;
    if (s.filter_on) {
        const t: i64 = if (s.ftype == 4) (if (s.morph < 0.25) 0 else if (s.morph < 0.75) 2 else 1) else s.ftype;
        ft = switch (t) {
            0 => if (s.slope24) 2 else 1,
            1 => 3,
            2 => 4,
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
        // Coarse 0 is the 0.5 ratio; Fine adds thousandths of the coarse step (fitted, §3d)
        const ratio = if (coarse < 0.5) 0.5 * (1 + fine / 1000) else coarse + fine / 1000;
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
    put(out, &n, F.algorithm, g.manual("Algorithm", 0));
    put(out, &n, F.volume, if (vol <= 1e-7) -70 else 20 * std.math.log10(vol));
    put(out, &n, F.pan, g.manual("Panorama", 0));
    put(out, &n, F.tone, g.manual("Tone", 0.7));
    put(out, &n, F.spread, g.manual("SpreadAmount", 0) / 100);
    put(out, &n, F.transpose, g.manual("Transpose", 0));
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
