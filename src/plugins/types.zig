//! Shared plugin types (WS-P).
const std = @import("std");
const core = @import("core");

pub const Format = core.project.PluginFormat; // vst3, au, clap

/// One catalog entry (one plugin class; a bundle may hold several).
/// Strings are owned by whoever made the Info (the Catalog's arena, or the caller).
pub const Info = struct {
    format: Format,
    /// Same id as `core.PluginRef.uid`: VST3 class id (32 hex chars), AU "type:subtype:manufacturer",
    /// CLAP plugin id.
    uid: []const u8,
    name: []const u8,
    vendor: []const u8 = "",
    version: []const u8 = "",
    is_instrument: bool = false,
    /// D156: the plug-in's own category metadata, `|`-separated as the format gives it: VST3
    /// sub-categories ("Fx|EQ", from moduleinfo.json or the factory), AU component type plus
    /// JUCE's category ("aufx|Effect"), CLAP features ("audio-effect|equalizer|stereo"). Empty
    /// when the cache predates it and the bundle carries no readable metadata.
    category: []const u8 = "",
    /// Main-bus channel counts as the plugin reports them (VST3/AU include sidechain buses).
    n_in: u32 = 2,
    n_out: u32 = 2,
    /// VST3/CLAP bundle path; AU: JUCE identifier ("AudioUnit:Effects/aufx,dely,appl").
    path: []const u8 = "",
    /// Bundle key at scan time (meta.bundleKey: newest mtime + size of binaries and Info.plist);
    /// rescans skip bundles whose path, mtime and size are unchanged.
    mtime: i64 = 0,
    size: u64 = 0,
    /// false = listed from metadata only (moduleinfo.json, Info.plist, AU registry, CLAP
    /// descriptor): nothing was instantiated, so channel counts are defaults until first load.
    probed: bool = true,
};

/// A plugin parameter, normalised like every value in 3DAW (core.ParamAddr, D51).
pub const Param = struct {
    /// Stable format id: CLAP clap_id, VST3 ParamID, AU parameter id.
    id: u32,
    name: []const u8,
    /// Always 0..1: `value` and `default` are normalised for every format. (Kept so callers that
    /// map value ↔ min..max keep working unchanged.)
    min: f64 = 0,
    max: f64 = 1,
    default: f64 = 0,
    value: f64 = 0,
    /// 0 = continuous; else the number of steps (stepped/enum params).
    steps: u32 = 0,
    /// The plugin's own (plain) range: CLAP min/max; VST3/AU expose only normalised values, so 0..1.
    /// Use `Instance.valueToText` for display.
    plain_min: f64 = 0,
    plain_max: f64 = 1,
    automatable: bool = true,
    /// The plug-in's unit label ("dB", "Hz") where the format has one (VST3 / AU); else "".
    units: []const u8 = "",
};

/// A parameter change at a sample offset inside the block given to `Instance.processEvents`.
/// Sorted by `offset`. `value` is normalised 0..1.
pub const ParamEvent = extern struct { offset: u32, param: u32, value: f32 };

/// A modulation offset (D52) at a sample offset: the parameter plays at clamp(base + amount),
/// non-destructively (the plugin's own value stays `base`). `amount` is normalised -1..1 and holds
/// until the next ModEvent for that param. Sorted by `offset`.
pub const ModEvent = extern struct { offset: u32, param: u32, amount: f32 };

/// M4 MIDI: a note event at a sample offset inside the block (sorted by offset; at equal offsets
/// offs come before ons). CLAP gets NOTE_ON/OFF/EXPRESSION/MIDI natively; VST3/AU get MIDI bytes
/// through the shim's timed MIDI buffer (expressions as MPE channel messages on `channel`).
pub const NoteKind = enum(u8) { on, off, expr, midi };

/// CLAP note-expression ids (clap/events.h).
pub const NoteExpr = enum(u8) { volume = 0, pan = 1, tuning = 2, vibrato = 3, expression = 4, brightness = 5, pressure = 6 };

pub const NoteEvent = extern struct {
    offset: u32,
    kind: NoteKind,
    /// on/off/expr: MIDI key. midi: first data byte.
    key: u8 = 0,
    /// on/off/expr: channel 0..15. midi: status byte.
    channel: u8 = 0,
    /// expr: which expression. midi: second data byte.
    expr: u8 = 0,
    /// CLAP note id (-1 = none, e.g. live input).
    note_id: i32 = -1,
    /// on/off: velocity 0..1. expr: tuning = semitones, pan 0..1 (0.5 centre), others 0..1.
    value: f32 = 0,

    pub fn midiBytes(e: NoteEvent) [3]u8 {
        return .{ e.channel, e.key, e.expr };
    }
};

pub const Events = struct {
    params: []const ParamEvent = &.{},
    mods: []const ModEvent = &.{},
    notes: []const NoteEvent = &.{},
    /// Song time of the block's first frame (CLAP gets a transport event); null = none.
    transport: ?Transport = null,
};

/// D128: the host's song position for a block, so plug-ins (the 3DAW instruments' per-note
/// seeds among them) see musical time.
pub const Transport = struct {
    playing: bool = true,
    bpm: f64,
    /// Song position of frame 0 in beats (quarter notes).
    beats: f64,
    beats_per_bar: u8 = 4,

    /// The same transport `frames` later at `sample_rate`.
    pub fn after(t: Transport, frames: u32, sample_rate: f64) Transport {
        var o = t;
        if (t.playing) o.beats += @as(f64, @floatFromInt(frames)) / sample_rate * t.bpm / 60.0;
        return o;
    }
};

/// Bytes a MIDI message of this status byte carries (incl. status); 0 = not a channel message.
pub fn midiLen(status: u8) u8 {
    return switch (status & 0xF0) {
        0x80, 0x90, 0xA0, 0xB0, 0xE0 => 3,
        0xC0, 0xD0 => 2,
        else => 0,
    };
}

/// One note event as MIDI 1.0 bytes (VST3/AU via the shim). Expression maps to MPE channel
/// messages on the note's channel: tuning → pitch bend (±48 st), pressure → channel pressure,
/// brightness → CC74, pan → CC10. Returns the number of bytes (0 = nothing to send).
pub fn toMidi(e: NoteEvent, out: *[3]u8) u8 {
    const ch = e.channel & 0x0F;
    const v7 = struct {
        fn f(x: f32) u8 {
            return @intFromFloat(std.math.clamp(@round(x * 127), 0, 127));
        }
    }.f;
    switch (e.kind) {
        .on => out.* = .{ 0x90 | ch, e.key & 0x7F, @max(1, v7(e.value)) },
        .off => out.* = .{ 0x80 | ch, e.key & 0x7F, v7(e.value) },
        .midi => {
            out.* = e.midiBytes();
            return midiLen(e.channel);
        },
        .expr => switch (@as(NoteExpr, @enumFromInt(e.expr))) {
            .tuning => {
                const b: u16 = @intFromFloat(std.math.clamp(@round(8192 + e.value / 48 * 8192), 0, 16383));
                out.* = .{ 0xE0 | ch, @intCast(b & 0x7F), @intCast(b >> 7) };
            },
            .pressure => {
                out.* = .{ 0xD0 | ch, v7(e.value), 0 };
                return 2;
            },
            .brightness => out.* = .{ 0xB0 | ch, 74, v7(e.value) },
            .pan => out.* = .{ 0xB0 | ch, 10, v7(e.value) },
            else => return 0,
        },
    }
    return 3;
}

test "note events as MIDI bytes (MPE expression)" {
    var b: [3]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 3), toMidi(.{ .offset = 0, .kind = .on, .key = 60, .channel = 2, .value = 1 }, &b));
    try std.testing.expectEqualSlices(u8, &.{ 0x92, 60, 127 }, &b);
    _ = toMidi(.{ .offset = 0, .kind = .on, .key = 60, .value = 0.001 }, &b);
    try std.testing.expectEqual(@as(u8, 1), b[2]); // note-on velocity never 0 (= note-off)
    _ = toMidi(.{ .offset = 0, .kind = .expr, .channel = 1, .expr = @intFromEnum(NoteExpr.tuning), .value = 48 }, &b);
    try std.testing.expectEqualSlices(u8, &.{ 0xE1, 0x7F, 0x7F }, &b);
    _ = toMidi(.{ .offset = 0, .kind = .expr, .channel = 1, .expr = @intFromEnum(NoteExpr.tuning), .value = 0 }, &b);
    try std.testing.expectEqualSlices(u8, &.{ 0xE1, 0, 0x40 }, &b);
    try std.testing.expectEqual(@as(u8, 2), toMidi(.{ .offset = 0, .kind = .expr, .expr = @intFromEnum(NoteExpr.pressure), .value = 0.5 }, &b));
    try std.testing.expectEqual(@as(u8, 2), toMidi(.{ .offset = 0, .kind = .midi, .channel = 0xC3, .key = 5 }, &b));
}

pub const TouchPhase = enum(u8) { begin = 0, change = 1, end = 2 };

/// An edit made in the plugin's own editor (D51 capture): begin/change/end of a gesture.
pub const ParamTouch = extern struct { param: u32, value: f32, phase: TouchPhase };

/// Bounded multi-producer / single-consumer queue (Vyukov) for touches: the plugin may report
/// edits from its UI thread and its audio thread; the main thread drains. Lock-free, no alloc.
pub const TouchQueue = struct {
    pub const cap = 1024;
    const Cell = struct { seq: std.atomic.Value(u32), item: ParamTouch };
    cells: [cap]Cell = blk: {
        @setEvalBranchQuota(10000);
        var c: [cap]Cell = undefined;
        for (&c, 0..) |*x, i| x.* = .{ .seq = .init(i), .item = undefined };
        break :blk c;
    },
    enq: std.atomic.Value(u32) = .init(0),
    deq: u32 = 0,
    dropped: std.atomic.Value(u32) = .init(0),

    pub fn push(q: *TouchQueue, t: ParamTouch) bool {
        var pos = q.enq.load(.monotonic);
        while (true) {
            const cell = &q.cells[pos % cap];
            const seq = cell.seq.load(.acquire);
            const dif = @as(i32, @bitCast(seq -% pos));
            if (dif == 0) {
                if (q.enq.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |p| {
                    pos = p;
                    continue;
                }
                cell.item = t;
                cell.seq.store(pos +% 1, .release);
                return true;
            } else if (dif < 0) {
                _ = q.dropped.fetchAdd(1, .monotonic);
                return false;
            } else pos = q.enq.load(.monotonic);
        }
    }

    pub fn pop(q: *TouchQueue) ?ParamTouch {
        const cell = &q.cells[q.deq % cap];
        const seq = cell.seq.load(.acquire);
        if (seq != q.deq +% 1) return null;
        const t = cell.item;
        cell.seq.store(q.deq +% cap, .release);
        q.deq +%= 1;
        return t;
    }
};

/// Per-parameter lookup, sorted by id, built on the main thread at load (audio thread reads only).
pub const ParamSlot = struct {
    id: u32,
    /// JUCE parameter index (VST3/AU); CLAP: index in clap.params.
    index: i32,
    plain_min: f64 = 0,
    plain_max: f64 = 1,
    stepped: bool = false,
    cookie: ?*anyopaque = null,

    pub fn toPlain(s: *const ParamSlot, norm: f64) f64 {
        const v = s.plain_min + std.math.clamp(norm, 0, 1) * (s.plain_max - s.plain_min);
        return if (s.stepped) @round(v) else v;
    }
    pub fn toNorm(s: *const ParamSlot, plain: f64) f64 {
        const span = s.plain_max - s.plain_min;
        return if (span > 0) std.math.clamp((plain - s.plain_min) / span, 0, 1) else 0;
    }
};

pub fn findSlot(slots: []const ParamSlot, id: u32) ?usize {
    var lo: usize = 0;
    var hi: usize = slots.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (slots[mid].id == id) return mid;
        if (slots[mid].id < id) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn sortSlots(slots: []ParamSlot) void {
    std.mem.sort(ParamSlot, slots, {}, struct {
        fn lt(_: void, l: ParamSlot, r: ParamSlot) bool {
            return l.id < r.id;
        }
    }.lt);
}

/// Rectangle in a parent NSView, top-left origin, points.
pub const Rect = struct { x: f64 = 0, y: f64 = 0, w: f64, h: f64 };

/// Single-producer (main thread) / single-consumer (audio thread) queue of parameter changes
/// (normalised values).
/// Fixed capacity, no allocation, no locks: when full, setParam reports false.
pub const ParamQueue = struct {
    pub const cap = 512;
    pub const Item = extern struct { id: u32, _pad: u32 = 0, value: f64 };
    head: std.atomic.Value(u32) = .init(0), // written by consumer
    tail: std.atomic.Value(u32) = .init(0), // written by producer
    items: [cap]Item = undefined,

    pub fn push(q: *ParamQueue, id: u32, value: f64) bool {
        const t = q.tail.load(.monotonic);
        if (t -% q.head.load(.acquire) >= cap) return false;
        q.items[t % cap] = .{ .id = id, .value = value };
        q.tail.store(t +% 1, .release);
        return true;
    }

    pub fn pop(q: *ParamQueue) ?Item {
        const h = q.head.load(.monotonic);
        if (h == q.tail.load(.acquire)) return null;
        const it = q.items[h % cap];
        q.head.store(h +% 1, .release);
        return it;
    }
};

/// Fixed copy of a string for extern/shared-memory structs.
pub fn Str(comptime n: usize) type {
    return extern struct {
        buf: [n]u8 = @splat(0),
        pub fn from(s: []const u8) @This() {
            var r: @This() = .{};
            const k = @min(n - 1, s.len);
            @memcpy(r.buf[0..k], s[0..k]);
            return r;
        }
        pub fn slice(s: *const @This()) []const u8 {
            return std.mem.sliceTo(&s.buf, 0);
        }
    };
}

test "param queue wraps and stays FIFO" {
    var q: ParamQueue = .{};
    for (0..3) |round| {
        for (0..ParamQueue.cap) |i| try std.testing.expect(q.push(@intCast(i), @floatFromInt(round)));
        try std.testing.expect(!q.push(0, 0));
        for (0..ParamQueue.cap) |i| try std.testing.expectEqual(@as(u32, @intCast(i)), q.pop().?.id);
        try std.testing.expect(q.pop() == null);
    }
}

test "touch queue: multi-producer FIFO per producer, drops when full" {
    const q = try std.testing.allocator.create(TouchQueue);
    defer std.testing.allocator.destroy(q);
    q.* = .{};
    const N = 400;
    const P = struct {
        fn run(qq: *TouchQueue, base: u32) void {
            var i: u32 = 0;
            while (i < N) : (i += 1) while (!qq.push(.{ .param = base + i, .value = 0, .phase = .change })) std.atomic.spinLoopHint();
        }
    };
    const t1 = try std.Thread.spawn(.{}, P.run, .{ q, 0 });
    const t2 = try std.Thread.spawn(.{}, P.run, .{ q, 10000 });
    var last = [2]i64{ -1, -1 };
    var got: u32 = 0;
    while (got < 2 * N) {
        const t = q.pop() orelse continue;
        const k: usize = if (t.param >= 10000) 1 else 0;
        const v: i64 = t.param - @as(u32, if (k == 1) 10000 else 0);
        try std.testing.expect(v > last[k]);
        last[k] = v;
        got += 1;
    }
    t1.join();
    t2.join();
    for (0..TouchQueue.cap) |_| _ = q.push(.{ .param = 1, .value = 0, .phase = .begin });
    try std.testing.expect(!q.push(.{ .param = 1, .value = 0, .phase = .begin }));
}

// ------------------------------------------------------------------ D156 browser grouping

/// What a plug-in is, for the browser's "By type" grouping.
pub const Kind = enum {
    instrument,
    effect,
    midi_effect,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .instrument => "Instruments",
            .effect => "Audio Effects",
            .midi_effect => "MIDI Effects",
        };
    }
};

pub const Class = struct { kind: Kind, sub: []const u8 };

/// Metadata words (VST3 sub-categories, CLAP features, AU types, JUCE categories) → the
/// browser's subcategory. First match wins, so the specific words come before the broad ones.
const sub_words = [_]struct { []const u8, []const u8 }{
    .{ "drum", "Drums" },                .{ "sampler", "Sampler" },       .{ "piano", "Piano & Keys" },
    .{ "synth", "Synth" },               .{ "granular", "Synth" },        .{ "equalizer", "EQ" },
    .{ "eq", "EQ" },                     .{ "de-esser", "Dynamics" },     .{ "compressor", "Dynamics" },
    .{ "limiter", "Dynamics" },          .{ "expander", "Dynamics" },     .{ "gate", "Dynamics" },
    .{ "transient-shaper", "Dynamics" }, .{ "dynamics", "Dynamics" },     .{ "reverb", "Reverb" },
    .{ "delay", "Delay" },               .{ "distortion", "Distortion" }, .{ "glitch", "Distortion" },
    .{ "chorus", "Modulation" },         .{ "flanger", "Modulation" },    .{ "phaser", "Modulation" },
    .{ "tremolo", "Modulation" },        .{ "modulation", "Modulation" }, .{ "filter", "Filter" },
    .{ "pitch-correction", "Pitch" },    .{ "pitch-shifter", "Pitch" },   .{ "pitch shift", "Pitch" },
    .{ "frequency-shifter", "Pitch" },   .{ "pitch", "Pitch" },           .{ "restoration", "Restoration" },
    .{ "spatial", "Spatial" },           .{ "surround", "Spatial" },      .{ "ambisonic", "Spatial" },
    .{ "up-downmix", "Spatial" },        .{ "analyzer", "Analyzer" },     .{ "mastering", "Mastering" },
    .{ "mixing", "Utility" },            .{ "utility", "Utility" },       .{ "tools", "Utility" },
    .{ "generator", "Generator" },
};

/// Plug-in name words → subcategory, used only when the metadata names none (AU components and
/// cache entries from before `category`; docs/DECISIONS.md Assumed under D156).
const name_words = [_]struct { []const u8, []const u8 }{
    .{ "drum", "Drums" },         .{ "sampler", "Sampler" },      .{ "piano", "Piano & Keys" },
    .{ "synth", "Synth" },        .{ "eq", "EQ" },                .{ "equaliz", "EQ" },
    .{ "comp", "Dynamics" },      .{ "limit", "Dynamics" },       .{ "dynamics", "Dynamics" },
    .{ "gate", "Dynamics" },      .{ "de-ess", "Dynamics" },      .{ "deesser", "Dynamics" },
    .{ "maximizer", "Dynamics" }, .{ "reverb", "Reverb" },        .{ "verb", "Reverb" },
    .{ "delay", "Delay" },        .{ "echo", "Delay" },           .{ "distort", "Distortion" },
    .{ "saturat", "Distortion" }, .{ "fuzz", "Distortion" },      .{ "overdrive", "Distortion" },
    .{ "trash", "Distortion" },   .{ "chorus", "Modulation" },    .{ "flang", "Modulation" },
    .{ "phaser", "Modulation" },  .{ "filter", "Filter" },        .{ "pitch", "Pitch" },
    .{ "tune", "Pitch" },         .{ "de-noise", "Restoration" }, .{ "denoise", "Restoration" },
    .{ "rx ", "Restoration" },    .{ "imager", "Spatial" },       .{ "stereo", "Spatial" },
    .{ "panner", "Spatial" },     .{ "meter", "Analyzer" },       .{ "analy", "Analyzer" },
    .{ "scope", "Analyzer" },     .{ "master", "Mastering" },
};

fn tokenIs(tok: []const u8, word: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, tok, " "), word);
}

fn lowerInto(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    for (s[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

/// The AU component type of an AU uid "type:subtype:manufacturer" (null for other formats).
fn auType(info: Info) ?[]const u8 {
    if (info.format != .au or info.uid.len < 4) return null;
    return info.uid[0..4];
}

/// D156: instrument / audio effect / MIDI effect and a subcategory, from the plug-in's own
/// metadata (`category`, the AU type, `is_instrument`), the name only as a last resort.
/// `sub` is a static string ("Other" when nothing says).
pub fn classify(info: Info) Class {
    var kind: Kind = if (info.is_instrument) .instrument else .effect;
    var it = std.mem.tokenizeScalar(u8, info.category, '|');
    var any_fx = false;
    while (it.next()) |tok| {
        if (tokenIs(tok, "instrument") or tokenIs(tok, "synthesizer") or tokenIs(tok, "aumu")) kind = .instrument;
        if (tokenIs(tok, "note-effect") or tokenIs(tok, "aumi") or tokenIs(tok, "midi effect")) kind = .midi_effect;
        if (tokenIs(tok, "fx") or tokenIs(tok, "audio-effect") or tokenIs(tok, "aufx") or tokenIs(tok, "aumf")) any_fx = true;
    }
    if (auType(info)) |t| {
        if (std.mem.eql(u8, t, "aumu") or std.mem.eql(u8, t, "augn")) kind = .instrument;
        if (std.mem.eql(u8, t, "aumi")) kind = .midi_effect;
    }
    if (any_fx and !info.is_instrument and kind == .instrument and auType(info) == null) kind = .effect;
    // subcategory: the metadata's words, in sub_words order
    var lb: [256]u8 = undefined;
    const cat = lowerInto(&lb, info.category);
    for (sub_words) |w| {
        var tt = std.mem.tokenizeScalar(u8, cat, '|');
        while (tt.next()) |tok| if (std.mem.eql(u8, std.mem.trim(u8, tok, " "), w[0])) return .{ .kind = kind, .sub = w[1] };
    }
    if (auType(info)) |t| {
        if (std.mem.eql(u8, t, "augn")) return .{ .kind = kind, .sub = "Generator" };
        if (std.mem.eql(u8, t, "aufc") or std.mem.eql(u8, t, "aumx") or std.mem.eql(u8, t, "aupn") or std.mem.eql(u8, t, "auou")) return .{ .kind = kind, .sub = "Utility" };
    }
    // last resort: the name
    var nb: [128]u8 = undefined;
    var name_buf: [130]u8 = undefined;
    const nm = std.fmt.bufPrint(&name_buf, "{s} ", .{lowerInto(&nb, info.name)}) catch lowerInto(&nb, info.name);
    for (name_words) |w| if (std.mem.indexOf(u8, nm, w[0]) != null) {
        // instrument words name instruments only; effect words effects only
        const inst_word = std.mem.eql(u8, w[1], "Drums") or std.mem.eql(u8, w[1], "Sampler") or std.mem.eql(u8, w[1], "Piano & Keys") or std.mem.eql(u8, w[1], "Synth");
        if (inst_word == (kind == .instrument)) return .{ .kind = kind, .sub = w[1] };
    };
    return .{ .kind = kind, .sub = "Other" };
}

test "D156 classify: VST3 sub-categories, CLAP features, AU types, name fallback" {
    const t = std.testing;
    var c = classify(.{ .format = .vst3, .uid = "x", .name = "Q", .category = "Fx|EQ" });
    try t.expectEqual(Kind.effect, c.kind);
    try t.expectEqualStrings("EQ", c.sub);
    c = classify(.{ .format = .vst3, .uid = "x", .name = "S", .category = "Instrument|Synth", .is_instrument = true });
    try t.expectEqual(Kind.instrument, c.kind);
    try t.expectEqualStrings("Synth", c.sub);
    c = classify(.{ .format = .vst3, .uid = "x", .name = "D", .category = "Instrument|Drum" });
    try t.expectEqual(Kind.instrument, c.kind);
    try t.expectEqualStrings("Drums", c.sub);
    c = classify(.{ .format = .clap, .uid = "x", .name = "C", .category = "audio-effect|compressor|stereo" });
    try t.expectEqual(Kind.effect, c.kind);
    try t.expectEqualStrings("Dynamics", c.sub);
    c = classify(.{ .format = .clap, .uid = "x", .name = "V", .category = "instrument|sampler|stereo", .is_instrument = true });
    try t.expectEqualStrings("Sampler", c.sub);
    c = classify(.{ .format = .clap, .uid = "x", .name = "Arp", .category = "note-effect" });
    try t.expectEqual(Kind.midi_effect, c.kind);
    c = classify(.{ .format = .au, .uid = "aumu:abcd:vndr", .name = "Thing" });
    try t.expectEqual(Kind.instrument, c.kind);
    try t.expectEqualStrings("Other", c.sub);
    c = classify(.{ .format = .au, .uid = "aufx:rvb2:appl", .name = "AUReverb2" });
    try t.expectEqual(Kind.effect, c.kind);
    try t.expectEqualStrings("Reverb", c.sub); // name fallback: AUs carry no subcategory
    c = classify(.{ .format = .au, .uid = "aumi:arpg:vndr", .name = "Arp" });
    try t.expectEqual(Kind.midi_effect, c.kind);
    c = classify(.{ .format = .au, .uid = "aufc:vari:appl", .name = "AUVarispeed" });
    try t.expectEqualStrings("Utility", c.sub);
    // metadata beats the name; an effect word never makes an instrument's subcategory
    c = classify(.{ .format = .vst3, .uid = "x", .name = "Delay Synth", .category = "Fx|Reverb" });
    try t.expectEqualStrings("Reverb", c.sub);
    c = classify(.{ .format = .vst3, .uid = "x", .name = "Comp Keys", .is_instrument = true });
    try t.expectEqualStrings("Other", c.sub);
}
