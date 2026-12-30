//! ⌘K provider (D32): actions, devices, tracks and library sounds for `ui.PaletteProvider`, and
//! what running or dropping an item does (`run`). Sections come in display order.
//!
//! Actions that need a path or a number take it from the typed text: "open ~/Music/Song.3daw",
//! "als ~/Sets/x.als", "import ~/kick.wav", "save as /tmp/New.3daw", "render /tmp/mix.wav",
//! "tempo 128". Everything else is a fixed list filtered by the words typed.
const std = @import("std");
const core = @import("core");
const mcp = @import("mcp");
const ui = @import("ui");
const App = @import("app.zig").App;
const SoundCtl = @import("sounds_ctl.zig").SoundCtl;

pub const Action = enum(u32) {
    play,
    stop,
    record,
    toggle_loop,
    // Live workflow gaps (docs/live-gaps.md)
    punch_in,
    punch_out,
    tap_tempo,
    capture_midi,
    undo,
    redo,
    add_track,
    remove_track,
    mute_track,
    solo_track,
    arm_track,
    add_lane,
    save,
    new_project,
    render,
    reveal_logs,
    auto_record,
    // with an argument from the text
    open_path,
    open_als,
    /// D71: write the project as an Ableton Live set.
    export_als,
    export_dawproject,
    open_dawproject,
    /// A55: AAF exchange (Pro Tools and other editors).
    open_aaf,
    export_aaf,
    export_aaf_linked,
    import_audio,
    save_as,
    render_to,
    set_tempo,
    // M4 MIDI
    add_midi_track,
    add_midi_clip,
    open_piano_roll,
    next_scale,
    next_chord,
    toggle_mpe,
    set_scale,
    // M5 MIDI (with a path argument)
    import_midi,
    export_midi,
    export_midi_clip,
    quantize_notes,
    quantize_notes_half,
    legato_notes,
    duplicate_notes,
    select_all_notes,
    // MIDI depth (docs/ux/midi-depth.md)
    humanize_notes,
    glue_notes,
    split_notes,
    strum_notes,
    arpeggiate_notes,
    quantize_swing,
    fold_rows,
    next_lane,
    step_seq,
    set_lane,
    // native instruments (docs/instruments.md)
    add_sampler,
    add_drum_rack,
    add_specimen,
    add_station,
    load_inst_preset,
    set_midi_input,
    set_midi_channel,
    // D77
    toggle_look,
    // D164 round 2: the Specimen's looks and Athanor's journeys
    specimen_classic,
    specimen_observatory,
    specimen_greenhouse,
    specimen_athanor,
    specimen_scene,
    specimen_counter,
    specimen_cycle,
    // D103: the Collab dialog's two actions
    share_project,
    join_project,
    // ---- Linked clips + playlists (D69)
    make_clip_unique,
    duplicate_clip_linked,
    duplicate_clip_copy,
    toggle_take_lanes,
    new_playlist,
    duplicate_playlist,
    // ---- docs/export.md: rendering workflows
    export_mixdown,
    export_stems,
    freeze_track,
    unfreeze_track,
    flatten_track,
    bounce_track,
    bounce_clip,
    cancel_job,
    // ---- R27 H3: the History panel
    show_history,
    history_back,
    history_fwd,
    save_copy,

    pub fn title(a: Action) []const u8 {
        return switch (a) {
            .play => "Play",
            .stop => "Stop",
            .record => "Record",
            .toggle_loop => "Loop on/off",
            .punch_in => "Punch-In on/off (the loop brace is the punch range)",
            .punch_out => "Punch-Out on/off",
            .tap_tempo => "Tap Tempo",
            .capture_midi => "Capture MIDI (what you just played becomes a clip)",
            .undo => "Undo",
            .redo => "Redo",
            .add_track => "New track",
            .remove_track => "Delete selected track",
            .mute_track => "Mute selected track",
            .solo_track => "Solo selected track",
            .arm_track => "Arm selected track",
            .add_lane => "Add shaper lane to selected track",
            .save => "Save project",
            .new_project => "New project",
            .render => "Render song to render.wav",
            .export_mixdown => "Export mixdown",
            .export_stems => "Export stems",
            .freeze_track => "Freeze selected track",
            .unfreeze_track => "Unfreeze selected track",
            .flatten_track => "Flatten selected track (frozen audio for good)",
            .bounce_track => "Bounce selected track in place",
            .bounce_clip => "Bounce selected clip in place",
            .cancel_job => "Cancel the running render / export",
            .show_history => "History (timeline of every step, branches, versions)",
            .history_back => "History: previous state in time (across branches)",
            .history_fwd => "History: next state in time (across branches)",
            .save_copy => "Save a copy (a branch in this project's history)",
            .reveal_logs => "Reveal logs in Finder",
            .auto_record => "Automation record on/off",
            .open_path => "Open project",
            .open_als => "Import Ableton set (.als)",
            .export_als => "Export Ableton set (.als)",
            .export_dawproject => "Export DAWproject (.dawproject)",
            .open_dawproject => "Import DAWproject (.dawproject)",
            .open_aaf => "Import AAF (Pro Tools, .aaf)",
            .export_aaf => "Export AAF with audio (Pro Tools, .aaf)",
            .export_aaf_linked => "Export AAF linked to media (.aaf)",
            .import_audio => "Import audio",
            .save_as => "Save project as",
            .render_to => "Render song to",
            .set_tempo => "Set tempo",
            .add_midi_track => "New MIDI track",
            .add_midi_clip => "Insert MIDI clip at the playhead",
            .open_piano_roll => "Open piano roll",
            .next_scale => "Piano roll: next scale",
            .next_chord => "Piano roll: next chord stamp",
            .toggle_mpe => "MPE output on/off for selected track",
            .set_scale => "Piano roll: set scale",
            .import_midi => "Import MIDI file",
            .export_midi => "Export song as MIDI file",
            .export_midi_clip => "Export MIDI clip",
            .quantize_notes => "Piano roll: quantise notes to the grid",
            .quantize_notes_half => "Piano roll: quantise notes 50 %",
            .legato_notes => "Piano roll: legato notes",
            .duplicate_notes => "Piano roll: duplicate selected notes",
            .select_all_notes => "Piano roll: select all notes",
            .humanize_notes => "Piano roll: humanise notes",
            .glue_notes => "Piano roll: glue notes",
            .split_notes => "Piano roll: split notes (playhead, else the grid)",
            .strum_notes => "Piano roll: strum chords",
            .arpeggiate_notes => "Piano roll: arpeggiate chords",
            .quantize_swing => "Piano roll: quantise with swing",
            .fold_rows => "Piano roll: fold to scale / used keys",
            .next_lane => "Piano roll: next lane (velocity, release, MPE, CC)",
            .step_seq => "Piano roll: open the step sequencer",
            .set_lane => "Piano roll: show lane",
            .add_sampler => "Instrument: Sampler on the selected track",
            .add_drum_rack => "Instrument: Sampler Rack (drum rack) on the selected track",
            .add_specimen => "Instrument: Specimen synth on the selected track",
            .add_station => "Instrument: Synth Station on the selected track",
            .load_inst_preset => "Instrument: load preset",
            .set_midi_input => "MIDI input device for selected track",
            .set_midi_channel => "MIDI input channel for selected track",
            .toggle_look => "Toggle look: Classic / Console",
            .specimen_classic => "Specimen: Classic Lab",
            .specimen_observatory => "Specimen: Observatory look",
            .specimen_greenhouse => "Specimen: Greenhouse look",
            .specimen_athanor => "Specimen: Athanor look",
            .specimen_scene => "Specimen: Athanor journey, one scene",
            .specimen_counter => "Specimen: Athanor journey, the shop counter",
            .specimen_cycle => "Specimen: next look",
            .share_project => "Collaborate: share this project",
            .join_project => "Collaborate: join a project by code",
            .make_clip_unique => "Make clip unique (break its link)",
            .duplicate_clip_linked => "Duplicate clip as linked",
            .duplicate_clip_copy => "Duplicate clip as copy",
            .toggle_take_lanes => "Show take lanes / playlists",
            .new_playlist => "New playlist (empty take lane)",
            .duplicate_playlist => "Duplicate playlist",
        };
    }

    pub fn hint(a: Action) []const u8 {
        return switch (a) {
            .play, .stop => "Space",
            .record => "R",
            .toggle_loop => "L",
            .tap_tempo => "T",
            .undo => "⌘Z",
            .redo => "⇧⌘Z",
            .add_track => "⌘T",
            .open_path => "type: open /path/Song.3daw",
            .open_als => "type: als /path/Set.als",
            .export_als => "type: export /path/Set.als",
            .export_dawproject => "type: export /path/Song.dawproject",
            .open_dawproject => "type: open /path/Song.dawproject",
            .open_aaf => "type: aaf /path/Session.aaf",
            .export_aaf => "type: export /path/Song.aaf",
            .export_aaf_linked => "type: export linked /path/Song.aaf",
            .import_audio => "type: import /path/file.wav",
            .save_as => "type: save as /path/New.3daw",
            .save_copy => "type: save copy /path/Copy.3daw",
            .show_history => "⇧⌘H",
            .specimen_cycle => "⌥⇧⌘Y",
            .history_back => "⌥⌘Z",
            .history_fwd => "⇧⌥⌘Z",
            .render_to => "type: render /path/mix.wav",
            .export_mixdown => "type: export mix [16|24|32f] [44.1k] [-14 lufs] [norm -1] [tail] /path/song.wav",
            .export_stems => "type: stems [16|24|32f] [44.1k] [dry|prefader] [mix] [tail] /path/folder",
            .set_tempo => "type: tempo 128",
            .set_scale => "type: scale D dorian",
            .open_piano_roll => "double-click a MIDI clip",
            .import_midi => "type: import /path/song.mid",
            .export_midi => "type: export /path/song.mid",
            .export_midi_clip => "type: export clip /path/clip.mid",
            .quantize_notes => "⌘U (selection, else the whole clip)",
            .legato_notes => "⌘J",
            .duplicate_notes => "⌘D",
            .select_all_notes => "⌘A",
            .set_midi_input => "type: midi in Keystep (or: midi in all)",
            .set_midi_channel => "type: midi channel 2 (or: midi channel all)",
            .make_clip_unique => "or click the ∞ badge",
            .toggle_take_lanes => "T in the track header",
            else => "",
        };
    }

    const fixed = [_]Action{ .play, .stop, .record, .toggle_loop, .punch_in, .punch_out, .tap_tempo, .capture_midi, .undo, .redo, .add_track, .remove_track, .mute_track, .solo_track, .arm_track, .add_lane, .save, .new_project, .render, .reveal_logs, .auto_record, .open_path, .open_als, .export_als, .open_dawproject, .export_dawproject, .open_aaf, .export_aaf, .export_aaf_linked, .import_audio, .save_as, .render_to, .set_tempo, .add_midi_track, .add_midi_clip, .open_piano_roll, .next_scale, .next_chord, .toggle_mpe, .import_midi, .export_midi, .export_midi_clip, .quantize_notes, .quantize_notes_half, .legato_notes, .duplicate_notes, .select_all_notes, .humanize_notes, .glue_notes, .split_notes, .strum_notes, .arpeggiate_notes, .quantize_swing, .fold_rows, .next_lane, .step_seq, .add_sampler, .add_drum_rack, .add_specimen, .add_station, .set_midi_input, .set_midi_channel, .make_clip_unique, .duplicate_clip_linked, .duplicate_clip_copy, .toggle_take_lanes, .new_playlist, .duplicate_playlist, .toggle_look, .specimen_classic, .specimen_observatory, .specimen_greenhouse, .specimen_athanor, .specimen_scene, .specimen_counter, .specimen_cycle, .share_project, .join_project, .export_mixdown, .export_stems, .freeze_track, .unfreeze_track, .flatten_track, .bounce_track, .bounce_clip, .cancel_job, .show_history, .history_back, .history_fwd, .save_copy };
};

pub const Device = enum(u32) { eq = 1, shaper = 2, compressor = 3, delay = 4, saturator = 5, limiter = 6, multiband = 7, goodizer = 8, tune = 9, reverb = 10, scope = 11, correlation = 12, spectrum = 13, loudness = 14, width = 15, sampler_rack = 16, utility = 17, modfx = 18, autofilter = 19, deesser = 20, gate_trans = 21, lofi = 22, arpeggiator = 23, chord = 24, scale_lock = 25 };

/// M5 FX entries for ⌘K: tag, title, detail, haystack.
const fx_devices = [_]struct { Device, []const u8, []const u8, []const u8 }{
    .{ .compressor, "Compressor", "dynamics with sidechain, upward expansion", "Compressor device dynamics sidechain ducking expander glue" },
    .{ .delay, "Delay", "tempo-synced or ms, ping-pong, filtered feedback", "Delay device echo ping pong tempo sync" },
    .{ .saturator, "Saturator", "drive, 4 curves, 4x oversampled", "Saturator device drive distortion tube clip fold warm" },
    .{ .limiter, "Limiter", "brickwall, lookahead, true-peak-ish ceiling", "Limiter device brickwall ceiling loud master true peak" },
    .{ .multiband, "Multiband", "3-band compressor (Linkwitz-Riley)", "Multiband device compressor 3 band crossover" },
    .{ .tune, "Tune", "hard-tune pitch correction: key, scale, retune speed, formant", "Tune device pitch correction autotune hard-tune tuner vocal key scale" },
    // ---- Reverb (D61)
    .{ .reverb, "Reverb", "algorithmic reverb: space, decay-rate EQ, shimmer, freeze", "Reverb device room hall plate vintage shimmer space decay ambience freeze tail send return verb" },
    // ---- Wave 3 SOTA Native FX (R37 §3)
    .{ .utility, "Utility", "gain, pan, M/S width, bass mono, phase invert, DC filter", "Utility device gain trim pan width stereo mono bass phase invert swap dc filter mute" },
    .{ .modfx, "Modulation", "chorus, flanger & phaser with BBD warmth and tempo sync", "Modulation device chorus flanger phaser bbd stereo ensemble sweep" },
    .{ .autofilter, "Auto-Filter", "SVF 12/24 & 2x Moog Ladder with envelope follower & LFO", "Auto-Filter filter cutoff resonance ladder moog svf morph lfo envelope wah sweep" },
    .{ .deesser, "De-Esser", "split-band & wideband sibilance control with listen", "De-Esser deesser sibilance vocal ess harshness split band listen" },
    .{ .gate_trans, "Gate / Transient", "hysteresis noise gate + SPL-style attack/sustain shaper", "Gate Transient noise gate expander punch attack sustain drums shaper" },
    .{ .lofi, "Lo-Fi", "bitcrusher, fractional downsampler, wow/flutter & vinyl", "Lo-Fi bitcrusher redux crush downsample sample rate wow flutter tape vinyl noise retro" },
    // ---- Wave 3 Native MIDI FX
    .{ .arpeggiator, "Arpeggiator", "MIDI FX: synced note patterns, octaves, gate, swing & hold", "Arpeggiator arp midi fx pattern sequence up down chord hold swing gate" },
    .{ .chord, "Chord", "MIDI FX: up to 6 harmonic shifts with velocity & strum", "Chord midi fx harmony triad intervals strum poly" },
    .{ .scale_lock, "Scale Lock", "MIDI FX: snap, fold or filter MIDI notes into any key & scale", "Scale Lock midi fx key snap quantize pitch major minor pentatonic blues" },
    // ---- D79 analysis devices (pass-through meters; full editor areas)
    .{ .scope, "Vectorscope", "goniometer: Lissajous dots, polar, phosphor trail", "Vectorscope goniometer scope lissajous polar phosphor stereo image analysis meter" },
    .{ .correlation, "Correlation", "phase correlation meter with history", "Correlation phase meter mono compatibility stereo analysis" },
    .{ .spectrum, "Spectrum", "spectrum analyzer + spectrogram (mid, side, L, R)", "Spectrum analyzer spectrogram FFT frequency waterfall analysis meter" },
    .{ .loudness, "Loudness", "LUFS momentary / short-term / integrated, LRA, true peak", "Loudness meter LUFS LKFS EBU R128 BS.1770 integrated short term momentary LRA true peak streaming analysis" },
    .{ .width, "Stereo Width", "stereo field: width, balance, mid/side per band", "Stereo width field image balance mid side analysis meter" },
    .{ .goodizer, "Sound-goodizer", "one knob: multiband + saturation + air + limiter", "Sound-goodizer goodizer device one knob loud macro master" },
    // ---- Sampler Rack (docs/sampler-rack.md): the track's instrument
    .{ .sampler_rack, "Sampler Rack", "instrument: 4x4 pads, drop or pick samples, play from MIDI", "Sampler Rack instrument drum rack pads samples kit one-shot sampler drums beat" },
};

// ---- Shaper modules (D62): "Shaper: Time", "Shaper: Crush" … in the device section. Running one
// adds the module to the selected shaper device (else the track's last shaper device, else a new
// shaper device whose first module is that kind). Keys: `shaper_module_key + ShapeTarget`.
pub const shaper_module_key: u64 = 100;
/// D63: "Curve: <preset>" keys (`curve_preset_key + preset index`); applied to the selected shape
/// (module / lane), else the first module of the track's shaper device.
pub const curve_preset_key: u64 = 200;
/// D117 browser: the native instruments (`instrument_key + 0..2`: Sampler, Sampler Rack kit,
/// Specimen) and Live's "Sounds", the instrument presets (`inst_preset_key + index` into
/// `inst_ctl.allPresets`).
pub const instrument_key: u64 = 9_000;
pub const inst_preset_key: u64 = 9_100;
const instruments = [_]struct { core.project.DeviceKind, []const u8, []const u8 }{
    .{ .sampler, "Sampler", "instrument: multisample zones" },
    .{ .drums, "Drum Sampler", "instrument: a kit of pads (Sampler Rack)" },
    .{ .specimen, "Specimen", "instrument: synth" },
    .{ .station, "Synth Station", "instrument: modular synth" },
};
const shaper_module_detail = [_][]const u8{
    "shaper module: volume (gate, tremolo, sidechain-style pumping)",
    "shaper module: pan (auto-pan)",
    "shaper module: filter cutoff sweep",
    "shaper module: time (stutter, reverse, tape stop; fine range for wow / vibrato)",
    "shaper module: stereo width (side only, mono-safe)",
    "shaper module: drive (saturator curves)",
    "shaper module: crush (bit depth + sample-rate, anti-aliased option)",
    "shaper module: liquid (chorus / flanger / phaser)",
    "shaper module: pitch (shaped transposition)",
    "shaper module: noise (shaped noise layer)",
};

fn shaperModuleTitle(a: std.mem.Allocator, k: core.project.ShapeTarget) []const u8 {
    return std.fmt.allocPrint(a, "Shaper: {s}", .{core.project.moduleName(k)}) catch "Shaper";
}

/// Every typed word appears in `hay` (case-insensitive). Empty text matches everything.
pub fn matches(text: []const u8, hay: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " \t");
    while (it.next()) |w| {
        if (std.ascii.indexOfIgnoreCase(hay, w) == null) return false;
    }
    return true;
}

/// The path argument of "verb /path" (absolute or ~/...), if the text has one.
pub fn pathArg(text: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text, " \t");
    const i = std.mem.indexOfAny(u8, t, "/~") orelse return null;
    if (i > 0 and t[i - 1] != ' ') return null;
    return std.mem.trim(u8, t[i..], " \t");
}

fn hasExt(p: []const u8, exts: []const []const u8) bool {
    for (exts) |e| if (std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, p, "/"), e)) return true;
    return false;
}

pub const midi_exts = [_][]const u8{ ".mid", ".midi", ".smf" };

pub const audio_exts = [_][]const u8{ ".wav", ".wave", ".mp3", ".aif", ".aiff", ".flac", ".m4a", ".caf", ".ogg" };

pub const Palette = struct {
    app: *App,
    /// The text of the last query (path/number arguments for actions).
    text: std.ArrayList(u8) = .empty,
    scratch: std.heap.ArenaAllocator,

    pub fn init(app: *App) Palette {
        return .{ .app = app, .scratch = .init(app.gpa) };
    }

    pub fn deinit(p: *Palette) void {
        p.text.deinit(p.app.gpa);
        p.scratch.deinit();
    }

    pub fn provider(p: *Palette) ui.types.PaletteProvider {
        return .{ .ctx = p, .query_scoped = queryScopedFn, .query = queryFn, .revision = revisionFn };
    }

    fn queryFn(ctx: ?*anyopaque, text: []const u8, sink: *const ui.types.PaletteSink) void {
        const p: *Palette = @ptrCast(@alignCast(ctx.?));
        p.query(text, sink);
    }

    fn revisionFn(ctx: ?*anyopaque) u64 {
        const p: *Palette = @ptrCast(@alignCast(ctx.?));
        return (p.app.sounds.rev.load(.acquire) << 40) ^ (p.app.samples.rev.load(.acquire) << 20) ^ p.app.project.revision ^ (p.app.places.rev << 52);
    }

    fn queryScopedFn(ctx: ?*anyopaque, text: []const u8, scope: ui.types.PaletteScope, sink: *const ui.types.PaletteSink) void {
        const p: *Palette = @ptrCast(@alignCast(ctx.?));
        p.queryScoped(text, scope, sink);
    }

    /// Relevance of `title` for `text` (0 = no match): exact > prefix > word start > substring.
    pub fn score(text: []const u8, title: []const u8) f32 {
        const t = std.mem.trim(u8, text, " \t");
        if (t.len == 0) return 0.1;
        if (!matches(t, title)) return 0;
        if (std.ascii.eqlIgnoreCase(t, title)) return 1;
        // within a tier, the title the text covers more of ranks first (UX audit: "rev" made
        // "Reveal logs in Finder" the TOP HIT over the Reverb device, a tie broken by order)
        const cover = 0.15 * @as(f32, @floatFromInt(t.len)) / @as(f32, @floatFromInt(@max(title.len, 1)));
        if (std.ascii.startsWithIgnoreCase(title, t)) return 0.8 + cover;
        var it = std.mem.tokenizeAny(u8, title, " -_./");
        while (it.next()) |w| if (std.ascii.startsWithIgnoreCase(w, t)) return 0.6 + cover;
        return 0.4 + cover;
    }

    /// D50: one scope's results. Online sounds only for `.online`; `.all` is everything local.
    pub fn queryScoped(p: *Palette, text: []const u8, scope: ui.types.PaletteScope, sink: *const ui.types.PaletteSink) void {
        const app = p.app;
        p.text.clearRetainingCapacity();
        p.text.appendSlice(app.gpa, text) catch {};
        _ = p.scratch.reset(.retain_capacity);
        const a = p.scratch.allocator();
        const want = struct {
            fn f(sc: ui.types.PaletteScope, sec: ui.types.PaletteSection) bool {
                return sc.admits(sec);
            }
        }.f;

        if (want(scope, .action)) {
            var abuf: [4]Action = undefined;
            const args = argActions(text, &abuf);
            for (args) |act| sink.add(.{ .section = .action, .key = @intFromEnum(act), .title = act.title(), .detail = pathArg(text) orelse text, .score = 0.9 });
            if (args.len == 0) for (Action.fixed) |act| {
                const arg_only = act == .set_tempo or act == .set_midi_input or act == .set_midi_channel; // path actions open a file dialog without a path
                if (arg_only and text.len == 0) continue;
                const sc = score(text, act.title());
                if (sc == 0) continue;
                sink.add(.{ .section = .action, .key = @intFromEnum(act), .title = act.title(), .detail = act.hint(), .score = sc });
            };
        }
        if (want(scope, .device)) {
            for ([_]struct { Device, []const u8, []const u8, []const u8 }{
                .{ .eq, "EQ", "8-band equalizer", "EQ equalizer device" },
                .{ .shaper, "Shaper", "volume / pan / filter / time shapes", "Shaper device lfo volume pan filter time" },
            } ++ fx_devices) |d| {
                if (!matches(text, d[3])) continue;
                sink.add(.{ .section = .device, .key = @intFromEnum(d[0]), .title = d[1], .detail = d[2], .score = @max(score(text, d[1]), 0.3) });
            }
            inline for (@typeInfo(core.project.ShapeTarget).@"enum".fields) |fd| {
                const kind: core.project.ShapeTarget = @enumFromInt(fd.value);
                const title = shaperModuleTitle(a, kind);
                const hay = std.fmt.allocPrint(a, "{s} {s} shaper module {s}", .{ title, shaper_module_detail[fd.value], fd.name }) catch title;
                if (matches(text, hay)) sink.add(.{ .section = .device, .key = shaper_module_key + fd.value, .title = title, .detail = shaper_module_detail[fd.value], .score = @max(score(text, title), 0.25) });
            }
            for (instruments, 0..) |ins, i| if (matches(text, ins[1])) {
                sink.add(.{ .section = .device, .key = instrument_key + i, .title = ins[1], .detail = ins[2], .score = @max(score(text, ins[1]), 0.3) });
            };
            // the browser (scope devices) lists every preset; ⌘K only the ones typed for
            const presets: []const @import("inst_ctl.zig").Preset = if (text.len > 0 or scope == .devices) @import("inst_ctl.zig").allPresets(app, a) catch &.{} else &.{};
            for (presets, 0..) |pr, i| {
                const hay = std.fmt.allocPrint(a, "{s} {s} {s} preset sound", .{ pr.name, pr.kind, pr.category }) catch continue;
                if (text.len > 0 and !matches(text, hay)) continue;
                const detail = std.fmt.allocPrint(a, "Preset \u{00b7} {s} \u{00b7} {s}", .{ pr.kind, pr.category }) catch continue;
                sink.add(.{ .section = .device, .key = inst_preset_key + i, .title = pr.name, .detail = detail, .score = @max(score(text, pr.name), 0.2) });
            }
            if (text.len > 0) for (core.project.curve_presets, 0..) |cp, i| {
                const title = std.fmt.allocPrint(a, "Curve: {s}", .{cp.name}) catch continue;
                const cat = core.project.curveCategoryName(cp.category);
                const hay = std.fmt.allocPrint(a, "{s} {s} curve preset shape", .{ title, cat }) catch continue;
                if (matches(text, hay)) sink.add(.{ .section = .device, .key = curve_preset_key + i, .title = title, .detail = cat, .score = @max(score(text, title), 0.2) });
            };
        }
        if (want(scope, .plugin)) {
            var list: std.ArrayList(@import("plugins").Info) = .empty;
            app.plugs.catalog(&list, a) catch {};
            for (list.items, 0..) |info, i| {
                const hay = std.fmt.allocPrint(a, "{s} {s} {s}", .{ info.name, info.vendor, @tagName(info.format) }) catch continue;
                if (!matches(text, hay)) continue;
                const fmt_name: []const u8 = switch (info.format) {
                    .vst3 => "VST3",
                    .au => "AU",
                    .clap => "CLAP",
                    .live => "Live",
                };
                // D156: maker · format · type · subcategory (the browser groups by any of them)
                const cls = @import("plugins").types.classify(info);
                sink.add(.{ .section = .plugin, .key = i, .title = info.name, .detail = std.fmt.allocPrint(a, "{s} · {s} · {s} · {s}", .{ info.vendor, fmt_name, cls.kind.label(), cls.sub }) catch "", .score = score(text, info.name) });
            }
        }
        if (want(scope, .track)) for (app.project.tracks.items) |*t| {
            const sc = score(text, t.name.slice());
            if (sc == 0) continue;
            sink.add(.{ .section = .track, .key = t.id, .title = t.name.slice(), .detail = std.fmt.allocPrint(a, "{d} clips", .{t.clips.items.len}) catch "", .score = sc });
        };
        if (want(scope, .clip) and text.len > 0) for (app.project.tracks.items) |*t| for (t.clips.items) |*c| {
            const title = if (c.name.len > 0) c.name.slice() else if (app.project.findMedia(c.media)) |m| std.fs.path.stem(m.path.slice()) else "clip";
            const sc = score(text, title);
            if (sc == 0) continue;
            const bars = @as(f64, @floatFromInt(c.start)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter)) / @as(f64, @floatFromInt(app.project.beats_per_bar));
            sink.add(.{ .section = .clip, .key = c.id, .title = a.dupe(u8, title) catch title, .detail = std.fmt.allocPrint(a, "{s} · bar {d:.0}", .{ t.name.slice(), bars + 1 }) catch "", .score = sc * 0.95 });
        };
        if (want(scope, .sample)) {
            app.sampleSources();
            app.samples.request(text);
            var rows: std.ArrayList(SoundCtl.Row) = .empty;
            app.samples.rows(&rows, a) catch {};
            for (rows.items) |r| sink.add(.{ .section = .sample, .key = r.key, .title = r.title, .detail = r.author, .licence = r.licence, .duration_s = r.duration_s, .score = score(text, r.title) * 0.9 });
            if (text.len > 0 or scope == .samples) @import("places_ctl.zig").rows(app, text, sink, &score); // D117 browser Places
        }
        if (want(scope, .sound)) {
            app.sounds.request(text);
            var rows: std.ArrayList(SoundCtl.Row) = .empty;
            app.sounds.rows(&rows, a) catch {};
            for (rows.items) |r| sink.add(.{ .section = .sound, .key = r.key, .title = r.title, .detail = r.author, .licence = r.licence, .duration_s = r.duration_s });
        }
    }

    /// Which actions the current text offers with an argument (path or number).
    fn argActions(text: []const u8, buf: *[4]Action) []const Action {
        var n: usize = 0;
        if (pathArg(text)) |path| {
            if (hasExt(path, &.{".als"})) {
                // the verb picks the order: "export …/Set.als" writes, anything else opens
                const exp = std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, text, " \t"), "export");
                buf[n] = if (exp) .export_als else .open_als;
                buf[n + 1] = if (exp) .open_als else .export_als;
                n += 2;
            } else if (hasExt(path, &.{".aaf"})) {
                // "export …" writes (with "linked": media by reference), anything else opens
                const t = std.mem.trimStart(u8, text, " \t");
                const exp = std.ascii.startsWithIgnoreCase(t, "export");
                const linked = std.ascii.indexOfIgnoreCase(t[0 .. t.len - path.len], "link") != null;
                const order: [3]Action = if (exp and linked) .{ .export_aaf_linked, .export_aaf, .open_aaf } else if (exp) .{ .export_aaf, .export_aaf_linked, .open_aaf } else .{ .open_aaf, .export_aaf, .export_aaf_linked };
                for (order) |o| {
                    buf[n] = o;
                    n += 1;
                }
            } else if (hasExt(path, &midi_exts)) { // M5 MIDI: the verb picks the order
                const t = std.mem.trimStart(u8, text, " \t");
                const exp = std.ascii.startsWithIgnoreCase(t, "export");
                const clip = std.ascii.indexOfIgnoreCase(t[0 .. t.len - path.len], "clip") != null;
                const order: [3]Action = if (exp and clip) .{ .export_midi_clip, .export_midi, .import_midi } else if (exp) .{ .export_midi, .export_midi_clip, .import_midi } else .{ .import_midi, .export_midi, .export_midi_clip };
                for (order) |a| {
                    buf[n] = a;
                    n += 1;
                }
            } else if (hasExt(path, &.{".3daw"})) {
                buf[n] = .open_path;
                buf[n + 1] = .save_as;
                buf[n + 2] = .save_copy;
                n += 3;
            } else if (std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, text, " \t"), "stems")) {
                buf[n] = .export_stems;
                n += 1;
            } else if (hasExt(path, &.{".wav"}) and std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, text, " \t"), "export")) {
                buf[n] = .export_mixdown;
                buf[n + 1] = .render_to;
                n += 2;
            } else if (hasExt(path, &audio_exts)) {
                buf[n] = .import_audio;
                n += 1;
                if (hasExt(path, &.{".wav"})) {
                    buf[n] = .render_to;
                    n += 1;
                }
            }
        } else if (tempoArg(text) != null) {
            buf[n] = .set_tempo;
            n += 1;
        } else if (scaleArg(text) != null) {
            buf[n] = .set_scale;
            n += 1;
        } else if (presetArg(text) != null) {
            buf[n] = .load_inst_preset;
            n += 1;
        } else if (laneArg(text) != null) {
            buf[n] = .set_lane;
            n += 1;
        } else if (midiArg(text, "in") != null) {
            buf[n] = .set_midi_input;
            n += 1;
        } else if (midiArg(text, "channel") != null) {
            buf[n] = .set_midi_channel;
            n += 1;
        }
        return buf[0..n];
    }

    /// "scale D dorian", "scale f# minor", "scale off" → (root 0..11, mode).
    pub fn scaleArg(text: []const u8) ?struct { root: u8, mode: ui.view.piano.ScaleMode } {
        var it = std.mem.tokenizeAny(u8, text, " \t");
        const first = it.next() orelse return null;
        if (!std.ascii.eqlIgnoreCase(first, "scale")) return null;
        const r = it.next() orelse return null;
        if (std.ascii.eqlIgnoreCase(r, "off")) return .{ .root = 0, .mode = .off };
        const names = [_][]const u8{ "c", "c#", "d", "d#", "e", "f", "f#", "g", "g#", "a", "a#", "b" };
        const flats = [_][]const u8{ "", "db", "", "eb", "", "", "gb", "", "ab", "", "bb", "" };
        var root: ?u8 = null;
        for (names, flats, 0..) |nm, fl, i| if (std.ascii.eqlIgnoreCase(r, nm) or (fl.len > 0 and std.ascii.eqlIgnoreCase(r, fl))) {
            root = @intCast(i);
        };
        const mw = it.next() orelse "major";
        var mode: ?ui.view.piano.ScaleMode = null;
        inline for (@typeInfo(ui.view.piano.ScaleMode).@"enum".fields) |fd| {
            if (std.ascii.startsWithIgnoreCase(fd.name, mw)) mode = mode orelse @enumFromInt(fd.value);
        }
        return .{ .root = root orelse return null, .mode = mode orelse return null };
    }

    /// M5 MIDI: "midi in Keystep" → "Keystep"; "midi channel 2" → "2" (`word` = in / channel).
    pub fn midiArg(text: []const u8, comptime word: []const u8) ?[]const u8 {
        const t = std.mem.trim(u8, text, " \t");
        const pre = "midi " ++ word ++ " ";
        if (t.len <= pre.len or !std.ascii.startsWithIgnoreCase(t, pre)) return null;
        return std.mem.trim(u8, t[pre.len..], " \t");
    }

    /// "preset Alien Kit" → the preset name.
    pub fn presetArg(text: []const u8) ?[]const u8 {
        const tt = std.mem.trim(u8, text, " \t");
        if (tt.len < 8 or !std.ascii.startsWithIgnoreCase(tt, "preset ")) return null;
        const n = std.mem.trim(u8, tt[7..], " \t");
        return if (n.len > 0) n else null;
    }

    /// "lane velocity|release|pitch|pressure|slide", "lane cc 21" → the piano roll's lane.
    pub fn laneArg(text: []const u8) ?struct { kind: ui.view.piano.LaneKind, cc: u7 = 1 } {
        var it = std.mem.tokenizeAny(u8, text, " \t");
        const first = it.next() orelse return null;
        if (!std.ascii.eqlIgnoreCase(first, "lane")) return null;
        const w = it.next() orelse return null;
        if (std.ascii.eqlIgnoreCase(w, "cc")) {
            const n = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
            return if (n <= 127) .{ .kind = .cc, .cc = @intCast(n) } else null;
        }
        inline for (@typeInfo(ui.view.piano.LaneKind).@"enum".fields) |fd| {
            if (comptime std.mem.eql(u8, fd.name, "param")) continue; // picked in the MIDI Clip View's Envelopes box
            if (std.ascii.eqlIgnoreCase(w, fd.name)) return .{ .kind = @enumFromInt(fd.value) };
        }
        return null;
    }

    pub fn tempoArg(text: []const u8) ?f64 {
        var it = std.mem.tokenizeAny(u8, text, " \t");
        var saw_word = false;
        while (it.next()) |w| {
            if (std.ascii.eqlIgnoreCase(w, "tempo") or std.ascii.eqlIgnoreCase(w, "bpm")) {
                saw_word = true;
                continue;
            }
            const v = std.fmt.parseFloat(f64, w) catch continue;
            if (saw_word or std.mem.indexOf(u8, text, "bpm") != null) return if (v >= 20 and v <= 999) v else null;
        }
        return null;
    }

    pub fn query(p: *Palette, text: []const u8, sink: *const ui.types.PaletteSink) void {
        const app = p.app;
        p.text.clearRetainingCapacity();
        p.text.appendSlice(app.gpa, text) catch {};
        _ = p.scratch.reset(.retain_capacity);
        const a = p.scratch.allocator();

        // actions: argument-bearing ones first when the text has a path or number
        var abuf: [4]Action = undefined;
        const args = argActions(text, &abuf);
        for (args) |act| sink.add(.{ .section = .action, .key = @intFromEnum(act), .title = act.title(), .detail = pathArg(text) orelse text });
        if (args.len == 0) for (Action.fixed) |act| {
            if (act == .set_tempo or act == .set_midi_input or act == .set_midi_channel) {
                if (text.len == 0 or !matches(text, act.title())) continue;
            } else if (!matches(text, act.title())) continue;
            sink.add(.{ .section = .action, .key = @intFromEnum(act), .title = act.title(), .detail = act.hint() });
        };
        // devices
        if (matches(text, "EQ equalizer device")) sink.add(.{ .section = .device, .key = @intFromEnum(Device.eq), .title = "EQ", .detail = "8-band equalizer" });
        if (matches(text, "Shaper device lfo volume pan filter time")) sink.add(.{ .section = .device, .key = @intFromEnum(Device.shaper), .title = "Shaper", .detail = "volume / pan / filter / time shapes" });
        for (fx_devices) |d| if (matches(text, d[3])) sink.add(.{ .section = .device, .key = @intFromEnum(d[0]), .title = d[1], .detail = d[2] });
        inline for (@typeInfo(core.project.ShapeTarget).@"enum".fields) |fd| {
            const title = shaperModuleTitle(a, @enumFromInt(fd.value));
            if (text.len > 0 and matches(text, title)) sink.add(.{ .section = .device, .key = shaper_module_key + fd.value, .title = title, .detail = shaper_module_detail[fd.value] });
        }
        if (text.len > 0) for (core.project.curve_presets, 0..) |cp, i| {
            const title = std.fmt.allocPrint(a, "Curve: {s}", .{cp.name}) catch continue;
            const hay = std.fmt.allocPrint(a, "{s} {s}", .{ title, core.project.curveCategoryName(cp.category) }) catch continue;
            if (matches(text, hay)) sink.add(.{ .section = .device, .key = curve_preset_key + i, .title = title, .detail = core.project.curveCategoryName(cp.category) });
        };
        // tracks
        for (app.project.tracks.items) |*t| {
            if (text.len > 0 and !matches(text, t.name.slice())) continue;
            sink.add(.{ .section = .track, .key = t.id, .title = t.name.slice(), .detail = std.fmt.allocPrint(a, "{d} clips", .{t.clips.items.len}) catch "" });
        }
        // sounds (streamed; the UI re-queries when the revision changes)
        if (args.len == 0) {
            app.sounds.request(text);
            var rows: std.ArrayList(SoundCtl.Row) = .empty;
            app.sounds.rows(&rows, a) catch {};
            for (rows.items) |r| sink.add(.{ .section = .sound, .key = r.key, .title = r.title, .detail = r.author, .licence = r.licence, .duration_s = r.duration_s });
        }
    }

    /// D63: "Curve: <preset>" on the selected shape, else the track's (last) shaper device.
    pub fn applyCurvePreset(p: *Palette, track: core.Id, preset: u16) !void {
        const app = p.app;
        var target: ?core.Id = null;
        if (app.win) |w| if (w.view.sel_shape) |id| {
            if (app.project.findLane(id) != null or app.project.findDevice(id) != null) target = id;
        };
        if (target == null) if (app.project.trackIndex(track)) |ti| for (app.project.tracks.items[ti].devices.items) |d| if (d.kind == .shaper) {
            target = d.id;
        };
        const id = target orelse return app.say("Select a shaper module or lane first", .{});
        _ = try app.applyCommand(.{ .set_shape_preset = .{ .target = id, .preset = preset } });
        app.say("Curve: {s}", .{core.project.curve_presets[preset].name});
    }

    /// D62: "Shaper: <kind>" on `track` (see `shaper_module_key`).
    pub fn addShaperModule(p: *Palette, track: core.Id, kind: core.project.ShapeTarget) !void {
        const app = p.app;
        const ti = app.project.trackIndex(track) orelse return error.NotFound;
        const tr = &app.project.tracks.items[ti];
        var dev: ?core.Id = null;
        for (tr.devices.items) |d| if (d.kind == .shaper) {
            dev = d.id;
        };
        if (app.win) |w| if (w.view.sel_device) |sd| for (tr.devices.items) |d| if (d.id == sd and d.kind == .shaper) {
            dev = sd;
        };
        var sel: core.Id = undefined;
        if (dev) |d| {
            sel = (try app.applyCommand(.{ .add_shaper_module = .{ .device = d, .target = kind } })).created;
        } else {
            const d = (try app.applyCommand(.{ .add_device = .{ .track = track, .kind = .shaper } })).created;
            _ = try app.applyCommand(.{ .set_shape = .{ .target = d, .shape = core.project.Shape.forTarget(kind) } });
            dev = d;
            sel = d;
        }
        if (app.win) |w| {
            w.view.sel_device = dev;
            w.view.sel_shape = sel;
        }
        app.say("Shaper: {s} added", .{core.project.moduleName(kind)});
    }

    /// palette_run (track = selected track) / palette_drop (track under the pointer, `at` given).
    pub fn run(p: *Palette, section: ui.types.PaletteSection, key: u64, track: ?core.Id, at: ?core.Tick) !void {
        const app = p.app;
        // by tag name, so sections the UI adds later (WS-D D50: clip, sample) fall through
        const tag = @tagName(section);
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        if (is(tag, "action")) {
            const act: Action = @enumFromInt(@as(u32, @intCast(key)));
            p.runAction(act, track) catch |e| switch (e) {
                // an action that takes a path, run without one: say so instead of closing silently
                error.NoPath => return app.say("{s} needs a path: type it after the name ({s})", .{ act.title(), act.hint() }),
                error.Cancelled => return app.say("{s}: no file chosen", .{act.title()}),
                else => return e,
            };
        } else if (is(tag, "device")) {
            const t = track orelse return app.say("Select a track first", .{});
            if (key >= inst_preset_key) return p.loadPresetOn(t, @intCast(key - inst_preset_key));
            if (key >= instrument_key) {
                const ins = instruments[@min(key - instrument_key, instruments.len - 1)];
                _ = try app.applyCommand(.{ .set_instrument = .{ .track = t, .kind = ins[0] } });
                return app.say("{s} is now the instrument", .{ins[1]});
            }
            if (key >= curve_preset_key) return p.applyCurvePreset(t, @intCast(key - curve_preset_key));
            if (key >= shaper_module_key) return p.addShaperModule(t, @enumFromInt(@as(u8, @intCast(key - shaper_module_key))));
            const kind: core.project.DeviceKind = switch (@as(Device, @enumFromInt(@as(u32, @intCast(key))))) {
                .eq => .eq,
                .shaper => .shaper,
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
                .goodizer => {
                    _ = try app.applyCommand(.{ .add_goodizer = .{ .track = t } });
                    return;
                },
                .sampler_rack => {
                    _ = try @import("rack_ctl.zig").rackOn(app, t, true);
                    app.say("Sampler Rack: drop samples on the pads or use Pick files…", .{});
                    return;
                },
            };
            _ = try app.applyCommand(.{ .add_device = .{ .track = t, .kind = kind } });
        } else if (is(tag, "track")) {
            const ti = app.project.trackIndex(key) orelse return error.NotFound;
            const tr = &app.project.tracks.items[ti];
            if (app.win) |w| {
                _ = w.revealTrack(key);
            } else if (tr.clips.items.len > 0) try app.transport(.{ .locate = tr.clips.items[0].start });
            app.say("Track {s}", .{tr.name.slice()});
        } else if (is(tag, "clip")) {
            const loc = app.project.findClip(key) orelse return error.NotFound;
            const tr = &app.project.tracks.items[loc.track];
            if (app.win) |w| _ = w.revealTrack(tr.id);
            try app.transport(.{ .locate = tr.clips.items[loc.clip].start });
        } else if (is(tag, "plugin")) {
            const t = track orelse return app.say("Select a track first", .{});
            var list: std.ArrayList(@import("plugins").Info) = .empty;
            app.plugs.catalog(&list, p.scratch.allocator()) catch {};
            if (key >= list.items.len) return error.NotFound;
            const info = list.items[key];
            if (info.is_instrument) {
                // M4: an instrument goes into the track's instrument slot (the track becomes MIDI)
                _ = try app.applyCommand(.{ .set_instrument = .{ .track = t, .format = info.format, .uid = core.Name.from(info.uid), .name = core.Name.from(info.name) } });
                app.say("{s} is now the instrument", .{info.name});
            } else _ = try app.applyCommand(.{ .add_plugin = .{ .track = t, .format = info.format, .uid = core.Name.from(info.uid), .name = core.Name.from(info.name) } });
        } else if (is(tag, "sample")) {
            if (key >= ui.types.place_key) return @import("places_ctl.zig").run(app, key, track, at orelse app.engine.snapshot().playhead);
            try app.dropSample(key, track, at orelse app.engine.snapshot().playhead);
        } else if (is(tag, "sound")) {
            const where = at orelse app.engine.snapshot().playhead;
            try app.dropSound(key, track, where);
        } else {
            app.say("{s}: not yet", .{tag});
        }
    }

    // "Look: <name>" rows (D59, D122) come from the view (areas_view.paletteItems), with the
    // workspace rows, so the menu, the web build and the app list the same looks.
    /// D117 browser Sounds: a preset onto `track`: its instrument first when the track has
    /// none of that kind (Live: a preset brings its device).
    fn loadPresetOn(p: *Palette, track: core.Id, i: usize) !void {
        const app = p.app;
        const ic = @import("inst_ctl.zig");
        const a = p.scratch.allocator();
        const presets = try ic.allPresets(app, a);
        if (i >= presets.len) return error.NotFound;
        const pr = presets[i];
        const kind: core.project.DeviceKind = @import("io").inst_preset.kindOf(pr.kind) orelse return error.BadValue;
        const t0 = app.project.findTrack(track) orelse return error.NotFound;
        const has = if (core.project.instrumentIndex(t0)) |k| t0.devices.items[k].kind == kind else false;
        if (!has) _ = try app.applyCommand(.{ .set_instrument = .{ .track = track, .kind = kind } });
        const t = app.project.findTrack(track) orelse return error.NotFound;
        const k = core.project.instrumentIndex(t) orelse return app.say("{s}: this track cannot hold an instrument", .{pr.name});
        const r = try ic.presetLoad(app, a, t.devices.items[k].id, pr.name);
        app.say("Preset {s}: {d} zones, {d} pads", .{ pr.name, r.zones, r.pads });
    }


    /// The selected clip: the arrangement's audio clip, else the selected MIDI clip.
    fn selClip(p: *Palette) ?core.Id {
        const w = p.app.win orelse return null;
        if (w.view.sel_clip) |c| if (p.app.project.findClip(c) != null) return c;
        if (w.view.pr.sel_clip) |c| if (core.project.findMidiClip(&p.app.project, c) != null) return c;
        return null;
    }

    fn runAction(p: *Palette, act: Action, track: ?core.Id) !void {
        const app = p.app;
        const text = p.text.items;
        switch (act) {
            .toggle_look => app.toggleLook(),
            .specimen_classic, .specimen_observatory, .specimen_greenhouse, .specimen_athanor, .specimen_scene, .specimen_counter, .specimen_cycle => {
                const w = app.win orelse return app.say("No window", .{});
                ui.view.lab.setLook(&w.view, @intCast(@intFromEnum(act) - @intFromEnum(Action.specimen_classic)));
            },
            // D103: both open the one Collaborate dialog; Share also starts sharing right away
            .share_project => {
                const w = app.win orelse return app.say("No window", .{});
                if (!w.view.presence.sharing) {
                    var arena = std.heap.ArenaAllocator.init(app.gpa);
                    defer arena.deinit();
                    _ = try app.sessionShare(arena.allocator());
                }
                if (w.view.dialog != .collab) ui.view.presence.toggleCollab(&w.view);
            },
            .join_project => {
                const w = app.win orelse return app.say("No window", .{});
                if (w.view.dialog != .collab) ui.view.presence.toggleCollab(&w.view);
            },
            // ---- docs/export.md
            .export_mixdown, .export_stems => {
                const path = try p.needPath(text, act);
                const arg_len = if (pathArg(text)) |pa| pa.len else 0;
                const o = exportOpts(text[0 .. text.len - arg_len]);
                // D111: the end marker limits the range (0 = the end of the song)
                const range: mcp.Range = .{ .start = 0, .end = if (app.win) |w| w.view.arr.end_marker orelse 0 else 0 };
                if (act == .export_mixdown)
                    try app.startUiLong(.{ .export_mixdown = .{ .range = range, .path = path, .opts = o.opts } })
                else
                    try app.startUiLong(.{ .export_stems = .{ .range = range, .dir = path, .fx = !o.dry, .post_fader = !o.prefader, .include_mix = o.mix, .opts = o.opts } });
            },
            .freeze_track, .bounce_track => {
                const t = track orelse return app.say("Select a track first", .{});
                try app.startUiLong(.{ .render_track = .{ .track = t, .op = if (act == .freeze_track) .freeze else .bounce } });
            },
            .bounce_clip => {
                const c = p.selClip() orelse return app.say("Select an audio clip first", .{});
                const loc = app.project.findClip(c) orelse return app.say("Bounce works on audio clips", .{});
                const tid = app.project.tracks.items[loc.track].id;
                const one = [_]core.Id{c};
                try app.startUiLong(.{ .render_track = .{ .track = tid, .op = .bounce, .with_fx = false, .clips = &one } });
            },
            .unfreeze_track, .flatten_track => {
                const t = track orelse return app.say("Select a track first", .{});
                _ = try app.applyCommand(if (act == .unfreeze_track) .{ .unfreeze_track = .{ .track = t } } else .{ .flatten_track = .{ .track = t } });
            },
            .cancel_job => if (!try app.cancelLong()) app.say("No render running", .{}),
            .show_history => if (app.win) |w| ui.view.history_ui.showPanel(&w.view) else app.say("No window", .{}),
            .history_back, .history_fwd => try @import("history_ctl.zig").uiRequest(app, .{ .op = if (act == .history_back) .chrono_back else .chrono_fwd }),
            .save_copy => try @import("history_ctl.zig").saveCopy(app, try p.needPath(text, act)),
            // ---- Linked clips + playlists (D69)
            .make_clip_unique => {
                const c = p.selClip() orelse return app.say("Select a clip first", .{});
                if (core.project.linkCount(&app.project, c) == 0) return app.say("The clip is not linked", .{});
                _ = try app.applyCommand(.{ .make_clip_unique = .{ .clip = c } });
            },
            .duplicate_clip_linked, .duplicate_clip_copy => {
                const c = p.selClip() orelse return app.say("Select a clip first", .{});
                const end = switch (core.project.findAnyClip(&app.project, c).?) {
                    .audio => |l| blk: {
                        const x = app.project.tracks.items[l.track].clips.items[l.clip];
                        break :blk x.start + x.length;
                    },
                    .midi => |l| blk: {
                        const x = app.project.tracks.items[l.track].midi_clips.items[l.index];
                        break :blk x.start + x.length;
                    },
                };
                _ = try app.applyCommand(.{ .duplicate_clip = .{ .clip = c, .start = end, .linked = act == .duplicate_clip_linked } });
            },
            .toggle_take_lanes => {
                const id = track orelse return app.say("Select a track first", .{});
                const t = app.project.findTrack(id) orelse return error.NotFound;
                if (!t.show_lanes and t.playlists.items.len == 0) _ = try app.applyCommand(.{ .add_playlist = .{ .track = id } });
                _ = try app.applyCommand(.{ .set_track_lanes_shown = .{ .track = id, .on = !t.show_lanes } });
            },
            .new_playlist, .duplicate_playlist => {
                const id = track orelse return app.say("Select a track first", .{});
                _ = try app.applyCommand(.{ .add_playlist = .{ .track = id, .duplicate = act == .duplicate_playlist } });
                _ = try app.applyCommand(.{ .set_track_lanes_shown = .{ .track = id, .on = true } });
            },
            .play => try app.transport(.play),
            .stop => try app.transport(.stop),
            .record => try app.transport(.{ .record = true }),
            .toggle_loop => {
                if (!app.core.loop.on and app.core.loop.end <= app.core.loop.start) {
                    app.core.loop.start = 0;
                    app.core.loop.end = core.time.bars(4, app.project.beats_per_bar);
                }
                try app.transport(.{ .loop = .{ .on = !app.core.loop.on } });
            },
            .punch_in => try app.core.setPunch(!app.core.punch_in, app.core.punch_out),
            .punch_out => try app.core.setPunch(app.core.punch_in, !app.core.punch_out),
            .tap_tempo => _ = try app.core.tapTempo(app.core.now()),
            .capture_midi => {
                const tr: ?core.Id = if (track) |id| (if (app.project.trackIndex(id)) |i| (if (app.project.tracks.items[i].kind == .midi) id else null) else null) else null;
                const x = app.core.captureMidi(tr) catch |e| return app.say("Capture MIDI: {s}", .{switch (e) {
                    error.NothingPlayed => "nothing played on the MIDI input yet",
                    error.NoMidiTrack => "add or arm a MIDI track first",
                    else => @errorName(e),
                }});
                _ = x;
            },
            .undo => _ = try app.undo(),
            .redo => _ = try app.redo(),
            .add_track => _ = try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("Track") } }),
            .remove_track => _ = try app.applyCommand(.{ .remove_track = .{ .track = track orelse return app.say("Select a track first", .{}) } }),
            .mute_track, .solo_track, .arm_track => {
                const id = track orelse return app.say("Select a track first", .{});
                const t = app.project.findTrack(id) orelse return error.NotFound;
                _ = try app.applyCommand(switch (act) {
                    .mute_track => .{ .set_track_mute = .{ .track = id, .on = !t.mute } },
                    .solo_track => .{ .set_track_solo = .{ .track = id, .on = !t.solo } },
                    else => .{ .set_track_arm = .{ .track = id, .on = !t.arm } },
                });
            },
            .add_lane => _ = try app.applyCommand(.{ .add_shaper_lane = .{ .track = track orelse return app.say("Select a track first", .{}) } }),
            // Untitled (still in its temp session folder): ask where it goes, like Save As
            .save => try app.startUiLong(.{ .save = if (app.isUntitled()) try p.askPath(.save_as) else app.folder }),
            .new_project => {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                const f = try app.newProject(null, arena.allocator());
                app.say("New project {s}", .{f});
            },
            .render => {
                const out = try std.fmt.allocPrint(p.scratch.allocator(), "{s}/render.wav", .{app.folder});
                try app.startUiLong(.{ .render_offline = .{ .range = .{ .start = 0, .end = @import("engine").engine.projectEnd(&app.project) }, .path = out } });
            },
            .reveal_logs => try app.revealLogs(),
            .auto_record => try app.autoRecord(!app.core.rec.armed, if (app.core.rec.mode == .latch) .latch else .touch),
            .open_path => try app.startUiLong(.{ .open = try p.needPath(text, act) }),
            .open_als => try app.startUiLong(.{ .open_als = .{ .path = try p.needPath(text, act) } }),
            .export_als => {
                const path = try p.needPath(text, act);
                var ar = std.heap.ArenaAllocator.init(app.gpa);
                defer ar.deinit();
                const r = try app.exportAls(path, ar.allocator());
                app.say("Wrote {s}: {d} tracks, {d} clips, {d} plug-ins; {d} things not exported (see log)", .{ std.fs.path.basename(path), r.tracks, r.audio_clips + r.midi_clips, r.plugins, r.lines.len });
            },
            .export_dawproject => {
                const path = try p.needPath(text, act);
                var ar = std.heap.ArenaAllocator.init(app.gpa);
                defer ar.deinit();
                const n_tracks = try app.exportDawproject(path, ar.allocator());
                app.say("Wrote {s}: {d} tracks (DAWproject 1.0)", .{ std.fs.path.basename(path), n_tracks });
            },
            .open_dawproject => {
                const path = try p.needPath(text, act);
                const n_tracks = try app.importDawproject(path);
                app.say("Imported {s}: {d} track(s) (DAWproject 1.0)", .{ std.fs.path.basename(path), n_tracks });
            },
            .open_aaf => try app.startUiLong(.{ .open_aaf = .{ .path = try p.needPath(text, act) } }),
            .export_aaf, .export_aaf_linked => {
                const path = try p.needPath(text, act);
                var ar = std.heap.ArenaAllocator.init(app.gpa);
                defer ar.deinit();
                const r = try app.exportAaf(path, act == .export_aaf, ar.allocator());
                app.say("Wrote {s}: {d} tracks, {d} clips, {d} media file(s); {d} things not exported (see log)", .{ std.fs.path.basename(path), r.tracks, r.clips, r.media, r.lines.len });
            },
            .save_as => try app.startUiLong(.{ .save = try p.needPath(text, act) }),
            .render_to => try app.startUiLong(.{ .render_offline = .{ .range = .{ .start = 0, .end = if (app.win) |w| w.view.arr.end_marker orelse @import("engine").engine.projectEnd(&app.project) else @import("engine").engine.projectEnd(&app.project) }, .path = try p.needPath(text, act) } }),
            .import_audio => try app.importAt(try p.needPath(text, act), track, app.engine.snapshot().playhead),
            .import_midi => try app.importAt(try p.needPath(text, act), track, app.engine.snapshot().playhead),
            .export_midi, .export_midi_clip => {
                const path = try p.needPath(text, act);
                const clip: ?core.Id = if (act == .export_midi) null else blk: {
                    const w = app.win orelse return app.say("No window", .{});
                    break :blk w.view.pr.clip orelse return app.say("Open a MIDI clip in the piano roll first", .{});
                };
                const n = try app.exportMidi(path, clip);
                app.say("Wrote {d} note(s) to {s}", .{ n, path });
            },
            .set_tempo => _ = try app.applyCommand(.{ .set_tempo = .{ .bpm = tempoArg(text) orelse return error.BadValue } }),
            .add_midi_track => _ = try app.applyCommand(.{ .add_track = .{ .name = core.Name.from("MIDI"), .color = 0x9b7bff, .kind = .midi } }),
            .add_midi_clip => {
                const id = track orelse return app.say("Select a track first", .{});
                const bar = core.time.bars(1, app.project.beats_per_bar);
                const at = @divFloor(app.engine.snapshot().playhead, bar) * bar;
                const c = try app.applyCommand(.{ .add_midi_clip = .{ .track = id, .start = at, .length = bar } });
                if (app.win) |w| ui.view.piano.open(&w.view, &app.project, c.created);
            },
            .open_piano_roll => {
                const w = app.win orelse return app.say("No window", .{});
                var clip: ?core.Id = w.view.pr.sel_clip;
                if (clip == null) if (track) |id| if (app.project.findTrack(id)) |t| if (t.midi_clips.items.len > 0) {
                    clip = t.midi_clips.items[0].id;
                };
                if (clip) |c| ui.view.piano.open(&w.view, &app.project, c) else w.view.bottom = .piano;
            },
            .next_scale, .next_chord, .set_scale => {
                const w = app.win orelse return app.say("No window", .{});
                const s = &w.view.pr;
                switch (act) {
                    .next_scale => s.mode = @enumFromInt((@intFromEnum(s.mode) + 1) % @typeInfo(ui.view.piano.ScaleMode).@"enum".fields.len),
                    .next_chord => s.chord = @enumFromInt((@intFromEnum(s.chord) + 1) % @typeInfo(ui.view.piano.Chord).@"enum".fields.len),
                    else => {
                        const a = scaleArg(text) orelse return error.BadValue;
                        s.root = a.root;
                        s.mode = a.mode;
                    },
                }
                app.say("Scale {s} · chord {s}", .{ @tagName(s.mode), @tagName(s.chord) });
            },
            .toggle_mpe => {
                const id = track orelse return app.say("Select a track first", .{});
                const t = app.project.findTrack(id) orelse return error.NotFound;
                _ = try app.applyCommand(.{ .set_track_mpe = .{ .track = id, .on = !t.mpe } });
            },
            // M5 MIDI
            .add_sampler, .add_drum_rack, .add_specimen, .add_station => {
                const id = track orelse return app.say("Select a track first", .{});
                const kind: core.project.DeviceKind = switch (act) {
                    .add_sampler => .sampler,
                    .add_drum_rack => .drums,
                    .add_station => .station,
                    else => .specimen,
                };
                _ = try app.applyCommand(.{ .set_instrument = .{ .track = id, .kind = kind } });
            },
            .load_inst_preset => {
                const id = track orelse return app.say("Select a track first", .{});
                const name = presetArg(text) orelse return error.BadValue;
                const t = app.project.findTrack(id) orelse return error.NotFound;
                const i = core.project.instrumentIndex(t) orelse return app.say("No instrument on this track", .{});
                const dev = t.devices.items[i].id;
                const r = try @import("inst_ctl.zig").presetLoad(app, p.scratch.allocator(), dev, name);
                app.say("Preset {s}: {d} zones, {d} pads", .{ name, r.zones, r.pads });
            },
            .humanize_notes, .glue_notes, .split_notes, .strum_notes, .arpeggiate_notes, .quantize_swing, .fold_rows, .next_lane, .step_seq, .set_lane => {
                const w = app.win orelse return app.say("No window", .{});
                const v = &w.view;
                const pr = ui.view.piano;
                switch (act) {
                    .fold_rows => v.pr.fold = !v.pr.fold,
                    .next_lane => pr.nextLane(&v.pr),
                    .set_lane => {
                        const l = laneArg(text) orelse return error.BadValue;
                        v.pr.lane = l.kind;
                        if (l.kind == .cc) v.pr.cc = l.cc;
                    },
                    .step_seq => pr.openSteps(v),
                    else => {
                        const which: ui.view.PrAct = switch (act) {
                            .humanize_notes => .humanize,
                            .glue_notes => .glue,
                            .split_notes => .split,
                            .strum_notes => .strum,
                            .arpeggiate_notes => .arp,
                            else => .quantize,
                        };
                        if (act == .quantize_swing and v.pr.swing == 0) v.pr.swing = 0.5;
                        _ = try app.applyCommand(pr.toolCmd(v, &app.project, p.scratch.allocator(), which, .{}) orelse return app.say("Open a MIDI clip first", .{}));
                    },
                }
            },
            .quantize_notes, .quantize_notes_half, .legato_notes, .duplicate_notes, .select_all_notes => {
                const w = app.win orelse return app.say("No window", .{});
                const v = &w.view;
                const pr = ui.view.piano;
                const a = p.scratch.allocator();
                switch (act) {
                    .select_all_notes => {
                        const cl = pr.clipOf(&app.project, v.pr.clip orelse return app.say("Open a MIDI clip first", .{})) orelse return;
                        v.pr.sel.clearRetainingCapacity();
                        for (cl.nt.notes.items) |n| if (n.clip == cl.key) try v.pr.sel.put(v.gpa, n.id, {});
                    },
                    .duplicate_notes => {
                        pr.copySel(v, &app.project);
                        _ = try app.applyCommand(pr.pasteCmd(v, &app.project, a, .duplicate) orelse return app.say("Select notes first", .{}));
                    },
                    .legato_notes => _ = try app.applyCommand(pr.legatoCmd(v, &app.project, a) orelse return app.say("Open a MIDI clip first", .{})),
                    else => _ = try app.applyCommand(pr.quantizeCmd(v, &app.project, a, if (act == .quantize_notes_half) 0.5 else 1) orelse return app.say("Open a MIDI clip first", .{})),
                }
            },
            .set_midi_input => {
                const id = track orelse return app.say("Select a track first", .{});
                const t = app.project.findTrack(id) orelse return error.NotFound;
                const arg = midiArg(text, "in") orelse return error.BadValue;
                var dev: []const u8 = "";
                if (!std.ascii.eqlIgnoreCase(arg, "all")) {
                    const names = try app.midiSources(p.scratch.allocator());
                    dev = for (names) |nm| {
                        if (std.ascii.indexOfIgnoreCase(nm, arg) != null) break nm;
                    } else arg; // not connected now: keep the name (it filters once the device appears)
                }
                _ = try app.applyCommand(.{ .set_track_midi_input = .{ .track = id, .device = core.Name.from(dev), .channel = t.midi_in_channel } });
                app.say("MIDI input: {s}", .{if (dev.len > 0) dev else "all devices"});
            },
            .set_midi_channel => {
                const id = track orelse return app.say("Select a track first", .{});
                const t = app.project.findTrack(id) orelse return error.NotFound;
                const arg = midiArg(text, "channel") orelse return error.BadValue;
                const ch: u8 = if (std.ascii.eqlIgnoreCase(arg, "all")) 0 else std.fmt.parseInt(u8, arg, 10) catch return error.BadValue;
                if (ch > 16) return error.BadValue;
                _ = try app.applyCommand(.{ .set_track_midi_input = .{ .track = id, .device = t.midi_in_device, .channel = ch } });
            },
        }
    }

    /// Path argument with `~` expanded (into the scratch arena); none typed = the file dialog
    /// for `act` (error.Cancelled when the user cancels it).
    fn needPath(p: *Palette, text: []const u8, act: Action) ![]const u8 {
        const path = pathArg(text) orelse return p.askPath(act);
        if (path[0] == '~') {
            const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else return error.NoPath;
            return std.fmt.allocPrint(p.scratch.allocator(), "{s}{s}", .{ home, path[1..] });
        }
        return path;
    }

    fn askPath(p: *Palette, act: Action) ![]const u8 {
        return askPathFor(p, act);
    }
};

const audio_dialog_exts = [_][]const u8{ "wav", "wave", "aif", "aiff", "aifc", "flac", "mp3", "m4a", "caf" };

fn firstPath(x: []const []const u8) ?[]const u8 {
    return if (x.len > 0) x[0] else null;
}

/// The file dialog an action without a typed path opens.
fn askPathFor(p: *Palette, act: Action) ![]const u8 {
    const app = p.app;
    const a = p.scratch.allocator();
    const name = app.project.name.slice();
    const nm = struct {
        fn f(al: std.mem.Allocator, n: []const u8, ext: []const u8) []const u8 {
            return std.fmt.allocPrint(al, "{s}.{s}", .{ if (n.len > 0) n else "Untitled", ext }) catch "";
        }
    }.f;
    const got: ?[]const u8 = switch (act) {
        .open_path => firstPath(try app.openFiles(a, .{ .kind = .project, .title = "Open project", .exts = &.{"3daw"}, .folders = true })),
        .open_als => firstPath(try app.openFiles(a, .{ .kind = .interchange, .title = "Import Ableton set", .exts = &.{"als"} })),
        .open_aaf => firstPath(try app.openFiles(a, .{ .kind = .interchange, .title = "Import AAF", .exts = &.{"aaf"} })),
        .import_audio => firstPath(try app.openFiles(a, .{ .kind = .audio, .title = "Import audio", .exts = &audio_dialog_exts })),
        .import_midi => firstPath(try app.openFiles(a, .{ .kind = .midi, .title = "Import MIDI file", .exts = &.{ "mid", "midi", "smf" } })),
        .export_stems => firstPath(try app.openFiles(a, .{ .kind = .export_folder, .title = "Folder for the stems", .folders_only = true })),
        .save_as => try app.saveFile(a, .{ .kind = .project, .title = "Save project as", .name = nm(a, name, "3daw"), .ext = "3daw" }),
        .save_copy => try app.saveFile(a, .{ .kind = .project, .title = "Save a copy", .name = nm(a, name, "copy.3daw"), .ext = "3daw" }),
        .export_als => try app.saveFile(a, .{ .kind = .interchange, .title = "Export Ableton set", .name = nm(a, name, "als"), .ext = "als" }),
        .export_dawproject => try app.saveFile(a, .{ .kind = .interchange, .title = "Export DAWproject", .name = nm(a, name, "dawproject"), .ext = "dawproject" }),
        .open_dawproject => firstPath(try app.openFiles(a, .{ .kind = .interchange, .title = "Import DAWproject", .exts = &.{"dawproject"} })),
        .export_aaf, .export_aaf_linked => try app.saveFile(a, .{ .kind = .interchange, .title = "Export AAF", .name = nm(a, name, "aaf"), .ext = "aaf" }),
        .render_to, .export_mixdown => try app.saveFile(a, .{ .kind = .export_audio, .title = "Render to", .name = nm(a, name, "wav"), .ext = "wav" }),
        .export_midi, .export_midi_clip => try app.saveFile(a, .{ .kind = .midi, .title = "Export MIDI file", .name = nm(a, name, "mid"), .ext = "mid" }),
        else => return error.NoPath,
    };
    return got orelse error.Cancelled;
}

test "palette text helpers" {
    try std.testing.expect(matches("new tr", "New track"));
    try std.testing.expect(!matches("new x", "New track"));
    try std.testing.expectEqualStrings("/a b/Song.3daw", pathArg("open /a b/Song.3daw").?);
    try std.testing.expectEqualStrings("~/x.als", pathArg("als ~/x.als").?);
    try std.testing.expect(pathArg("a/b") == null);
    try std.testing.expectEqual(@as(?f64, 128), Palette.tempoArg("tempo 128"));
    try std.testing.expectEqual(@as(?f64, 90.5), Palette.tempoArg("90.5 bpm"));
    try std.testing.expect(Palette.tempoArg("track 2") == null);
}

test "palette score: tiers stay ordered; within a tier the closer title wins (UX audit)" {
    const s = Palette.score;
    try std.testing.expect(s("rev", "Reverb") > s("rev", "Reveal logs in Finder"));
    try std.testing.expect(s("rev", "Reveal logs in Finder") > s("rev", "AUMatrixReverb")); // prefix > substring
    try std.testing.expect(s("eq", "EQ") == 1);
    try std.testing.expect(s("eq", "EQ Eight") < 1);
    try std.testing.expect(s("time", "Shaper: Time") < s("time", "Time stretch"));
}


/// docs/export.md: options typed between "export mix" / "stems" and the path (the parser is
/// shared with the web build: `engine.export_.parseOptions`).
pub fn exportOpts(text: []const u8) struct { opts: mcp.ExportOpts, dry: bool = false, prefader: bool = false, mix: bool = false } {
    const o = @import("engine").export_.parseOptions(text);
    return .{ .opts = .{
        .format = switch (o.format) {
            .pcm16 => .wav16,
            .pcm24 => .wav24,
            .f32 => .wav32f,
        },
        .sample_rate = o.sample_rate,
        .dither = o.dither,
        .normalize_db = o.normalize_db,
        .loudness_lufs = o.loudness_lufs,
        .tail_s = o.tail_s,
        .tail_auto = o.tail_auto,
    }, .dry = o.dry, .prefader = o.prefader, .mix = o.mix };
}

test "export options from palette text" {
    const o = exportOpts("export mix 16 44.1k -14 lufs norm -1 tail");
    try std.testing.expectEqual(mcp.ExportFormat.wav16, o.opts.format);
    try std.testing.expectEqual(@as(?u32, 44_100), o.opts.sample_rate);
    try std.testing.expect(o.opts.tail_auto);
}
