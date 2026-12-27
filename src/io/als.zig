//! Ableton Live `.als` import (WS-X, M2; R10, D2, D20, D25).
//!
//! Clean-room: reads only the gzipped XML that Live saves; nothing of Live itself is inspected.
//! A Zig port of the parts of `experiments/R10-formats/als_dump.py` that map onto `core.Project`:
//! tempo, meter, audio tracks (name, colour, volume, pan, mute, solo) and their arrangement audio
//! clips, and VST3/AU plug-ins on audio tracks with their saved state (`als_plugins.zig`).
//! Everything else is counted in `Report` (MIDI, built-in devices, automation, session clips,
//! warping beyond a straight 1:1 warp, pitch, fades, sends, groups, returns).
//!
//! D69: Live 12 take lanes import as the track's alternate playlists (shown as lanes when Live had
//! them unfolded), their clips on those lanes; the arrangement (Live's main lane, the comp) is the
//! main playlist. A looped Live clip unrolls into one core clip per pass, and the passes are linked
//! clips (one shared content, as in Live: editing one pass edits the loop).
//!
//! Referenced samples are looked up relative to the set, then by absolute path, then relative to
//! the set's parent folders. WAVs are copied byte for byte into `project_dir/media/`; AIFF/AIFC
//! is converted to WAV; anything else (FLAC, MP3, ...) and files not found are registered as
//! placeholder media (path in `media/`, rate and length from the set, no file) so the arrangement
//! survives and the file can be relinked; they are listed in `Report.missing`.
//!
//! Every project edit goes through `core.Command`; media registration uses `Project.addMedia`
//! (not a command, as in `project_file.importWav`). Not for the audio thread.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const wav = @import("wav.zig");
pub const plug = @import("als_plugins.zig");
const shaperbox = @import("als_shaperbox.zig");
const kirchhoff = @import("als_kirchhoff.zig");
/// D100 live-devices: racks and Simpler → 3DAW sampler.
pub const rack = @import("als_rack.zig");
const Io = std.Io;
const time = core.time;
const Name = core.Name;

/// `design/tokens.json` → `clipColors`, in file order. Live colour index i maps to entry i mod 16.
pub const clip_palette = [16]u32{
    0xff6b6b, 0xff9f43, 0xffd23f, 0xc9e265, 0x6bd66b, 0x3dd9a5, 0x3cc8e6, 0x4c9bff,
    0x7b7bff, 0xb072ff, 0xe66bd8, 0xff7aa8, 0xb8a07a, 0x8f9aa3, 0xd9d9d9, 0x5c6570,
};

/// D75: Live's clip launch quantisation (0 Global, 1 None, 2 8 bars … 14 1/32); triplet steps go
/// to the straight step below them.
pub fn quantOf(v: i64) core.project.session.Quant {
    return switch (v) {
        0 => .global,
        1 => .none,
        2 => .bars_8,
        3 => .bars_4,
        4 => .bars_2,
        5 => .bar_1,
        6, 7 => .half,
        8, 9 => .quarter,
        10, 11 => .eighth,
        12, 13 => .sixteenth,
        14 => .thirtysecond,
        else => .global,
    };
}

fn launchOf(c: *const ClipX) core.project.session.Launch {
    const S = core.project.session;
    const act = struct {
        fn f(v: i64) S.FollowAct {
            return if (v >= 0 and v <= 9) @enumFromInt(@as(u8, @intCast(v))) else .none;
        }
    }.f;
    const total = c.chance_a + c.chance_b;
    return .{
        .mode = if (c.launch_mode >= 0 and c.launch_mode <= 3) @enumFromInt(@as(u8, @intCast(c.launch_mode))) else .trigger,
        .quant = quantOf(c.launch_quant),
        .legato = c.legato,
        .loop = c.loop_on,
        .follow = .{
            .on = c.follow_on,
            .linked = c.follow_linked,
            .count = @intCast(std.math.clamp(c.follow_count, 1, 1024)),
            .time = @max(1, time.quarters(c.follow_time)),
            .a = act(c.follow_a),
            .b = act(c.follow_b),
            .chance_a = if (total > 0) @intFromFloat(@round(std.math.clamp(c.chance_a / total * 100, 0, 100))) else 100,
            .jump_a = @intCast(std.math.clamp(c.jump_a - 1, 0, 1023)),
            .jump_b = @intCast(std.math.clamp(c.jump_b - 1, 0, 1023)),
        },
    };
}

pub fn liveColor(index: i64) u32 {
    return clip_palette[@intCast(@mod(index, clip_palette.len))];
}

/// Live stores the pre-song "default" value of every envelope at this time (R10).
const default_event_time: f64 = -63072000;

/// D100: in a Live-device placeholder's state file, what follows this line is the device's own
/// automation envelopes (Live's `AutomationEnvelope` XML), see `Builder.livePlaceholder`.
pub const live_envelopes_mark = "<!-- 3DAW: automation envelopes of this device -->";

// ---------------------------------------------------------------- report

pub const Counts = struct {
    audio_tracks: usize = 0,
    midi_tracks: usize = 0,
    group_tracks: usize = 0,
    return_tracks: usize = 0,
    /// Track sends above Live's minimum.
    active_sends: usize = 0,
    // M4 mixer
    groups_imported: usize = 0,
    returns_imported: usize = 0,
    /// Children placed in their group (group tracks we created).
    grouped_tracks: usize = 0,
    sends_imported: usize = 0,
    eq8_imported: usize = 0,
    utility_imported: usize = 0,
    /// Live built-ins with no 3DAW mapping (by name in `Report.skipped_builtins`).
    builtins_skipped: usize = 0,
    /// D100: Live devices with no 3DAW counterpart kept as `live` placeholders (pass audio through).
    live_placeholders: usize = 0,
    /// D100 live-devices: Live instruments (Simpler, racks of Simplers) imported as 3DAW samplers.
    live_samplers: usize = 0,
    live_sampler_zones: usize = 0,
    /// D100 live-devices: Live Operators imported as the 3DAW FM synth.
    live_fm: usize = 0,
    /// D100 live-devices: Live Cabinets imported as a fitted 3DAW EQ.
    live_cabinets: usize = 0,
    /// D100 round 6: Live Auto Filters imported as 3DAW EQs (`als_devices.autoFilterFit`).
    live_auto_filters: usize = 0,
    /// D100: ... of which Live MIDI effects (Arpeggiator, Chord, Pitch, Velocity, …, Max MIDI effects).
    midi_effects_kept: usize = 0,
    /// D100: ... of which the engine also plays (Pitch; the rest pass notes through).
    midi_effects_played: usize = 0,
    /// D100: Live Compressor / Glue / Delay / Reverb / Limiter / Saturator imported as 3DAW devices.
    builtins_mapped: usize = 0,
    /// D100: their sidechains keyed from another track (and those that could not be).
    sidechains_imported: usize = 0,
    sidechains_dropped: usize = 0,
    /// VST3/AU plug-ins imported onto group or return tracks.
    bus_plugins: usize = 0,
    /// Arrangement audio clips found in the set.
    arrangement_audio_clips: usize = 0,
    /// Core clips created (a looped Live clip becomes one core clip per loop pass).
    clips_created: usize = 0,
    looped_clips: usize = 0,
    // D75 Session view
    session_clips_imported: usize = 0,
    scenes_imported: usize = 0,
    midi_clips: usize = 0,
    session_clips: usize = 0,
    take_lane_clips: usize = 0,
    // ---- Linked clips + playlists (D69)
    /// Live take lanes imported as playlists, and the core clips created on them.
    take_lanes: usize = 0,
    take_lane_clips_created: usize = 0,
    /// Loop passes created as linked instances of their clip's first pass.
    linked_passes: usize = 0,
    /// Deactivated audio clips (skipped: core audio clips have no mute).
    disabled_clips: usize = 0,
    /// Deactivated MIDI clips, imported muted.
    muted_midi_clips: usize = 0,
    /// Warped clips whose markers are not a straight line at the set tempo (M4 stretch: imported
    /// warped and stretched like every warped clip; counted for comparison with older reports).
    warp_beyond_straight: usize = 0,
    /// Clips with transpose/detune.
    pitched_clips: usize = 0,
    /// M4 stretch: warped Live clips imported with warp on (markers, mode, transpose/detune).
    warped_clips: usize = 0,
    /// Warp markers created (one set per core clip, so looped clips count once per pass).
    warp_markers: usize = 0,
    /// Pitched clips that are not warped: their transpose/detune is dropped (no re-pitch of
    /// unwarped clips yet).
    pitched_unwarped: usize = 0,
    /// Warped clips per Live warp mode: beats, tones, texture, re-pitch, complex, complex pro.
    warp_modes: [6]usize = @splat(0),
    /// Clips imported with their own fades, and joins of two clips that Live crossfades (imported
    /// as a plain cut).
    clip_fades: usize = 0,
    clip_crossfades: usize = 0,
    fades_bent: usize = 0,
    clip_envelopes: usize = 0,
    /// Clips (or loop passes) that start past the end of their sample, dropped.
    clips_outside_sample: usize = 0,
    /// Every device in a track's or the main track's top-level chain.
    devices: usize = 0,
    /// VST3/AU plug-ins on audio tracks turned into 3DAW plug-in devices.
    plugins_imported: usize = 0,
    /// ... of which with their saved state.
    plugin_states: usize = 0,
    /// Plug-in states that could not be decoded (plug-in added with its defaults).
    plugin_state_errors: usize = 0,
    /// VST2 plug-ins with no installed VST3/AU of the same name (3DAW hosts VST3, AU and CLAP).
    vst2_plugins: usize = 0,
    /// ShaperBox devices that are not installed, rebuilt as 3DAW shapers from their saved state.
    shaperbox_rebuilt: usize = 0,
    kirchhoff_rebuilt: usize = 0,
    /// ... of which VST2 (no placeholder is kept for those).
    vst2_rebuilt: usize = 0,
    /// VST2 plug-ins loaded as the installed VST3/AU of the same name ...
    vst2_replaced: usize = 0,
    /// ... of which without their settings (parameter-list presets, AU targets).
    vst2_defaults: usize = 0,
    automated_params: usize = 0,
    /// D100: track Volume / Pan envelopes imported as automation lanes.
    automation_imported: usize = 0,
    /// D130: plug-in parameter envelopes imported as lanes of the plug-in's parameters ...
    plugin_automation_imported: usize = 0,
    /// ... and plug-in on/off envelopes imported as device on/off lanes.
    plugin_on_automation: usize = 0,
    /// ... and envelopes of a VST2 loaded as its VST3/AU twin (parameter ids differ): skipped.
    plugin_automation_unmapped: usize = 0,
    /// D100: envelopes on mapped Live devices' parameters imported as lanes on their 3DAW devices.
    device_automation_imported: usize = 0,
    /// D100: envelopes on Live devices kept as placeholders, with them (exported back as they were).
    device_automation_kept: usize = 0,
    /// D100: envelopes on mapped devices' parameters 3DAW's device has no counterpart for.
    device_automation_dropped: usize = 0,
    tempo_automated: bool = false,
    media_copied: usize = 0,
    media_converted: usize = 0,
    /// D100: compressed files (MP3, AAC, FLAC…) decoded to WAV through `Options.decode`.
    media_decoded: usize = 0,
    /// Distinct samples not found (placeholder media registered).
    media_missing: usize = 0,
    /// Distinct samples found but in a format we do not convert (placeholder media registered).
    media_unsupported: usize = 0,
    // ---- M5 MIDI
    /// Core MIDI clips created (a looped Live clip becomes one per pass).
    midi_clips_created: usize = 0,
    /// Arrangement MIDI clips found on MIDI tracks.
    arrangement_midi_clips: usize = 0,
    notes_imported: usize = 0,
    /// Notes Live has switched off (imported muted).
    notes_disabled: usize = 0,
    /// Notes with a play chance below 100 % (imported as always playing).
    notes_probability: usize = 0,
    /// Notes with a velocity range (imported at their base velocity).
    notes_velocity_deviation: usize = 0,
    /// MIDI clips with per-note expression envelopes (MPE; not imported).
    midi_expression_clips: usize = 0,
    /// VST3/AU instruments put in a MIDI track's instrument slot (also in `plugins_imported`).
    instruments_imported: usize = 0,
    instrument_states: usize = 0,
    /// MIDI tracks whose instrument is a Live built-in (Simpler, racks, ...): imported without one.
    builtin_instruments: usize = 0,
    /// MIDI tracks with no instrument at all.
    midi_tracks_no_instrument: usize = 0,
    // ---- end M5 MIDI
};

pub const Missing = struct {
    /// The path as the set stores it (relative path if any, else absolute).
    path: []const u8,
    reason: enum { not_found, unsupported_format },
    media: core.MediaId,
};

pub const PluginNote = struct {
    track: []const u8,
    name: []const u8,
    format: core.project.PluginFormat,
    uid: []const u8,
    device: core.Id,
    state: bool,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    creator: []const u8 = "",
    tempo_bpm: f64 = 120,
    time_sig: [2]u8 = .{ 4, 4 },
    counts: Counts = .{},
    /// Human-readable summary, one line per skipped or changed thing.
    lines: []const []const u8 = &.{},
    missing: []const Missing = &.{},
    /// Plug-ins added as devices (the app checks them against the installed catalog).
    plugins: []const PluginNote = &.{},
    /// M4: Live built-ins not mapped, by device tag, with how many.
    skipped_builtins: []const struct { []const u8, usize } = &.{},
    /// `Options.keep_states`: the plug-in states, by `state_path`.
    states: []const KeptState = &.{},

    /// The kept state saved under `path`, if any.
    pub fn state(r: *const Report, path: []const u8) ?[]const u8 {
        for (r.states) |s| if (std.mem.eql(u8, s.path, path)) return s.bytes;
        return null;
    }

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }
};

pub const Result = struct {
    project: core.Project,
    report: Report,

    pub fn deinit(r: *Result, gpa: std.mem.Allocator) void {
        r.project.deinit(gpa);
        r.report.deinit();
    }
};

pub const MediaMode = enum {
    /// Copy/convert found audio into `project_dir/media/`.
    copy,
    /// Only check that referenced files exist; register everything as placeholder media.
    /// Writes nothing (used for read-only corpus sweeps).
    locate_only,
};

/// An installed plug-in (from the app's catalog): lets a VST2 device in the set load as the
/// same plug-in's VST3 or AU (3DAW does not host VST2).
pub const Installed = struct { format: core.project.PluginFormat, uid: []const u8, name: []const u8 };

pub const Options = struct {
    media: MediaMode = .copy,
    installed: []const Installed = &.{},
    /// Keep every plug-in state blob in `Report.states` (also with `locate_only`, which writes
    /// no files): lets a read-only sweep export the project again (`als_write`).
    keep_states: bool = false,
    /// D100: decode a sample file that is neither WAV nor AIFF (MP3, AAC/m4a, FLAC, ALAC…) into
    /// WAV bytes at the file's own rate, or fail. The app passes its AudioToolbox decoder
    /// (`app/audiofile.zig`); without one such files stay placeholders (`unsupported_format`).
    decode: ?*const fn (gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 = null,
};

/// A plug-in state blob kept by `Options.keep_states`, under the `state_path` its device got.
pub const KeptState = struct { path: []const u8, bytes: []const u8 };

/// Import `als_path` into a new project whose folder is `project_dir` (created if needed;
/// relative paths are against the cwd). Caller owns the result (`Result.deinit`).
pub fn importAls(gpa: std.mem.Allocator, io: Io, als_path: []const u8, project_dir: []const u8) !Result {
    return importAlsOpts(gpa, io, als_path, project_dir, .{});
}

pub fn importAlsOpts(gpa: std.mem.Allocator, io: Io, als_path: []const u8, project_dir: []const u8, opts: Options) !Result {
    const raw = try Io.Dir.cwd().readFileAlloc(io, als_path, gpa, .limited(1 << 30));
    defer gpa.free(raw);
    return importAlsBytes(gpa, io, raw, als_path, project_dir, opts);
}

/// `bytes` is the `.als` file content (gzipped or plain XML); `als_path` is only used to resolve
/// sample paths and to name the project.
pub fn importAlsBytes(gpa: std.mem.Allocator, io: Io, bytes: []const u8, als_path: []const u8, project_dir: []const u8, opts: Options) !Result {
    const xml = try gunzip(gpa, bytes);
    defer gpa.free(xml);

    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    const ar = report.arena.allocator();

    var set = try parseSet(ar, xml, &report.counts);
    report.creator = set.creator;

    var p: core.Project = .{ .name = Name.from(std.fs.path.stem(als_path)) };
    errdefer p.deinit(gpa);
    var b: Builder = .{ .gpa = gpa, .ar = ar, .io = io, .p = &p, .report = &report, .opts = opts, .als_dir = std.fs.path.dirname(als_path) orelse ".", .project_dir = project_dir };
    try b.build(&set);
    return .{ .project = p, .report = report };
}

pub const GunzipError = error{BadGzip} || std.mem.Allocator.Error;

pub fn gunzip(gpa: std.mem.Allocator, bytes: []const u8) GunzipError![]u8 {
    if (bytes.len < 2 or bytes[0] != 0x1f or bytes[1] != 0x8b) return gpa.dupe(u8, bytes);
    var in: Io.Reader = .fixed(bytes);
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var d: std.compress.flate.Decompress = .init(&in, .gzip, &.{});
    _ = d.reader.streamRemaining(&aw.writer) catch return error.BadGzip;
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------- streaming XML reader

/// Pull parser over an in-memory document. Yields open/close events (a self-closing tag yields
/// both); text, comments, processing instructions, DOCTYPE and CDATA are skipped (Live keeps all
/// data in attributes). Slices point into `src`; attribute values are raw (see `decode`).
pub const Xml = struct {
    src: []const u8,
    pos: usize = 0,
    pending_close: ?[]const u8 = null,

    pub const Error = error{BadXml};

    pub const Tag = struct {
        name: []const u8,
        attrs: []const u8,

        pub fn attr(t: Tag, key: []const u8) ?[]const u8 {
            const a = t.attrs;
            var i: usize = 0;
            while (true) {
                while (i < a.len and isSpace(a[i])) i += 1;
                if (i >= a.len) return null;
                const ns = i;
                while (i < a.len and a[i] != '=' and !isSpace(a[i])) i += 1;
                const name = a[ns..i];
                while (i < a.len and isSpace(a[i])) i += 1;
                if (i >= a.len or a[i] != '=') return null;
                i += 1;
                while (i < a.len and isSpace(a[i])) i += 1;
                if (i >= a.len or (a[i] != '"' and a[i] != '\'')) return null;
                const q = a[i];
                i += 1;
                const vs = i;
                while (i < a.len and a[i] != q) i += 1;
                if (i >= a.len) return null;
                const val = a[vs..i];
                i += 1;
                if (std.mem.eql(u8, name, key)) return val;
            }
        }
    };

    pub const Event = union(enum) { open: Tag, close: []const u8, eof };

    fn isSpace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r';
    }

    fn skipPast(x: *Xml, end: []const u8) Error!void {
        const i = std.mem.indexOfPos(u8, x.src, x.pos, end) orelse return error.BadXml;
        x.pos = i + end.len;
    }

    pub fn next(x: *Xml) Error!Event {
        if (x.pending_close) |n| {
            x.pending_close = null;
            return .{ .close = n };
        }
        while (true) {
            const lt = std.mem.indexOfScalarPos(u8, x.src, x.pos, '<') orelse {
                x.pos = x.src.len;
                return .eof;
            };
            x.pos = lt + 1;
            const rest = x.src[x.pos..];
            if (std.mem.startsWith(u8, rest, "?")) {
                try x.skipPast("?>");
            } else if (std.mem.startsWith(u8, rest, "!--")) {
                try x.skipPast("-->");
            } else if (std.mem.startsWith(u8, rest, "![CDATA[")) {
                try x.skipPast("]]>");
            } else if (std.mem.startsWith(u8, rest, "!")) {
                try x.skipPast(">");
            } else if (std.mem.startsWith(u8, rest, "/")) {
                const gt = std.mem.indexOfScalarPos(u8, x.src, x.pos, '>') orelse return error.BadXml;
                const name = std.mem.trim(u8, x.src[x.pos + 1 .. gt], " \t\r\n");
                x.pos = gt + 1;
                if (name.len == 0) return error.BadXml;
                return .{ .close = name };
            } else {
                // find the closing '>' outside quotes
                var i = x.pos;
                var q: u8 = 0;
                while (i < x.src.len) : (i += 1) {
                    const c = x.src[i];
                    if (q != 0) {
                        if (c == q) q = 0;
                    } else if (c == '"' or c == '\'') {
                        q = c;
                    } else if (c == '>') break;
                }
                if (i >= x.src.len) return error.BadXml;
                var body = x.src[x.pos..i];
                x.pos = i + 1;
                const self_close = body.len > 0 and body[body.len - 1] == '/';
                if (self_close) body = body[0 .. body.len - 1];
                var n: usize = 0;
                while (n < body.len and !isSpace(body[n])) n += 1;
                if (n == 0) return error.BadXml;
                const tag: Tag = .{ .name = body[0..n], .attrs = body[n..] };
                if (self_close) x.pending_close = tag.name;
                return .{ .open = tag };
            }
        }
    }

    /// Character data right after the element just opened (up to the next tag), raw.
    pub fn text(x: *const Xml) []const u8 {
        if (x.pending_close != null) return "";
        const end = std.mem.indexOfScalarPos(u8, x.src, x.pos, '<') orelse x.src.len;
        return x.src[x.pos..end];
    }
};

/// Decode XML entities (`&amp;` `&lt;` `&gt;` `&quot;` `&apos;` `&#N;` `&#xN;`).
pub fn decode(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return gpa.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') if (std.mem.indexOfScalarPos(u8, raw, i, ';')) |semi| {
            const ent = raw[i + 1 .. semi];
            const named: ?u8 = if (std.mem.eql(u8, ent, "amp")) '&' else if (std.mem.eql(u8, ent, "lt")) '<' else if (std.mem.eql(u8, ent, "gt")) '>' else if (std.mem.eql(u8, ent, "quot")) '"' else if (std.mem.eql(u8, ent, "apos")) '\'' else null;
            if (named) |c| {
                try out.append(gpa, c);
                i = semi + 1;
                continue;
            }
            if (ent.len > 1 and ent[0] == '#') {
                const cp = (if (ent[1] == 'x' or ent[1] == 'X') std.fmt.parseInt(u21, ent[2..], 16) else std.fmt.parseInt(u21, ent[1..], 10)) catch null;
                if (cp) |c| {
                    var buf: [4]u8 = undefined;
                    if (std.unicode.utf8Encode(c, &buf)) |n| {
                        try out.appendSlice(gpa, buf[0..n]);
                        i = semi + 1;
                        continue;
                    } else |_| {}
                }
            }
        };
        try out.append(gpa, raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- set model (parse stage)

const ClipX = struct {
    time: f64 = 0,
    cur_start: f64 = 0,
    cur_end: f64 = 0,
    loop_start: f64 = 0,
    loop_end: f64 = 0,
    start_rel: f64 = 0,
    loop_on: bool = false,
    name: []const u8 = "",
    color: ?i64 = null,
    disabled: bool = false,
    warped: bool = true,
    rel_path: []const u8 = "",
    abs_path: []const u8 = "",
    sample_rate: f64 = 0,
    frames: u64 = 0,
    volume: f64 = 1,
    pitched: bool = false,
    /// M4 stretch: Live `WarpMode` (0 beats … 6 complex pro), PitchCoarse (st), PitchFine (ct).
    warp_mode: i64 = 0,
    /// Beats: TransientResolution (0 1 Bar … 5 1/32, 6 Transients), TransientLoopMode (0 off,
    /// 1 forward, 2 back-and-forth), TransientEnvelope (0–100). Live's defaults.
    transient_res: i64 = 6,
    transient_loop: i64 = 2,
    transient_env: f64 = 100,
    pitch_coarse: f64 = 0,
    pitch_fine: f64 = 0,
    /// The clip's fades in beats. On a crossfade the left clip's fade-out holds its length and the
    /// right clip has `CrossfadeInState` set.
    fade_in: f64 = 0,
    fade_out: f64 = 0,
    xfade_in: bool = false,
    fade_bent: bool = false,
    /// D100: the clip's `Fade` switch (Live's clip-edge declick); absent = off
    declick: bool = false,
    /// (seconds in the sample, beats in the clip)
    markers: std.ArrayList([2]f64) = .empty,
    // M5 MIDI
    midi: bool = false,
    notes: std.ArrayList(NoteX) = .empty,
    /// First note of the `KeyTrack` being read (its `MidiKey` comes after its notes).
    kt_first: usize = 0,
    /// Per-note expression lists (MPE envelopes).
    note_expr: usize = 0,
    /// D69: 0 = the arrangement (main lane), k = take lane k-1 of its track.
    lane: usize = 0,
    // ---- D75 Session view: the slot (scene index) of a session clip, and its launch settings
    slot: ?usize = null,
    launch_mode: i64 = 0,
    launch_quant: i64 = 0,
    legato: bool = false,
    follow_on: bool = false,
    follow_time: f64 = 4,
    follow_linked: bool = true,
    follow_count: i64 = 1,
    follow_a: i64 = 4,
    follow_b: i64 = 0,
    chance_a: f64 = 100,
    chance_b: f64 = 0,
    jump_a: i64 = 1,
    jump_b: i64 = 1,
};

/// D75: a Live scene.
const SceneX = struct { name: []const u8 = "", color: i64 = -1 };

/// D69: a Live 12 take lane.
const LaneX = struct {
    name: []const u8 = "",
    clips: std.ArrayList(ClipX) = .empty,
};

/// M5 MIDI: a `MidiNoteEvent` (content beats, Live velocity 1..127).
const NoteX = struct {
    t: f64,
    dur: f64,
    vel: f64,
    key: i64 = -1,
    prob: f64 = 1,
    vdev: f64 = 0,
    on: bool = true,
};

const TrackKind = enum { audio, midi, group, ret, other };

/// Live's send minimum is 0.000316 (about −70 dB) = off.
const send_floor = 0.00032;

const TrackX = struct {
    kind: TrackKind,
    name: []const u8 = "",
    user_name: []const u8 = "",
    color: i64 = 13,
    volume: f64 = 1,
    pan: f64 = 0,
    speaker: bool = true,
    solo: bool = false,
    clips: std.ArrayList(ClipX) = .empty,
    /// Top-level device chain, in order.
    devices: std.ArrayList(plug.DevX) = .empty,
    // M4 mixer
    live_id: i64 = -1,
    group_id: i64 = -1,
    /// Send levels (linear) per return, in return-track order, and whether each is enabled.
    sends: std.ArrayList(struct { f64, bool }) = .empty,
    // D69: take lanes (`TakeLanes/TakeLanes/TakeLane`) and whether Live showed them
    lanes: std.ArrayList(LaneX) = .empty,
    lanes_folded: bool = true,
    // D75: session clips (each knows its slot) and the slot being read
    session: std.ArrayList(ClipX) = .empty,
    n_slots: usize = 0,
    // D100: mixer automation — the Volume / Pan AutomationTarget ids and the track's envelopes
    vol_target: []const u8 = "",
    pan_target: []const u8 = "",
    envs: std.ArrayList(EnvX) = .empty,
    /// D100: every automation target inside the top-level devices: device index, the
    /// parameter's path below the device tag, the target id.
    dev_targets: std.ArrayList(DevTarget) = .empty,
};

/// D100: one `AutomationTarget` of a device parameter (paths point into the set's XML).
const DevTarget = struct { dev: usize, path: []const []const u8, id: []const u8 };

/// D100: one track envelope: its target id and its events (beats, value; Bool/Enum events as
/// 0/1 and the enum index); the default event (time −63072000, the value before the first
/// breakpoint) is kept at time −1. `raw` is the envelope's own XML (kept for Live devices 3DAW
/// has no counterpart for, so export can write it back).
const EnvX = struct { target: []const u8, events: std.ArrayList([2]f64) = .empty, raw: []const u8 = "" };

/// Offset of the `<` of the tag just read (its name points into `xml`).
fn tagStart(xml: []const u8, t: Xml.Tag) usize {
    return @intFromPtr(t.name.ptr) - @intFromPtr(xml.ptr) - 1;
}

const SetX = struct {
    creator: []const u8 = "",
    tempo: f64 = 120,
    time_sig: ?i64 = null,
    tempo_target: []const u8 = "",
    tracks: std.ArrayList(TrackX) = .empty,
    /// M4: pre-fader flag per return track (`LiveSet/SendsPre/SendPreBool`).
    sends_pre: std.ArrayList(bool) = .empty,
    /// Main-track envelopes: (pointee id, points after the default event)
    main_envs: std.ArrayList(struct { []const u8, usize }) = .empty,
    /// Live's Main (master) track: volume, pan and its device chain.
    main: TrackX = .{ .kind = .other },
    // D75
    scenes: std.ArrayList(SceneX) = .empty,
    global_quant: i64 = 4,
    /// D117: arrangement locators (LiveSet/Locators/Locators/Locator): time in beats, name.
    locators: std.ArrayList(struct { time: f64 = 0, name: []const u8 = "" }) = .empty,
};

fn eqPath(s: []const []const u8, base: usize, comptime path: []const []const u8) bool {
    if (s.len != base + path.len) return false;
    inline for (path, 0..) |p, i| if (!std.mem.eql(u8, s[base + i], p)) return false;
    return true;
}

/// D100 render parity: source frames of silence Live keeps at the start of a decoded file that
/// the system decoder (AudioToolbox) trims. Measured on Live 12.2.7 with MP3s from our own
/// encoder at 44.1 and 48 kHz: Live places a click 1057 source frames after its true position,
/// AudioToolbox 528, so 529 (Layer III's decoder delay). AAC (m4a) lined up with no offset.
pub fn liveDecoderDelay(path: []const u8) usize {
    return if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".mp3")) 529 else 0;
}

test "D100: Live keeps the MP3 decoder delay, nothing for other formats" {
    try testing.expectEqual(@as(usize, 529), liveDecoderDelay("/a/b/Bell.MP3"));
    try testing.expectEqual(@as(usize, 0), liveDecoderDelay("/a/b/x.m4a"));
    try testing.expectEqual(@as(usize, 0), liveDecoderDelay("/a/b/x.wav"));
}

/// D100: a Live MIDI effect's device tag (built-in `Midi*` devices, Max MIDI effects).
pub fn isMidiEffectTag(tag: []const u8) bool {
    return std.mem.startsWith(u8, tag, "Midi") or std.mem.eql(u8, tag, "MxDeviceMidiEffect");
}

/// Linear amplitude → dB (silence → −150), unclamped above.
fn linToDbF(x: f64) f64 {
    return @max(20 * std.math.log10(@max(x, 1e-12)), -150);
}

/// D100: the track's envelope for target `id` (none for "").
fn findEnv(tr: *const TrackX, id: []const u8) ?*const EnvX {
    if (id.len == 0) return null;
    for (tr.envs.items) |*e| if (std.mem.eql(u8, e.target, id)) return e;
    return null;
}

/// D100: an envelope's value at beat `t` (linear between events; `right`: the value after a step
/// at `t`, else the value arriving at it). Events are in time order; the default event is at −1.
fn envAt(ev: []const [2]f64, t: f64, right: bool) f64 {
    if (ev.len == 0) return 0;
    if (right) {
        var i: usize = 0;
        while (i + 1 < ev.len and ev[i + 1][0] <= t) i += 1;
        if (ev[i][0] > t or i + 1 == ev.len) return ev[i][1];
        const a = ev[i];
        const c = ev[i + 1];
        return a[1] + (c[1] - a[1]) * (t - a[0]) / (c[0] - a[0]);
    }
    var j: usize = 0;
    while (j < ev.len and ev[j][0] < t) j += 1;
    if (j == 0) return ev[0][1];
    if (j == ev.len) return ev[ev.len - 1][1];
    const a = ev[j - 1];
    const c = ev[j];
    return a[1] + (c[1] - a[1]) * (t - a[0]) / (c[0] - a[0]);
}

fn fnum(v: ?[]const u8) f64 {
    return std.fmt.parseFloat(f64, v orelse return 0) catch 0;
}

fn inum(v: ?[]const u8) i64 {
    const s = v orelse return 0;
    return std.fmt.parseInt(i64, s, 10) catch @intFromFloat(std.math.clamp(fnum(s), -1e15, 1e15));
}

fn isTrue(v: ?[]const u8) bool {
    return std.mem.eql(u8, v orelse return false, "true");
}

fn parseSet(ar: std.mem.Allocator, xml: []const u8, counts: *Counts) !SetX {
    var set: SetX = .{};
    var x: Xml = .{ .src = xml };
    var stack: std.ArrayList([]const u8) = .empty;
    var track: ?TrackX = null;
    var clip: ?ClipX = null;
    var clip_depth: usize = 0;
    var dev: ?plug.DevX = null;
    var dev_depth: usize = 0;
    // automation envelope being read (track or main)
    var env_depth: usize = 0;
    var env_points: usize = 0;
    var env_target: []const u8 = "";
    var env_events: std.ArrayList([2]f64) = .empty;
    var env_start: usize = 0;
    var main_base: usize = 0;
    // D130: where the device element being read starts (its raw XML is kept)
    var dev_start: usize = 0;

    while (true) {
        switch (try x.next()) {
            .eof => break,
            .open => |t| {
                try stack.append(ar, t.name);
                const s = stack.items;
                const L = s.len;
                const val = t.attr("Value");
                if (L == 1) {
                    if (!std.mem.eql(u8, t.name, "Ableton")) return error.NotAbletonSet;
                    set.creator = try decode(ar, t.attr("Creator") orelse "");
                    continue;
                }
                if (L < 3 or !std.mem.eql(u8, s[1], "LiveSet")) continue;

                // envelope contents (track or main)
                if (env_depth != 0 and L > env_depth) {
                    if (eqPath(s, env_depth, &.{ "EnvelopeTarget", "PointeeId" })) env_target = val orelse "";
                    if (L == env_depth + 3 and std.mem.eql(u8, s[env_depth], "Automation") and std.mem.eql(u8, s[env_depth + 1], "Events")) {
                        const tm = fnum(t.attr("Time"));
                        if (tm > default_event_time + 1) env_points += 1;
                        const ev_val: ?f64 = if (std.mem.eql(u8, t.name, "FloatEvent") or std.mem.eql(u8, t.name, "EnumEvent"))
                            fnum(t.attr("Value"))
                        else if (std.mem.eql(u8, t.name, "BoolEvent"))
                            (if (isTrue(t.attr("Value"))) 1 else 0)
                        else
                            null;
                        if (ev_val) |ev| try env_events.append(ar, .{ if (tm > default_event_time + 1) tm else -1, ev });
                    }
                    continue;
                }

                if (std.mem.eql(u8, s[2], "Tracks")) {
                    if (L == 4) {
                        const kind: TrackKind = if (std.mem.eql(u8, t.name, "AudioTrack")) .audio else if (std.mem.eql(u8, t.name, "MidiTrack")) .midi else if (std.mem.eql(u8, t.name, "GroupTrack")) .group else if (std.mem.eql(u8, t.name, "ReturnTrack")) .ret else .other;
                        track = .{ .kind = kind, .live_id = inum(t.attr("Id")) };
                        continue;
                    }
                    const tr = if (track) |*tp| tp else continue;
                    if (dev) |*d| {
                        if (L > dev_depth) {
                            plug.field(d, s[dev_depth..], val, x.text());
                            try plug.paramField(ar, d, s[dev_depth..], val, t.attr("Id"));
                            try devTarget(ar, tr, s, dev_depth, t);
                        }
                        continue;
                    }
                    if (clip) |*c| {
                        if (L > clip_depth) try clipField(ar, c, s, clip_depth, t, counts);
                        continue;
                    }
                    if (eqPath(s, 4, &.{ "Name", "EffectiveName" })) {
                        tr.name = try decode(ar, val orelse "");
                    } else if (eqPath(s, 4, &.{ "Name", "UserName" })) {
                        tr.user_name = try decode(ar, val orelse "");
                    } else if (eqPath(s, 4, &.{"Color"}) or eqPath(s, 4, &.{"ColorIndex"})) {
                        tr.color = inum(val);
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Volume", "Manual" })) {
                        tr.volume = fnum(val);
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Pan", "Manual" })) {
                        tr.pan = fnum(val);
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Volume", "AutomationTarget" })) {
                        tr.vol_target = t.attr("Id") orelse "";
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Pan", "AutomationTarget" })) {
                        tr.pan_target = t.attr("Id") orelse "";
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Speaker", "Manual" })) {
                        tr.speaker = isTrue(val);
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "SoloSink" })) {
                        tr.solo = isTrue(val);
                    } else if (eqPath(s, 4, &.{"TrackGroupId"})) {
                        tr.group_id = inum(val);
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Sends", "TrackSendHolder", "Send", "Manual" })) {
                        if (fnum(val) > send_floor) counts.active_sends += 1; // Live's minimum is about -70 dB
                        try tr.sends.append(ar, .{ fnum(val), true });
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "Mixer", "Sends", "TrackSendHolder", "EnabledByUser" })) {
                        if (tr.sends.items.len > 0) tr.sends.items[tr.sends.items.len - 1][1] = !std.mem.eql(u8, val orelse "true", "false");
                    } else if (L == 8 and eqPath(s[0..7], 4, &.{ "DeviceChain", "DeviceChain", "Devices" })) {
                        counts.devices += 1;
                        dev = .{ .tag = t.name, .bi = .{ .kind = plug.builtin.kindOf(t.name) } };
                        dev_depth = L;
                        dev_start = tagStart(xml, t);
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "MainSequencer", "Sample", "ArrangerAutomation", "Events", "AudioClip" })) {
                        clip = .{ .time = fnum(t.attr("Time")) };
                        clip_depth = L;
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "MainSequencer", "ClipTimeable", "ArrangerAutomation", "Events", "MidiClip" })) {
                        counts.midi_clips += 1;
                        clip = .{ .time = fnum(t.attr("Time")), .midi = true }; // M5 MIDI
                        clip_depth = L;
                    } else if (eqPath(s, 4, &.{ "DeviceChain", "MainSequencer", "ClipSlotList", "ClipSlot" })) {
                        tr.n_slots += 1; // D75: slot k = scene k
                    } else if (L == 11 and eqPath(s[0..10], 4, &.{ "DeviceChain", "MainSequencer", "ClipSlotList", "ClipSlot", "ClipSlot", "Value" })) {
                        counts.session_clips += 1;
                        const midi = std.mem.eql(u8, t.name, "MidiClip");
                        if (midi) counts.midi_clips += 1;
                        if (midi or std.mem.eql(u8, t.name, "AudioClip")) {
                            clip = .{ .midi = midi, .slot = tr.n_slots -| 1 };
                            clip_depth = L;
                        }
                    } else if (eqPath(s, 4, &.{ "TakeLanes", "TakeLanes", "TakeLane" })) {
                        try tr.lanes.append(ar, .{}); // D69
                    } else if (eqPath(s, 4, &.{ "TakeLanes", "TakeLanes", "TakeLane", "Name" })) {
                        if (tr.lanes.items.len > 0) tr.lanes.items[tr.lanes.items.len - 1].name = try decode(ar, val orelse "");
                    } else if (eqPath(s, 4, &.{ "TakeLanes", "AreTakeLanesFolded" })) {
                        tr.lanes_folded = isTrue(val);
                    } else if (L == 10 and eqPath(s[0..9], 4, &.{ "TakeLanes", "TakeLanes", "TakeLane", "ClipAutomation", "Events" })) {
                        counts.take_lane_clips += 1;
                        if (tr.lanes.items.len > 0 and (std.mem.eql(u8, t.name, "AudioClip") or std.mem.eql(u8, t.name, "MidiClip"))) {
                            clip = .{ .time = fnum(t.attr("Time")), .midi = std.mem.eql(u8, t.name, "MidiClip"), .lane = tr.lanes.items.len };
                            clip_depth = L;
                        }
                    } else if (eqPath(s, 4, &.{ "AutomationEnvelopes", "Envelopes", "AutomationEnvelope" })) {
                        env_depth = L;
                        env_points = 0;
                        env_target = "";
                        env_events = .empty;
                        env_start = std.mem.lastIndexOfScalar(u8, xml[0..x.pos], '<') orelse x.pos;
                    }
                    continue;
                }

                // D75: scenes and the global launch quantisation
                if (std.mem.eql(u8, s[2], "Scenes")) {
                    if (L == 4 and std.mem.eql(u8, t.name, "Scene")) try set.scenes.append(ar, .{});
                    if (set.scenes.items.len > 0 and L == 5) {
                        const sc = &set.scenes.items[set.scenes.items.len - 1];
                        if (std.mem.eql(u8, t.name, "Name")) sc.name = try decode(ar, val orelse "");
                        if (std.mem.eql(u8, t.name, "Color")) sc.color = inum(val);
                    }
                    continue;
                }
                // D117: locators
                if (std.mem.eql(u8, s[2], "Locators")) {
                    if (L == 5 and std.mem.eql(u8, s[3], "Locators") and std.mem.eql(u8, t.name, "Locator")) try set.locators.append(ar, .{});
                    if (L == 6 and set.locators.items.len > 0 and std.mem.eql(u8, s[4], "Locator")) {
                        const lc = &set.locators.items[set.locators.items.len - 1];
                        if (std.mem.eql(u8, t.name, "Time")) lc.time = fnum(val);
                        if (std.mem.eql(u8, t.name, "Name")) lc.name = try decode(ar, val orelse "");
                    }
                    continue;
                }
                if (L == 3 and std.mem.eql(u8, t.name, "GlobalQuantisation")) {
                    set.global_quant = inum(val);
                    continue;
                }

                if (L == 4 and std.mem.eql(u8, s[2], "SendsPre") and std.mem.eql(u8, t.name, "SendPreBool")) {
                    try set.sends_pre.append(ar, isTrue(val));
                    continue;
                }

                if (std.mem.eql(u8, s[2], "MainTrack") or std.mem.eql(u8, s[2], "MasterTrack")) {
                    main_base = 3;
                    if (dev) |*d| {
                        if (L > dev_depth) {
                            plug.field(d, s[dev_depth..], val, x.text());
                            try plug.paramField(ar, d, s[dev_depth..], val, t.attr("Id"));
                            try devTarget(ar, &set.main, s, dev_depth, t);
                        }
                        continue;
                    }
                    if (eqPath(s, 3, &.{ "DeviceChain", "Mixer", "Volume", "Manual" })) {
                        set.main.volume = fnum(val);
                    } else if (eqPath(s, 3, &.{ "DeviceChain", "Mixer", "Pan", "Manual" })) {
                        set.main.pan = fnum(val);
                    } else if (eqPath(s, 3, &.{ "DeviceChain", "Mixer", "Tempo", "Manual" })) {
                        set.tempo = fnum(val);
                    } else if (eqPath(s, 3, &.{ "DeviceChain", "Mixer", "Tempo", "AutomationTarget" })) {
                        set.tempo_target = t.attr("Id") orelse "";
                    } else if (eqPath(s, 3, &.{ "DeviceChain", "Mixer", "TimeSignature", "Manual" })) {
                        set.time_sig = inum(val);
                    } else if (L == 7 and eqPath(s[0..6], 3, &.{ "DeviceChain", "DeviceChain", "Devices" })) {
                        counts.devices += 1;
                        dev = .{ .tag = t.name, .bi = .{ .kind = plug.builtin.kindOf(t.name) } };
                        dev_depth = L;
                        dev_start = tagStart(xml, t);
                    } else if (eqPath(s, 3, &.{ "AutomationEnvelopes", "Envelopes", "AutomationEnvelope" })) {
                        env_depth = L;
                        env_points = 0;
                        env_target = "";
                        env_events = .empty;
                        env_start = std.mem.lastIndexOfScalar(u8, xml[0..x.pos], '<') orelse x.pos;
                    }
                }
            },
            .close => |name| {
                const L = stack.items.len;
                if (L == 0 or !std.mem.eql(u8, stack.items[L - 1], name)) return error.BadXml;
                if (env_depth != 0 and L == env_depth) {
                    env_depth = 0;
                    const raw = if (env_start < x.pos) xml[env_start..x.pos] else "";
                    // the default event only says what plays before the first breakpoint: none
                    // does when a breakpoint sits at the start (as our export writes them)
                    if (env_events.items.len >= 2 and env_events.items[0][0] == -1 and env_events.items[1][0] <= 0) _ = env_events.orderedRemove(0);
                    if (std.mem.eql(u8, stack.items[2], "Tracks")) {
                        if (env_points > 0) {
                            counts.automated_params += 1;
                            if (track) |*tp| try tp.envs.append(ar, .{ .target = env_target, .events = env_events, .raw = raw });
                        }
                    } else {
                        try set.main_envs.append(ar, .{ env_target, env_points });
                        // D100: main-track device envelopes (tempo / time signature are not devices)
                        if (env_points > 0) try set.main.envs.append(ar, .{ .target = env_target, .events = env_events, .raw = raw });
                    }
                    env_events = .empty;
                }
                if (dev != null and L == dev_depth) {
                    var d = dev.?;
                    d.raw = xml[dev_start..x.pos];
                    d.name = try decode(ar, d.name);
                    d.user_name = try decode(ar, d.user_name);
                    if (track) |*tr| {
                        try tr.devices.append(ar, d);
                    } else if (std.mem.eql(u8, stack.items[2], "MainTrack") or std.mem.eql(u8, stack.items[2], "MasterTrack")) {
                        try set.main.devices.append(ar, d);
                    }
                    dev = null;
                    dev_depth = 0;
                }
                if (clip != null and L == clip_depth) {
                    if (track) |*tr| {
                        const c = clip.?;
                        if (c.slot != null) {
                            try tr.session.append(ar, c);
                        } else if (c.lane > 0) try tr.lanes.items[c.lane - 1].clips.append(ar, c) else try tr.clips.append(ar, c);
                    }
                    clip = null;
                    clip_depth = 0;
                }
                if (L == 4 and track != null and std.mem.eql(u8, stack.items[2], "Tracks")) {
                    try set.tracks.append(ar, track.?);
                    track = null;
                }
                stack.items.len -= 1;
            },
        }
    }
    if (stack.items.len != 0) return error.BadXml;
    if (set.creator.len == 0 and set.tracks.items.len == 0 and main_base == 0) return error.NotAbletonSet;

    for (set.main_envs.items) |e| {
        if (e[1] == 0) continue;
        if (set.tempo_target.len > 0 and std.mem.eql(u8, e[0], set.tempo_target)) counts.tempo_automated = true else counts.automated_params += 1;
    }
    return set;
}

/// D100: an `AutomationTarget` inside a device being read → the track's device targets.
fn devTarget(ar: std.mem.Allocator, tr: *TrackX, s: []const []const u8, dev_depth: usize, t: Xml.Tag) !void {
    if (!std.mem.eql(u8, t.name, "AutomationTarget") or s.len < dev_depth + 2) return;
    const id = t.attr("Id") orelse return;
    try tr.dev_targets.append(ar, .{ .dev = tr.devices.items.len, .path = try ar.dupe([]const u8, s[dev_depth .. s.len - 1]), .id = id });
}

fn clipField(ar: std.mem.Allocator, c: *ClipX, s: []const []const u8, d: usize, t: Xml.Tag, counts: *Counts) !void {
    const val = t.attr("Value");
    if (eqPath(s, d, &.{"Name"})) {
        c.name = try decode(ar, val orelse "");
    } else if (eqPath(s, d, &.{"Color"}) or eqPath(s, d, &.{"ColorIndex"})) {
        c.color = inum(val);
    } else if (eqPath(s, d, &.{"CurrentStart"})) {
        c.cur_start = fnum(val);
    } else if (eqPath(s, d, &.{"CurrentEnd"})) {
        c.cur_end = fnum(val);
    } else if (eqPath(s, d, &.{ "Loop", "LoopStart" })) {
        c.loop_start = fnum(val);
    } else if (eqPath(s, d, &.{ "Loop", "LoopEnd" })) {
        c.loop_end = fnum(val);
    } else if (eqPath(s, d, &.{ "Loop", "StartRelative" })) {
        c.start_rel = fnum(val);
    } else if (eqPath(s, d, &.{ "Loop", "LoopOn" })) {
        c.loop_on = isTrue(val);
    } else if (eqPath(s, d, &.{"Disabled"})) {
        c.disabled = isTrue(val);
    } else if (eqPath(s, d, &.{"IsWarped"})) {
        c.warped = isTrue(val);
    } else if (eqPath(s, d, &.{ "SampleRef", "FileRef", "RelativePath" })) {
        c.rel_path = try decode(ar, val orelse "");
    } else if (eqPath(s, d, &.{ "SampleRef", "FileRef", "Path" })) {
        c.abs_path = try decode(ar, val orelse "");
    } else if (eqPath(s, d, &.{ "SampleRef", "DefaultDuration" })) {
        c.frames = @intCast(@max(inum(val), 0));
    } else if (eqPath(s, d, &.{ "SampleRef", "DefaultSampleRate" })) {
        c.sample_rate = fnum(val);
    } else if (eqPath(s, d, &.{"SampleVolume"})) {
        c.volume = fnum(val);
    } else if (eqPath(s, d, &.{"PitchCoarse"}) or eqPath(s, d, &.{"PitchFine"})) {
        if (fnum(val) != 0) c.pitched = true;
        if (eqPath(s, d, &.{"PitchCoarse"})) c.pitch_coarse = fnum(val) else c.pitch_fine = fnum(val);
    } else if (eqPath(s, d, &.{"WarpMode"})) {
        c.warp_mode = inum(val);
    } else if (eqPath(s, d, &.{"TransientResolution"})) {
        c.transient_res = inum(val);
    } else if (eqPath(s, d, &.{"TransientLoopMode"})) {
        c.transient_loop = inum(val);
    } else if (eqPath(s, d, &.{"TransientEnvelope"})) {
        c.transient_env = fnum(val);
    } else if (eqPath(s, d, &.{ "Fades", "FadeInLength" })) {
        c.fade_in = @max(fnum(val), 0);
    } else if (eqPath(s, d, &.{ "Fades", "FadeOutLength" })) {
        c.fade_out = @max(fnum(val), 0);
    } else if (eqPath(s, d, &.{ "Fades", "CrossfadeInState" })) {
        c.xfade_in = inum(val) != 0;
    } else if (eqPath(s, d, &.{ "Fades", "FadeInCurveSlope" }) or eqPath(s, d, &.{ "Fades", "FadeOutCurveSlope" })) {
        if (fnum(val) != 0) c.fade_bent = true;
    } else if (eqPath(s, d, &.{"Fade"})) {
        c.declick = isTrue(val);
    } else if (eqPath(s, d, &.{ "WarpMarkers", "WarpMarker" })) {
        try c.markers.append(ar, .{ fnum(t.attr("SecTime")), fnum(t.attr("BeatTime")) });
    } else if (eqPath(s, d, &.{ "Envelopes", "Envelopes", "ClipEnvelope" })) {
        counts.clip_envelopes += 1;
    } else if (eqPath(s, d, &.{"LaunchMode"})) {
        c.launch_mode = inum(val);
    } else if (eqPath(s, d, &.{"LaunchQuantisation"})) {
        c.launch_quant = inum(val);
    } else if (eqPath(s, d, &.{"Legato"})) {
        c.legato = isTrue(val);
    } else if (s.len == d + 2 and std.mem.eql(u8, s[d], "FollowAction")) {
        const k = s[d + 1];
        if (std.mem.eql(u8, k, "FollowTime")) c.follow_time = fnum(val);
        if (std.mem.eql(u8, k, "IsLinked")) c.follow_linked = isTrue(val);
        if (std.mem.eql(u8, k, "LoopIterations")) c.follow_count = inum(val);
        if (std.mem.eql(u8, k, "FollowActionA")) c.follow_a = inum(val);
        if (std.mem.eql(u8, k, "FollowActionB")) c.follow_b = inum(val);
        if (std.mem.eql(u8, k, "FollowChanceA")) c.chance_a = fnum(val);
        if (std.mem.eql(u8, k, "FollowChanceB")) c.chance_b = fnum(val);
        if (std.mem.eql(u8, k, "JumpIndexA")) c.jump_a = inum(val);
        if (std.mem.eql(u8, k, "JumpIndexB")) c.jump_b = inum(val);
        if (std.mem.eql(u8, k, "FollowActionEnabled")) c.follow_on = isTrue(val);
    } else if (c.midi) {
        // ---- M5 MIDI: Notes/KeyTracks/KeyTrack/{Notes/MidiNoteEvent…, MidiKey}
        if (eqPath(s, d, &.{ "Notes", "KeyTracks", "KeyTrack" })) {
            c.kt_first = c.notes.items.len;
        } else if (eqPath(s, d, &.{ "Notes", "KeyTracks", "KeyTrack", "Notes", "MidiNoteEvent" })) {
            try c.notes.append(ar, .{
                .t = fnum(t.attr("Time")),
                .dur = fnum(t.attr("Duration")),
                .vel = fnum(t.attr("Velocity")),
                .prob = if (t.attr("Probability")) |v| fnum(v) else 1,
                .vdev = fnum(t.attr("VelocityDeviation")),
                .on = !std.mem.eql(u8, t.attr("IsEnabled") orelse "true", "false"),
            });
        } else if (eqPath(s, d, &.{ "Notes", "KeyTracks", "KeyTrack", "MidiKey" })) {
            for (c.notes.items[@min(c.kt_first, c.notes.items.len)..]) |*n| n.key = inum(val);
        } else if (s.len == d + 4 and eqPath(s[0 .. d + 3], d, &.{ "Notes", "PerNoteEventStore", "EventLists" })) {
            c.note_expr += 1;
        }
    }
}

// ---------------------------------------------------------------- mapping (build stage)

pub fn linToDb(lin: f64) f32 {
    if (!(lin > 0)) return -150;
    return @floatCast(std.math.clamp(20 * std.math.log10(lin), -150, 24));
}

/// Live's time-signature enum: (numerator - 1) + 99 * log2(denominator) (R10 hypothesis,
/// consistent on 4/4 = 201 and 3/4 = 200).
pub fn timeSig(v: i64) [2]u8 {
    if (v < 0 or v > 99 * 7) return .{ 4, 4 };
    const num: u8 = @intCast(@mod(v, 99) + 1);
    const den: u8 = @as(u8, 1) << @intCast(@divTrunc(v, 99));
    return .{ num, den };
}

/// Map a clip-beat position to seconds in the sample through the warp markers (piecewise
/// linear, extrapolated from the end segments; `k` = beats per second for <2 markers).
fn warpSec(m: []const [2]f64, beat: f64, k: f64) f64 {
    if (m.len == 0) return beat / k;
    if (m.len == 1) return m[0][0] + (beat - m[0][1]) / k;
    var i: usize = 0;
    while (i + 2 < m.len and beat > m[i + 1][1]) i += 1;
    const a = m[i];
    const b = m[i + 1];
    if (b[1] == a[1]) return a[0];
    return a[0] + (beat - a[1]) * (b[0] - a[0]) / (b[1] - a[1]);
}

/// Inverse of `warpSec`: the clip beat at `sec` seconds in the sample.
fn warpBeat(m: []const [2]f64, sec: f64, k: f64) f64 {
    if (m.len == 0) return sec * k;
    if (m.len == 1) return m[0][1] + (sec - m[0][0]) * k;
    var i: usize = 0;
    while (i + 2 < m.len and sec > m[i + 1][0]) i += 1;
    const a = m[i];
    const b = m[i + 1];
    if (b[0] == a[0]) return a[1];
    return a[1] + (sec - a[0]) * (b[1] - a[1]) / (b[0] - a[0]);
}

/// Live `WarpMode` → core (R10: 0 beats, 1 tones, 2 texture, 3 re-pitch, 4 complex, 6 complex pro).
fn warpModeOf(v: i64) core.project.WarpMode {
    return switch (v) {
        1 => .tones,
        2 => .texture,
        3 => .repitch,
        4 => .complex,
        5, 6 => .complex_pro,
        else => .beats,
    };
}

fn straightWarp(m: []const [2]f64, k: f64) bool {
    if (m.len < 2) return true;
    for (m[0 .. m.len - 1], m[1..]) |a, b| {
        const ds = b[0] - a[0];
        if (ds <= 0) return false;
        if (@abs((b[1] - a[1]) / ds - k) > 1e-4 * k) return false;
    }
    return true;
}

const MediaKey = struct { id: core.MediaId, rate: f64, frames: u64 };

const Builder = struct {
    gpa: std.mem.Allocator,
    ar: std.mem.Allocator,
    io: Io,
    p: *core.Project,
    report: *Report,
    opts: Options,
    als_dir: []const u8,
    project_dir: []const u8,
    media: std.StringHashMapUnmanaged(MediaKey) = .empty,
    missing: std.ArrayList(Missing) = .empty,
    lines: std.ArrayList([]const u8) = .empty,
    /// D75: the scenes made for the set, by Live scene index.
    scenes: std.ArrayList(core.Id) = .empty,
    plugins: std.ArrayList(PluginNote) = .empty,
    states: std.ArrayList(KeptState) = .empty,
    made_media_dir: bool = false,
    /// D100 live-devices: the current MIDI track's rack MIDI Velocity curve (applied to its notes).
    vel_curve: ?*const [127]f32 = null,
    /// M4: Live built-ins with no mapping, by device tag → count.
    skipped: std.StringArrayHashMapUnmanaged(usize) = .empty,
    /// D100: compressors keyed from another track, resolved once every track exists.
    sidechains: std.ArrayList(struct { dev: core.Id, track: []const u8, target: []const u8, gain: f64, mix: f64 }) = .empty,

    fn cmd(b: *Builder, c: core.Command) !core.Id {
        return (b.p.apply(b.gpa, c) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ImportCommandRejected,
        }).created;
    }

    fn build(b: *Builder, set: *SetX) !void {
        const counts = &b.report.counts;
        const tempo = if (set.tempo >= 20 and set.tempo <= 999) set.tempo else 120;
        _ = try b.cmd(.{ .set_tempo = .{ .bpm = tempo } });
        b.report.tempo_bpm = tempo;
        const ts = timeSig(set.time_sig orelse 201);
        b.report.time_sig = ts;
        // core counts bars in quarter notes
        if (ts[1] == 4) {
            b.p.beats_per_bar = ts[0];
        } else if (@mod(@as(u32, ts[0]) * 4, ts[1]) == 0 and ts[0] * 4 / ts[1] > 0) {
            b.p.beats_per_bar = ts[0] * 4 / ts[1];
            try b.line("time signature {d}/{d} stored as {d} quarter notes per bar", .{ ts[0], ts[1], b.p.beats_per_bar });
        } else {
            try b.line("time signature {d}/{d} has no quarter-note bar; kept 4/4", .{ ts[0], ts[1] });
        }

        // D75: scenes (only when the set has session clips: an arrangement-only set gets none)
        var max_slot: usize = 0;
        var any_session = false;
        for (set.tracks.items) |*tr| for (tr.session.items) |c| {
            if (!(c.loop_end > c.loop_start)) continue; // nothing to play
            any_session = true;
            max_slot = @max(max_slot, c.slot.? + 1);
        };
        if (any_session) {
            const n = @min(@max(set.scenes.items.len, max_slot), core.project.session.max_scenes);
            for (0..n) |si| {
                const sc: SceneX = if (si < set.scenes.items.len) set.scenes.items[si] else .{};
                const sid = try b.cmd(.{ .add_scene = .{ .name = Name.from(sc.name) } });
                if (sc.color >= 0) _ = try b.cmd(.{ .set_scene = .{ .scene = sid, .color = liveColor(sc.color) } });
                try b.scenes.append(b.ar, sid);
            }
            counts.scenes_imported = n;
            _ = try b.cmd(.{ .set_launch_quant = .{ .quant = quantOf(set.global_quant + 1) } });
        }

        for (set.locators.items) |lc| if (lc.time >= 0) {
            _ = try b.cmd(.{ .add_locator = .{ .tick = core.time.quarters(lc.time), .name = Name.from(lc.name) } });
        };

        const ids = try b.ar.alloc(?core.Id, set.tracks.items.len);
        for (set.tracks.items, ids) |*tr, *id| {
            id.* = null;
            switch (tr.kind) {
                .audio => {
                    counts.audio_tracks += 1;
                    try b.audioTrack(tr, tempo);
                    id.* = b.p.tracks.items[b.p.tracks.items.len - 1].id;
                    try b.sessionClips(id.*.?, tr, tempo / 60.0);
                },
                .midi => {
                    counts.midi_tracks += 1;
                    id.* = try b.midiTrack(tr); // M5 MIDI
                    try b.sessionClips(id.*.?, tr, 1);
                },
                .group => {
                    counts.group_tracks += 1;
                    id.* = try b.busTrack(tr, .group);
                },
                .ret => {
                    counts.return_tracks += 1;
                    id.* = try b.busTrack(tr, .ret);
                },
                .other => {},
            }
        }
        try b.mixer(set, ids);
        try b.mainTrack(&set.main);
        try b.keySidechains(set, ids);
        b.report.missing = b.missing.items;
        b.report.plugins = b.plugins.items;
        b.report.states = b.states.items;
        const sk = try b.ar.alloc(struct { []const u8, usize }, b.skipped.count());
        for (b.skipped.keys(), b.skipped.values(), sk) |k, v, *o| o.* = .{ k, v };
        b.report.skipped_builtins = sk;
        try b.summarize();
        b.report.lines = b.lines.items;
    }

    fn line(b: *Builder, comptime fmt: []const u8, args: anytype) !void {
        try b.lines.append(b.ar, try std.fmt.allocPrint(b.ar, fmt, args));
    }

    fn summarize(b: *Builder) !void {
        const c = b.report.counts;
        if (c.tempo_automated) try b.line("tempo automation ignored; constant {d} BPM", .{b.report.tempo_bpm});
        if (c.groups_imported > 0) try b.line("{d} group tracks imported ({d} tracks inside them)", .{ c.groups_imported, c.grouped_tracks });
        if (c.returns_imported > 0) try b.line("{d} return tracks imported, {d} sends", .{ c.returns_imported, c.sends_imported });
        if (c.active_sends > c.sends_imported) try b.line("{d} active sends not imported (between returns, or switched off)", .{c.active_sends - c.sends_imported});
        if (c.eq8_imported > 0) try b.line("{d} EQ Eight devices imported as 3DAW EQs", .{c.eq8_imported});
        if (c.utility_imported > 0) try b.line("{d} Utility devices folded into track gain/pan/mute", .{c.utility_imported});
        if (c.builtins_skipped > 0) {
            var buf: std.ArrayList(u8) = .empty;
            for (b.skipped.keys(), b.skipped.values(), 0..) |k, v, i| {
                if (i > 0) try buf.appendSlice(b.ar, ", ");
                try buf.print(b.ar, "{s} ×{d}", .{ k, v });
            }
            try b.line("{d} Live built-in devices without a 3DAW counterpart kept as placeholders (audio passes through; exported back to Live as they were): {s}", .{ c.builtins_skipped, buf.items });
        }
        // M5 MIDI
        if (c.midi_tracks > 0) try b.line("{d} MIDI tracks imported: {d} arrangement MIDI clips → {d} clips, {d} notes", .{ c.midi_tracks, c.arrangement_midi_clips, c.midi_clips_created, c.notes_imported });
        if (c.instruments_imported > 0) try b.line("{d} VST3/AU instruments in instrument slots ({d} with their saved settings)", .{ c.instruments_imported, c.instrument_states });
        if (c.builtin_instruments > 0) try b.line("{d} MIDI tracks play a Live instrument (Simpler, racks, …): kept as a silent placeholder in the instrument slot", .{c.builtin_instruments});
        if (c.midi_tracks_no_instrument > 0) try b.line("{d} MIDI tracks have no instrument", .{c.midi_tracks_no_instrument});
        if (c.notes_probability > 0) try b.line("{d} notes with a chance below 100 % imported as always playing", .{c.notes_probability});
        if (c.notes_velocity_deviation > 0) try b.line("{d} notes with a velocity range imported at their base velocity", .{c.notes_velocity_deviation});
        if (c.notes_disabled > 0) try b.line("{d} deactivated notes imported muted", .{c.notes_disabled});
        if (c.midi_expression_clips > 0) try b.line("{d} MIDI clips with per-note expression (MPE envelopes) imported without it", .{c.midi_expression_clips});
        if (c.plugins_imported > 0) try b.line("{d} VST3/AU plug-ins added ({d} with their saved settings)", .{ c.plugins_imported, c.plugin_states });
        if (c.plugin_state_errors > 0) try b.line("{d} plug-in states unreadable (plug-in added with its defaults)", .{c.plugin_state_errors});
        if (c.vst2_replaced > 0) try b.line("{d} VST2 plug-ins loaded as their installed VST3/AU ({d} with default settings)", .{ c.vst2_replaced, c.vst2_defaults });
        if (c.vst2_plugins > 0) try b.line("{d} VST2 plug-ins skipped: not installed as VST3/AU (3DAW does not host VST2)", .{c.vst2_plugins});
        if (c.builtins_mapped > 0) try b.line("{d} Live Compressor / Glue / Delay / Reverb / Limiter / Saturator devices imported as 3DAW devices (our sound, their settings)", .{c.builtins_mapped});
        if (c.shaperbox_rebuilt > 0) try b.line("{d} ShaperBox devices rebuilt as 3DAW shapers from their saved settings (ShaperBox is not installed)", .{c.shaperbox_rebuilt});
        if (c.kirchhoff_rebuilt > 0) try b.line("{d} Kirchhoff-EQ devices rebuilt as 3DAW EQs from their saved settings (Kirchhoff-EQ is not installed)", .{c.kirchhoff_rebuilt});
        const handled = c.vst2_rebuilt + c.plugins_imported + c.vst2_plugins + c.eq8_imported + c.utility_imported + c.builtins_skipped + c.builtins_mapped;
        if (c.devices > handled) try b.line("{d} other devices skipped (on the main track, or plug-ins without an id)", .{c.devices - handled});
        if (c.automation_imported > 0) try b.line("{d} volume/pan automations imported as lanes", .{c.automation_imported});
        if (c.plugin_automation_imported + c.plugin_on_automation > 0) try b.line("{d} plug-in parameter and {d} plug-in on/off automations imported as lanes", .{ c.plugin_automation_imported, c.plugin_on_automation });
        if (c.plugin_automation_unmapped > 0) try b.line("{d} automations of VST2 plug-ins loaded as their VST3/AU skipped (parameter ids differ; freeze the track in Live before exporting, or re-draw them)", .{c.plugin_automation_unmapped});
        if (c.device_automation_imported > 0) try b.line("{d} device-parameter automations imported as lanes", .{c.device_automation_imported});
        if (c.sidechains_imported > 0) try b.line("{d} compressor sidechains keyed from their tracks", .{c.sidechains_imported});
        if (c.midi_effects_kept > 0) try b.line("{d} Live MIDI effects kept as placeholders ({d} played: Pitch, Note Length; the others pass notes through unchanged)", .{ c.midi_effects_kept, c.midi_effects_played });
        if (c.device_automation_kept > 0) try b.line("{d} automations of Live devices kept with their placeholders (exported back to Live)", .{c.device_automation_kept});
        if (c.automated_params > 0) try b.line("{d} automated parameters skipped", .{c.automated_params});
        if (c.clip_envelopes > 0) try b.line("{d} clip envelopes skipped", .{c.clip_envelopes});
        if (c.session_clips > c.session_clips_imported) try b.line("{d} session clips skipped", .{c.session_clips - c.session_clips_imported});
        if (c.session_clips_imported > 0) try b.line("{d} session clips imported into {d} scenes", .{ c.session_clips_imported, c.scenes_imported });
        if (c.take_lanes > 0) try b.line("{d} take lanes imported as playlists ({d} clips in the set → {d} clips on lanes)", .{ c.take_lanes, c.take_lane_clips, c.take_lane_clips_created });
        if (c.linked_passes > 0) try b.line("{d} loop passes imported as linked clips of their first pass", .{c.linked_passes});
        if (c.disabled_clips > 0) try b.line("{d} deactivated audio clips skipped", .{c.disabled_clips});
        if (c.muted_midi_clips > 0) try b.line("{d} deactivated MIDI clips imported muted", .{c.muted_midi_clips});
        if (c.looped_clips > 0) try b.line("{d} looped clips unrolled into one clip per pass", .{c.looped_clips});
        if (c.warped_clips > 0) try b.line("{d} warped clips stretched to the set's tempo ({d} warp markers; {d} with bent warps)", .{ c.warped_clips, c.warp_markers, c.warp_beyond_straight });
        if (c.pitched_unwarped > 0) try b.line("{d} unwarped clips imported without their transpose/detune", .{c.pitched_unwarped});
        if (c.clip_fades > 0) try b.line("{d} clips imported with their fades", .{c.clip_fades});
        if (c.fades_bent > 0) try b.line("{d} clips with a bent fade curve: imported as a straight fade", .{c.fades_bent});
        if (c.clip_crossfades > 0) try b.line("{d} crossfades between neighbouring clips imported as plain cuts", .{c.clip_crossfades});
        if (c.clips_outside_sample > 0) try b.line("{d} clip parts beyond the end of their sample dropped", .{c.clips_outside_sample});
        if (c.media_converted > 0) try b.line("{d} AIFF files converted to WAV", .{c.media_converted});
        if (c.media_decoded > 0) try b.line("{d} compressed files (MP3, AAC, …) decoded to WAV", .{c.media_decoded});
        if (c.media_missing > 0) try b.line("{d} samples not found (placeholders, relink needed)", .{c.media_missing});
        if (c.media_unsupported > 0) try b.line("{d} samples in unsupported formats (placeholders, convert and relink)", .{c.media_unsupported});
    }

    /// D100: Live's Volume and Pan automation → a 3DAW track-gain / track-pan lane. Volume
    /// events are linear amplitude → dB → the lane's normalised value (the engine's
    /// `automation.fromReal(.gain_db)`: −60…+6 dB linear, at or below −60 dB = silence); pan
    /// −1…1 → 0…1. The default event (the value before the first breakpoint) goes at tick 0;
    /// a step (two events at one time) keeps its order one tick apart.
    ///
    /// A Utility is folded into the track's gain and pan (`device`), so its Gain / Balance
    /// envelopes and the track's own Volume / Pan become one lane each: the sum (dB, pan) of every
    /// part — the envelope where there is one, the static value where not — at every breakpoint
    /// of any of them. A static Utility under an automated fader is kept the same way.
    fn mixerAutomation(b: *Builder, tid: core.Id, tr: *const TrackX) !void {
        const counts = &b.report.counts;
        const PP = core.project.params;
        for ([_]u32{ PP.track_gain, PP.track_pan }) |param| {
            const gain = param == PP.track_gain;
            var parts: std.ArrayList(Part) = .empty;
            var n_env: usize = 0;
            const own = findEnv(tr, if (gain) tr.vol_target else tr.pan_target);
            if (own != null) n_env += 1;
            try parts.append(b.ar, .{ .env = own, .static = if (gain) linToDbF(tr.volume) else tr.pan, .conv = if (gain) .lin_db else .pan });
            for (tr.devices.items, 0..) |*d, di| {
                if (d.bi.kind != .utility or !d.on) continue;
                const bi = &d.bi;
                const name: []const u8 = if (!gain) "Balance" else if (bi.legacy_mode) "LegacyGain" else "Gain";
                const env = findEnv(tr, devTargetId(tr, di, &.{name}));
                if (env != null) n_env += 1;
                try parts.append(b.ar, .{
                    .env = env,
                    .static = if (gain) plug.builtin.utilityDb(bi) else bi.balance,
                    .conv = if (!gain) .pan else if (bi.legacy_mode) .db else .lin_db,
                });
            }
            if (n_env == 0) continue;
            // every breakpoint time of every envelope, in order
            var times: std.ArrayList(f64) = .empty;
            for (parts.items) |pt| if (pt.env) |e| for (e.events.items) |ev| try times.append(b.ar, ev[0]);
            std.mem.sort(f64, times.items, {}, std.sort.asc(f64));
            const lane = try b.cmd(.{ .add_auto_lane = .{ .track = tid, .addr = .{ .owner = tid, .param = param } } });
            var last: core.Tick = -1;
            var prev_t: ?f64 = null;
            for (times.items) |t| {
                if (prev_t != null and t == prev_t.?) continue;
                prev_t = t;
                const left = sumParts(parts.items, t, false);
                const right = sumParts(parts.items, t, true);
                const vals = [2]f64{ left, right };
                const n: usize = if (last >= 0 and @abs(left - right) > 1e-9) 2 else 1;
                for (vals[2 - n ..]) |v| {
                    var tick = time.quarters(@max(t, 0));
                    if (tick <= last) tick = last + 1;
                    last = tick;
                    const norm: f32 = if (gain)
                        (if (v <= -60) 0 else @floatCast(std.math.clamp((v + 60) / 66, 0, 1)))
                    else
                        @floatCast(std.math.clamp((v + 1) / 2, 0, 1));
                    _ = try b.cmd(.{ .add_auto_point = .{ .lane = lane, .tick = tick, .value = norm } });
                }
            }
            counts.automated_params -|= n_env;
            counts.automation_imported += n_env;
        }
        // Utility parameters with nothing to fold into
        for (tr.devices.items, 0..) |*d, di| {
            if (d.bi.kind != .utility) continue;
            for (tr.dev_targets.items) |tg| {
                if (tg.dev != di or findEnv(tr, tg.id) == null) continue;
                if (tg.path.len == 1 and d.on and (std.mem.eql(u8, tg.path[0], "Balance") or std.mem.eql(u8, tg.path[0], if (d.bi.legacy_mode) "LegacyGain" else "Gain"))) continue;
                counts.device_automation_dropped += 1;
                counts.automated_params -|= 1;
                try b.line("Utility automation of {s} not imported (nothing in 3DAW to follow it)", .{tg.path[tg.path.len - 1]});
            }
        }
    }

    const Part = struct { env: ?*const EnvX, static: f64, conv: enum { lin_db, db, pan } };

    /// The sum of the parts at beat `t` (`right`: after a step at `t`, else before it).
    fn sumParts(parts: []const Part, t: f64, right: bool) f64 {
        var sum: f64 = 0;
        for (parts) |pt| {
            const v = if (pt.env) |e| envAt(e.events.items, t, right) else {
                sum += pt.static;
                continue;
            };
            sum += switch (pt.conv) {
                .lin_db => linToDbF(v),
                .db, .pan => v,
            };
        }
        return sum;
    }

    /// D100: the device envelope's id for parameter `path` of device `di`, or "".
    fn devTargetId(tr: *const TrackX, di: usize, path: []const []const u8) []const u8 {
        for (tr.dev_targets.items) |tg| {
            if (tg.dev != di or tg.path.len != path.len) continue;
            for (tg.path, path) |x, y| {
                if (!std.mem.eql(u8, x, y)) break;
            } else return tg.id;
        }
        return "";
    }

    /// D100: Live envelopes on a mapped device's parameters → 3DAW automation lanes on its
    /// counterpart: each event through `paramReal` (the same mapping as the device's static
    /// settings), then normalised as the engine reads it (`plug.builtin.toNorm`). Parameters
    /// 3DAW's device lacks (the device's On switch, EQ Eight's second channel, …) are reported.
    fn deviceAutomation(b: *Builder, tid: core.Id, tr: *const TrackX, di: usize, d: *const plug.DevX, dev: core.Id, kind: core.project.DeviceKind) !void {
        const counts = &b.report.counts;
        const B = plug.builtin;
        for (tr.dev_targets.items) |tg| {
            if (tg.dev != di) continue;
            const env = findEnv(tr, tg.id) orelse continue;
            if (env.events.items.len == 0) continue;
            var o: [2]B.Out = undefined;
            const first = B.paramReal(&d.bi, tg.path, env.events.items[0][1], &o);
            var made: usize = 0;
            for (first, 0..) |r0, k| {
                if (B.toNorm(kind, r0.param, r0.real) == null) continue;
                const lane = try b.cmd(.{ .add_auto_lane = .{ .track = tid, .addr = .{ .owner = dev, .param = r0.param } } });
                var last: core.Tick = -1;
                for (env.events.items) |ev| {
                    var oo: [2]B.Out = undefined;
                    const rs = B.paramReal(&d.bi, tg.path, ev[1], &oo);
                    if (k >= rs.len) continue;
                    var tick = time.quarters(@max(ev[0], 0));
                    if (tick <= last) tick = last + 1;
                    last = tick;
                    _ = try b.cmd(.{ .add_auto_point = .{ .lane = lane, .tick = tick, .value = B.toNorm(kind, rs[k].param, rs[k].real).? } });
                }
                made += 1;
            }
            counts.automated_params -|= 1;
            if (made > 0) {
                counts.device_automation_imported += 1;
            } else {
                counts.device_automation_dropped += 1;
                try b.line("{s}: automation of {s} not imported (3DAW's device has no such parameter)", .{ d.displayName(), tg.path[tg.path.len - 1] });
            }
        }
    }

    fn audioTrack(b: *Builder, tr: *TrackX, tempo: f64) !void {
        const counts = &b.report.counts;
        const name = if (tr.name.len > 0) tr.name else tr.user_name;
        const tid = try b.cmd(.{ .add_track = .{ .name = Name.from(name), .color = liveColor(tr.color) } });
        const db = linToDb(tr.volume);
        if (db != 0) _ = try b.cmd(.{ .set_track_gain = .{ .track = tid, .db = db } });
        const pan: f32 = @floatCast(std.math.clamp(tr.pan, -1, 1));
        if (pan != 0) _ = try b.cmd(.{ .set_track_pan = .{ .track = tid, .pan = pan } });
        if (!tr.speaker) _ = try b.cmd(.{ .set_track_mute = .{ .track = tid, .on = true } });
        if (tr.solo) _ = try b.cmd(.{ .set_track_solo = .{ .track = tid, .on = true } });
        try b.devices(tid, name, tr);
        try b.mixerAutomation(tid, tr);

        const k = tempo / 60.0; // beats per second
        b.crossfadesToCuts(tr.clips.items);
        for (tr.clips.items) |*c| {
            counts.arrangement_audio_clips += 1;
            try b.audioClip(tid, c, k);
        }
        try b.takeLanes(tid, tr, k);
    }

    /// D75: Live's session clips → clips in their scene's slot, with their launch settings. Each
    /// is built like an arrangement clip at 0 covering its loop region (one pass), then moved
    /// into the slot.
    fn sessionClips(b: *Builder, tid: core.Id, tr: *TrackX, k: f64) !void {
        const counts = &b.report.counts;
        for (tr.session.items) |*c| {
            const si = c.slot.?;
            if (si >= b.scenes.items.len) continue;
            const ti = b.p.trackIndex(tid).?;
            if (core.project.session.slotClip(b.p, ti, b.scenes.items[si]) != null) continue;
            var one = c.*;
            const unit: f64 = if (c.midi or c.warped) 1 else k; // loop units → beats
            one.time = 0;
            one.loop_on = false;
            one.start_rel = 0;
            one.cur_start = 0;
            one.cur_end = (c.loop_end - c.loop_start) * unit;
            if (!(one.cur_end > 1e-9)) continue;
            const na = b.p.tracks.items[ti].clips.items.len;
            const nm = b.p.tracks.items[ti].midi_clips.items.len;
            if (c.midi) try b.midiClip(tid, &one) else try b.audioClip(tid, &one, k);
            const t = &b.p.tracks.items[ti];
            const id = if (t.clips.items.len > na) t.clips.items[na].id else if (t.midi_clips.items.len > nm) t.midi_clips.items[nm].id else continue;
            _ = try b.cmd(.{ .set_clip_slot = .{ .clip = id, .scene = b.scenes.items[si] } });
            _ = try b.cmd(.{ .set_clip_launch = .{ .clip = id, .launch = launchOf(c) } });
            counts.session_clips_imported += 1;
        }
    }

    /// D69: Live's take lanes → the track's playlists, their clips on them.
    fn takeLanes(b: *Builder, tid: core.Id, tr: *TrackX, k: f64) !void {
        const counts = &b.report.counts;
        for (tr.lanes.items) |*lane| {
            const pl = try b.cmd(.{ .add_playlist = .{ .track = tid, .name = Name.from(lane.name) } });
            counts.take_lanes += 1;
            const ti = b.p.trackIndex(tid).?;
            const na = b.p.tracks.items[ti].clips.items.len;
            const nm = b.p.tracks.items[ti].midi_clips.items.len;
            b.crossfadesToCuts(lane.clips.items);
            for (lane.clips.items) |*c| {
                if (c.midi) try b.midiClip(tid, c) else try b.audioClip(tid, c, k);
            }
            const t = &b.p.tracks.items[ti];
            var ids: std.ArrayList(core.Id) = .empty;
            for (t.clips.items[na..]) |c| try ids.append(b.ar, c.id);
            for (t.midi_clips.items[nm..]) |c| try ids.append(b.ar, c.id);
            for (ids.items) |id| _ = try b.cmd(.{ .set_clip_lane = .{ .clip = id, .lane = pl } });
            counts.take_lane_clips_created += ids.items.len;
        }
        if (tr.lanes.items.len > 0 and !tr.lanes_folded) _ = try b.cmd(.{ .set_track_lanes_shown = .{ .track = tid, .on = true } });
    }

    /// One Live arrangement audio clip → core clips (one per loop pass; passes after the first
    /// are linked instances of it).
    fn audioClip(b: *Builder, tid: core.Id, c: *const ClipX, k: f64) !void {
        const counts = &b.report.counts;
        {
            if (c.disabled) {
                counts.disabled_clips += 1;
                return;
            }
            if (c.pitched) counts.pitched_clips += 1;
            if (c.pitched and !c.warped) counts.pitched_unwarped += 1;
            if (c.warped) {
                counts.warped_clips += 1;
                counts.warp_modes[@intFromEnum(warpModeOf(c.warp_mode))] += 1;
            }
            const faded = c.fade_in > 0 or c.fade_out > 0;
            const straight = !c.warped or straightWarp(c.markers.items, k);
            if (!straight) counts.warp_beyond_straight += 1;
            const mk = try b.mediaFor(c);

            // Clip content positions are in clip beats when warped, seconds when not.
            const toSec = struct {
                fn f(cc: *const ClipX, u: f64, kk: f64) f64 {
                    return if (cc.warped) warpSec(cc.markers.items, u, kk) else u;
                }
            }.f;
            // M4 stretch: warped clips import warped, so their content beats are timeline beats
            const unitToBeats: f64 = if (c.warped) 1 else k;

            var pos = c.time;
            var remain = c.cur_end - c.cur_start;
            var from = c.loop_start + (if (c.loop_on) c.start_rel else 0);
            const loops = c.loop_on and c.loop_end > c.loop_start;
            if (loops and remain > (c.loop_end - from) * unitToBeats + 1e-9) counts.looped_clips += 1;
            var passes: usize = 0;
            var first: ?core.Id = null;
            var head: ?core.Id = null;
            var tail: ?core.Id = null;
            while (remain > 1e-9 and passes < 4096) : (passes += 1) {
                const avail = if (loops) (c.loop_end - from) * unitToBeats else remain;
                const len = @min(remain, avail);
                if (!(len > 1e-9)) break;
                const id = try b.emit(tid, c, mk, pos, len, toSec(c, from, k), k, first);
                if (first == null and !faded) first = id; // linked passes would share the fades
                if (passes == 0) head = id;
                tail = id;
                pos += len;
                remain -= len;
                if (!loops) break;
                from = c.loop_start;
            }
            if (faded) try b.clipFades(tid, c, head, tail);
        }
    }

    /// Live's clip fades: straight lines by default (measured on a bounce), lengths in beats. The
    /// fade-in goes on the first loop pass and the fade-out on the last, each within its pass.
    fn clipFades(b: *Builder, tid: core.Id, c: *const ClipX, head: ?core.Id, tail: ?core.Id) !void {
        if (c.fade_bent) b.report.counts.fades_bent += 1;
        const both = head != null and tail != null and head.? == tail.?;
        var any = false;
        for ([_]?core.Id{ head, tail }, 0..) |maybe, i| {
            if (both and i == 1) break;
            const id = maybe orelse continue;
            const len = for (b.p.tracks.items[b.p.trackIndex(tid).?].clips.items) |*x| {
                if (x.id == id) break x.length;
            } else continue;
            const in = if (i == 0) @min(time.quarters(c.fade_in), len) else 0;
            const out = if (i == 1 or both) @min(time.quarters(c.fade_out), len - in) else 0;
            if (in == 0 and out == 0) continue;
            _ = try b.cmd(.{ .set_clip_fades = .{ .clip = id, .fade_in = in, .fade_out = out, .shape = .linear } });
            any = true;
        }
        if (any) b.report.counts.clip_fades += 1;
    }

    /// The right half of a crossfade is not stored as a fade; without this the left clip would
    /// fade to silence before the join. Both edges become a plain (declicked) cut.
    fn crossfadesToCuts(b: *Builder, clips: []ClipX) void {
        for (clips) |*r| {
            if (r.midi or !r.xfade_in) continue;
            r.fade_in = 0;
            for (clips) |*l| if (l != r and !l.midi and @abs(l.time + (l.cur_end - l.cur_start) - r.time) < 1e-6) {
                if (l.fade_out > 0) b.report.counts.clip_crossfades += 1;
                l.fade_out = 0;
            };
        }
    }

    /// A VST3/AU device in Live's chain → a 3DAW plug-in device (same order, bypass, saved state).
    /// Live's built-in devices and VST2 plug-ins stay counted in `Counts.devices`.
    // ---- M4 mixer

    /// A group or return track: mixer, role and devices (no clips: Live's have none).
    fn busTrack(b: *Builder, tr: *TrackX, role: core.project.TrackRole) !core.Id {
        const name = if (tr.name.len > 0) tr.name else tr.user_name;
        const tid = try b.cmd(.{ .add_track = .{ .name = Name.from(name), .color = liveColor(tr.color) } });
        _ = try b.cmd(.{ .set_track_role = .{ .track = tid, .role = role } });
        const db = linToDb(tr.volume);
        if (db != 0) _ = try b.cmd(.{ .set_track_gain = .{ .track = tid, .db = db } });
        const pan: f32 = @floatCast(std.math.clamp(tr.pan, -1, 1));
        if (pan != 0) _ = try b.cmd(.{ .set_track_pan = .{ .track = tid, .pan = pan } });
        if (!tr.speaker) _ = try b.cmd(.{ .set_track_mute = .{ .track = tid, .on = true } });
        if (tr.solo) _ = try b.cmd(.{ .set_track_solo = .{ .track = tid, .on = true } });
        try b.devices(tid, name, tr);
        try b.mixerAutomation(tid, tr);
        if (role == .group) b.report.counts.groups_imported += 1 else b.report.counts.returns_imported += 1;
        return tid;
    }

    /// Live's Main track → our main track (last): volume, pan, plug-ins and mapped built-ins.
    fn mainTrack(b: *Builder, m: *TrackX) !void {
        const mid = try core.project.ensureMain(b.p, b.gpa);
        const db = linToDb(m.volume);
        if (db != 0) _ = try b.cmd(.{ .set_track_gain = .{ .track = mid, .db = std.math.clamp(db, -150, 24) } });
        const pan: f32 = @floatCast(std.math.clamp(m.pan, -1, 1));
        if (pan != 0) _ = try b.cmd(.{ .set_track_pan = .{ .track = mid, .pan = pan } });
        try b.devices(mid, "Main", m);
        if (m.devices.items.len > 0 or db != 0) try b.line("Main track: {d:.1} dB, {d} device(s) from Live's Main", .{ db, m.devices.items.len });
    }

    /// D100: Live Compressor / Glue sidechains keyed from another track → 3DAW's compressor key
    /// (that track's post-chain signal = Live's "Post FX" tap). Other taps are keyed the same
    /// way and reported; S/C gain and mix other than unity are reported.
    fn keySidechains(b: *Builder, set: *const SetX, ids: []const ?core.Id) !void {
        const counts = &b.report.counts;
        for (b.sidechains.items) |sc| {
            const src = plug.builtin.sidechainSource(sc.target) orelse {
                counts.sidechains_dropped += 1;
                try b.line("compressor on \"{s}\": sidechain from {s} not imported (keyed from its own input)", .{ sc.track, if (sc.target.len > 0) sc.target else "nothing" });
                continue;
            };
            const key = for (set.tracks.items, ids) |*t, id| {
                if (t.live_id == src[0]) break id;
            } else null;
            const kid = key orelse {
                counts.sidechains_dropped += 1;
                try b.line("compressor on \"{s}\": its sidechain track was not imported (keyed from its own input)", .{sc.track});
                continue;
            };
            if (b.p.apply(b.gpa, .{ .set_sidechain = .{ .device = sc.dev, .track = kid } })) |_| {
                counts.sidechains_imported += 1;
            } else |e| {
                if (e == error.OutOfMemory) return e;
                counts.sidechains_dropped += 1;
                try b.line("compressor on \"{s}\": sidechain refused ({s})", .{ sc.track, @errorName(e) });
                continue;
            }
            if (!std.mem.eql(u8, src[1], "PostFxOut")) try b.line("compressor on \"{s}\": sidechain tap {s} keyed post-FX", .{ sc.track, src[1] });
            if (@abs(sc.gain - 1) > 1e-4 or @abs(sc.mix - 1) > 1e-4) try b.line("compressor on \"{s}\": sidechain gain/mix not imported (unity used)", .{sc.track});
        }
    }

    /// Group membership and sends, once every track exists. `ids[i]` = the core track made
    /// for `set.tracks[i]` (null: skipped, e.g. MIDI).
    fn mixer(b: *Builder, set: *const SetX, ids: []const ?core.Id) !void {
        const counts = &b.report.counts;
        for (set.tracks.items, ids) |*tr, id| {
            const tid = id orelse continue;
            if (tr.group_id < 0 or tr.kind == .ret) continue;
            for (set.tracks.items, ids) |*g, gid| if (g.kind == .group and g.live_id == tr.group_id) {
                const pid = gid orelse break;
                if (b.p.apply(b.gpa, .{ .set_track_parent = .{ .track = tid, .parent = pid } })) |_| {
                    counts.grouped_tracks += 1;
                } else |e| if (e == error.OutOfMemory) return e;
                break;
            };
        }
        var rets: std.ArrayList(core.Id) = .empty;
        for (set.tracks.items, ids) |*tr, id| if (tr.kind == .ret) {
            if (id) |r| try rets.append(b.ar, r);
        };
        for (set.tracks.items, ids) |*tr, id| {
            const tid = id orelse continue;
            if (tr.kind == .ret) continue;
            for (tr.sends.items, 0..) |sv, k| {
                if (k >= rets.items.len or !sv[1] or !(sv[0] > send_floor)) continue;
                const pre = k < set.sends_pre.items.len and set.sends_pre.items[k];
                const db = std.math.clamp(linToDb(sv[0]), -150, 24);
                if (b.p.apply(b.gpa, .{ .set_send = .{ .track = tid, .target = rets.items[k], .db = db, .pre = pre } })) |_| {
                    counts.sends_imported += 1;
                } else |e| if (e == error.OutOfMemory) return e;
            }
        }
    }

    /// A track's top-level chain: plug-ins, EQ Eight, Utility; other built-ins are reported.
    fn devices(b: *Builder, tid: core.Id, track_name: []const u8, tr: *const TrackX) !void {
        const counts = &b.report.counts;
        // M5 MIDI: on a MIDI track Live orders MIDI effects → instrument → audio effects. The
        // first device that is not a MIDI effect is the instrument: a VST3/AU instrument goes in
        // the instrument slot, a Live one is reported; everything after it is handled as usual.
        var want_inst = tr.kind == .midi;
        for (tr.devices.items, 0..) |*d, di| {
            if (want_inst and !isMidiEffect(d)) {
                want_inst = false;
                if (d.format != .none and d.isInstrument() and d.hasId()) {
                    try b.pluginAs(tid, track_name, d, true, tr.envs.items);
                    continue;
                }
                if (d.format == .none and d.bi.kind == .none) {
                    // D100 live-devices: Simpler and racks of Simplers → the 3DAW sampler,
                    // Operator → the 3DAW FM synth
                    if (try b.liveSampler(tid, track_name, tr, d)) continue;
                    if (try b.liveFm(tid, track_name, d)) continue;
                    // D100: Live's instrument kept as a placeholder in the instrument slot
                    counts.builtin_instruments += 1;
                    _ = try b.livePlaceholder(tid, tr, di, d, true);
                    continue;
                }
                counts.midi_tracks_no_instrument += 1;
            }
            try b.device(tid, track_name, tr, di, d);
        }
        if (want_inst) counts.midi_tracks_no_instrument += 1;
    }

    /// D100 live-devices: a Live Simpler, or an Instrument Rack whose chains reach only Simplers,
    /// → one 3DAW sampler (every Simpler zone, cut to the rack zones above it, its gain = zone
    /// volume × chain volumes × its Simpler's volume relative to the first one). A rack with a
    /// single active chain also brings the chain's audio effects (imported like top-level ones)
    /// and its volume/pan (folded into the track's). Returns false when the device is not that
    /// (it then stays a `live` placeholder).
    fn liveSampler(b: *Builder, tid: core.Id, track_name: []const u8, tr: *const TrackX, d: *const plug.DevX) !bool {
        const counts = &b.report.counts;
        if (d.raw.len == 0) return false;
        if (!std.mem.eql(u8, d.tag, "OriginalSimpler") and !std.mem.eql(u8, d.tag, "InstrumentGroupDevice")) return false;
        var root = rack.parse(b.ar, d.raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        try rack.applyMacros(b.ar, &root); // the values the rack's macros give its controls
        var flat = rack.flatten(b.ar, &root) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFlat => return false,
        };
        // a Simpler without samples has nothing to play: it stays a placeholder (round trip)
        var n_parts: usize = 0;
        for (flat.voices.items) |v| n_parts += (try rack.parts(b.ar, v.simpler)).len;
        if (n_parts == 0) return false;
        const first = try rack.Simpler.of(b.ar, flat.voices.items[0].simpler);
        var differ = false;
        var env_differ = false;
        for (flat.voices.items[1..]) |v| {
            const s = try rack.Simpler.of(b.ar, v.simpler);
            if (!first.sameSound(&s)) differ = true;
            if (!first.sameEnv(&s)) env_differ = true;
        }
        const dev = try b.cmd(.{ .set_instrument = .{ .track = tid, .kind = .sampler, .name = Name.from(d.displayName()) } });
        if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
        var pbuf: [32][2]f32 = undefined;
        for (rack.samplerParams(&first, &pbuf)) |pv| {
            _ = b.p.apply(b.gpa, .{ .set_fx_param = .{ .device = dev, .param = @intFromFloat(pv[0]), .value = pv[1] } }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
        // MIDI effects in front of the instrument: MidiVelocity's linear map goes into the zones'
        // velocity ranges (exact for any linear map); anything else is reported
        var vmap: rack.VelMap = .{};
        for (flat.midi_fx.items) |m| {
            if (std.mem.eql(u8, m.tag, "MidiVelocity")) {
                if (rack.VelMap.of(m)) |x| {
                    vmap = x;
                    continue;
                }
                // a measured curve: applied to the track's notes (what Live plays)
                if (rack.velCurve(m)) |c| {
                    b.vel_curve = c;
                    try b.line("\"{s}\": the rack's MIDI Velocity curve is applied to the note velocities", .{track_name});
                    continue;
                }
            }
            try b.line("\"{s}\": MIDI effect {s} inside the instrument rack not imported", .{ track_name, m.tag });
        }
        for (flat.voices.items) |v| {
            const s = try rack.Simpler.of(b.ar, v.simpler);
            const rel_db = s.volume_db - first.volume_db;
            for (try rack.parts(b.ar, v.simpler)) |pt| {
                const k = rack.Range.meet(pt.key, v.key) orelse continue;
                const vin = vmap.inverse(rack.Range.meet(pt.vel, v.vel) orelse continue) orelse continue;
                const ck: ClipX = .{ .abs_path = pt.abs_path, .rel_path = pt.rel_path, .sample_rate = pt.rate, .frames = pt.frames };
                const mk = try b.mediaFor(&ck);
                const g = pt.volume * v.gain;
                const gdb: f64 = if (g <= 1e-7) -150 else 20 * std.math.log10(g) + rel_db;
                _ = b.p.apply(b.gpa, .{ .add_zone = .{
                    .device = dev,
                    .media = mk.id,
                    .root = pt.root,
                    .lo_key = k.lo,
                    .hi_key = k.hi,
                    .lo_vel = vin.lo,
                    .hi_vel = vin.hi,
                    .gain_db = @floatCast(std.math.clamp(gdb, -150, 24)),
                    .tune = @floatCast(pt.detune),
                    .start = pt.start,
                    .end = if (pt.end > pt.start) pt.end + 1 else 0,
                    // Simplers with their own envelopes (Grand Piano's Upper/Lower release ranges)
                    .env = if (env_differ) s.zoneEnv() else .{},
                } }) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                counts.live_sampler_zones += 1;
                if (pt.fades) try flat.notes.append(b.ar, "zone crossfades");
            }
        }
        counts.live_samplers += 1;
        if (differ) try b.line("\"{s}\": the rack's Simplers differ in more than volume; all use the first one's settings", .{track_name});
        for (first.lost.items) |what| try b.line("\"{s}\": Simpler {s} not imported", .{ track_name, what });
        for (flat.notes.items) |what| try b.line("\"{s}\": {s} not imported", .{ track_name, what });
        // the single chain's audio effects, then its volume/pan (after them, like the fader)
        for (flat.audio_fx.items) |n| {
            var dx = try devxOfNode(b.ar, n);
            // inside a rack: no top-level device index, so the track's device envelopes (keyed
            // by it) are not applied to it
            try b.device(tid, track_name, tr, std.math.maxInt(usize), &dx);
        }
        if (flat.post_gain != 1 or flat.post_pan != 0) {
            const t = b.p.findTrack(tid).?;
            const db: f32 = @floatCast(std.math.clamp(@as(f64, t.gain_db) + (if (flat.post_gain <= 1e-7) -150 else 20 * std.math.log10(flat.post_gain)), -150, 24));
            if (db != t.gain_db) _ = try b.cmd(.{ .set_track_gain = .{ .track = tid, .db = db } });
            const pan: f32 = @floatCast(std.math.clamp(@as(f64, t.pan) + flat.post_pan, -1, 1));
            if (pan != t.pan) _ = try b.cmd(.{ .set_track_pan = .{ .track = tid, .pan = pan } });
        }
        return true;
    }

    /// D100 live-devices: Live's Operator → the 3DAW FM synth with the patch's settings.
    fn liveFm(b: *Builder, tid: core.Id, track_name: []const u8, d: *const plug.DevX) !bool {
        if (d.raw.len == 0 or !std.mem.eql(u8, d.tag, "Operator")) return false;
        const root = rack.parse(b.ar, d.raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        var lost: std.ArrayList([]const u8) = .empty;
        var buf: [64][2]f32 = undefined;
        const ps = rack.operatorParams(b.ar, &root, &buf, &lost) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const dev = try b.cmd(.{ .set_instrument = .{ .track = tid, .kind = .fm, .name = Name.from(d.displayName()) } });
        if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
        for (ps) |pv| {
            _ = b.p.apply(b.gpa, .{ .set_fx_param = .{ .device = dev, .param = @intFromFloat(pv[0]), .value = pv[1] } }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
        b.report.counts.live_fm += 1;
        // each lost feature once
        for (lost.items, 0..) |what, i| {
            var dup = false;
            for (lost.items[0..i]) |o| dup = dup or std.mem.eql(u8, o, what);
            if (!dup) try b.line("\"{s}\": Operator {s} not imported", .{ track_name, what });
        }
        return true;
    }

    /// A rack chain's device after macro evaluation: built from the DOM (whose `Manual` values the
    /// macros rewrote); plug-ins (state as element text) from their raw XML.
    fn devxOfNode(ar: std.mem.Allocator, n: *const rack.Node) !plug.DevX {
        if (std.mem.indexOf(u8, n.tag, "PluginDevice") != null) return devxOf(ar, n.raw);
        var d: plug.DevX = .{ .tag = n.tag, .raw = n.raw, .bi = .{ .kind = plug.builtin.kindOf(n.tag) } };
        var stack: std.ArrayList([]const u8) = .empty;
        try fieldsOf(ar, &d, n, &stack);
        return d;
    }
    fn fieldsOf(ar: std.mem.Allocator, d: *plug.DevX, n: *const rack.Node, stack: *std.ArrayList([]const u8)) !void {
        for (n.kids) |*k| {
            try stack.append(ar, k.tag);
            plug.field(d, stack.items, k.value, "");
            try fieldsOf(ar, d, k, stack);
            _ = stack.pop();
        }
    }

    /// A device element (`raw` XML, e.g. inside a rack chain) parsed the way the set's top-level
    /// devices are.
    fn devxOf(ar: std.mem.Allocator, raw: []const u8) !plug.DevX {
        var x: Xml = .{ .src = raw };
        var stack: std.ArrayList([]const u8) = .empty;
        var d: plug.DevX = .{ .tag = "", .raw = raw };
        while (true) switch (x.next() catch break) {
            .eof => break,
            .open => |t| {
                try stack.append(ar, t.name);
                if (stack.items.len == 1) {
                    d.tag = t.name;
                    d.bi = .{ .kind = plug.builtin.kindOf(t.name) };
                    continue;
                }
                const val = t.attr("Value");
                plug.field(&d, stack.items[1..], val, x.text());
                try plug.paramField(ar, &d, stack.items[1..], val, t.attr("Id"));
            },
            .close => {
                _ = stack.pop();
                if (stack.items.len == 0) break;
            },
        };
        return d;
    }

    /// Live's MIDI effects (built-in `Midi*` devices, Max MIDI effects).
    fn isMidiEffect(d: *const plug.DevX) bool {
        return d.format == .none and isMidiEffectTag(d.tag);
    }

    fn device(b: *Builder, tid: core.Id, track_name: []const u8, tr: *const TrackX, di: usize, d: *const plug.DevX) !void {
        const envs = tr.envs.items;
        const counts = &b.report.counts;
        switch (d.bi.kind) {
            .eq8 => {
                const bi = &d.bi;
                const dev = try b.cmd(.{ .add_device = .{ .track = tid, .kind = .eq } });
                for (0..8) |i| _ = try b.cmd(.{ .set_eq_band = .{ .device = dev, .band = @intCast(i), .value = plug.builtin.eqBand(bi, i) } });
                if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
                if (bi.eq_mode != 0) try b.line("EQ Eight on \"{s}\" is in L/R or M/S mode: imported with the first channel's bands on both", .{track_name});
                if (bi.global_gain != 0) try b.line("EQ Eight on \"{s}\": output gain {d:.1} dB not imported", .{ track_name, bi.global_gain });
                counts.eq8_imported += 1;
                try b.deviceAutomation(tid, tr, di, d, dev, .eq);
            },
            .utility => {
                counts.utility_imported += 1;
                if (!d.on) return;
                const bi = &d.bi;
                const t = b.p.findTrack(tid).?;
                const db = std.math.clamp(t.gain_db + plug.builtin.utilityDb(bi), -150, 24);
                if (db != t.gain_db) _ = try b.cmd(.{ .set_track_gain = .{ .track = tid, .db = db } });
                const pan: f32 = @floatCast(std.math.clamp(@as(f64, t.pan) + bi.balance, -1, 1));
                if (pan != t.pan) _ = try b.cmd(.{ .set_track_pan = .{ .track = tid, .pan = pan } });
                if (bi.mute) _ = try b.cmd(.{ .set_track_mute = .{ .track = tid, .on = true } });
                if (plug.builtin.utilityLoss(bi)) |what| try b.line("Utility on \"{s}\": {s} not imported", .{ track_name, what });
            },
            .cabinet => {
                // D100 live-devices: Cabinet → a 3DAW EQ with the bands fitted to Live's response
                const bi = &d.bi;
                const cab: i64 = @intFromFloat(bi.get("CabinetType") orelse 0);
                const pos: i64 = @intFromFloat(bi.get("MicrophonePosition") orelse 0);
                const dyn = (bi.get("MicrophoneTypeSwitch") orelse 0) >= 0.5;
                const wet = bi.get("DryWet") orelse 1;
                const pick = plug.builtin.cabinetFit(cab, pos, dyn, wet);
                const dev = try b.cmd(.{ .add_device = .{ .track = tid, .kind = .eq } });
                for (pick.fit.bands, 0..) |cb, i| {
                    _ = try b.cmd(.{ .set_eq_band = .{ .device = dev, .band = @intCast(i), .value = .{ .on = true, .kind = cb.kind, .freq_hz = cb.freq, .gain_db = cb.gain, .q = cb.q, .slope_db = cb.slope } } });
                }
                // Cabinet outside Dual mode plays mono (measured: no side signal at all): a 96 dB/oct
                // high cut at 10 Hz on the side channel
                if ((bi.get("DualMono") orelse 0) < 0.5)
                    _ = try b.cmd(.{ .set_eq_band = .{ .device = dev, .band = @intCast(pick.fit.bands.len), .value = .{ .on = true, .kind = .high_cut, .freq_hz = 10, .slope_db = 96, .place = .side } } });
                if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
                if (!pick.exact) try b.line("Cabinet on \"{s}\": this setting was not measured; imported with the nearest measured one", .{track_name});
                counts.live_cabinets += 1;
            },
            .auto_filter => if (plug.builtin.autoFilterFit(&d.bi)) |fit| {
                // D100 round 6: Auto Filter → a 3DAW EQ with Live's measured filter shape
                const dev = try b.cmd(.{ .add_device = .{ .track = tid, .kind = .eq } });
                for (fit.bands[0..fit.n], 0..) |bd, i| _ = try b.cmd(.{ .set_eq_band = .{ .device = dev, .band = @intCast(i), .value = bd } });
                if (fit.out_gain_db != 0) _ = try b.cmd(.{ .set_eq_config = .{ .device = dev, .value = .{ .out_gain_db = fit.out_gain_db } } });
                if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
                if (fit.loss) |w| try b.line("Auto Filter on \"{s}\": {s} not followed", .{ track_name, w });
                counts.live_auto_filters += 1;
            } else {
                _ = try b.livePlaceholder(tid, tr, di, d, false);
                try b.line("Auto Filter on \"{s}\": this mode is not measured; kept as a placeholder (passes audio through)", .{track_name});
            },
            .compressor, .glue, .delay, .reverb, .limiter, .saturator => {
                const bi = &d.bi;
                const dev = try b.cmd(.{ .add_device = .{ .track = tid, .kind = plug.builtin.deviceKind(bi.kind).? } });
                var buf: [24][2]f32 = undefined;
                for (plug.builtin.fxParams(bi, &buf)) |pv| {
                    _ = b.p.apply(b.gpa, .{ .set_fx_param = .{ .device = dev, .param = @intFromFloat(pv[0]), .value = pv[1] } }) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {},
                    };
                }
                if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
                counts.builtins_mapped += 1;
                if (bi.sc_on) try b.sidechains.append(b.ar, .{ .dev = dev, .track = try b.ar.dupe(u8, track_name), .target = try b.ar.dupe(u8, bi.sc_target), .gain = bi.sc_gain, .mix = bi.sc_mix });
                try b.deviceAutomation(tid, tr, di, d, dev, plug.builtin.deviceKind(bi.kind).?);
            },
            .none, .midi_pitch, .midi_note_length => if (d.format == .none) {
                counts.builtins_skipped += 1;
                const gop = try b.skipped.getOrPut(b.ar, d.tag);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try b.ar.dupe(u8, d.tag); // the tag points into the XML, freed after import
                    gop.value_ptr.* = 0;
                }
                gop.value_ptr.* += 1;
                // D100: MIDI effects too (after our instrument slot; export puts them back in
                // front of the instrument, where Live runs them)
                if (isMidiEffect(d)) counts.midi_effects_kept += 1;
                const dev = try b.livePlaceholder(tid, tr, di, d, false);
                // D100: the MIDI effects the engine plays get their settings
                var pb: [8][2]f32 = undefined;
                var what: ?[]const u8 = null;
                const ps = plug.builtin.liveMidiParams(&d.bi, &pb, &what);
                for (ps) |pv| _ = try b.cmd(.{ .set_fx_param = .{ .device = dev, .param = @intFromFloat(pv[0]), .value = pv[1] } });
                if (ps.len > 0 and what == null) counts.midi_effects_played += 1;
                if (what) |w| try b.line("{s} on \"{s}\": {s} not followed (passes notes through unchanged)", .{ d.displayName(), track_name, w });
            } else if (!try b.shaperBox(tid, track_name, d, envs) and !try b.kirchhoffEq(tid, track_name, d, envs)) try b.pluginAs(tid, track_name, d, false, envs),
        }
    }

    /// ShaperBox when it is not installed → a 3DAW shaper with its saved curves. A VST3 or AU also
    /// stays in the chain as a bypassed placeholder, so `.als` export still has it. False = not
    /// ShaperBox, installed, or nothing readable in it: import it like any plug-in.
    fn shaperBox(b: *Builder, tid: core.Id, track_name: []const u8, d: *const plug.DevX, envs: []const EnvX) !bool {
        if (!shaperbox.isShaperBox(d.name) or b.installedNamed(d.name) != null) return false;
        const hex = if (d.format == .vst3) d.proc_hex else d.buffer_hex;
        const blob = plug.liveBlob(b.ar, hex) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const r = shaperbox.convert(b.ar, blob, b.p.tempo_bpm, b.p.beats_per_bar) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadState => {
                try b.line("ShaperBox on \"{s}\": its saved settings are not readable", .{track_name});
                return false;
            },
        };
        const automated = onAutomated(d, envs);
        try b.keepBypassed(tid, track_name, d, envs);
        b.report.counts.shaperbox_rebuilt += 1;
        if (r.modules.len > 0) {
            const dev = try b.cmd(.{ .add_device = .{ .track = tid, .kind = .shaper } });
            for (r.modules, 0..) |m, i| {
                const at = if (i == 0) dev else try b.cmd(.{ .add_shaper_module = .{ .device = dev, .target = m.shape.target } });
                _ = try b.cmd(.{ .set_shape = .{ .target = at, .shape = m.shape } });
            }
            if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
        }
        for (r.losses) |w| try b.line("ShaperBox on \"{s}\" not rebuilt exactly: {s}", .{ track_name, w });
        var moved = automated;
        for (d.params.items) |p| for (envs) |*e| if (e.events.items.len > 0 and std.mem.eql(u8, e.target, p.target)) {
            moved = true;
        };
        if (moved) try b.line("ShaperBox on \"{s}\": its automation does not move the rebuilt shaper", .{track_name});
        return true;
    }

    /// The original of a device rebuilt with ours: a VST3 / AU stays as a bypassed placeholder.
    fn keepBypassed(b: *Builder, tid: core.Id, track_name: []const u8, d: *const plug.DevX, envs: []const EnvX) !void {
        if (d.format == .vst2) {
            b.report.counts.vst2_rebuilt += 1;
            return;
        }
        try b.pluginAs(tid, track_name, d, false, envs);
        const t = b.p.findTrack(tid).?;
        const id = t.devices.items[t.devices.items.len - 1].id;
        _ = try b.cmd(.{ .set_device_bypass = .{ .device = id, .on = true } });
    }

    /// Kirchhoff-EQ when it is not installed → our EQ with its saved bands; the original is kept
    /// like ShaperBox's. False: not one, installed, or unreadable settings.
    fn kirchhoffEq(b: *Builder, tid: core.Id, track_name: []const u8, d: *const plug.DevX, envs: []const EnvX) !bool {
        if (!kirchhoff.isKirchhoff(d.name) or b.installedNamed(d.name) != null) return false;
        const hex = if (d.format == .vst3) d.proc_hex else d.buffer_hex;
        const blob = plug.liveBlob(b.ar, hex) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const r = kirchhoff.convert(b.ar, blob) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadState => {
                try b.line("Kirchhoff-EQ on \"{s}\": its saved settings are not readable", .{track_name});
                return false;
            },
        };
        const automated = onAutomated(d, envs);
        try b.keepBypassed(tid, track_name, d, envs);
        b.report.counts.kirchhoff_rebuilt += 1;
        const dev = try b.cmd(.{ .add_device = .{ .track = tid, .kind = .eq } });
        for (r.bands, 0..) |v, i| _ = try b.cmd(.{ .set_eq_band = .{ .device = dev, .band = @intCast(i), .value = v } });
        _ = try b.cmd(.{ .set_eq_config = .{ .device = dev, .value = r.config } });
        if (!d.on or r.bypassed) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
        for (r.losses) |w| try b.line("Kirchhoff-EQ on \"{s}\" not rebuilt exactly: {s}", .{ track_name, w });
        var moved = automated;
        for (d.params.items) |p| for (envs) |*e| if (e.events.items.len > 0 and std.mem.eql(u8, e.target, p.target)) {
            moved = true;
        };
        if (moved) try b.line("Kirchhoff-EQ on \"{s}\": its automation does not move the rebuilt EQ", .{track_name});
        return true;
    }
    // ---- end M4 mixer

    // ---- M5 MIDI
    /// A MIDI track: mixer, instrument + effects, arrangement MIDI clips (loops unrolled like
    /// audio clips: one core clip per pass, each with the notes that start inside it).
    fn midiTrack(b: *Builder, tr: *TrackX) !core.Id {
        const counts = &b.report.counts;
        b.vel_curve = null;
        defer b.vel_curve = null;
        const name = if (tr.name.len > 0) tr.name else tr.user_name;
        const tid = try b.cmd(.{ .add_track = .{ .name = Name.from(name), .color = liveColor(tr.color), .kind = .midi } });
        const db = linToDb(tr.volume);
        if (db != 0) _ = try b.cmd(.{ .set_track_gain = .{ .track = tid, .db = db } });
        const pan: f32 = @floatCast(std.math.clamp(tr.pan, -1, 1));
        if (pan != 0) _ = try b.cmd(.{ .set_track_pan = .{ .track = tid, .pan = pan } });
        if (!tr.speaker) _ = try b.cmd(.{ .set_track_mute = .{ .track = tid, .on = true } });
        if (tr.solo) _ = try b.cmd(.{ .set_track_solo = .{ .track = tid, .on = true } });
        try b.devices(tid, name, tr);
        try b.mixerAutomation(tid, tr);
        for (tr.clips.items) |*c| {
            if (!c.midi) continue;
            counts.arrangement_midi_clips += 1;
            try b.midiClip(tid, c);
        }
        try b.takeLanes(tid, tr, 1);
        return tid;
    }

    /// One Live MIDI clip → core MIDI clips, one per loop pass. The first pass holds every note
    /// of the loop; later passes are linked instances of it (D69).
    fn midiClip(b: *Builder, tid: core.Id, c: *const ClipX) !void {
        const counts = &b.report.counts;
        {
            // a deactivated MIDI clip is a muted one (audio clips have no mute: those are skipped)
            if (c.disabled) counts.muted_midi_clips += 1;
            if (c.note_expr > 0) counts.midi_expression_clips += 1;
            for (c.notes.items) |n| {
                if (n.prob < 1) counts.notes_probability += 1;
                if (n.vdev != 0) counts.notes_velocity_deviation += 1;
            }
            // MIDI clip content is always in beats
            var pos = c.time;
            var remain = c.cur_end - c.cur_start;
            var from = c.loop_start + (if (c.loop_on) c.start_rel else 0);
            const loops = c.loop_on and c.loop_end > c.loop_start;
            if (loops and remain > (c.loop_end - from) + 1e-9) counts.looped_clips += 1;
            var passes: usize = 0;
            var first: ?core.Id = null;
            // content window of all passes: the first pass's start .. the loop end
            const lo = if (loops) @min(from, c.loop_start) else from;
            const base = @min(lo, 0);
            while (remain > 1e-9 and passes < 4096) : (passes += 1) {
                const len = if (loops) @min(remain, c.loop_end - from) else remain;
                if (!(len > 1e-9)) break;
                if (first) |f| {
                    const start = time.quarters(pos);
                    const length = time.quarters(pos + len) - start;
                    if (length > 0 and start >= 0) {
                        const id = try b.cmd(.{ .duplicate_clip = .{ .clip = f, .start = start, .linked = true } });
                        _ = try b.cmd(.{ .trim_midi_clip = .{ .clip = id, .start = start, .length = length, .offset = time.quarters(from - base) } });
                        if (c.disabled) _ = try b.cmd(.{ .set_midi_clip_mute = .{ .clip = id, .on = true } });
                        counts.midi_clips_created += 1;
                        counts.linked_passes += 1;
                    }
                } else {
                    const hi = if (loops) @max(from + len, c.loop_end) else from + len;
                    first = try b.midiPass(tid, c, pos, len, from, base, lo, hi);
                }
                pos += len;
                remain -= len;
                if (!loops) break;
                from = c.loop_start;
            }
        }
    }

    /// One core MIDI clip at `pos` (beats) for `len` beats showing content from beat `from`.
    /// Notes starting in [lo, hi) are imported (the clip plays those in its window); `base` is the
    /// content origin shift (content ticks must be ≥ 0 when the window starts before beat 0).
    fn midiPass(b: *Builder, tid: core.Id, c: *const ClipX, pos: f64, len: f64, from: f64, base: f64, lo: f64, hi: f64) !?core.Id {
        const counts = &b.report.counts;
        const start = time.quarters(pos);
        const length = time.quarters(pos + len) - start;
        if (length <= 0 or start < 0) return null;
        const color: ?u32 = if (c.color) |ci| liveColor(ci) else null;
        const id = try b.cmd(.{ .add_midi_clip = .{ .track = tid, .start = start, .length = length, .name = Name.from(c.name), .color = color } });
        const off = time.quarters(from - base);
        if (off != 0) _ = try b.cmd(.{ .trim_midi_clip = .{ .clip = id, .start = start, .length = length, .offset = off } });
        if (c.disabled) _ = try b.cmd(.{ .set_midi_clip_mute = .{ .clip = id, .on = true } });
        counts.midi_clips_created += 1;
        const eps = 1e-9;
        for (c.notes.items) |n| {
            if (n.t < lo - eps or n.t >= hi - eps) continue; // Live plays notes that start in the window
            if (n.key < 0 or n.key > 127) continue;
            const v_in = if (b.vel_curve) |cv| cv[@intFromFloat(std.math.clamp(@round(n.vel), 1, 127) - 1)] else n.vel;
            const vel: f32 = @floatCast(std.math.clamp(v_in / 127, 1.0 / 127.0, 1));
            const nid = try b.cmd(.{ .add_note = .{ .clip = id, .tick = time.quarters(n.t - base), .length = @max(1, time.quarters(n.dur)), .key = @intCast(n.key), .velocity = vel } });
            if (!n.on) {
                _ = try b.cmd(.{ .set_note_mute = .{ .note = nid, .on = true } });
                counts.notes_disabled += 1;
            }
            counts.notes_imported += 1;
        }
        return id;
    }
    // ---- end M5 MIDI

    /// `instrument`: M5 MIDI, into the track's instrument slot (`set_instrument`).
    /// D130: `envs` = the track's automation envelopes; those aimed at this device's parameters or
    /// its on/off switch become 3DAW plug-in automation lanes (`pluginAutomation`).
    fn pluginAs(b: *Builder, tid: core.Id, track_name: []const u8, d: *const plug.DevX, instrument: bool, envs: []const EnvX) !void {
        const counts = &b.report.counts;
        var ub: [64]u8 = undefined;
        var uid: []const u8 = undefined;
        var format: core.project.PluginFormat = undefined;
        var blob: ?[]u8 = null;
        if (d.format == .vst2) {
            // VST2 → the installed VST3 (else AU) of the same name; a JUCE-built plug-in reads its
            // VST2 chunk as VST3 component state (same `getStateInformation` data).
            const sub = b.installedNamed(d.name) orelse {
                counts.vst2_plugins += 1;
                return;
            };
            format = sub.format;
            uid = sub.uid;
            counts.vst2_replaced += 1;
            if (sub.format == .vst3) {
                if (plug.vst2Chunk(b.gpa, d) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                }) |chunk| {
                    defer b.gpa.free(chunk);
                    blob = try plug.juceVst3State(b.gpa, chunk, "");
                }
            }
            if (blob == null) counts.vst2_defaults += 1;
        } else {
            if ((d.format != .vst3 and d.format != .au) or !d.hasId()) return;
            uid = plug.uid(d, &ub);
            format = if (d.format == .vst3) .vst3 else .au;
            blob = plug.stateBlob(b.gpa, d) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    counts.plugin_state_errors += 1;
                    break :blk null;
                },
            };
        }
        defer if (blob) |bl| b.gpa.free(bl);
        // same naming as the app's own saves (plugin_ctl.saveStates)
        var nb: [48]u8 = undefined;
        const rel: []const u8 = if (blob) |bl| try std.fmt.bufPrint(&nb, "plugins/{x:0>16}.bin", .{std.hash.Wyhash.hash(0x3da3, bl)}) else "";
        // D130: the device element as Live stored it (and its envelopes that cannot be lanes),
        // so `.als` export writes it back unchanged where nothing changed here
        const kept = try plug.keptDevice(b.ar, d, rel, try b.unmappedEnvs(d, envs));
        var ob: [48]u8 = undefined;
        const origin = try std.fmt.bufPrint(&ob, "plugins/{x:0>16}.als.xml", .{std.hash.Wyhash.hash(0x3da3, kept)});
        if (b.opts.media == .copy) {
            var pd = try Io.Dir.cwd().createDirPathOpen(b.io, b.project_dir, .{});
            defer pd.close(b.io);
            try pd.createDirPath(b.io, "plugins");
            try pd.writeFile(b.io, .{ .sub_path = origin, .data = kept });
        }
        if (b.opts.keep_states) try b.states.append(b.ar, .{ .path = try b.ar.dupe(u8, origin), .bytes = kept });
        const dev = if (instrument)
            try b.cmd(.{ .set_instrument = .{ .track = tid, .format = format, .uid = Name.from(uid), .name = Name.from(d.displayName()), .origin = Name.from(origin) } })
        else
            try b.cmd(.{ .add_plugin = .{ .track = tid, .format = format, .uid = Name.from(uid), .name = Name.from(d.displayName()), .origin = Name.from(origin) } });
        if (instrument) counts.instruments_imported += 1;
        // an automated on/off switch: the lane decides (Live's automation overrides the switch)
        if (!d.on and !onAutomated(d, envs)) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
        counts.plugins_imported += 1;
        try b.pluginAutomation(tid, dev, d, envs);
        if (b.p.findTrack(tid).?.role != .normal) counts.bus_plugins += 1;

        var has_state = false;
        if (blob) |bl| {
            if (b.opts.media == .copy) {
                var pd = try Io.Dir.cwd().createDirPathOpen(b.io, b.project_dir, .{});
                defer pd.close(b.io);
                try pd.createDirPath(b.io, "plugins");
                try pd.writeFile(b.io, .{ .sub_path = rel, .data = bl });
            }
            _ = try b.cmd(.{ .set_plugin_state = .{ .device = dev, .state_path = Name.from(rel) } });
            if (b.opts.keep_states) try b.states.append(b.ar, .{ .path = try b.ar.dupe(u8, rel), .bytes = try b.ar.dupe(u8, bl) });
            counts.plugin_states += 1;
            if (instrument) counts.instrument_states += 1;
            has_state = true;
        }
        try b.plugins.append(b.ar, .{ .track = track_name, .name = d.displayName(), .format = format, .uid = try b.ar.dupe(u8, uid), .device = dev, .state = has_state });
    }

    /// D130: the raw envelopes aimed at device `d` that do not become 3DAW lanes (a VST2's
    /// parameters, a target outside the parameter list); kept with the device for `.als` export.
    fn unmappedEnvs(b: *Builder, d: *const plug.DevX, envs: []const EnvX) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (envs) |*e| {
            if (e.events.items.len == 0 or e.raw.len == 0 or !plug.ownsTarget(d, e.target)) continue;
            if (d.on_target.len > 0 and std.mem.eql(u8, e.target, d.on_target)) continue;
            if (d.format != .vst2 and plug.paramOf(d, e.target) != null) continue;
            try out.append(b.ar, e.raw);
        }
        return out.items;
    }

    /// D100: a Live device with no 3DAW counterpart → a `live` plug-in placeholder in its place
    /// (passes audio through, never loaded) whose state file is the device's own XML, so the
    /// chain keeps its order and `.als` export can write the device back as it was.
    ///
    /// The device's automation stays with it: the envelopes that target its parameters follow
    /// its XML in the state file, after `live_envelopes_mark` (export writes them back to the
    /// track, their targets renumbered with the device's).
    fn livePlaceholder(b: *Builder, tid: core.Id, tr: *const TrackX, di: usize, d: *const plug.DevX, instrument: bool) !core.Id {
        const dev = if (instrument)
            try b.cmd(.{ .set_instrument = .{ .track = tid, .format = .live, .uid = Name.from(d.tag), .name = Name.from(d.displayName()) } })
        else
            try b.cmd(.{ .add_plugin = .{ .track = tid, .format = .live, .uid = Name.from(d.tag), .name = Name.from(d.displayName()) } });
        if (!d.on) _ = try b.cmd(.{ .set_device_bypass = .{ .device = dev, .on = true } });
        b.report.counts.live_placeholders += 1;
        if (d.raw.len == 0) return dev;
        var raw = d.raw;
        var n_env: usize = 0;
        for (tr.dev_targets.items) |tg| {
            if (tg.dev != di) continue;
            const env = findEnv(tr, tg.id) orelse continue;
            if (env.raw.len == 0) continue;
            if (n_env == 0) raw = try std.mem.concat(b.ar, u8, &.{ raw, "\n", live_envelopes_mark });
            raw = try std.mem.concat(b.ar, u8, &.{ raw, "\n", env.raw });
            n_env += 1;
        }
        b.report.counts.device_automation_kept += n_env;
        b.report.counts.automated_params -|= n_env;
        var nb: [48]u8 = undefined;
        const rel = try std.fmt.bufPrint(&nb, "plugins/{x:0>16}.xml", .{std.hash.Wyhash.hash(0x3da3, raw)});
        if (b.opts.media == .copy) {
            var pd = try Io.Dir.cwd().createDirPathOpen(b.io, b.project_dir, .{});
            defer pd.close(b.io);
            try pd.createDirPath(b.io, "plugins");
            try pd.writeFile(b.io, .{ .sub_path = rel, .data = raw });
        }
        _ = try b.cmd(.{ .set_plugin_state = .{ .device = dev, .state_path = Name.from(rel) } });
        if (b.opts.keep_states) try b.states.append(b.ar, .{ .path = try b.ar.dupe(u8, rel), .bytes = try b.ar.dupe(u8, raw) });
        return dev;
    }

    fn onAutomated(d: *const plug.DevX, envs: []const EnvX) bool {
        if (d.on_target.len == 0) return false;
        for (envs) |*e| if (e.events.items.len > 0 and std.mem.eql(u8, e.target, d.on_target)) return true;
        return false;
    }

    /// D130: Live's automation of a plug-in → 3DAW lanes on plug-in device `dev`: a parameter's
    /// envelope → the lane of the same plug-in parameter id (Live stores the plug-in's own id
    /// and normalised values, as 3DAW does); the on/off envelope → `params.device_on`, as steps.
    /// The default event goes at tick 0; a step (two events at one time) keeps its order one
    /// tick apart. A VST2 loaded as its VST3/AU twin keeps only on/off: its parameter ids are
    /// indices, not the twin's ids (reported).
    fn pluginAutomation(b: *Builder, tid: core.Id, dev: core.Id, d: *const plug.DevX, envs: []const EnvX) !void {
        const counts = &b.report.counts;
        for (envs) |*e| {
            if (e.events.items.len == 0) continue;
            const on = d.on_target.len > 0 and std.mem.eql(u8, e.target, d.on_target);
            const param: u32 = if (on) core.project.params.device_on else if (plug.paramOf(d, e.target)) |pp| pp.id else continue;
            if (!on and d.format == .vst2) {
                counts.automated_params -|= 1; // reported on its own line instead
                counts.plugin_automation_unmapped += 1;
                continue;
            }
            const lane = try b.cmd(.{ .add_auto_lane = .{ .track = tid, .addr = .{ .owner = dev, .param = param } } });
            var last: core.Tick = -1;
            var prev: ?f32 = null;
            for (e.events.items) |ev| {
                var tick = time.quarters(@max(ev[0], 0));
                const v: f32 = @floatCast(std.math.clamp(ev[1], 0, 1));
                // on/off holds its value until the next event: a point one tick before each change
                if (on) if (prev) |pv| if (pv != v and tick - 1 > last) {
                    _ = try b.cmd(.{ .add_auto_point = .{ .lane = lane, .tick = tick - 1, .value = pv } });
                    last = tick - 1;
                };
                if (tick <= last) tick = last + 1;
                last = tick;
                prev = v;
                _ = try b.cmd(.{ .add_auto_point = .{ .lane = lane, .tick = tick, .value = v } });
            }
            counts.automated_params -|= 1;
            if (on) counts.plugin_on_automation += 1 else counts.plugin_automation_imported += 1;
        }
    }

    /// Installed VST3 (preferred) or AU whose name matches, ignoring case.
    fn installedNamed(b: *Builder, name: []const u8) ?Installed {
        if (name.len == 0) return null;
        var au: ?Installed = null;
        for (b.opts.installed) |i| {
            if (!std.ascii.eqlIgnoreCase(i.name, name)) continue;
            if (i.format == .vst3) return i;
            if (i.format == .au and au == null) au = i;
        }
        return au;
    }

    /// One core clip for a pass; with `link` (the clip's first pass) a linked instance of it.
    fn emit(b: *Builder, tid: core.Id, c: *const ClipX, mk: MediaKey, pos0: f64, len0: f64, sec0: f64, k: f64, link: ?core.Id) !?core.Id {
        var pos = pos0;
        var len = len0;
        var sec = sec0;
        if (sec < 0) { // the clip starts before its sample: start the core clip where sound starts
            // warped: the beat where the sample starts, through the markers (M4 stretch)
            const skip = if (c.warped) warpBeat(c.markers.items, 0, k) - warpBeat(c.markers.items, sec, k) else -sec * k;
            pos += skip;
            len -= skip;
            sec = 0;
        }
        const offset: u64 = @intFromFloat(@round(sec * mk.rate));
        const start = time.quarters(pos);
        const length = time.quarters(pos + len) - start;
        if (length <= 0 or offset >= mk.frames) {
            b.report.counts.clips_outside_sample += 1;
            return null;
        }
        if (link) |first| { // D69: the same Live clip's next loop pass shares its content
            const id = try b.cmd(.{ .duplicate_clip = .{ .clip = first, .start = start, .linked = true } });
            _ = try b.cmd(.{ .trim_clip = .{ .clip = id, .start = start, .length = length, .offset = offset } });
            b.report.counts.clips_created += 1;
            b.report.counts.linked_passes += 1;
            return id;
        }
        const color: ?u32 = if (c.color) |ci| liveColor(ci) else null;
        const id = try b.cmd(.{ .add_clip = .{ .track = tid, .media = mk.id, .start = start, .length = length, .offset = offset, .name = Name.from(c.name), .color = color } });
        const gdb = linToDb(c.volume);
        if (gdb != 0) _ = try b.cmd(.{ .set_clip_gain = .{ .clip = id, .db = gdb } });
        if (c.declick) _ = try b.cmd(.{ .set_clip_fades = .{ .clip = id, .fade_in = 0, .fade_out = 0, .declick = true } });
        b.report.counts.clips_created += 1;
        if (c.warped) try b.warpClip(id, c, mk, k);
        return id;
    }

    /// M4 stretch: markers (SecTime → source frame, BeatTime → content tick), mode, pitch.
    fn warpClip(b: *Builder, id: core.Id, c: *const ClipX, mk: MediaKey, k: f64) !void {
        var last_f: i64 = std.math.minInt(i64);
        var last_t: core.Tick = std.math.minInt(core.Tick);
        var n: usize = 0;
        // D100 render parity: Live writes its last marker a 1/32 beat after the one before it
        // (a straight warp is two markers 0.03125 beat apart); that pair only sets the slope
        // beyond. Rounded to whole frames, so short a segment skews the speed (689.06 → 689
        // frames ≈ 9e-5: audible drift over a long clip), so the last marker is moved along the
        // same line to the end of the media before rounding. Same warp, exact slope.
        var ms = try b.ar.dupe([2]f64, c.markers.items);
        if (ms.len >= 2) {
            const a = ms[ms.len - 2];
            const z = ms[ms.len - 1];
            const end_s = @as(f64, @floatFromInt(mk.frames)) / mk.rate;
            if (z[0] > a[0] and z[1] > a[1] and end_s > z[0]) {
                ms[ms.len - 1] = .{ end_s, a[1] + (end_s - a[0]) * (z[1] - a[1]) / (z[0] - a[0]) };
            }
        }
        for (ms) |m| {
            const f: i64 = @intFromFloat(@round(m[0] * mk.rate));
            const t = time.quarters(m[1]);
            if (f <= last_f or t <= last_t) continue; // rounding or a bent set: keep it monotonic
            _ = b.cmd(.{ .add_warp_marker = .{ .clip = id, .frame = f, .tick = t } }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            last_f = f;
            last_t = t;
            n += 1;
        }
        if (n < 2) {
            // Live keeps ≥ 2 markers, but be safe: a straight warp at the set tempo from marker 0
            const f0: i64 = if (n == 1) last_f else 0;
            const t0: core.Tick = if (n == 1) last_t else 0;
            const f1 = f0 + @as(i64, @intFromFloat(@round(mk.rate)));
            const t1 = t0 + time.quarters(k);
            if (b.cmd(.{ .add_warp_marker = .{ .clip = id, .frame = f1, .tick = t1 } })) |_| n += 1 else |e| if (e == error.OutOfMemory) return e;
            if (n == 1) {
                if (b.cmd(.{ .add_warp_marker = .{ .clip = id, .frame = f0, .tick = t0 } })) |_| n += 1 else |e| if (e == error.OutOfMemory) return e;
            }
        }
        b.report.counts.warp_markers += n;
        _ = try b.cmd(.{ .set_clip_warp = .{ .clip = id, .on = true, .mode = warpModeOf(c.warp_mode) } });
        const st: i8 = @intFromFloat(std.math.clamp(@round(c.pitch_coarse), -48, 48));
        const ct: f32 = @floatCast(std.math.clamp(c.pitch_fine, -50, 50));
        if (st != 0 or ct != 0) _ = try b.cmd(.{ .set_clip_pitch = .{ .clip = id, .transpose = st, .detune = ct } });
        const pres: core.project.BeatsPreserve = if (c.transient_res >= 0 and c.transient_res <= 6) @enumFromInt(c.transient_res) else .transients;
        const lp: core.project.TransientLoop = if (c.transient_loop >= 0 and c.transient_loop <= 2) @enumFromInt(c.transient_loop) else .back_forth;
        const env: f32 = @floatCast(std.math.clamp(c.transient_env, 0, 100));
        if (pres != .transients or lp != .back_forth or env != 100) _ = try b.cmd(.{ .set_clip_beats = .{ .clip = id, .preserve = pres, .loop = lp, .envelope = env } });
    }

    fn exists(b: *Builder, path: []const u8) bool {
        Io.Dir.cwd().access(b.io, path, .{}) catch return false;
        return true;
    }

    fn locate(b: *Builder, c: *const ClipX) !?[]const u8 {
        if (c.rel_path.len > 0 and !std.fs.path.isAbsolute(c.rel_path)) {
            const p = try std.fs.path.join(b.ar, &.{ b.als_dir, c.rel_path });
            if (b.exists(p)) return p;
        }
        if (c.abs_path.len > 0 and b.exists(c.abs_path)) return c.abs_path;
        if (c.rel_path.len > 0) {
            var dir: []const u8 = b.als_dir;
            for (0..3) |_| {
                dir = std.fs.path.dirname(dir) orelse break;
                const p = try std.fs.path.join(b.ar, &.{ dir, c.rel_path });
                if (b.exists(p)) return p;
            }
        }
        return null;
    }

    /// "media/NNNN-<stem><ext>", at most 48 bytes (core.Name) and never cutting UTF-8.
    fn mediaName(b: *Builder, id: core.MediaId, src: []const u8, ext: []const u8) ![]const u8 {
        var st = std.fs.path.stem(std.fs.path.basename(src));
        const room = 48 - "media/0000-".len - ext.len;
        if (st.len > room) {
            var cut = room;
            while (cut > 0 and (st[cut] & 0xC0) == 0x80) cut -= 1;
            st = st[0..cut];
        }
        return std.fmt.allocPrint(b.ar, "media/{d:0>4}-{s}{s}", .{ id, st, ext });
    }

    fn mediaFor(b: *Builder, c: *const ClipX) !MediaKey {
        const shown = if (c.rel_path.len > 0) c.rel_path else c.abs_path;
        const found = try b.locate(c);
        const key = found orelse shown;
        if (b.media.get(key)) |m| return m;

        const id: core.MediaId = @intCast(b.p.media.items.len + 1);
        const ext_src = std.fs.path.extension(key);
        var mk: ?MediaKey = null;
        var unsupported = false;
        if (found) |path| if (b.opts.media == .copy) {
            if (try b.copyAudio(id, path)) |m| mk = m else unsupported = true;
        };
        if (mk == null) {
            // placeholder: rate/length as the set reports them; the file can be relinked later
            const rate = if (c.sample_rate > 0) c.sample_rate else 48_000;
            const rel = try b.mediaName(id, if (key.len > 0) key else "missing", if (isWav(ext_src)) ext_src else ".wav");
            const got = try b.p.addMedia(b.gpa, rel, rate, 2, @max(c.frames, 1));
            std.debug.assert(got == id);
            mk = .{ .id = id, .rate = rate, .frames = @max(c.frames, 1) };
            if (found == null) {
                b.report.counts.media_missing += 1;
                try b.missing.append(b.ar, .{ .path = shown, .reason = .not_found, .media = id });
            } else if (unsupported) {
                b.report.counts.media_unsupported += 1;
                try b.missing.append(b.ar, .{ .path = shown, .reason = .unsupported_format, .media = id });
            }
        }
        try b.media.put(b.ar, key, mk.?);
        return mk.?;
    }

    fn isWav(ext: []const u8) bool {
        return std.ascii.eqlIgnoreCase(ext, ".wav") or std.ascii.eqlIgnoreCase(ext, ".wave");
    }

    /// Copy a WAV or convert an AIFF into the project's media folder and register it.
    /// Returns null for formats we do not read.
    fn copyAudio(b: *Builder, id: core.MediaId, path: []const u8) !?MediaKey {
        const gpa = b.gpa;
        // An online-only cloud file (Google Drive, iCloud, Dropbox) would block the read until the
        // provider downloads it, possibly forever when offline: report it as missing instead.
        if (isDataless(path)) return null;
        const bytes = Io.Dir.cwd().readFileAlloc(b.io, path, gpa, .limited(@min(4 << 30, std.math.maxInt(usize)))) catch return null;
        defer gpa.free(bytes);
        var out: []const u8 = bytes;
        var owned: ?[]u8 = null;
        defer if (owned) |o| gpa.free(o);
        var converted = false;
        var decoded = false;
        if (std.mem.startsWith(u8, bytes, "FORM")) {
            owned = aiffToWav(gpa, bytes) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            out = owned.?;
            converted = true;
        } else if (!std.mem.startsWith(u8, bytes, "RIFF")) {
            const dec = b.opts.decode orelse return null;
            owned = dec(gpa, path) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            out = owned.?;
            decoded = true;
        }
        const h = wav.info(out) catch return null;
        const ok = switch (h.tag) {
            1 => h.bits == 8 or h.bits == 16 or h.bits == 24 or h.bits == 32,
            3 => h.bits == 32 or h.bits == 64,
            else => false,
        };
        if (!ok) return null;
        const frames: u64 = h.data.len / ((@as(usize, h.bits) + 7) / 8 * h.channels);
        if (frames == 0) return null;

        const rel = try b.mediaName(id, path, ".wav");
        var pd = try Io.Dir.cwd().createDirPathOpen(b.io, b.project_dir, .{});
        defer pd.close(b.io);
        if (!b.made_media_dir) {
            try pd.createDirPath(b.io, "media");
            b.made_media_dir = true;
        }
        try pd.writeFile(b.io, .{ .sub_path = rel, .data = out });
        const got = try b.p.addMedia(gpa, rel, @floatFromInt(h.rate), @intCast(@min(h.channels, 255)), frames);
        std.debug.assert(got == id);
        if (decoded) b.report.counts.media_decoded += 1 else if (converted) b.report.counts.media_converted += 1 else b.report.counts.media_copied += 1;
        return .{ .id = id, .rate = @floatFromInt(h.rate), .frames = frames };
    }
};

// ---------------------------------------------------------------- AIFF / AIFC → WAV

pub const AiffError = error{ NotAiff, BadAiff, UnsupportedAiff } || std.mem.Allocator.Error;

fn ext80(b: *const [10]u8) f64 {
    const se = std.mem.readInt(u16, b[0..2], .big);
    const mant = std.mem.readInt(u64, b[2..10], .big);
    const e: i32 = @as(i32, se & 0x7FFF) - 16383 - 63;
    const v = std.math.ldexp(@as(f64, @floatFromInt(mant)), e);
    return if (se & 0x8000 != 0) -v else v;
}

/// Decode an AIFF/AIFC (PCM big- or little-endian, float 32/64) into a WAV file in memory
/// (24-bit for integer sources up to 24 bits, else 32-bit float).
pub fn aiffToWav(gpa: std.mem.Allocator, bytes: []const u8) AiffError![]u8 {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "FORM")) return error.NotAiff;
    const aifc = std.mem.eql(u8, bytes[8..12], "AIFC");
    if (!aifc and !std.mem.eql(u8, bytes[8..12], "AIFF")) return error.NotAiff;
    var ch: usize = 0;
    var frames: usize = 0;
    var bits: usize = 0;
    var rate: f64 = 0;
    var comp: [4]u8 = "NONE".*;
    var data: ?[]const u8 = null;
    var pos: usize = 12;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos..][0..4];
        const len = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .big);
        const body = bytes[pos + 8 .. @min(bytes.len, pos + 8 + @as(usize, len))];
        if (std.mem.eql(u8, id, "COMM")) {
            if (body.len < 18) return error.BadAiff;
            ch = std.mem.readInt(u16, body[0..2], .big);
            frames = std.mem.readInt(u32, body[2..6], .big);
            bits = std.mem.readInt(u16, body[6..8], .big);
            rate = ext80(body[8..18]);
            if (aifc and body.len >= 22) comp = body[18..22].*;
        } else if (std.mem.eql(u8, id, "SSND")) {
            if (body.len < 8) return error.BadAiff;
            const off = std.mem.readInt(u32, body[0..4], .big);
            data = body[@min(body.len, 8 + @as(usize, off))..];
        }
        pos += 8 + @as(usize, len) + (len & 1);
    }
    const d = data orelse return error.BadAiff;
    if (ch == 0 or !(rate >= 1 and rate < 1e7)) return error.BadAiff;
    const Kind = enum { be, le, f32be, f64be };
    const kind: Kind = if (std.mem.eql(u8, &comp, "NONE") or std.mem.eql(u8, &comp, "twos")) .be else if (std.mem.eql(u8, &comp, "sowt")) .le else if (std.ascii.eqlIgnoreCase(&comp, "fl32")) .f32be else if (std.ascii.eqlIgnoreCase(&comp, "fl64")) .f64be else return error.UnsupportedAiff;
    const bps: usize = switch (kind) {
        .f32be => 4,
        .f64be => 8,
        else => if (bits >= 1 and bits <= 32) (bits + 7) / 8 else return error.UnsupportedAiff,
    };
    const n = @min(frames, d.len / (bps * ch));
    const chans = try gpa.alloc([]f32, ch);
    var done: usize = 0;
    defer {
        for (chans[0..done]) |c| gpa.free(c);
        gpa.free(chans);
    }
    while (done < ch) : (done += 1) chans[done] = try gpa.alloc(f32, n);
    for (0..n) |i| for (0..ch) |c| {
        const s = d[(i * ch + c) * bps ..][0..bps];
        chans[c][i] = switch (kind) {
            .f32be => @bitCast(std.mem.readInt(u32, s[0..4], .big)),
            .f64be => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, s[0..8], .big)))),
            .be, .le => blk: {
                var u: u32 = 0;
                for (0..bps) |j| {
                    const byte = if (kind == .be) s[j] else s[bps - 1 - j];
                    u = (u << 8) | byte;
                }
                u <<= @intCast(32 - bps * 8);
                const v: i32 = @bitCast(u);
                break :blk @floatCast(@as(f64, @floatFromInt(v)) / 2147483648.0);
            },
        };
    };
    const fmt: wav.Format = if (kind == .be or kind == .le) (if (bits <= 24) .pcm24 else .f32) else .f32;
    return wav.write(gpa, @ptrCast(chans), @intFromFloat(@round(rate)), fmt);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "xml reader: events, attributes, entities, comments" {
    const src =
        \\<?xml version="1.0"?>
        \\<!-- c --><A x="1" y='a&amp;b &#x48;&#105;'><B Value="2"/><C></C></A>
    ;
    var x: Xml = .{ .src = src };
    var e = try x.next();
    try testing.expectEqualStrings("A", e.open.name);
    try testing.expectEqualStrings("1", e.open.attr("x").?);
    const y = try decode(testing.allocator, e.open.attr("y").?);
    defer testing.allocator.free(y);
    try testing.expectEqualStrings("a&b Hi", y);
    try testing.expect(e.open.attr("z") == null);
    e = try x.next();
    try testing.expectEqualStrings("2", e.open.attr("Value").?);
    try testing.expectEqualStrings("B", (try x.next()).close);
    try testing.expectEqualStrings("C", (try x.next()).open.name);
    try testing.expectEqualStrings("C", (try x.next()).close);
    try testing.expectEqualStrings("A", (try x.next()).close);
    try testing.expect((try x.next()) == .eof);
}

test "time signature enum, colours, gain" {
    try testing.expectEqual([2]u8{ 4, 4 }, timeSig(201));
    try testing.expectEqual([2]u8{ 3, 4 }, timeSig(200));
    try testing.expectEqual([2]u8{ 6, 8 }, timeSig(5 + 99 * 3));
    try testing.expectEqual(@as(u32, 0xff6b6b), liveColor(0));
    try testing.expectEqual(@as(u32, 0xff9f43), liveColor(17));
    try testing.expectEqual(@as(f32, 0), linToDb(1));
    try testing.expectEqual(@as(f32, -150), linToDb(0));
}

// The R10 fixture (one of Jorik's sets, already in the repo; no audio inside).
test "R10 fixture parses" {
    const gpa = testing.allocator;
    const path = "experiments/R10-formats/fixtures/taigidechted.als";
    Io.Dir.cwd().access(testing.io, path, .{}) catch return error.SkipZigTest;
    var r = try importAlsOpts(gpa, testing.io, path, "unused-not-written.3daw", .{ .media = .locate_only });
    defer r.deinit(gpa);
    const c = r.report.counts;
    try testing.expectEqualStrings("Ableton Live 12.2.7", r.report.creator);
    try testing.expectEqual(@as(f64, 120), r.project.tempo_bpm);
    try testing.expectEqual(@as(u8, 4), r.project.beats_per_bar);
    try testing.expectEqual(@as(usize, 2), c.audio_tracks);
    try testing.expectEqual(@as(usize, 2), c.return_tracks);
    try testing.expectEqual(@as(usize, 2), c.devices); // Reverb, Delay
    try testing.expectEqual(@as(usize, 1), c.arrangement_audio_clips);
    try testing.expectEqual(@as(usize, 1), c.take_lane_clips);
    try testing.expectEqual(@as(usize, 0), c.warp_beyond_straight);
    try testing.expectEqual(@as(usize, 5), r.project.tracks.items.len); // M4: + 2 returns, + main
    try testing.expectEqual(core.project.TrackRole.ret, r.project.tracks.items[2].role);
    try testing.expectEqual(core.project.TrackRole.ret, r.project.tracks.items[3].role);
    try testing.expectEqual(@as(usize, 0), c.builtins_skipped);
    try testing.expectEqual(@as(usize, 2), c.builtins_mapped); // D100: Reverb, Delay on the returns
    try testing.expectEqualStrings("1-Audio", r.project.tracks.items[0].name.slice());
    const clip = r.project.tracks.items[0].clips.items[0];
    try testing.expectEqual(@as(core.Tick, 0), clip.start);
    try testing.expectEqual(time.quarters(1184.7679999687812), clip.length);
    try testing.expectEqual(@as(u64, 0), clip.offset);
    try testing.expectEqual(@as(usize, 1), r.project.media.items.len);
    try testing.expectEqual(@as(u64, 28434432), r.project.media.items[0].frames);
    try testing.expectEqual(@as(f64, 48000), r.project.media.items[0].sample_rate);
}

fn gzip(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var aw = try Io.Writer.Allocating.initCapacity(gpa, 256);
    errdefer aw.deinit();
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var c = try std.compress.flate.Compress.init(&aw.writer, &buf, .gzip, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

fn makeAiff16(gpa: std.mem.Allocator, rate: u16, samples: []const i16) ![]u8 {
    var l: std.ArrayList(u8) = .empty;
    errdefer l.deinit(gpa);
    const data_len: u32 = @intCast(samples.len * 2);
    const w32 = struct {
        fn f(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .big);
            try list.appendSlice(a, &b);
        }
    }.f;
    try l.appendSlice(gpa, "FORM");
    try w32(&l, gpa, 4 + 26 + 16 + data_len);
    try l.appendSlice(gpa, "AIFFCOMM");
    try w32(&l, gpa, 18);
    try l.appendSlice(gpa, &.{ 0, 1 }); // mono
    try w32(&l, gpa, @intCast(samples.len));
    try l.appendSlice(gpa, &.{ 0, 16 });
    // 80-bit extended rate
    const e: u16 = 16383 + @as(u16, std.math.log2_int(u16, rate));
    var ext: [10]u8 = undefined;
    std.mem.writeInt(u16, ext[0..2], e, .big);
    std.mem.writeInt(u64, ext[2..10], @as(u64, rate) << @intCast(63 - @as(u32, std.math.log2_int(u16, rate))), .big);
    try l.appendSlice(gpa, &ext);
    try l.appendSlice(gpa, "SSND");
    try w32(&l, gpa, 8 + data_len);
    try w32(&l, gpa, 0);
    try w32(&l, gpa, 0);
    for (samples) |s| {
        var b: [2]u8 = undefined;
        std.mem.writeInt(i16, &b, s, .big);
        try l.appendSlice(gpa, &b);
    }
    return l.toOwnedSlice(gpa);
}

const synth_xml =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<Ableton MajorVersion="5" MinorVersion="12.0_12203" Creator="Synthetic Test">
    \\<LiveSet>
    \\<Tracks>
    \\<GroupTrack Id="1"><Name><EffectiveName Value="Grp"/></Name><Color Value="3"/>
    \\  <DeviceChain><Mixer><Volume><Manual Value="0.5"/></Volume></Mixer></DeviceChain></GroupTrack>
    \\<AudioTrack Id="2"><Name><EffectiveName Value="Drums &amp; Perc"/></Name><Color Value="17"/><TrackGroupId Value="1"/>
    \\  <AutomationEnvelopes><Envelopes><AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="900"/></EnvelopeTarget>
    \\    <Automation><Events><FloatEvent Time="-63072000" Value="1"/><FloatEvent Time="4" Value="0.5"/></Events></Automation></AutomationEnvelope></Envelopes></AutomationEnvelopes>
    \\  <DeviceChain>
    \\    <Mixer><Volume><Manual Value="0.5"/></Volume><Pan><Manual Value="-0.25"/></Pan><Speaker><Manual Value="true"/></Speaker><SoloSink Value="true"/>
    \\      <Sends><TrackSendHolder Id="0"><Send><Manual Value="0.5"/></Send></TrackSendHolder></Sends></Mixer>
    \\    <MainSequencer>
    \\      <Sample><ArrangerAutomation><Events>
    \\        <AudioClip Id="0" Time="4"><CurrentStart Value="4"/><CurrentEnd Value="8"/>
    \\          <Loop><LoopStart Value="1"/><LoopEnd Value="5"/><StartRelative Value="0"/><LoopOn Value="false"/></Loop>
    \\          <Name Value="kick"/><Color Value="5"/><IsWarped Value="true"/><Disabled Value="false"/><Fade Value="true"/>
    \\          <SampleRef><FileRef><RelativePathType Value="3"/><RelativePath Value="Samples/kick.wav"/><Path Value="/nonexistent/kick.wav"/></FileRef>
    \\            <DefaultDuration Value="48000"/><DefaultSampleRate Value="48000"/></SampleRef>
    \\          <PitchCoarse Value="0"/><PitchFine Value="0"/><SampleVolume Value="1"/>
    \\          <WarpMarkers><WarpMarker Id="0" SecTime="0" BeatTime="0"/><WarpMarker Id="1" SecTime="0.5" BeatTime="1"/></WarpMarkers>
    \\        </AudioClip>
    \\        <AudioClip Id="1" Time="16"><CurrentStart Value="16"/><CurrentEnd Value="22"/>
    \\          <Loop><LoopStart Value="0"/><LoopEnd Value="4"/><StartRelative Value="1"/><LoopOn Value="true"/></Loop>
    \\          <Name Value="loop"/><Color Value="5"/><IsWarped Value="true"/>
    \\          <SampleRef><FileRef><RelativePath Value="Samples/kick.wav"/><Path Value=""/></FileRef>
    \\            <DefaultDuration Value="48000"/><DefaultSampleRate Value="48000"/></SampleRef>
    \\          <SampleVolume Value="0.5"/><WarpMode Value="4"/><PitchCoarse Value="-3"/><PitchFine Value="25"/>
    \\          <WarpMarkers><WarpMarker Id="0" SecTime="0" BeatTime="0"/><WarpMarker Id="1" SecTime="0.5" BeatTime="1"/></WarpMarkers>
    \\        </AudioClip>
    \\      </Events></ArrangerAutomation></Sample>
    \\      <ClipSlotList><ClipSlot Id="0"><ClipSlot><Value><AudioClip Id="2" Time="0"/></Value></ClipSlot></ClipSlot></ClipSlotList>
    \\    </MainSequencer>
    \\    <DeviceChain><Devices><Reverb Id="0"><On><Manual Value="true"/></On></Reverb></Devices></DeviceChain>
    \\  </DeviceChain>
    \\</AudioTrack>
    \\<AudioTrack Id="3"><Name><EffectiveName Value="Vox"/></Name><Color Value="7"/>
    \\  <DeviceChain><Mixer><Volume><Manual Value="1"/></Volume><Pan><Manual Value="0"/></Pan><Speaker><Manual Value="false"/></Speaker><SoloSink Value="false"/></Mixer>
    \\    <MainSequencer><Sample><ArrangerAutomation><Events>
    \\      <AudioClip Id="0" Time="2"><CurrentStart Value="2"/><CurrentEnd Value="3"/>
    \\        <Loop><LoopStart Value="0.5"/><LoopEnd Value="1.5"/><StartRelative Value="0"/><LoopOn Value="false"/></Loop>
    \\        <Name Value="vox"/><Color Value="7"/><IsWarped Value="false"/>
    \\        <SampleRef><FileRef><RelativePath Value="Samples/vox.aif"/></FileRef><DefaultDuration Value="22050"/><DefaultSampleRate Value="22050"/></SampleRef>
    \\        <SampleVolume Value="1"/><PitchCoarse Value="2"/>
    \\        <Fades><FadeInLength Value="0.1"/><FadeOutLength Value="0"/></Fades>
    \\        <WarpMarkers><WarpMarker Id="0" SecTime="0" BeatTime="0"/><WarpMarker Id="1" SecTime="1" BeatTime="3"/></WarpMarkers>
    \\      </AudioClip>
    \\      <AudioClip Id="1" Time="8"><CurrentStart Value="8"/><CurrentEnd Value="9"/>
    \\        <Loop><LoopStart Value="0"/><LoopEnd Value="1"/><LoopOn Value="false"/></Loop>
    \\        <Name Value="gone"/><IsWarped Value="true"/>
    \\        <SampleRef><FileRef><RelativePath Value="Samples/gone.flac"/></FileRef><DefaultDuration Value="96000"/><DefaultSampleRate Value="48000"/></SampleRef>
    \\      </AudioClip>
    \\    </Events></ArrangerAutomation></Sample></MainSequencer>
    \\  </DeviceChain>
    \\</AudioTrack>
    \\<MidiTrack Id="4"><Name><EffectiveName Value="Keys"/></Name>
    \\  <DeviceChain><MainSequencer><ClipTimeable><ArrangerAutomation><Events><MidiClip Id="0" Time="0"/></Events></ArrangerAutomation></ClipTimeable></MainSequencer></DeviceChain>
    \\</MidiTrack>
    \\<ReturnTrack Id="5"><Name><EffectiveName Value="A-Reverb"/></Name>
    \\  <DeviceChain><DeviceChain><Devices><Reverb Id="0"/><Delay Id="1"/></Devices></DeviceChain></DeviceChain></ReturnTrack>
    \\</Tracks>
    \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/><AutomationTarget Id="77"/></Tempo>
    \\  <TimeSignature><Manual Value="200"/></TimeSignature></Mixer></DeviceChain>
    \\  <AutomationEnvelopes><Envelopes><AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="77"/></EnvelopeTarget>
    \\    <Automation><Events><FloatEvent Time="-63072000" Value="120"/></Events></Automation></AutomationEnvelope></Envelopes></AutomationEnvelopes>
    \\</MainTrack>
    \\</LiveSet>
    \\</Ableton>
;

fn expectSameProject(want: *const core.Project, got: *const core.Project) !void {
    try testing.expectEqualStrings(want.name.slice(), got.name.slice());
    try testing.expectEqual(want.tempo_bpm, got.tempo_bpm);
    try testing.expectEqual(want.beats_per_bar, got.beats_per_bar);
    try testing.expectEqual(want.sample_rate, got.sample_rate);
    try testing.expectEqual(want.next_id, got.next_id);
    try testing.expectEqual(want.media.items.len, got.media.items.len);
    for (want.media.items, got.media.items) |a, b| {
        try testing.expectEqualStrings(a.path.slice(), b.path.slice());
        try testing.expectEqual(a.id, b.id);
        try testing.expectEqual(a.sample_rate, b.sample_rate);
        try testing.expectEqual(a.channels, b.channels);
        try testing.expectEqual(a.frames, b.frames);
    }
    try testing.expectEqual(want.tracks.items.len, got.tracks.items.len);
    for (want.tracks.items, got.tracks.items) |a, b| {
        try testing.expectEqualStrings(a.name.slice(), b.name.slice());
        try testing.expectEqual(a.id, b.id);
        try testing.expectEqual(a.color, b.color);
        try testing.expectApproxEqAbs(a.gain_db, b.gain_db, 1e-4);
        try testing.expectEqual(a.pan, b.pan);
        try testing.expectEqual(a.mute, b.mute);
        try testing.expectEqual(a.solo, b.solo);
        try testing.expectEqual(a.devices.items.len, b.devices.items.len);
        try testing.expectEqual(a.clips.items.len, b.clips.items.len);
        for (a.clips.items, b.clips.items) |x, y| {
            try testing.expectEqualStrings(x.name.slice(), y.name.slice());
            try testing.expectEqual(x.id, y.id);
            try testing.expectEqual(x.color, y.color);
            try testing.expectEqual(x.media, y.media);
            try testing.expectEqual(x.start, y.start);
            try testing.expectEqual(x.length, y.length);
            try testing.expectEqual(x.offset, y.offset);
            try testing.expectApproxEqAbs(x.gain_db, y.gain_db, 1e-4);
            try testing.expectEqual(x.warp, y.warp);
        }
        try testing.expectEqualSlices(core.project.WarpMarker, a.warp_markers.items, b.warp_markers.items);
    }
}

test "synthetic set imports to the exact expected project" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // the set's folder: Set/Song.als, Set/Samples/{kick.wav, vox.aif}
    try tmp.dir.createDirPath(io, "Set/Samples");
    var kick: [48000]f32 = undefined;
    for (&kick, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(i)) * 0.01));
    try wav.writeFile(gpa, io, tmp.dir, "Set/Samples/kick.wav", &.{&kick}, 48000, .pcm24);
    var vox: [22050]i16 = undefined;
    for (&vox, 0..) |*s, i| s.* = @intCast(@as(i32, @intCast(i % 2000)) - 1000);
    const aif = try makeAiff16(gpa, 22050, &vox);
    defer gpa.free(aif);
    try tmp.dir.writeFile(io, .{ .sub_path = "Set/Samples/vox.aif", .data = aif });
    const gz = try gzip(gpa, synth_xml);
    defer gpa.free(gz);
    try tmp.dir.writeFile(io, .{ .sub_path = "Set/Song.als", .data = gz });

    // absolute paths for the importer (cwd-relative API)
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const als = try std.fs.path.join(gpa, &.{ root, "Set/Song.als" });
    defer gpa.free(als);
    const proj = try std.fs.path.join(gpa, &.{ root, "Song.3daw" });
    defer gpa.free(proj);

    var r = try importAls(gpa, io, als, proj);
    defer r.deinit(gpa);

    // expected, built with the same commands by hand
    var want: core.Project = .{ .name = Name.from("Song"), .beats_per_bar = 3 };
    defer want.deinit(gpa);
    _ = try want.apply(gpa, .{ .set_tempo = .{ .bpm = 120 } });
    _ = try want.addMedia(gpa, "media/0001-kick.wav", 48000, 1, 48000);
    _ = try want.addMedia(gpa, "media/0002-vox.wav", 22050, 1, 22050);
    _ = try want.addMedia(gpa, "media/0003-gone.wav", 48000, 2, 96000);
    // M4: the group track (Live colour 3, volume 0.5), then its child
    const grp = (try want.apply(gpa, .{ .add_track = .{ .name = Name.from("Grp"), .color = liveColor(3) } })).created;
    _ = try want.apply(gpa, .{ .set_track_role = .{ .track = grp, .role = .group } });
    _ = try want.apply(gpa, .{ .set_track_gain = .{ .track = grp, .db = linToDb(0.5) } });
    const t1 = (try want.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums & Perc"), .color = clip_palette[1] } })).created;
    _ = try want.apply(gpa, .{ .set_track_gain = .{ .track = t1, .db = linToDb(0.5) } });
    _ = try want.apply(gpa, .{ .set_track_pan = .{ .track = t1, .pan = -0.25 } });
    _ = try want.apply(gpa, .{ .set_track_solo = .{ .track = t1, .on = true } });
    _ = try want.apply(gpa, .{ .add_device = .{ .track = t1, .kind = .reverb } }); // D100: Live's Reverb
    // kick: timeline beat 4..8, content from clip beat 1 = 0.5 s = 24000 frames
    const k1 = (try want.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = time.quarters(4), .length = time.quarters(4), .offset = 24000, .name = Name.from("kick"), .color = clip_palette[5] } })).created;
    // D100: Live's clip-edge declick (the clip's `Fade` switch)
    _ = try want.apply(gpa, .{ .set_clip_fades = .{ .clip = k1, .fade_in = 0, .fade_out = 0, .declick = true } });
    // M4 stretch: warped clips keep their markers (0 s ↔ beat 0, 0.5 s ↔ beat 1), mode, pitch;
    // D100: the last marker moved along its line to the end of the 1 s media (1 s ↔ beat 2)
    const Warp = struct {
        fn apply(p: *core.Project, clip: core.Id, mode: core.project.WarpMode) !void {
            _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = clip, .frame = 0, .tick = 0 } });
            _ = try p.apply(gpa, .{ .add_warp_marker = .{ .clip = clip, .frame = 48000, .tick = time.quarters(2) } });
            _ = try p.apply(gpa, .{ .set_clip_warp = .{ .clip = clip, .on = true, .mode = mode } });
            if (mode == .complex) _ = try p.apply(gpa, .{ .set_clip_pitch = .{ .clip = clip, .transpose = -3, .detune = 25 } });
        }
    };
    try Warp.apply(&want, k1, .beats);
    // loop: 6 beats from loop start+1 (beat 1..4 = 3 beats), then 0..3 (3 beats of the 4-beat loop)
    const l1 = (try want.apply(gpa, .{ .add_clip = .{ .track = t1, .media = 1, .start = time.quarters(16), .length = time.quarters(3), .offset = 24000, .name = Name.from("loop"), .color = clip_palette[5] } })).created;
    _ = try want.apply(gpa, .{ .set_clip_gain = .{ .clip = l1, .db = linToDb(0.5) } });
    try Warp.apply(&want, l1, .complex);
    // D69: the second pass is a linked instance of the first (shared markers, gain, warp)
    const l2 = (try want.apply(gpa, .{ .duplicate_clip = .{ .clip = l1, .start = time.quarters(19) } })).created;
    _ = try want.apply(gpa, .{ .trim_clip = .{ .clip = l2, .start = time.quarters(19), .length = time.quarters(3), .offset = 0 } });
    const t2 = (try want.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox"), .color = clip_palette[7] } })).created;
    _ = try want.apply(gpa, .{ .set_track_mute = .{ .track = t2, .on = true } });
    // unwarped: content in seconds, starts at 0.5 s = 11025 frames
    _ = try want.apply(gpa, .{ .add_clip = .{ .track = t2, .media = 2, .start = time.quarters(2), .length = time.quarters(1), .offset = 11025, .name = Name.from("vox"), .color = clip_palette[7] } });
    const g1 = (try want.apply(gpa, .{ .add_clip = .{ .track = t2, .media = 3, .start = time.quarters(8), .length = time.quarters(1), .offset = 0, .name = Name.from("gone") } })).created;
    // no markers in the set: a straight warp at the set tempo (1 s ↔ 2 beats at 120)
    _ = try want.apply(gpa, .{ .add_warp_marker = .{ .clip = g1, .frame = 48000, .tick = time.quarters(2) } });
    _ = try want.apply(gpa, .{ .add_warp_marker = .{ .clip = g1, .frame = 0, .tick = 0 } });
    _ = try want.apply(gpa, .{ .set_clip_warp = .{ .clip = g1, .on = true, .mode = .beats } });
    // M5 MIDI: the MIDI track (its one clip is empty: CurrentStart = CurrentEnd)
    _ = try want.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .color = liveColor(13), .kind = .midi } });
    // M4: the return track (D100: its Reverb and Delay as 3DAW devices), then membership and the send
    const ret = (try want.apply(gpa, .{ .add_track = .{ .name = Name.from("A-Reverb"), .color = liveColor(13) } })).created;
    _ = try want.apply(gpa, .{ .set_track_role = .{ .track = ret, .role = .ret } });
    _ = try want.apply(gpa, .{ .add_device = .{ .track = ret, .kind = .reverb } });
    _ = try want.apply(gpa, .{ .add_device = .{ .track = ret, .kind = .delay } });
    _ = try want.apply(gpa, .{ .set_track_parent = .{ .track = t1, .parent = grp } });
    _ = try want.apply(gpa, .{ .set_send = .{ .track = t1, .target = ret, .db = linToDb(0.5) } });
    _ = try core.project.ensureMain(&want, gpa); // Live's Main track (no devices, 0 dB)

    try expectSameProject(&want, &r.project);
    for (want.tracks.items, r.project.tracks.items) |a, b| {
        try testing.expectEqual(a.role, b.role);
        try testing.expectEqual(a.parent, b.parent);
        try testing.expectEqual(a.sends[0].target, b.sends[0].target);
        try testing.expectApproxEqAbs(a.sends[0].gain_db, b.sends[0].gain_db, 1e-4);
    }
    try testing.expectEqual(@as(usize, 1), r.report.counts.groups_imported);
    try testing.expectEqual(@as(usize, 1), r.report.counts.returns_imported);
    try testing.expectEqual(@as(usize, 1), r.report.counts.grouped_tracks);
    try testing.expectEqual(@as(usize, 1), r.report.counts.sends_imported);
    try testing.expectEqual(@as(usize, 0), r.report.counts.builtins_skipped);
    try testing.expectEqual(@as(usize, 3), r.report.counts.builtins_mapped); // D100: Reverb ×2, Delay

    const c = r.report.counts;
    try testing.expectEqual(@as(usize, 2), c.audio_tracks);
    try testing.expectEqual(@as(usize, 1), c.group_tracks);
    try testing.expectEqual(@as(usize, 1), c.return_tracks);
    try testing.expectEqual(@as(usize, 1), c.midi_tracks);
    try testing.expectEqual(@as(usize, 1), c.midi_clips);
    try testing.expectEqual(@as(usize, 1), c.session_clips);
    try testing.expectEqual(@as(usize, 3), c.devices);
    try testing.expectEqual(@as(usize, 1), c.automated_params);
    try testing.expectEqual(@as(usize, 1), c.active_sends);
    try testing.expectEqual(@as(usize, 4), c.arrangement_audio_clips);
    try testing.expectEqual(@as(usize, 5), c.clips_created);
    try testing.expectEqual(@as(usize, 1), c.looped_clips);
    try testing.expectEqual(@as(usize, 2), c.pitched_clips);
    try testing.expectEqual(@as(usize, 1), c.pitched_unwarped);
    try testing.expectEqual(@as(usize, 3), c.warped_clips);
    try testing.expectEqual(@as(usize, 6), c.warp_markers); // D69: the loop's second pass shares the first's
    try testing.expectEqual(@as(usize, 2), c.warp_modes[@intFromEnum(core.project.WarpMode.beats)]);
    try testing.expectEqual(@as(usize, 1), c.warp_modes[@intFromEnum(core.project.WarpMode.complex)]);
    try testing.expectEqual(@as(usize, 1), c.clip_fades);
    const vox_clip = &r.project.tracks.items[2].clips.items[0];
    try testing.expectEqualStrings("vox", vox_clip.name.slice());
    try testing.expectEqual(time.quarters(0.1), vox_clip.fade_in);
    try testing.expectEqual(@as(core.time.Tick, 0), vox_clip.fade_out);
    try testing.expectEqual(core.project.FadeShape.linear, vox_clip.fade_shape);
    try testing.expectEqual(@as(usize, 0), c.clip_crossfades);
    try testing.expect(!c.tempo_automated);
    try testing.expectEqual(@as(usize, 1), c.media_copied);
    try testing.expectEqual(@as(usize, 1), c.media_converted);
    try testing.expectEqual(@as(usize, 1), c.media_missing);
    try testing.expectEqual([2]u8{ 3, 4 }, r.report.time_sig);
    try testing.expectEqual(@as(usize, 1), r.report.missing.len);
    try testing.expectEqualStrings("Samples/gone.flac", r.report.missing[0].path);
    try testing.expect(r.report.lines.len >= 8);

    // copied media is byte-identical; converted AIFF decodes to the same samples
    const pd = try tmp.dir.openDir(io, "Song.3daw", .{});
    defer pd.close(io);
    var k = try wav.readFile(gpa, io, pd, "media/0001-kick.wav");
    defer k.deinit(gpa);
    try testing.expectEqual(@as(usize, 48000), k.frames());
    var v = try wav.readFile(gpa, io, pd, "media/0002-vox.wav");
    defer v.deinit(gpa);
    try testing.expectEqual(@as(u32, 22050), v.sample_rate);
    for (vox, v.channels[0]) |a, b| try testing.expectEqual(@as(f32, @floatFromInt(a)) / 32768.0, b);
    try testing.expectError(error.FileNotFound, pd.access(io, "media/0003-gone.wav", .{}));
}

test "M4: EQ Eight, Utility and plug-ins on group and return tracks (hand-built XML)" {
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks>
        \\<GroupTrack Id="10"><Name><EffectiveName Value="Bus"/></Name><TrackGroupId Value="-1"/>
        \\  <DeviceChain><Mixer><Volume><Manual Value="1"/></Volume></Mixer><DeviceChain><Devices>
        \\    <Eq8 Id="0"><On><Manual Value="true"/></On><Mode Value="0"/><Scale><Manual Value="1"/></Scale>
        \\      <Bands.0><ParameterA><IsOn><Manual Value="true"/></IsOn><Mode><Manual Value="1"/></Mode><Freq><Manual Value="80"/></Freq><Gain><Manual Value="0"/></Gain><Q><Manual Value="0.71"/></Q></ParameterA>
        \\        <ParameterB><IsOn><Manual Value="false"/></IsOn><Mode><Manual Value="3"/></Mode><Freq><Manual Value="999"/></Freq></ParameterB></Bands.0>
        \\      <Bands.3><ParameterA><IsOn><Manual Value="true"/></IsOn><Mode><Manual Value="3"/></Mode><Freq><Manual Value="2500"/></Freq><Gain><Manual Value="-4.5"/></Gain><Q><Manual Value="1.5"/></Q></ParameterA></Bands.3>
        \\      <Bands.7><ParameterA><IsOn><Manual Value="false"/></IsOn><Mode><Manual Value="6"/></Mode><Freq><Manual Value="16000"/></Freq><Gain><Manual Value="0"/></Gain><Q><Manual Value="0.71"/></Q></ParameterA></Bands.7>
        \\    </Eq8>
        \\    <AuPluginDevice Id="1"><On><Manual Value="true"/></On><PluginDesc><AuPluginInfo><Name Value="AUDelay"/>
        \\      <ComponentType Value="1635083896"/><ComponentSubType Value="1684368505"/><ComponentManufacturer Value="1634758764"/>
        \\      <Preset><AuPreset><Buffer>3C706C6973742076657273696F6E3D22312E30223E3C646963742F3E3C2F706C6973743E</Buffer></AuPreset></Preset></AuPluginInfo></PluginDesc></AuPluginDevice>
        \\  </Devices></DeviceChain></DeviceChain></GroupTrack>
        \\<AudioTrack Id="11"><Name><EffectiveName Value="Kick"/></Name><TrackGroupId Value="10"/>
        \\  <DeviceChain><Mixer><Volume><Manual Value="0.5"/></Volume><Pan><Manual Value="0.2"/></Pan>
        \\    <Sends><TrackSendHolder Id="0"><Send><Manual Value="0.25"/></Send><EnabledByUser Value="true"/></TrackSendHolder>
        \\           <TrackSendHolder Id="1"><Send><Manual Value="1"/></Send><EnabledByUser Value="false"/></TrackSendHolder></Sends></Mixer>
        \\  <DeviceChain><Devices>
        \\    <StereoGain Id="0"><On><Manual Value="true"/></On><Gain><Manual Value="0.5"/></Gain><Balance><Manual Value="0.5"/></Balance>
        \\      <Mute><Manual Value="false"/></Mute><StereoWidth><Manual Value="0"/></StereoWidth><LegacyMode Value="false"/></StereoGain>
        \\    <Compressor2 Id="1"/><Compressor2 Id="2"/><Saturator Id="3"/>
        \\  </Devices></DeviceChain></DeviceChain></AudioTrack>
        \\<ReturnTrack Id="12"><Name><EffectiveName Value="A-Verb"/></Name>
        \\  <DeviceChain><DeviceChain><Devices><AuPluginDevice Id="0"><On><Manual Value="false"/></On><PluginDesc><AuPluginInfo><Name Value="AUReverb"/>
        \\      <ComponentType Value="1635083896"/><ComponentSubType Value="1920361010"/><ComponentManufacturer Value="1634758764"/></AuPluginInfo></PluginDesc></AuPluginDevice>
        \\  </Devices></DeviceChain></DeviceChain></ReturnTrack>
        \\<ReturnTrack Id="13"><Name><EffectiveName Value="B-Delay"/></Name></ReturnTrack>
        \\</Tracks><SendsPre><SendPreBool Id="0" Value="true"/><SendPreBool Id="1" Value="false"/></SendsPre></LiveSet></Ableton>
    ;
    const gpa = testing.allocator;
    var r = try importAlsBytes(gpa, testing.io, xml, "/nonexistent/Set.als", "unused-not-written.3daw", .{ .media = .locate_only });
    defer r.deinit(gpa);
    const p = &r.project;
    try testing.expectEqual(@as(usize, 5), p.tracks.items.len); // + the main track
    const bus = &p.tracks.items[0];
    const kick = &p.tracks.items[1];
    const ra = &p.tracks.items[2];
    try testing.expectEqual(core.project.TrackRole.group, bus.role);
    try testing.expectEqual(bus.id, kick.parent);
    // EQ Eight → our EQ, band by band (ParameterB ignored), then the AU on the group with its state
    try testing.expectEqual(@as(usize, 2), bus.devices.items.len);
    const e = &bus.devices.items[0];
    try testing.expectEqual(core.project.DeviceKind.eq, e.kind);
    try testing.expect(!e.bypass);
    try testing.expectEqual(core.project.EqBandKind.low_cut, e.eq[0].kind);
    try testing.expectEqual(@as(u8, 12), e.eq[0].slope_db);
    try testing.expectEqual(@as(f32, 80), e.eq[0].freq_hz);
    try testing.expect(e.eq[0].on);
    try testing.expectEqual(core.project.EqBandKind.bell, e.eq[3].kind);
    try testing.expectEqual(@as(f32, 2500), e.eq[3].freq_hz);
    try testing.expectEqual(@as(f32, -4.5), e.eq[3].gain_db);
    try testing.expectEqual(@as(f32, 1.5), e.eq[3].q);
    try testing.expect(!e.eq[7].on);
    try testing.expectEqual(core.project.EqBandKind.high_cut, e.eq[7].kind);
    try testing.expectEqual(core.project.DeviceKind.plugin, bus.devices.items[1].kind);
    try testing.expectEqualStrings("aufx:dely:appl", bus.devices.items[1].plugin.uid.slice());
    try testing.expect(bus.devices.items[1].plugin.state_path.len > 0);
    // Utility folded: -6 dB fader + -6 dB utility, pan 0.2 + 0.5; width loss reported
    try testing.expectApproxEqAbs(@as(f32, -12.0412), kick.gain_db, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.7), kick.pan, 1e-6);
    // D100: its two Compressors and the Saturator became 3DAW devices (no settings stored: defaults)
    try testing.expectEqual(@as(usize, 3), kick.devices.items.len);
    try testing.expectEqual(core.project.DeviceKind.compressor, kick.devices.items[0].kind);
    // returns: the bypassed AU (no state) and an empty one; one send (the other is switched off), pre-fader
    try testing.expectEqual(core.project.TrackRole.ret, ra.role);
    try testing.expect(ra.devices.items[0].bypass);
    try testing.expectEqual(ra.id, kick.sends[0].target);
    try testing.expectApproxEqAbs(linToDb(0.25), kick.sends[0].gain_db, 1e-4);
    try testing.expect(kick.sends[0].pre);
    try testing.expectEqual(core.project.none, kick.sends[1].target);
    const c = r.report.counts;
    try testing.expectEqual(@as(usize, 1), c.eq8_imported);
    try testing.expectEqual(@as(usize, 1), c.utility_imported);
    try testing.expectEqual(@as(usize, 2), c.plugins_imported);
    try testing.expectEqual(@as(usize, 0), c.builtins_skipped);
    try testing.expectEqual(@as(usize, 3), c.builtins_mapped); // D100: Compressor ×2, Saturator
    try testing.expectEqual(@as(usize, 1), c.sends_imported);
    var saw_skip = false;
    var saw_width = false;
    for (r.report.lines) |l| {
        saw_skip = saw_skip or std.mem.indexOf(u8, l, "3 Live Compressor / Glue") != null;
        saw_width = saw_width or std.mem.indexOf(u8, l, "width/mono not imported") != null;
    }
    try testing.expect(saw_skip and saw_width);
}

test "M5: MIDI track, instrument, effects and looped MIDI clip (hand-built XML)" {
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks>
        \\<MidiTrack Id="20"><Name><EffectiveName Value="Lead"/></Name><Color Value="2"/>
        \\  <DeviceChain><Mixer><Volume><Manual Value="0.5"/></Volume><Speaker><Manual Value="true"/></Speaker>
        \\    <Sends><TrackSendHolder Id="0"><Send><Manual Value="0.5"/></Send><EnabledByUser Value="true"/></TrackSendHolder></Sends></Mixer>
        \\  <MainSequencer><ClipTimeable><ArrangerAutomation><Events>
        \\    <MidiClip Id="0" Time="8"><CurrentStart Value="8"/><CurrentEnd Value="14"/>
        \\      <Loop><LoopStart Value="0"/><LoopEnd Value="4"/><StartRelative Value="1"/><LoopOn Value="true"/></Loop>
        \\      <Name Value="riff"/><Color Value="5"/><Disabled Value="false"/>
        \\      <Notes><KeyTracks>
        \\        <KeyTrack Id="0"><Notes>
        \\          <MidiNoteEvent Time="0" Duration="0.5" Velocity="127" OffVelocity="64" VelocityDeviation="0" Probability="1" IsEnabled="true" NoteId="1"/>
        \\          <MidiNoteEvent Time="2" Duration="1" Velocity="63.5" OffVelocity="64" VelocityDeviation="20" Probability="0.5" IsEnabled="true" NoteId="2"/>
        \\        </Notes><MidiKey Value="60"/></KeyTrack>
        \\        <KeyTrack Id="1"><Notes>
        \\          <MidiNoteEvent Time="1.5" Duration="0.25" Velocity="100" OffVelocity="64" IsEnabled="false" NoteId="3"/>
        \\        </Notes><MidiKey Value="67"/></KeyTrack>
        \\      </KeyTracks><PerNoteEventStore><EventLists><PerNoteEventList NoteId="3"/></EventLists></PerNoteEventStore></Notes>
        \\    </MidiClip>
        \\    <MidiClip Id="1" Time="20"><CurrentStart Value="20"/><CurrentEnd Value="21"/><Disabled Value="true"/></MidiClip>
        \\  </Events></ArrangerAutomation></ClipTimeable></MainSequencer>
        \\  <DeviceChain><Devices>
        \\    <MidiPitcher Id="0"/>
        \\    <PluginDevice Id="1"><On><Manual Value="true"/></On><PluginDesc><Vst3PluginInfo><Name Value="SynthX"/><DeviceType Value="1"/>
        \\      <Preset><Vst3Preset><Uid><Fields.0 Value="1"/><Fields.1 Value="2"/><Fields.2 Value="3"/><Fields.3 Value="-1"/></Uid></Vst3Preset></Preset></Vst3PluginInfo></PluginDesc></PluginDevice>
        \\    <AuPluginDevice Id="2"><On><Manual Value="false"/></On><PluginDesc><AuPluginInfo><Name Value="AUDelay"/>
        \\      <ComponentType Value="1635083896"/><ComponentSubType Value="1684368505"/><ComponentManufacturer Value="1634758764"/></AuPluginInfo></PluginDesc></AuPluginDevice>
        \\  </Devices></DeviceChain></DeviceChain></MidiTrack>
        \\<MidiTrack Id="21"><Name><EffectiveName Value="Sampler"/></Name>
        \\  <DeviceChain><DeviceChain><Devices><OriginalSimpler Id="0"/><Eq8 Id="1"><On><Manual Value="true"/></On></Eq8></Devices></DeviceChain></DeviceChain></MidiTrack>
        \\<MidiTrack Id="22"><Name><EffectiveName Value="Empty"/></Name></MidiTrack>
        \\<ReturnTrack Id="23"><Name><EffectiveName Value="A"/></Name></ReturnTrack>
        \\</Tracks></LiveSet></Ableton>
    ;
    const gpa = testing.allocator;
    var r = try importAlsBytes(gpa, testing.io, xml, "/nonexistent/Set.als", "unused-not-written.3daw", .{ .media = .locate_only });
    defer r.deinit(gpa);
    const p = &r.project;
    try testing.expectEqual(@as(usize, 5), p.tracks.items.len); // + the main track
    const lead = &p.tracks.items[0];
    try testing.expectEqual(core.project.TrackKind.midi, lead.kind);
    try testing.expectApproxEqAbs(linToDb(0.5), lead.gain_db, 1e-4);
    // the instrument in the slot (index 0, flagged), then MidiPitcher kept as a Live placeholder
    // (D100), then the bypassed AU effect
    try testing.expectEqual(@as(usize, 3), lead.devices.items.len);
    try testing.expect(lead.devices.items[0].instrument);
    try testing.expectEqual(core.project.PluginFormat.vst3, lead.devices.items[0].plugin.format);
    try testing.expectEqualStrings("SynthX", lead.devices.items[0].plugin.name.slice());
    try testing.expectEqualStrings("MidiPitcher", lead.devices.items[1].plugin.uid.slice());
    try testing.expectEqual(core.project.PluginFormat.live, lead.devices.items[1].plugin.format);
    try testing.expect(!lead.devices.items[2].instrument);
    try testing.expect(lead.devices.items[2].bypass);
    try testing.expectEqualStrings("aufx:dely:appl", lead.devices.items[2].plugin.uid.slice());
    // the send from a MIDI track now imports
    try testing.expectEqual(p.tracks.items[3].id, lead.sends[0].target);
    // loop 0..4 from beat 1, 6 beats long: pass 1 = beats 8..11 (content 1..4), pass 2 = 11..14 (0..3)
    const q = time.quarters(1);
    // + the deactivated clip at beat 20, imported muted
    try testing.expectEqual(@as(usize, 3), lead.midi_clips.items.len);
    try testing.expect(lead.midi_clips.items[2].mute);
    try testing.expectEqual(20 * q, lead.midi_clips.items[2].start);
    try testing.expect(!lead.midi_clips.items[0].mute);
    const c1 = lead.midi_clips.items[0];
    const c2 = lead.midi_clips.items[1];
    try testing.expectEqual(8 * q, c1.start);
    try testing.expectEqual(3 * q, c1.length);
    try testing.expectEqual(q, c1.offset);
    try testing.expectEqual(11 * q, c2.start);
    try testing.expectEqual(3 * q, c2.length);
    try testing.expectEqual(@as(core.Tick, 0), c2.offset);
    try testing.expectEqual(liveColor(5), c1.color);
    try testing.expectEqualStrings("riff", c2.name.slice());
    // D69: the passes are linked; the shared content holds the loop's notes 0 (C), 1.5 (G,
    // muted), 2 (C, half velocity); pass 1 plays 1.5 and 2, pass 2 all three
    try testing.expectEqual(c1.id, c1.link);
    try testing.expectEqual(c1.id, c2.link);
    try testing.expectEqual(@as(usize, 2), core.project.linkCount(p, c2.id));
    try testing.expectEqual(@as(usize, 3), lead.notes.items.len);
    for (lead.notes.items) |n| {
        try testing.expectEqual(c1.id, n.clip);
        if (n.key == 67) try testing.expect(n.mute) else try testing.expect(!n.mute);
        if (n.key == 60 and n.tick == 2 * q) {
            try testing.expectEqual(q, n.length);
            try testing.expectApproxEqAbs(@as(f32, 0.5), n.velocity, 1e-6);
        }
        if (n.tick == 0) try testing.expectEqual(@as(f32, 1), n.velocity);
    }
    // Simpler track: D100: a Simpler without samples stays a Live placeholder in the instrument
    // slot (one with samples becomes the 3DAW sampler, see als_rack tests), EQ Eight kept
    const smp = &p.tracks.items[1];
    try testing.expectEqual(core.project.TrackKind.midi, smp.kind);
    try testing.expectEqual(@as(usize, 2), smp.devices.items.len);
    try testing.expect(smp.devices.items[0].instrument);
    try testing.expectEqual(core.project.PluginFormat.live, smp.devices.items[0].plugin.format);
    try testing.expectEqualStrings("OriginalSimpler", smp.devices.items[0].plugin.uid.slice());
    try testing.expectEqual(core.project.DeviceKind.eq, smp.devices.items[1].kind);
    const c = r.report.counts;
    try testing.expectEqual(@as(usize, 3), c.midi_tracks);
    try testing.expectEqual(@as(usize, 2), c.arrangement_midi_clips);
    try testing.expectEqual(@as(usize, 3), c.midi_clips_created);
    try testing.expectEqual(@as(usize, 3), c.notes_imported);
    try testing.expectEqual(@as(usize, 1), c.linked_passes);
    try testing.expectEqual(@as(usize, 1), c.notes_disabled); // shared by both passes
    try testing.expectEqual(@as(usize, 1), c.notes_probability);
    try testing.expectEqual(@as(usize, 1), c.notes_velocity_deviation);
    try testing.expectEqual(@as(usize, 1), c.midi_expression_clips);
    try testing.expectEqual(@as(usize, 0), c.disabled_clips);
    try testing.expectEqual(@as(usize, 1), c.muted_midi_clips);
    try testing.expectEqual(@as(usize, 1), c.looped_clips);
    try testing.expectEqual(@as(usize, 1), c.instruments_imported);
    try testing.expectEqual(@as(usize, 2), c.plugins_imported);
    try testing.expectEqual(@as(usize, 1), c.builtin_instruments);
    try testing.expectEqual(@as(usize, 0), c.live_samplers);
    try testing.expectEqual(@as(usize, 1), c.midi_tracks_no_instrument);
    try testing.expectEqual(@as(usize, 1), c.sends_imported);
    var saw = false;
    for (r.report.lines) |l| saw = saw or std.mem.indexOf(u8, l, "3 MIDI tracks imported: 2 arrangement MIDI clips → 3 clips, 3 notes") != null;
    try testing.expect(saw);
}

test "bent warp markers import warped (M4 stretch) and are reported" {
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks><AudioTrack Id="1"><DeviceChain><MainSequencer><Sample><ArrangerAutomation><Events>
        \\<AudioClip Id="0" Time="0"><CurrentStart Value="0"/><CurrentEnd Value="2"/><Loop><LoopStart Value="0"/><LoopEnd Value="2"/></Loop>
        \\<IsWarped Value="true"/><SampleRef><FileRef><Path Value="/nope/x.wav"/></FileRef><DefaultDuration Value="1000"/><DefaultSampleRate Value="1000"/></SampleRef>
        \\<WarpMarkers><WarpMarker SecTime="0" BeatTime="0"/><WarpMarker SecTime="0.25" BeatTime="1"/><WarpMarker SecTime="1" BeatTime="2"/></WarpMarkers>
        \\</AudioClip></Events></ArrangerAutomation></Sample></MainSequencer></DeviceChain></AudioTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    var r = try importAlsBytes(testing.allocator, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only });
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r.report.counts.warp_beyond_straight);
    try testing.expectEqual(@as(usize, 1), r.report.counts.media_missing);
    try testing.expectEqual(time.quarters(2), r.project.tracks.items[0].clips.items[0].length);
    try testing.expect(r.project.tracks.items[0].clips.items[0].warp.on);
    try testing.expectEqual(@as(usize, 3), r.project.tracks.items[0].warp_markers.items.len);
}

test "D100: Live's 1/32-beat slope marker is moved along its line to the media end (no speed skew)" {
    // A straight warp at the set tempo as Live writes it: two markers 1/32 beat apart. Rounded
    // as is, 0.015625 s at 44.1 kHz = 689.0625 frames → 689, a 9e-5 speed error.
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks><AudioTrack Id="1"><DeviceChain><MainSequencer><Sample><ArrangerAutomation><Events>
        \\<AudioClip Id="0" Time="0"><CurrentStart Value="0"/><CurrentEnd Value="16"/><Loop><LoopStart Value="0"/><LoopEnd Value="16"/></Loop>
        \\<IsWarped Value="true"/><WarpMode Value="4"/><SampleRef><FileRef><Path Value="/nope/x.wav"/></FileRef><DefaultDuration Value="441000"/><DefaultSampleRate Value="44100"/></SampleRef>
        \\<WarpMarkers><WarpMarker SecTime="0" BeatTime="0"/><WarpMarker SecTime="0.015625" BeatTime="0.03125"/></WarpMarkers>
        \\</AudioClip></Events></ArrangerAutomation></Sample></MainSequencer></DeviceChain></AudioTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    var r = try importAlsBytes(testing.allocator, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only });
    defer r.deinit(testing.allocator);
    const wm = r.project.tracks.items[0].warp_markers.items;
    try testing.expectEqual(@as(usize, 2), wm.len);
    try testing.expectEqual(@as(i64, 0), wm[0].frame);
    try testing.expectEqual(@as(i64, 441_000), wm[1].frame); // 10 s of media
    try testing.expectEqual(time.quarters(20), wm[1].tick); // 2 beats per second, exactly
    try testing.expectEqual(@as(usize, 0), r.report.counts.warp_beyond_straight);
}

test "D100: compressed samples go through Options.decode into WAV media; without it they stay placeholders" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Set/Samples");
    try tmp.dir.writeFile(io, .{ .sub_path = "Set/Samples/bell.mp3", .data = "ID3\x04not really an mp3" });
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks><AudioTrack Id="1"><DeviceChain><MainSequencer><Sample><ArrangerAutomation><Events>
        \\<AudioClip Id="0" Time="0"><CurrentStart Value="0"/><CurrentEnd Value="1"/><Loop><LoopStart Value="0"/><LoopEnd Value="0.5"/></Loop>
        \\<IsWarped Value="false"/><SampleRef><FileRef><RelativePath Value="Samples/bell.mp3"/></FileRef><DefaultDuration Value="44100"/><DefaultSampleRate Value="44100"/></SampleRef>
        \\</AudioClip></Events></ArrangerAutomation></Sample></MainSequencer></DeviceChain></AudioTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "Set/Song.als", .data = xml });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const als = try std.fs.path.join(gpa, &.{ root, "Set/Song.als" });
    defer gpa.free(als);
    const Dec = struct {
        fn f(a: std.mem.Allocator, path: []const u8) anyerror![]u8 {
            if (!std.mem.endsWith(u8, path, "bell.mp3")) return error.Unexpected;
            var x: [44100]f32 = undefined;
            for (&x, 0..) |*v, i| v.* = @floatCast(0.25 * @sin(@as(f64, @floatFromInt(i)) * 0.05));
            return wav.write(a, &.{&x}, 44100, .f32);
        }
    };
    {
        const proj = try std.fs.path.join(gpa, &.{ root, "A.3daw" });
        defer gpa.free(proj);
        var r = try importAlsOpts(gpa, io, als, proj, .{ .decode = Dec.f });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.report.counts.media_decoded);
        try testing.expectEqual(@as(usize, 0), r.report.counts.media_unsupported);
        try testing.expectEqual(@as(usize, 0), r.report.missing.len);
        const m = r.project.media.items[0];
        try testing.expectEqual(@as(f64, 44100), m.sample_rate);
        try testing.expectEqual(@as(u64, 44100), m.frames);
        try testing.expect(std.mem.endsWith(u8, m.path.slice(), ".wav"));
        const pd = try tmp.dir.openDir(io, "A.3daw", .{});
        defer pd.close(io);
        var w = try wav.readFile(gpa, io, pd, m.path.slice());
        defer w.deinit(gpa);
        try testing.expectEqual(@as(usize, 44100), w.frames());
    }
    {
        const proj = try std.fs.path.join(gpa, &.{ root, "B.3daw" });
        defer gpa.free(proj);
        var r = try importAlsOpts(gpa, io, als, proj, .{});
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 0), r.report.counts.media_decoded);
        try testing.expectEqual(@as(usize, 1), r.report.counts.media_unsupported);
    }
}

test "D100: Live Volume and Pan automation import as track-gain / track-pan lanes" {
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks><AudioTrack Id="1"><DeviceChain><Mixer>
        \\<Volume><Manual Value="0.25"/><AutomationTarget Id="5"/></Volume><Pan><Manual Value="0"/><AutomationTarget Id="6"/></Pan></Mixer></DeviceChain>
        \\<AutomationEnvelopes><Envelopes>
        \\<AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="5"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="1"/><FloatEvent Id="2" Time="4" Value="0.5"/><FloatEvent Id="3" Time="8" Value="0.5"/><FloatEvent Id="4" Time="8" Value="1"/>
        \\</Events></Automation></AutomationEnvelope>
        \\<AutomationEnvelope Id="1"><EnvelopeTarget><PointeeId Value="6"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="0"/><FloatEvent Id="2" Time="2" Value="-1"/>
        \\</Events></Automation></AutomationEnvelope>
        \\<AutomationEnvelope Id="2"><EnvelopeTarget><PointeeId Value="99"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="0"/><FloatEvent Id="2" Time="2" Value="1"/>
        \\</Events></Automation></AutomationEnvelope>
        \\</Envelopes></AutomationEnvelopes></AudioTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    var r = try importAlsBytes(testing.allocator, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only });
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r.report.counts.automation_imported);
    try testing.expectEqual(@as(usize, 1), r.report.counts.automated_params); // target 99: not the mixer
    const t = &r.project.tracks.items[0];
    try testing.expectEqual(@as(usize, 2), t.auto_lanes.items.len);
    const P = core.project;
    try testing.expectEqual(P.params.track_gain, t.auto_lanes.items[0].addr.param);
    try testing.expectEqual(t.id, t.auto_lanes.items[0].addr.owner);
    try testing.expectEqual(P.params.track_pan, t.auto_lanes.items[1].addr.param);
    const pts = t.auto_points.items;
    try testing.expectEqual(@as(usize, 6), pts.len);
    // volume: 0 dB at the start, −6.02 dB at beat 4, the step at beat 8 kept in order
    try testing.expectEqual(@as(core.Tick, 0), pts[0].tick);
    try testing.expectApproxEqAbs(@as(f32, 60.0 / 66.0), pts[0].value, 1e-6);
    try testing.expectEqual(time.quarters(4), pts[1].tick);
    try testing.expectApproxEqAbs(@as(f32, (60.0 - 6.0206) / 66.0), pts[1].value, 1e-5);
    try testing.expectEqual(time.quarters(8), pts[2].tick);
    try testing.expectEqual(time.quarters(8) + 1, pts[3].tick);
    try testing.expectApproxEqAbs(@as(f32, 60.0 / 66.0), pts[3].value, 1e-6);
    // pan: centre, then hard left at beat 2
    try testing.expectApproxEqAbs(@as(f32, 0.5), pts[4].value, 1e-6);
    try testing.expectEqual(time.quarters(2), pts[5].tick);
    try testing.expectApproxEqAbs(@as(f32, 0), pts[5].value, 1e-6);
}

test "D130: plug-in parameter and on/off automation import as lanes of the plug-in's own parameters" {
    // VST3 + AU on a track, a VST2 loaded as its installed VST3 twin, an AU on Main. Live stores
    // each plug-in parameter's own id (`ParameterId`) and normalised values; on/off is BoolEvents.
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks><AudioTrack Id="1"><Name><EffectiveName Value="Fx"/></Name><DeviceChain><DeviceChain><Devices>
        \\<PluginDevice Id="0"><On><Manual Value="false"/><AutomationTarget Id="40"><LockEnvelope Value="0"/></AutomationTarget></On>
        \\  <PluginDesc><Vst3PluginInfo><Name Value="Shaper"/><DeviceType Value="2"/><Preset><Vst3Preset><Uid><Fields.0 Value="1"/><Fields.1 Value="2"/><Fields.2 Value="3"/><Fields.3 Value="4"/></Uid></Vst3Preset></Preset></Vst3PluginInfo></PluginDesc>
        \\  <ParameterList>
        \\    <PluginFloatParameter Id="0"><ParameterName Value="Cutoff"/><ParameterId Value="1982"/><ParameterValue><Manual Value="0.3"/><AutomationTarget Id="41"/><ModulationTarget Id="91"/></ParameterValue></PluginFloatParameter>
        \\    <PluginEnumParameter Id="1"><ParameterName Value="Mode"/><ParameterId Value="7"/><ParameterValue><Manual Value="1"/><AutomationTarget Id="42"/></ParameterValue></PluginEnumParameter>
        \\  </ParameterList></PluginDevice>
        \\<AuPluginDevice Id="1"><On><Manual Value="true"/><AutomationTarget Id="46"/></On><PluginDesc><AuPluginInfo><Name Value="Box"/>
        \\  <ComponentType Value="1635083896"/><ComponentSubType Value="1684368505"/><ComponentManufacturer Value="1634758764"/></AuPluginInfo></PluginDesc>
        \\  <ParameterList><PluginFloatParameter Id="0"><ParameterName Value="Mix"/><ParameterId Value="-2"/><ParameterValue><Manual Value="1"/><AutomationTarget Id="43"/></ParameterValue></PluginFloatParameter></ParameterList></AuPluginDevice>
        \\<PluginDevice Id="2"><On><Manual Value="true"/><AutomationTarget Id="45"/></On><PluginDesc><VstPluginInfo><PlugName Value="Twin"/><Preset><VstPreset/></Preset></VstPluginInfo></PluginDesc>
        \\  <ParameterList><PluginFloatParameter Id="0"><ParameterName Value="Width"/><ParameterId Value="3"/><ParameterValue><Manual Value="1"/><AutomationTarget Id="44"/></ParameterValue></PluginFloatParameter></ParameterList></PluginDevice>
        \\</Devices></DeviceChain></DeviceChain>
        \\<AutomationEnvelopes><Envelopes>
        \\<AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="40"/></EnvelopeTarget><Automation><Events>
        \\<BoolEvent Id="1" Time="-63072000" Value="false"/><BoolEvent Id="2" Time="4" Value="true"/><BoolEvent Id="3" Time="8" Value="false"/></Events></Automation></AutomationEnvelope>
        \\<AutomationEnvelope Id="1"><EnvelopeTarget><PointeeId Value="41"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="0.5"/><FloatEvent Id="2" Time="0" Value="0.2"/><FloatEvent Id="3" Time="4" Value="0.9" CurveControl1X="0.3" CurveControl1Y="0.5" CurveControl2X="0.6" CurveControl2Y="1"/></Events></Automation></AutomationEnvelope>
        \\<AutomationEnvelope Id="2"><EnvelopeTarget><PointeeId Value="43"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="1"/><FloatEvent Id="2" Time="2" Value="0.25"/><FloatEvent Id="3" Time="2" Value="0.75"/></Events></Automation></AutomationEnvelope>
        \\<AutomationEnvelope Id="3"><EnvelopeTarget><PointeeId Value="44"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="0"/><FloatEvent Id="2" Time="1" Value="1"/></Events></Automation></AutomationEnvelope>
        \\<AutomationEnvelope Id="4"><EnvelopeTarget><PointeeId Value="45"/></EnvelopeTarget><Automation><Events>
        \\<BoolEvent Id="1" Time="-63072000" Value="true"/><BoolEvent Id="2" Time="16" Value="false"/></Events></Automation></AutomationEnvelope>
        \\</Envelopes></AutomationEnvelopes></AudioTrack></Tracks>
        \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/><AutomationTarget Id="77"/></Tempo></Mixer>
        \\<DeviceChain><Devices><AuPluginDevice Id="3"><On><Manual Value="true"/><AutomationTarget Id="51"/></On><PluginDesc><AuPluginInfo><Name Value="Lim"/>
        \\  <ComponentType Value="1635083896"/><ComponentSubType Value="1819112562"/><ComponentManufacturer Value="1634758764"/></AuPluginInfo></PluginDesc>
        \\  <ParameterList><PluginFloatParameter Id="0"><ParameterName Value="Ceiling"/><ParameterId Value="0"/><ParameterValue><Manual Value="0.5"/><AutomationTarget Id="50"/></ParameterValue></PluginFloatParameter></ParameterList></AuPluginDevice>
        \\</Devices></DeviceChain></DeviceChain>
        \\<AutomationEnvelopes><Envelopes><AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="50"/></EnvelopeTarget><Automation><Events>
        \\<FloatEvent Id="1" Time="-63072000" Value="0.5"/><FloatEvent Id="2" Time="8" Value="0.1"/></Events></Automation></AutomationEnvelope></Envelopes></AutomationEnvelopes>
        \\</MainTrack></LiveSet></Ableton>
    ;
    const twin = [_]Installed{.{ .format = .vst3, .uid = "0000000A0000000B0000000C0000000D", .name = "Twin" }};
    var r = try importAlsBytes(testing.allocator, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only, .installed = &twin });
    defer r.deinit(testing.allocator);
    const c = r.report.counts;
    try testing.expectEqual(@as(usize, 3), c.plugin_automation_imported); // Cutoff, Mix, Main's Ceiling
    try testing.expectEqual(@as(usize, 2), c.plugin_on_automation); // Shaper, Twin
    try testing.expectEqual(@as(usize, 1), c.plugin_automation_unmapped); // Twin's Width (a VST2 index)
    try testing.expectEqual(@as(usize, 0), c.automated_params); // every envelope accounted for
    const P = core.project;
    const t = &r.project.tracks.items[0];
    try testing.expectEqual(@as(usize, 3), t.devices.items.len);
    const sh = &t.devices.items[0];
    const box = &t.devices.items[1];
    const tw = &t.devices.items[2];
    // switched off in Live but its on/off is automated: the lane decides, the device is not bypassed
    try testing.expect(!sh.bypass);
    try testing.expectEqual(P.PluginFormat.vst3, tw.plugin.format);
    const Lane = struct {
        fn points(tr: *const core.Track, owner: core.Id, param: u32, out: *[8]P.AutoPoint) ![]P.AutoPoint {
            var lane: ?core.Id = null;
            for (tr.auto_lanes.items) |l| if (l.addr.owner == owner and l.addr.param == param) {
                lane = l.id;
            };
            const id = lane orelse return error.NoLane;
            var n: usize = 0;
            for (tr.auto_points.items) |p| if (p.lane == id) {
                out[n] = p;
                n += 1;
            };
            return out[0..n];
        }
    };
    var buf: [8]P.AutoPoint = undefined;
    // on/off: off, on at beat 4, off at beat 8, held as steps (a point one tick before each change)
    const on = try Lane.points(t, sh.id, P.params.device_on, &buf);
    try testing.expectEqual(@as(usize, 5), on.len);
    const want_on = [_]struct { core.Tick, f32 }{ .{ 0, 0 }, .{ time.quarters(4) - 1, 0 }, .{ time.quarters(4), 1 }, .{ time.quarters(8) - 1, 1 }, .{ time.quarters(8), 0 } };
    for (on, want_on) |p, w| {
        try testing.expectEqual(w[0], p.tick);
        try testing.expectEqual(w[1], p.value);
    }
    // the parameter's own id (1982), Live's normalised values as they are
    const cut = try Lane.points(t, sh.id, 1982, &buf);
    // D100: the default event (0.5) never plays when a breakpoint sits at beat 0: dropped
    try testing.expectEqual(@as(usize, 2), cut.len);
    try testing.expectEqual(@as(core.Tick, 0), cut[0].tick);
    try testing.expectApproxEqAbs(@as(f32, 0.2), cut[0].value, 1e-6);
    try testing.expectEqual(time.quarters(4), cut[1].tick);
    try testing.expectApproxEqAbs(@as(f32, 0.9), cut[1].value, 1e-6);
    try testing.expectError(error.NoLane, Lane.points(t, sh.id, 7, &buf)); // Mode: not automated
    // AU: the id as Live writes it (signed) keeps its bits; a step at beat 2 stays in order
    const mix = try Lane.points(t, box.id, 0xFFFF_FFFE, &buf);
    try testing.expectEqual(@as(usize, 3), mix.len);
    try testing.expectEqual(time.quarters(2), mix[1].tick);
    try testing.expectEqual(time.quarters(2) + 1, mix[2].tick);
    try testing.expectEqual(@as(f32, 0.75), mix[2].value);
    try testing.expectError(error.NoLane, Lane.points(t, box.id, P.params.device_on, &buf)); // 46: no envelope
    // the VST2 twin: on/off kept, its parameter envelope not (VST2 index ≠ the VST3's ParamID)
    try testing.expectEqual(@as(usize, 3), (try Lane.points(t, tw.id, P.params.device_on, &buf)).len);
    try testing.expectError(error.NoLane, Lane.points(t, tw.id, 3, &buf));
    // Main: its plug-in's envelope too
    const main = for (r.project.tracks.items) |*x| {
        if (x.role == .main) break x;
    } else return error.NoMain;
    try testing.expectEqual(@as(usize, 1), main.devices.items.len);
    const ceil = try Lane.points(main, main.devices.items[0].id, 0, &buf);
    try testing.expectEqual(@as(usize, 2), ceil.len);
    try testing.expectApproxEqAbs(@as(f32, 0.1), ceil[1].value, 1e-6);
    var saw = false;
    for (r.report.lines) |l| saw = saw or std.mem.indexOf(u8, l, "2 plug-in on/off automations imported") != null;
    try testing.expect(saw);
}

test "D69: Live take lanes import as playlists with their clips; unfolded lanes are shown" {
    const clip =
        \\<AudioClip Id="0" Time="{s}"><CurrentStart Value="0"/><CurrentEnd Value="2"/><Loop><LoopStart Value="0"/><LoopEnd Value="2"/></Loop>
        \\<IsWarped Value="false"/><SampleRef><FileRef><Path Value="/nope/x.wav"/></FileRef><DefaultDuration Value="48000"/><DefaultSampleRate Value="48000"/></SampleRef></AudioClip>
    ;
    const xml = "<Ableton Creator=\"t\"><LiveSet><Tracks><AudioTrack Id=\"1\"><DeviceChain><MainSequencer><Sample><ArrangerAutomation><Events>" ++
        std.fmt.comptimePrint(clip, .{"0"}) ++ "</Events></ArrangerAutomation></Sample></MainSequencer></DeviceChain>" ++
        "<TakeLanes><TakeLanes><TakeLane Id=\"0\"><Name Value=\"Take 1\"/><ClipAutomation><Events>" ++ std.fmt.comptimePrint(clip, .{"0"}) ++ std.fmt.comptimePrint(clip, .{"4"}) ++
        "</Events></ClipAutomation></TakeLane><TakeLane Id=\"1\"><Name Value=\"Take 2\"/><ClipAutomation><Events>" ++ std.fmt.comptimePrint(clip, .{"8"}) ++
        "</Events></ClipAutomation></TakeLane></TakeLanes><AreTakeLanesFolded Value=\"false\"/></TakeLanes></AudioTrack></Tracks>" ++
        "<MainTrack><DeviceChain><Mixer><Tempo><Manual Value=\"120\"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>";
    var r = try importAlsBytes(testing.allocator, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only });
    defer r.deinit(testing.allocator);
    const c = r.report.counts;
    try testing.expectEqual(@as(usize, 2), c.take_lanes);
    try testing.expectEqual(@as(usize, 3), c.take_lane_clips);
    try testing.expectEqual(@as(usize, 3), c.take_lane_clips_created);
    try testing.expectEqual(@as(usize, 1), c.arrangement_audio_clips);
    const t = &r.project.tracks.items[0];
    try testing.expect(t.show_lanes);
    try testing.expectEqual(@as(usize, 2), t.playlists.items.len);
    try testing.expectEqualStrings("Take 1", t.playlists.items[0].name.slice());
    try testing.expectEqualStrings("Take 2", t.playlists.items[1].name.slice());
    try testing.expectEqual(@as(usize, 4), t.clips.items.len);
    try testing.expectEqual(core.project.none, t.clips.items[0].lane);
    try testing.expectEqual(t.playlists.items[0].id, t.clips.items[1].lane);
    try testing.expectEqual(t.playlists.items[0].id, t.clips.items[2].lane);
    try testing.expectEqual(time.quarters(4), t.clips.items[2].start);
    try testing.expectEqual(t.playlists.items[1].id, t.clips.items[3].lane);
    var saw = false;
    for (r.report.lines) |l| saw = saw or std.mem.indexOf(u8, l, "2 take lanes imported as playlists") != null;
    try testing.expect(saw);
}

test "garbage is rejected" {
    try testing.expectError(error.BadXml, importAlsBytes(testing.allocator, testing.io, "<Ableton><LiveSet>", "x.als", "x.3daw", .{}));
    try testing.expectError(error.NotAbletonSet, importAlsBytes(testing.allocator, testing.io, "<html></html>", "x.als", "x.3daw", .{}));
    try testing.expectError(error.BadGzip, importAlsBytes(testing.allocator, testing.io, "\x1f\x8b\x08garbage", "x.als", "x.3daw", .{}));
}

test "opt-in sweep: every .als listed in $TDAW_ALS_SWEEP imports (locate_only), plug-in states decode" {
    // TDAW_ALS_SWEEP = a text file with one absolute .als path per line (e.g. from `find -L`).
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const list_path = std.mem.span(std.c.getenv("TDAW_ALS_SWEEP") orelse return error.SkipZigTest);
    const list = try Io.Dir.cwd().readFileAlloc(io, list_path, gpa, .limited(16 << 20));
    defer gpa.free(list);
    var sets: usize = 0;
    var failed: usize = 0;
    var total: Counts = .{};
    var skipped: std.StringArrayHashMapUnmanaged(usize) = .empty;
    defer {
        for (skipped.keys()) |k| gpa.free(k);
        skipped.deinit(gpa);
    }
    var it = std.mem.tokenizeScalar(u8, list, '\n');
    while (it.next()) |p| {
        var r = importAlsOpts(gpa, io, p, "/nonexistent", .{ .media = .locate_only }) catch |err| {
            std.debug.print("  FAIL {s}: {t}\n", .{ p, err });
            failed += 1;
            continue;
        };
        defer r.deinit(gpa);
        sets += 1;
        const c = r.report.counts;
        total.plugin_states += c.plugin_states;
        total.plugin_state_errors += c.plugin_state_errors;
        total.vst2_plugins += c.vst2_plugins;
        inline for (.{ "take_lanes", "take_lane_clips", "take_lane_clips_created", "linked_passes", "group_tracks", "return_tracks", "groups_imported", "returns_imported", "grouped_tracks", "active_sends", "sends_imported", "eq8_imported", "utility_imported", "builtins_skipped", "bus_plugins", "devices", "audio_tracks", "midi_tracks", "arrangement_midi_clips", "midi_clips_created", "notes_imported", "notes_disabled", "notes_probability", "notes_velocity_deviation", "midi_expression_clips", "instruments_imported", "instrument_states", "builtin_instruments", "midi_tracks_no_instrument", "plugins_imported", "looped_clips", "session_clips" }) |f| @field(total, f) += @field(c, f);
        for (r.report.skipped_builtins) |e| {
            const gop = try skipped.getOrPut(gpa, e[0]);
            if (!gop.found_existing) {
                gop.key_ptr.* = try gpa.dupe(u8, e[0]);
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* += e[1];
        }
        // M4 stretch
        total.arrangement_audio_clips += c.arrangement_audio_clips;
        total.clips_created += c.clips_created;
        total.warped_clips += c.warped_clips;
        total.warp_beyond_straight += c.warp_beyond_straight;
        total.warp_markers += c.warp_markers;
        total.pitched_clips += c.pitched_clips;
        total.pitched_unwarped += c.pitched_unwarped;
        for (&total.warp_modes, c.warp_modes) |*x, y| x.* += y;
        // every warped core clip has ≥ 2 strictly increasing markers
        for (r.project.tracks.items) |*t| for (t.clips.items) |*cl| if (cl.warp.on) {
            const ms = try core.project.contentMarkers(gpa, &r.project, cl);
            defer gpa.free(ms);
            try std.testing.expect(ms.len >= 2);
            for (ms[0 .. ms.len - 1], ms[1..]) |a, b| try std.testing.expect(a.tick < b.tick and a.frame < b.frame);
        };
        if (c.plugin_state_errors > 0) std.debug.print("  state errors in {s}: {d}\n", .{ p, c.plugin_state_errors });
    }
    std.debug.print("  sweep: {d} sets ({d} failed), {d} plug-ins, {d} with state, {d} state errors, {d} VST2 skipped\n", .{ sets, failed, total.plugins_imported, total.plugin_states, total.plugin_state_errors, total.vst2_plugins });
    std.debug.print("  warp: {d} arrangement audio clips, {d} warped ({d} bent), {d} core clips, {d} markers; modes beats/tones/texture/re-pitch/complex/pro = {any}; pitched {d} ({d} unwarped, pitch dropped)\n", .{ total.arrangement_audio_clips, total.warped_clips, total.warp_beyond_straight, total.clips_created, total.warp_markers, total.warp_modes, total.pitched_clips, total.pitched_unwarped });
    const T = total;
    std.debug.print("  M4: {d} audio + {d} MIDI tracks; groups {d}/{d} imported holding {d} tracks; returns {d}/{d}; sends {d} of {d} active; plug-ins on groups/returns {d}\n", .{ T.audio_tracks, T.midi_tracks, T.groups_imported, T.group_tracks, T.grouped_tracks, T.returns_imported, T.return_tracks, T.sends_imported, T.active_sends, T.bus_plugins });
    std.debug.print("  M5 MIDI: {d} MIDI tracks; {d} arrangement MIDI clips → {d} clips, {d} notes ({d} muted, {d} with chance < 100 %, {d} with velocity range); {d} clips with MPE envelopes; instruments {d} ({d} with state), {d} Live instruments, {d} tracks without; {d} session clips skipped\n", .{ T.midi_tracks, T.arrangement_midi_clips, T.midi_clips_created, T.notes_imported, T.notes_disabled, T.notes_probability, T.notes_velocity_deviation, T.midi_expression_clips, T.instruments_imported, T.instrument_states, T.builtin_instruments, T.midi_tracks_no_instrument, T.session_clips });
    std.debug.print("  D69: {d} take lanes → playlists; {d} take-lane clips in the sets → {d} core clips on lanes; {d} loop passes linked; {d} looped clips\n", .{ T.take_lanes, T.take_lane_clips, T.take_lane_clips_created, T.linked_passes, T.looped_clips });
    std.debug.print("  M4 devices: {d} in chains; EQ Eight {d}, Utility {d} mapped; {d} built-ins skipped:\n", .{ T.devices, T.eq8_imported, T.utility_imported, T.builtins_skipped });
    const Ctx = struct {
        vals: []const usize,
        pub fn lessThan(c: @This(), a: usize, b: usize) bool {
            return c.vals[a] > c.vals[b];
        }
    };
    skipped.sort(Ctx{ .vals = skipped.values() });
    for (skipped.keys()[0..@min(25, skipped.count())], skipped.values()[0..@min(25, skipped.count())]) |k, v| std.debug.print("    {s} ×{d}\n", .{ k, v });
    try std.testing.expectEqual(@as(usize, 0), total.plugin_state_errors);
}

// arm64 macOS: `stat` is the 64-bit-inode variant (x86_64 would need `stat$INODE64`).
extern "c" fn stat(path: [*:0]const u8, buf: *std.c.Stat) c_int;
const c_stat = stat;

/// macOS marks File Provider placeholders whose bytes are not on disk with SF_DATALESS.
fn isDataless(path: []const u8) bool {
    if (builtin.os.tag != .macos or !builtin.link_libc) return false;
    var zb: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= zb.len) return false;
    @memcpy(zb[0..path.len], path);
    zb[path.len] = 0;
    var st: std.c.Stat = undefined;
    if (c_stat(zb[0..path.len :0], &st) != 0) return false;
    const SF_DATALESS: u32 = 0x40000000;
    return st.flags & SF_DATALESS != 0;
}

/// D100 automation test set: EQ Eight (band 2 gain, band 0 on switch), Glue (threshold, its On
/// switch), Utility (gain) under an automated fader, Corpus (no 3DAW counterpart).
pub const test_device_automation_set =
    \\<Ableton Creator="t"><LiveSet><Tracks><AudioTrack Id="1"><Name><EffectiveName Value="A"/></Name><DeviceChain><Mixer>
    \\<Volume><Manual Value="1"/><AutomationTarget Id="5"/></Volume><Pan><Manual Value="0"/><AutomationTarget Id="6"/></Pan></Mixer>
    \\<DeviceChain><Devices>
    \\<Eq8 Id="0"><On><Manual Value="true"/><AutomationTarget Id="100"/></On><Scale><Manual Value="0.5"/><AutomationTarget Id="101"/></Scale>
    \\<Bands.0><ParameterA><IsOn><Manual Value="true"/><AutomationTarget Id="110"/></IsOn><Mode><Manual Value="3"/><AutomationTarget Id="111"/></Mode><Freq><Manual Value="200"/><AutomationTarget Id="112"/></Freq><Gain><Manual Value="0"/><AutomationTarget Id="113"/></Gain><Q><Manual Value="1"/><AutomationTarget Id="114"/></Q></ParameterA></Bands.0>
    \\<Bands.2><ParameterA><IsOn><Manual Value="true"/><AutomationTarget Id="130"/></IsOn><Mode><Manual Value="3"/><AutomationTarget Id="131"/></Mode><Freq><Manual Value="1000"/><AutomationTarget Id="132"/></Freq><Gain><Manual Value="0"/><AutomationTarget Id="133"/></Gain><Q><Manual Value="1"/><AutomationTarget Id="134"/></Q></ParameterA></Bands.2></Eq8>
    \\<GlueCompressor Id="1"><On><Manual Value="true"/><AutomationTarget Id="200"/></On><Threshold><Manual Value="-10"/><AutomationTarget Id="201"/></Threshold><Ratio><Manual Value="1"/><AutomationTarget Id="202"/></Ratio></GlueCompressor>
    \\<StereoGain Id="2"><On><Manual Value="true"/><AutomationTarget Id="300"/></On><Gain><Manual Value="0.5"/><AutomationTarget Id="301"/></Gain><Balance><Manual Value="0"/><AutomationTarget Id="302"/></Balance></StereoGain>
    \\<Corpus Id="3"><On><Manual Value="true"/><AutomationTarget Id="400"/></On><Decay><Manual Value="0.75"/><AutomationTarget Id="401"/></Decay></Corpus>
    \\</Devices></DeviceChain></DeviceChain>
    \\<AutomationEnvelopes><Envelopes>
    \\<AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="133"/></EnvelopeTarget><Automation><Events><FloatEvent Id="1" Time="-63072000" Value="0"/><FloatEvent Id="2" Time="4" Value="12"/><FloatEvent Id="3" Time="8" Value="-6"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="1"><EnvelopeTarget><PointeeId Value="110"/></EnvelopeTarget><Automation><Events><BoolEvent Id="1" Time="-63072000" Value="true"/><BoolEvent Id="2" Time="2" Value="false"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="2"><EnvelopeTarget><PointeeId Value="201"/></EnvelopeTarget><Automation><Events><FloatEvent Id="1" Time="-63072000" Value="-10"/><FloatEvent Id="2" Time="4" Value="-20"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="3"><EnvelopeTarget><PointeeId Value="200"/></EnvelopeTarget><Automation><Events><BoolEvent Id="1" Time="-63072000" Value="true"/><BoolEvent Id="2" Time="4" Value="false"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="4"><EnvelopeTarget><PointeeId Value="5"/></EnvelopeTarget><Automation><Events><FloatEvent Id="1" Time="-63072000" Value="1"/><FloatEvent Id="2" Time="4" Value="0.5"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="5"><EnvelopeTarget><PointeeId Value="301"/></EnvelopeTarget><Automation><Events><FloatEvent Id="1" Time="-63072000" Value="0.5"/><FloatEvent Id="2" Time="2" Value="1"/></Events></Automation></AutomationEnvelope>
    \\<AutomationEnvelope Id="6"><EnvelopeTarget><PointeeId Value="401"/></EnvelopeTarget><Automation><Events><FloatEvent Id="1" Time="-63072000" Value="0.75"/><FloatEvent Id="2" Time="4" Value="0.25"/></Events></Automation></AutomationEnvelope>
    \\</Envelopes></AutomationEnvelopes></AudioTrack></Tracks>
    \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
;

test "clip fades: a crossfaded join becomes a cut, a fade next to a gap or a plain join stays" {
    var rep: Report = .{ .arena = .init(testing.allocator) };
    defer rep.deinit();
    var b: Builder = undefined;
    b.report = &rep;
    var clips = [_]ClipX{
        .{ .time = 0, .cur_start = 0, .cur_end = 4, .fade_in = 1, .fade_out = 2 },
        .{ .time = 4, .cur_start = 4, .cur_end = 8, .xfade_in = true, .fade_out = 3 },
        .{ .time = 8, .cur_start = 8, .cur_end = 12, .fade_in = 0.5 },
        .{ .time = 20, .cur_start = 20, .cur_end = 24, .fade_out = 4 },
    };
    b.crossfadesToCuts(&clips);
    try testing.expectEqual(@as(usize, 1), rep.counts.clip_crossfades);
    const want = [_][2]f64{ .{ 1, 0 }, .{ 0, 3 }, .{ 0.5, 0 }, .{ 0, 4 } };
    for (want, clips) |w, c| try testing.expectEqual(w, [2]f64{ c.fade_in, c.fade_out });
}

test "D100: device-parameter automation: EQ Eight / Glue lanes, Utility folded into the fader lane, placeholders keep theirs" {
    const gpa = testing.allocator;
    const P = core.project;
    const F = P.fx;
    var r = try importAlsBytes(gpa, testing.io, test_device_automation_set, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only, .keep_states = true });
    defer r.deinit(gpa);
    const c = r.report.counts;
    try testing.expectEqual(@as(usize, 3), c.device_automation_imported); // EQ gain, EQ on, Glue threshold
    try testing.expectEqual(@as(usize, 1), c.device_automation_dropped); // Glue's On switch
    try testing.expectEqual(@as(usize, 1), c.device_automation_kept); // Corpus Decay
    try testing.expectEqual(@as(usize, 2), c.automation_imported); // Volume + Utility Gain, one lane
    try testing.expectEqual(@as(usize, 0), c.automated_params);
    const t = &r.project.tracks.items[0];
    const eq = t.devices.items[0];
    const comp = t.devices.items[1];
    try testing.expectEqual(P.DeviceKind.eq, eq.kind);
    try testing.expectEqual(P.DeviceKind.compressor, comp.kind);
    const Lane = struct {
        fn pts(tr: *const P.Track, addr: P.ParamAddr) []const P.AutoPoint {
            for (tr.auto_lanes.items) |l| if (l.addr.eql(addr)) {
                var lo: usize = tr.auto_points.items.len;
                var hi: usize = 0;
                for (tr.auto_points.items, 0..) |p, i| if (p.lane == l.id) {
                    lo = @min(lo, i);
                    hi = i + 1;
                };
                return tr.auto_points.items[lo..hi];
            };
            return &.{};
        }
    };
    // EQ band 2 gain: × Scale 0.5 → 0, +6, −3 dB, normalised as the engine reads it (−30…+30)
    const g = Lane.pts(t, .{ .owner = eq.id, .param = P.params.eq(2, P.params.eq_gain) });
    try testing.expectEqual(@as(usize, 3), g.len);
    try testing.expectApproxEqAbs(@as(f32, 0.5), g[0].value, 1e-6);
    try testing.expectEqual(time.quarters(4), g[1].tick);
    try testing.expectApproxEqAbs(@as(f32, 36.0 / 60.0), g[1].value, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 27.0 / 60.0), g[2].value, 1e-6);
    const on = Lane.pts(t, .{ .owner = eq.id, .param = P.params.eq(0, P.params.eq_on) });
    try testing.expectEqual(@as(usize, 2), on.len);
    try testing.expectEqual(@as(f32, 0), on[1].value);
    // Glue threshold through the calibrated offset, normalised over 3DAW's −60…0 dB
    const th = Lane.pts(t, .{ .owner = comp.id, .param = F.comp.threshold });
    try testing.expectEqual(@as(usize, 2), th.len);
    try testing.expectApproxEqAbs(@as(f32, @floatCast((60.0 - 20.0 + plug.builtin.glue.thr_offset) / 60.0)), th[1].value, 1e-6);
    // fader 0 dB → −6 dB at beat 4, Utility −6 dB → 0 dB at beat 2: one gain lane of the sum
    const fg = Lane.pts(t, .{ .owner = t.id, .param = P.params.track_gain });
    try testing.expectEqual(@as(usize, 3), fg.len);
    const db = struct {
        fn f(v: f32) f32 {
            return -60 + 66 * v;
        }
    }.f;
    try testing.expectApproxEqAbs(@as(f32, -6.0206), db(fg[0].value), 1e-3);
    try testing.expectEqual(time.quarters(2), fg[1].tick);
    try testing.expectApproxEqAbs(@as(f32, -3.0980), db(fg[1].value), 1e-3); // fader 0.7 (linear, from the default event at −1) + 0 dB
    try testing.expectApproxEqAbs(@as(f32, -6.0206), db(fg[2].value), 1e-3);
    // Corpus: a placeholder whose state carries its envelope, nothing else
    const corpus = t.devices.items[2];
    try testing.expectEqual(P.PluginFormat.live, corpus.plugin.format);
    var state: []const u8 = "";
    for (r.report.states) |s| if (std.mem.eql(u8, s.path, corpus.plugin.state_path.slice())) {
        state = s.bytes;
    };
    try testing.expect(std.mem.indexOf(u8, state, live_envelopes_mark) != null);
    try testing.expect(std.mem.indexOf(u8, state, "<PointeeId Value=\"401\"/>") != null);
    try testing.expect(std.mem.indexOf(u8, state, "<PointeeId Value=\"133\"/>") == null);
}

test "D100: a Glue keyed from another track's Post FX imports as a sidechained compressor" {
    const gpa = testing.allocator;
    const xml =
        \\<Ableton Creator="t"><LiveSet><Tracks>
        \\<AudioTrack Id="15"><Name><EffectiveName Value="Bed"/></Name><DeviceChain><Mixer><Volume><Manual Value="1"/></Volume></Mixer><DeviceChain><Devices>
        \\<GlueCompressor Id="0"><On><Manual Value="true"/></On><Threshold><Manual Value="-17"/></Threshold>
        \\<SideChain><OnOff><Manual Value="true"/></OnOff><RoutedInput><Routable><Target Value="AudioIn/Track.22/PostFxOut"/></Routable><Volume><Manual Value="1"/></Volume></RoutedInput><DryWet><Manual Value="1"/></DryWet></SideChain></GlueCompressor>
        \\<Compressor2 Id="1"><On><Manual Value="true"/></On><SideChain><OnOff><Manual Value="true"/></OnOff><RoutedInput><Routable><Target Value="AudioIn/External/S0"/></Routable></RoutedInput></SideChain></Compressor2>
        \\</Devices></DeviceChain></DeviceChain></AudioTrack>
        \\<AudioTrack Id="22"><Name><EffectiveName Value="Vocal"/></Name><DeviceChain><Mixer><Volume><Manual Value="1"/></Volume></Mixer></DeviceChain></AudioTrack>
        \\</Tracks><MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
    ;
    var r = try importAlsBytes(gpa, testing.io, xml, "/nope/t.als", "/nope/t.3daw", .{ .media = .locate_only });
    defer r.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), r.report.counts.sidechains_imported);
    try testing.expectEqual(@as(usize, 1), r.report.counts.sidechains_dropped);
    const bed = &r.project.tracks.items[0];
    try testing.expectEqual(r.project.tracks.items[1].id, bed.devices.items[0].sidechain);
    try testing.expectEqual(core.project.none, bed.devices.items[1].sidechain);
}
