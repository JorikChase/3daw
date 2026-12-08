//! Test-only CLAP plugin built from Zig (`libtdaw_testplug.dylib`, loaded as a plain dylib).
//! "com.3daw.test.delay-gain": stereo, output = input delayed by `latency_samples` × gain.
//! Params: 1 gain (0..2), 2 crash (segfaults in process), 3 hang (spins forever in process),
//! 4 level (0..1, linear, sample-accurate, modulatable: plays clamp(level + mod)), 5 touch (on
//! set: emits an editor-style gesture on gain → 1.5 through out events), 6 probe (asks the host
//! for the "3daw.test-marker" extension from inside process, so tests can see the crash marker).
//! Output = input delayed by `latency_samples` × gain × level, gain/level changing at event times.
//! State: "TDTP" + gain (f64 LE). Gives the tests a deterministic plugin for latency, state,
//! params and sandbox crash/hang isolation, whatever is installed on the machine.
//!
//! M4: "com.3daw.test.synth": an instrument with no audio input, one CLAP+MIDI note port and a
//! stereo output. Each note is a sine (cosine phase, so its first sample is non-zero: tests find
//! onsets exactly) at amplitude velocity × 0.25, stopped on the exact note-off sample. Note
//! expressions: tuning (semitones) moves the pitch, pan moves it left/right; pressure and
//! brightness are kept but silent. Raw MIDI note on/off work too (live input).
const std = @import("std");
const k = @import("clap_abi.zig");

pub const latency_samples = 64;
const P_GAIN = 1;
const P_CRASH = 2;
const P_HANG = 3;
const P_LEVEL = 4;
const P_TOUCH = 5;
const P_PROBE = 6;

const Data = struct {
    plugin: k.Plugin,
    host: *const k.Host,
    gain: f64 = 1,
    level: f64 = 1,
    level_mod: f64 = 0,
    touch: bool = false,
    probe: bool = false,
    crash: bool = false,
    hang: bool = false,
    ring: [2][latency_samples]f32 = @splat(@splat(0)),
    pos: usize = 0,
};

const features = [_:null]?[*:0]const u8{ "audio-effect", "delay", null };
const desc = k.PluginDescriptor{
    .clap_version = .{},
    .id = "com.3daw.test.delay-gain",
    .name = "3DAW Test Delay-Gain",
    .vendor = "3DAW",
    .url = null,
    .manual_url = null,
    .support_url = null,
    .version = "1.0.0",
    .description = "test plugin",
    .features = &features,
};

fn data(p: *const k.Plugin) *Data {
    return @ptrCast(@alignCast(p.plugin_data.?));
}

fn pInit(_: *const k.Plugin) callconv(.c) bool {
    return true;
}
fn pDestroy(p: *const k.Plugin) callconv(.c) void {
    std.heap.c_allocator.destroy(data(p));
}
fn pActivate(_: *const k.Plugin, _: f64, _: u32, _: u32) callconv(.c) bool {
    return true;
}
fn pVoid(_: *const k.Plugin) callconv(.c) void {}
fn pTrue(_: *const k.Plugin) callconv(.c) bool {
    return true;
}
fn pReset(p: *const k.Plugin) callconv(.c) void {
    data(p).ring = @splat(@splat(0));
}

fn applyOne(d: *Data, h: *const k.EventHeader) void {
    if (h.space_id != 0) return;
    if (h.type == k.EVENT_PARAM_MOD) {
        const ev: *const k.EventParamValue = @ptrCast(@alignCast(h)); // same layout, value = amount
        if (ev.param_id == P_LEVEL) d.level_mod = ev.value;
        return;
    }
    if (h.type != k.EVENT_PARAM_VALUE) return;
    const ev: *const k.EventParamValue = @ptrCast(@alignCast(h));
    switch (ev.param_id) {
        P_GAIN => d.gain = ev.value,
        P_CRASH => d.crash = ev.value >= 0.5,
        P_HANG => d.hang = ev.value >= 0.5,
        P_LEVEL => d.level = ev.value,
        P_TOUCH => d.touch = ev.value >= 0.5,
        P_PROBE => d.probe = ev.value >= 0.5,
        else => {},
    }
}

/// Editor-style edit: gesture begin, value, gesture end on gain (what a knob drag reports).
fn emitTouch(d: *Data, out: *const k.OutputEvents) void {
    if (!d.touch) return;
    d.touch = false;
    d.gain = 1.5;
    const b = k.EventParamGesture{ .header = .{ .size = @sizeOf(k.EventParamGesture), .time = 0, .type = k.EVENT_PARAM_GESTURE_BEGIN }, .param_id = P_GAIN };
    const v = k.EventParamValue{ .header = .{ .size = @sizeOf(k.EventParamValue), .time = 0, .type = k.EVENT_PARAM_VALUE }, .param_id = P_GAIN, .cookie = null, .value = 1.5 };
    const e = k.EventParamGesture{ .header = .{ .size = @sizeOf(k.EventParamGesture), .time = 0, .type = k.EVENT_PARAM_GESTURE_END }, .param_id = P_GAIN };
    _ = out.try_push(out, &b.header);
    _ = out.try_push(out, &v.header);
    _ = out.try_push(out, &e.header);
}

fn pProcess(p: *const k.Plugin, pr: *const k.Process) callconv(.c) k.ProcessStatus {
    const d = data(p);
    const in = pr.audio_inputs orelse return k.PROCESS_ERROR;
    const out = pr.audio_outputs orelse return k.PROCESS_ERROR;
    const ic = in.data32.?;
    const oc = out.data32.?;
    const evs = pr.in_events;
    const nev = evs.size(evs);
    var ei: u32 = 0;
    var pos = d.pos;
    for (0..pr.frames_count) |f| {
        while (ei < nev) : (ei += 1) {
            const h = evs.get(evs, ei) orelse continue;
            if (h.time > f) break;
            applyOne(d, h);
        }
        if (f == 0) {
            if (d.crash) {
                const bad: *allowzero volatile u32 = @ptrFromInt(0);
                bad.* = 0xdead; // deliberate segfault
            }
            while (d.hang) std.atomic.spinLoopHint(); // deliberate hang
            if (d.probe) {
                d.probe = false;
                _ = d.host.get_extension(d.host, "3daw.test-marker");
            }
        }
        const g: f32 = @floatCast(d.gain);
        const l: f32 = @floatCast(std.math.clamp(d.level + d.level_mod, 0, 1));
        for (0..2) |c| {
            const x = ic[@min(c, in.channel_count - 1)][f];
            oc[c][f] = d.ring[c][pos] * g * l;
            d.ring[c][pos] = x;
        }
        pos = (pos + 1) % latency_samples;
    }
    while (ei < nev) : (ei += 1) if (evs.get(evs, ei)) |h| applyOne(d, h);
    d.pos = pos;
    emitTouch(d, pr.out_events);
    return 1; // CONTINUE
}

// ---- extensions
fn latGet(_: *const k.Plugin) callconv(.c) u32 {
    return latency_samples;
}
const ext_latency = k.PluginLatency{ .get = latGet };

fn portCount(_: *const k.Plugin, _: bool) callconv(.c) u32 {
    return 1;
}
fn portGet(_: *const k.Plugin, index: u32, is_input: bool, info: *k.AudioPortInfo) callconv(.c) bool {
    if (index != 0) return false;
    info.* = .{ .id = if (is_input) 0 else 1, .name = @splat(0), .flags = 1, .channel_count = 2, .port_type = "stereo", .in_place_pair = k.INVALID_ID };
    @memcpy(info.name[0..4], "main");
    return true;
}
const ext_ports = k.PluginAudioPorts{ .count = portCount, .get = portGet };

const ParamDef = struct { id: u32, name: []const u8, min: f64, max: f64, def: f64, stepped: bool };
const pdefs = [_]ParamDef{
    .{ .id = P_GAIN, .name = "Gain", .min = 0, .max = 2, .def = 1, .stepped = false },
    .{ .id = P_CRASH, .name = "Crash", .min = 0, .max = 1, .def = 0, .stepped = true },
    .{ .id = P_HANG, .name = "Hang", .min = 0, .max = 1, .def = 0, .stepped = true },
    .{ .id = P_LEVEL, .name = "Level", .min = 0, .max = 1, .def = 1, .stepped = false },
    .{ .id = P_TOUCH, .name = "Touch", .min = 0, .max = 1, .def = 0, .stepped = true },
    .{ .id = P_PROBE, .name = "Probe", .min = 0, .max = 1, .def = 0, .stepped = true },
};
fn parCount(_: *const k.Plugin) callconv(.c) u32 {
    return pdefs.len;
}
fn parInfo(_: *const k.Plugin, i: u32, info: *k.ParamInfo) callconv(.c) bool {
    if (i >= pdefs.len) return false;
    const d = pdefs[i];
    info.* = .{ .id = d.id, .flags = (if (d.stepped) k.PARAM_IS_STEPPED else 0) | (1 << 5), .cookie = null, .name = @splat(0), .module = @splat(0), .min_value = d.min, .max_value = d.max, .default_value = d.def };
    @memcpy(info.name[0..d.name.len], d.name);
    return true;
}
fn parValue(p: *const k.Plugin, id: k.clap_id, out: *f64) callconv(.c) bool {
    const d = data(p);
    out.* = switch (id) {
        P_GAIN => d.gain,
        P_CRASH => @floatFromInt(@intFromBool(d.crash)),
        P_HANG => @floatFromInt(@intFromBool(d.hang)),
        P_LEVEL => d.level,
        P_TOUCH, P_PROBE => 0,
        else => return false,
    };
    return true;
}
fn parToText(_: *const k.Plugin, id: k.clap_id, v: f64, out: [*]u8, cap: u32) callconv(.c) bool {
    _ = std.fmt.bufPrintZ(out[0..cap], "{d:.3}{s}", .{ v, if (id == P_GAIN) "x" else "" }) catch return false;
    return true;
}
fn parFromText(_: *const k.Plugin, _: k.clap_id, t: [*:0]const u8, out: *f64) callconv(.c) bool {
    out.* = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, std.mem.span(t), "x ")) catch return false;
    return true;
}
fn parFlush(p: *const k.Plugin, in: *const k.InputEvents, out: *const k.OutputEvents) callconv(.c) void {
    const d = data(p);
    var i: u32 = 0;
    while (i < in.size(in)) : (i += 1) if (in.get(in, i)) |h| applyOne(d, h);
    emitTouch(d, out);
}
const ext_params = k.PluginParams{ .count = parCount, .get_info = parInfo, .get_value = parValue, .value_to_text = parToText, .text_to_value = parFromText, .flush = parFlush };

fn stSave(p: *const k.Plugin, s: *const k.OStream) callconv(.c) bool {
    var b: [12]u8 = undefined;
    @memcpy(b[0..4], "TDTP");
    std.mem.writeInt(u64, b[4..12], @bitCast(data(p).gain), .little);
    return s.write(s, &b, b.len) == b.len;
}
fn stLoad(p: *const k.Plugin, s: *const k.IStream) callconv(.c) bool {
    var b: [12]u8 = undefined;
    var got: usize = 0;
    while (got < b.len) {
        const n = s.read(s, &b[got], b.len - got);
        if (n <= 0) return false;
        got += @intCast(n);
    }
    if (!std.mem.eql(u8, b[0..4], "TDTP")) return false;
    data(p).gain = @bitCast(std.mem.readInt(u64, b[4..12], .little));
    return true;
}
const ext_state = k.PluginState{ .save = stSave, .load = stLoad };

fn pExt(_: *const k.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const s = std.mem.span(id);
    if (std.mem.eql(u8, s, k.EXT_LATENCY)) return &ext_latency;
    if (std.mem.eql(u8, s, k.EXT_AUDIO_PORTS)) return &ext_ports;
    if (std.mem.eql(u8, s, k.EXT_PARAMS)) return &ext_params;
    if (std.mem.eql(u8, s, k.EXT_STATE)) return &ext_state;
    return null;
}

// ---- M4 test synth

pub const synth_id = "com.3daw.test.synth";
pub const synth_amp: f64 = 0.25;
const max_voices = 32;

const Voice = struct {
    on: bool = false,
    key: i16 = 0,
    channel: i16 = 0,
    note_id: i32 = -1,
    vel: f64 = 0,
    phase: f64 = 0,
    tuning: f64 = 0,
    pan: f64 = 0.5,
    pressure: f64 = 0,
    brightness: f64 = 0.5,
};

const Synth = struct {
    plugin: k.Plugin,
    sr: f64 = 48_000,
    voices: [max_voices]Voice = @splat(.{}),
    /// MIDI depth: CC 7 (volume) scales the output, for CC-lane tests.
    vol: f64 = 1,
    next: usize = 0,
};

const synth_features = [_:null]?[*:0]const u8{ "instrument", "synthesizer", null };
const synth_desc = k.PluginDescriptor{
    .clap_version = .{},
    .id = synth_id,
    .name = "3DAW Test Synth",
    .vendor = "3DAW",
    .url = null,
    .manual_url = null,
    .support_url = null,
    .version = "1.0.0",
    .description = "test instrument",
    .features = &synth_features,
};

fn sdata(p: *const k.Plugin) *Synth {
    return @ptrCast(@alignCast(p.plugin_data.?));
}
fn sDestroy(p: *const k.Plugin) callconv(.c) void {
    std.heap.c_allocator.destroy(sdata(p));
}
fn sActivate(p: *const k.Plugin, sr: f64, _: u32, _: u32) callconv(.c) bool {
    sdata(p).sr = sr;
    return true;
}
fn sReset(p: *const k.Plugin) callconv(.c) void {
    sdata(p).voices = @splat(.{});
}

fn noteOn(s: *Synth, key: i16, ch: i16, id: i32, vel: f64) void {
    var slot: ?*Voice = null;
    for (&s.voices) |*v| if (!v.on) {
        slot = v;
        break;
    };
    const v = slot orelse blk: {
        s.next = (s.next + 1) % max_voices;
        break :blk &s.voices[s.next];
    };
    v.* = .{ .on = true, .key = key, .channel = ch, .note_id = id, .vel = vel, .phase = 0.25 };
}

fn noteOff(s: *Synth, key: i16, ch: i16, id: i32) void {
    for (&s.voices) |*v| if (v.on and (if (id >= 0) v.note_id == id else (v.key == key and (ch < 0 or v.channel == ch)))) {
        v.on = false;
    };
}

fn sApply(s: *Synth, h: *const k.EventHeader) void {
    if (h.space_id != 0) return;
    switch (h.type) {
        k.EVENT_NOTE_ON, k.EVENT_NOTE_OFF => {
            const e: *const k.EventNote = @ptrCast(@alignCast(h));
            if (h.type == k.EVENT_NOTE_ON and e.velocity > 0) noteOn(s, e.key, e.channel, e.note_id, e.velocity) else noteOff(s, e.key, e.channel, e.note_id);
        },
        k.EVENT_NOTE_EXPRESSION => {
            const e: *const k.EventNoteExpression = @ptrCast(@alignCast(h));
            for (&s.voices) |*v| if (v.on and (if (e.note_id >= 0) v.note_id == e.note_id else v.key == e.key)) switch (e.expression_id) {
                2 => v.tuning = e.value,
                1 => v.pan = e.value,
                6 => v.pressure = e.value,
                5 => v.brightness = e.value,
                else => {},
            };
        },
        k.EVENT_MIDI => {
            const e: *const k.EventMidi = @ptrCast(@alignCast(h));
            const st = e.data[0] & 0xF0;
            const ch: i16 = e.data[0] & 0x0F;
            if (st == 0x90 and e.data[2] > 0) noteOn(s, e.data[1], ch, -1, @as(f64, @floatFromInt(e.data[2])) / 127);
            if (st == 0x80 or (st == 0x90 and e.data[2] == 0)) noteOff(s, e.data[1], ch, -1);
            if (st == 0xB0 and e.data[1] == 7) s.vol = @as(f64, @floatFromInt(e.data[2])) / 127;
        },
        else => {},
    }
}

fn sProcess(p: *const k.Plugin, pr: *const k.Process) callconv(.c) k.ProcessStatus {
    const s = sdata(p);
    const out = pr.audio_outputs orelse return k.PROCESS_ERROR;
    const oc = out.data32.?;
    const evs = pr.in_events;
    const nev = evs.size(evs);
    var ei: u32 = 0;
    for (0..pr.frames_count) |f| {
        while (ei < nev) : (ei += 1) {
            const h = evs.get(evs, ei) orelse continue;
            if (h.time > f) break;
            sApply(s, h);
        }
        var l: f64 = 0;
        var r: f64 = 0;
        for (&s.voices) |*v| if (v.on) {
            const x = synth_amp * v.vel * @cos(2 * std.math.pi * (v.phase - 0.25));
            l += x * @min(1, 2 * (1 - v.pan));
            r += x * @min(1, 2 * v.pan);
            const hz = 440 * std.math.pow(f64, 2, (@as(f64, @floatFromInt(v.key)) - 69 + v.tuning) / 12);
            v.phase = @mod(v.phase + hz / s.sr, 1);
        };
        oc[0][f] = @floatCast(l * s.vol);
        oc[1][f] = @floatCast(r * s.vol);
    }
    while (ei < nev) : (ei += 1) if (evs.get(evs, ei)) |h| sApply(s, h);
    return 1;
}

fn sPortCount(_: *const k.Plugin, is_input: bool) callconv(.c) u32 {
    return if (is_input) 0 else 1;
}
fn sPortGet(_: *const k.Plugin, index: u32, is_input: bool, info: *k.AudioPortInfo) callconv(.c) bool {
    if (index != 0 or is_input) return false;
    info.* = .{ .id = 1, .name = @splat(0), .flags = 1, .channel_count = 2, .port_type = "stereo", .in_place_pair = k.INVALID_ID };
    @memcpy(info.name[0..4], "main");
    return true;
}
const synth_ports = k.PluginAudioPorts{ .count = sPortCount, .get = sPortGet };
fn nPortCount(_: *const k.Plugin, is_input: bool) callconv(.c) u32 {
    return if (is_input) 1 else 0;
}
fn nPortGet(_: *const k.Plugin, index: u32, is_input: bool, info: *k.NotePortInfo) callconv(.c) bool {
    if (index != 0 or !is_input) return false;
    info.* = .{ .id = 0, .supported_dialects = k.NOTE_DIALECT_CLAP | k.NOTE_DIALECT_MIDI, .preferred_dialect = k.NOTE_DIALECT_CLAP, .name = @splat(0) };
    @memcpy(info.name[0..5], "notes");
    return true;
}
const synth_note_ports = k.PluginNotePorts{ .count = nPortCount, .get = nPortGet };
fn sExt(_: *const k.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const s = std.mem.span(id);
    if (std.mem.eql(u8, s, k.EXT_AUDIO_PORTS)) return &synth_ports;
    if (std.mem.eql(u8, s, k.EXT_NOTE_PORTS)) return &synth_note_ports;
    return null;
}

fn createSynth() ?*const k.Plugin {
    const s = std.heap.c_allocator.create(Synth) catch return null;
    s.* = .{ .plugin = .{
        .desc = &synth_desc,
        .plugin_data = s,
        .init = pInit,
        .destroy = sDestroy,
        .activate = sActivate,
        .deactivate = pVoid,
        .start_processing = pTrue,
        .stop_processing = pVoid,
        .reset = sReset,
        .process = sProcess,
        .get_extension = sExt,
        .on_main_thread = pVoid,
    } };
    return &s.plugin;
}

// ---- factory + entry
fn facCount(_: *const k.PluginFactory) callconv(.c) u32 {
    return 2;
}
fn facDesc(_: *const k.PluginFactory, i: u32) callconv(.c) ?*const k.PluginDescriptor {
    return switch (i) {
        0 => &desc,
        1 => &synth_desc,
        else => null,
    };
}
fn facCreate(_: *const k.PluginFactory, host: *const k.Host, id: [*:0]const u8) callconv(.c) ?*const k.Plugin {
    if (std.mem.eql(u8, std.mem.span(id), synth_id)) return createSynth();
    if (!std.mem.eql(u8, std.mem.span(id), std.mem.span(desc.id))) return null;
    const d = std.heap.c_allocator.create(Data) catch return null;
    d.* = .{ .host = host, .plugin = .{
        .desc = &desc,
        .plugin_data = d,
        .init = pInit,
        .destroy = pDestroy,
        .activate = pActivate,
        .deactivate = pVoid,
        .start_processing = pTrue,
        .stop_processing = pVoid,
        .reset = pReset,
        .process = pProcess,
        .get_extension = pExt,
        .on_main_thread = pVoid,
    } };
    return &d.plugin;
}
const factory = k.PluginFactory{ .get_plugin_count = facCount, .get_plugin_descriptor = facDesc, .create_plugin = facCreate };

fn entryInit(_: [*:0]const u8) callconv(.c) bool {
    return true;
}
fn entryDeinit() callconv(.c) void {}
fn entryFactory(id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    if (std.mem.eql(u8, std.mem.span(id), k.PLUGIN_FACTORY_ID)) return &factory;
    return null;
}

export const clap_entry = k.PluginEntry{ .clap_version = .{}, .init = entryInit, .deinit = entryDeinit, .get_factory = entryFactory };
