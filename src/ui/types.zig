//! Public types of the 3DAW UI library (WS-D, M1). Pure data; no GPU, no OS.
const std = @import("std");
const core = @import("core");

/// What the engine reports each frame (the app fills it from `engine.snapshot()`).
pub const Meter = struct {
    /// Linear peak per channel, 0..1+ (values above 1 show as clipping).
    peak: [2]f32 = .{ 0, 0 },
    /// D174 (Main only): RMS per channel since the last status, linear.
    rms: [2]f32 = .{ 0, 0 },
    /// D75: the track's session state.
    sess: SessView = .{},
};

/// D75: one track's session state as the engine last reported it.
pub const SessView = struct {
    /// Playing session clip (0 = none), queued clip (0 = none) or a queued stop.
    clip: core.Id = 0,
    queued: core.Id = 0,
    queued_stop: bool = false,
    /// Loop position of the playing clip, 0..1.
    phase: f32 = 0,
    /// The track follows the session (not the arrangement).
    on: bool = false,
};

/// D75: Session view actions (transport, not undo steps).
pub const SessionReq = union(enum) {
    launch: struct { clip: core.Id, release: bool = false },
    stop_track: core.Id,
    scene: core.Id,
    stop_all,
    back_to_arrangement,
    capture: bool,
    slot_record: struct { track: core.Id, scene: core.Id },
    /// Live's Session Record button: record into the slots of every armed track in `scene`
    /// (0 = the first scene), or the next scene down whose slots are free (a new scene when
    /// none is); pressed while recording it ends the recording and the new clips play on.
    session_record: struct { scene: core.Id = 0 },
};

/// D110: one live note-on on an armed MIDI track (song time of the key press).
pub const LiveNote = struct { track: core.Id, tick: core.Tick, key: u8, velocity: f32 };

pub const Status = struct {
    playhead: core.Tick = 0,
    playing: bool = false,
    recording: bool = false,
    loop_on: bool = false,
    /// Live's punch switches.
    punch_in: bool = false,
    punch_out: bool = false,
    /// Metronome (O): on, and its level in dB.
    metronome: bool = false,
    metronome_db: f32 = -6,
    /// Live's MIDI Arrangement Overdub switch and the held tempo Nudge (-1 / 0 / +1).
    overdub: bool = false,
    nudge: i8 = 0,
    loop_start: core.Tick = 0,
    loop_end: core.Tick = 0,
    /// One meter per track, in `project.tracks` order. Shorter slices are allowed (rest = silent).
    meters: []const Meter = &.{},
    master: Meter = .{},
    /// Settings ▸ Updates (D112).
    update: UpdateView = .{},
    /// D139: Ableton Link (the shell fills it; the web build leaves `available` false).
    link: LinkView = .{},
    /// Optional engine load 0..1 shown in the transport bar.
    cpu: f32 = 0,
    /// One-line status shown in the transport bar (.als import summary, preview errors,
    /// render done …). The UI copies it each frame; empty = nothing shown.
    message: []const u8 = "",
    /// D177 J4: changes whenever a message is (re)posted, the same text included (0 = unknown).
    message_seq: u64 = 0,
    severity: Severity = .info,
    /// The running long job (render, export, save …) and its progress 0..1 (D111 sheet).
    job: ?JobView = null,

    // ---- M3 (D51, D52)
    /// Live values of parameters that are automated or modulated (normalised 0..1): `base` =
    /// automation/project value, `value` = with modulation. Drives the rings (D36: no easing).
    param_values: []const ParamValue = &.{},
    /// Current output of each modulator 0..1 (strip meters).
    mod_values: []const ModValue = &.{},
    /// Automation record armed (transport AUTO toggle; the app writes touch/latch from gestures).
    auto_record: bool = false,
    /// M5 FX: gain reduction (dB) of compressors / limiters / multiband bands, by device.
    fx_gr: []const FxGr = &.{},
    // ---- Reverb
    /// Display data of each reverb device (curves, live wet spectrum, decay trails).
    reverb: []const ReverbView = &.{},
    /// D79: display data of each analysis device (scope, correlation, spectrum, loudness, width).
    analysis: []const AnalysisView = &.{},
    /// D75: session → arrangement capture on; the slot being recorded into (0 = none).
    session_capture: bool = false,
    slot_rec_track: core.Id = 0,
    slot_rec_scene: core.Id = 0,
    // ---- Settings (R25)
    /// Settings ▸ Audio: devices, latencies, input meters, microphone access.
    audio: AudioView = .{},
    /// Settings ▸ Record: count-in, record quantisation, default warp mode, exclusive arm/solo.
    rec_prefs: RecordPrefs = .{},
    /// Settings ▸ MIDI: connected input ports and whether each feeds tracks.
    midi_ports: []const MidiPort = &.{},
    /// Takes being recorded right now: the clip grows with its waveform every frame.
    rec_live: []const RecLive = &.{},
    /// D110 3MAGIC: note-ons played live into armed MIDI tracks since the last frame.
    live_notes: []const LiveNote = &.{},
};

/// A take being recorded: one peak / RMS value per `block_ticks` from `start` (latency-compensated,
/// where the clip will land).
pub const RecLive = struct {
    track: core.Id,
    start: core.Tick,
    block_ticks: f64,
    peak: []const f32,
    rms: []const f32,
};

// ---- Settings (docs/research/R25-live-preferences.md)

pub const max_audio_inputs = 16;

pub const AudioDevice = struct { uid: []const u8, name: []const u8, in_ch: u16, out_ch: u16 };

/// Microphone permission of the process that launched 3DAW (macOS privacy).
pub const MicAccess = enum { unknown, granted, denied, not_asked };

pub const AudioView = struct {
    running: bool = false,
    driver: []const u8 = "CoreAudio",
    devices: []const AudioDevice = &.{},
    /// Selected devices ("" = follow the system default); `input_on` false = "No input".
    in_uid: []const u8 = "",
    out_uid: []const u8 = "",
    input_on: bool = true,
    /// Devices actually open ("" = none).
    in_name: []const u8 = "",
    out_name: []const u8 = "",
    in_channels: u16 = 0,
    out_channels: u16 = 0,
    sample_rate: f64 = 0,
    /// Chosen rate that applies at the next start (0 = same as running).
    pending_rate: f64 = 0,
    buffer: u32 = 0,
    in_latency_ms: f32 = 0,
    out_latency_ms: f32 = 0,
    /// Round trip + driver error compensation: how far recorded takes move.
    overall_ms: f32 = 0,
    driver_comp_ms: f32 = 0,
    in_mask: u32 = 0xffff_ffff,
    out_pair: u8 = 0,
    /// Input peak per channel since the last frame (linear), `n_inputs` of them.
    n_inputs: u8 = 0,
    in_peaks: [max_audio_inputs]f32 = @splat(0),
    test_tone: bool = false,
    tone_db: f32 = -36,
    tone_hz: f32 = 440,
    cpu_sim: u8 = 0,
    mic: MicAccess = .unknown,
    /// TDAW_FAKE_INPUT: a generated signal replaces the device input.
    fake_input: bool = false,
    /// One line: what is wrong with input and how to fix it ("" = fine).
    problem: []const u8 = "",
    /// The audio keeps dropping out: the buffer to offer (0 = no offer) and how often it did.
    offer_buffer: u32 = 0,
    offer_count: u32 = 0,
};

/// Record quantisation grids (Settings ▸ Record), in 1/n of a whole note; 0 = none, T = triplet.
pub const rec_quant_labels = [_][]const u8{ "None", "1/4", "1/8", "1/8T", "1/16", "1/16T", "1/32" };

pub const RecordPrefs = struct {
    /// Bars played before recording starts (0 = none).
    count_in: u8 = 0,
    /// Index into `rec_quant_labels`: recorded MIDI note starts snap to that grid.
    rec_quant: u8 = 0,
    /// core.project.WarpMode new clips get (Live's default: Beats).
    warp_mode: core.project.WarpMode = .beats,
    exclusive_arm: bool = true,
    exclusive_solo: bool = true,
};

pub const MidiPort = struct { name: []const u8, on: bool };

/// A Settings change (the app applies it, saves settings.zon and reports it in Status).
pub const SettingsReq = union(enum) {
    /// Device by uid ("" = system default); `input_off` = "No input".
    in_device: []const u8,
    input_off,
    out_device: []const u8,
    sample_rate: f64,
    buffer: u32,
    /// "Not now" on the offer of a larger buffer (dropout_ui.zig).
    buffer_offer_no,
    in_channel: struct { ch: u8, on: bool },
    out_pair: u8,
    driver_comp_ms: f32,
    test_tone: bool,
    tone_db: f32,
    tone_hz: f32,
    cpu_sim: u8,
    count_in: u8,
    rec_quant: u8,
    warp_mode: core.project.WarpMode,
    exclusive_arm: bool,
    exclusive_solo: bool,
    midi_port: struct { index: u8, on: bool },
    /// Settings ▸ Updates (D112 / D199, src/app/update.zig)
    update_check,
    update_install,
    update_relaunch,
    update_auto: bool,
    update_live: bool,
    /// D139 Settings ▸ Link (Live's Link/Tempo/MIDI preferences; the control bar's Link switch).
    link: bool,
    link_start_stop: bool,
};

/// D139: the Link session as the control bar and Settings ▸ Link show it.
pub const LinkView = struct {
    /// This build has the Link SDK (false on the web: the switch explains why).
    available: bool = false,
    on: bool = false,
    start_stop: bool = false,
    /// Other apps in the session.
    peers: u32 = 0,
    /// Play was pressed and the transport waits for the session's next bar.
    waiting: bool = false,
};

/// Settings ▸ Updates: the packaged app's update state (D112).
pub const UpdatePhase = enum { off, idle, checking, up_to_date, available, too_new_macos, installing, ready, failed };
pub const UpdateView = struct {
    phase: UpdatePhase = .off,
    /// This build ("0.1.2345") and the release found ("" before a check).
    current: []const u8 = "",
    found: []const u8 = "",
    /// Release notes' first line, or why the last check/install failed.
    note: []const u8 = "",
    auto: bool = true,
    /// D199: fast live tester channel (3die.fr/3daw/updates/) vs GitHub Releases.
    live: bool = true,
};

// ---- D79 analysis devices: what the panels draw, computed by the app (dsp.analysis.analyze)
// from each device's pass-through tap. Sizes match dsp.analysis (asserted in the app).
pub const analysis_bins = 128;
pub const analysis_pts = 512;
pub const analysis_rows = 160;
pub const analysis_hist = 480;
pub const AnalysisView = struct {
    dev: core.Id = 0,
    live: bool = false,
    /// gain-applied L/R samples (oldest first)
    n_pts: u16 = 0,
    pts_l: [analysis_pts]f32 = @splat(0),
    pts_r: [analysis_pts]f32 = @splat(0),
    scope_gain: f32 = 1,
    /// smoothed correlation −1..1, width (0 mono, 1 uncorrelated), balance −1..1
    corr: f32 = 0,
    width: f32 = 0,
    balance: f32 = 0,
    /// raw window values (MCP / tests)
    corr_now: f32 = 0,
    mid_rms: f32 = 0,
    side_rms: f32 = 0,
    /// width per band: lows < 250 Hz, mids, highs > 4 kHz
    band_width: [3]f32 = @splat(0),
    /// dB per log bin 20 Hz … 20 kHz (tilted), peak hold
    spec_db: [analysis_bins]f32 = @splat(-140),
    peak_db: [analysis_bins]f32 = @splat(-140),
    /// spectrogram rows (u8 0..255 over the device's range), `rows` × analysis_bins, newest
    /// written just before `spectro_head`
    spectro: []const u8 = &.{},
    spectro_head: usize = 0,
    /// correlation and short-term loudness history (frames), newest just before `hist_head`
    corr_hist: []const f32 = &.{},
    short_hist: []const f32 = &.{},
    hist_head: usize = 0,
    /// loudness (LUFS / LU / dBTP); -inf until enough audio
    momentary: f32 = -std.math.inf(f32),
    short_term: f32 = -std.math.inf(f32),
    integrated: f32 = -std.math.inf(f32),
    range: f32 = 0,
    true_peak: [2]f32 = @splat(-std.math.inf(f32)),
    max_momentary: f32 = -std.math.inf(f32),
    max_short_term: f32 = -std.math.inf(f32),
};

pub const FxGr = struct { dev: core.Id, gr: [3]f32 };

// ---- Reverb (D61): what the reverb panel draws, computed by the app (dsp.reverb.viewCurves /
// analyze) at `reverb_bins` log-spaced points 20 Hz … 20 kHz (the graph's own mapping).
pub const reverb_bins = 96;
pub const ReverbView = struct {
    dev: core.Id,
    /// Decay-rate EQ as a ratio of the decay time (1 = 100 %).
    decay_eq: [reverb_bins]f32 = @splat(1),
    /// Effective decay T60(f) / (Space × Decay Rate): room voicing + Brightness + decay EQ.
    decay_eff: [reverb_bins]f32 = @splat(1),
    post_db: [reverb_bins]f32 = @splat(0),
    /// Live wet output spectrum (dBFS) and its decay trails.
    spec_db: [reverb_bins]f32 = @splat(-140),
    trail_db: [reverb_bins]f32 = @splat(-140),
    /// RT60 at 1 kHz (s), the Space knob's readout.
    t60_1k: f32 = 0,
    /// Engine box running (spectrum valid).
    live: bool = false,
};

pub const ParamValue = struct { addr: core.project.ParamAddr, base: f32, value: f32 };
pub const ModValue = struct { modulator: core.Id, value: f32 };

/// M3 (D51): what any parameter is called and how its value reads. The app answers from the
/// built-in tables and the plugin host; without a provider the UI names built-ins itself and
/// plugin params through `PluginParams`.
pub const ParamDesc = struct { name: []const u8, unit: []const u8 = "", steps: u32 = 0, default: f32 = 0 };
pub const ParamInfo = struct {
    ctx: ?*anyopaque = null,
    describe: *const fn (ctx: ?*anyopaque, addr: core.project.ParamAddr) ?ParamDesc,
    /// Normalised value → display text (written into `buf`, returned slice).
    format: *const fn (ctx: ?*anyopaque, addr: core.project.ParamAddr, value: f32, buf: []u8) []const u8,
};

pub const Severity = enum { info, warn, err };

pub const Transport = union(enum) {
    play,
    stop,
    toggle_play,
    record,
    toggle_loop,
    locate: core.Tick,
    /// D162: the brace (and the switch when `on` is set; null keeps it). One undo step;
    /// `coalesce` ≠ 0 folds a drag's changes into one.
    set_loop: struct { start: core.Tick, end: core.Tick, on: ?bool = null, coalesce: u64 = 0 },
    /// Live's O: metronome on/off (null = toggle); level in dB (Settings ▸ Metronome).
    metronome: ?bool,
    metronome_level: f32,
    /// Live's Punch-In / Punch-Out switches (null = toggle).
    punch_in: ?bool,
    punch_out: ?bool,
    /// Live's Tap Tempo: one tap (the app stamps it).
    tap_tempo,
    /// Live's Capture MIDI onto this MIDI track (null: the armed / first MIDI track).
    capture_midi: ?core.Id,
    /// Live's tempo Nudge: -1 / +1 while Nudge Down / Up is held (the song plays slower /
    /// faster), 0 on release (back to the project tempo).
    nudge: i8,
    /// Live's MIDI Arrangement Overdub switch (null = toggle): recorded MIDI merges into the
    /// clip already there instead of laying a new clip over it.
    overdub: ?bool,
};

/// What `Window.frame` / `View.update` returns. The UI never edits the model: every edit is an
/// `.edit` the app applies with `core.History.do(…, cmd, coalesce)`.
pub const JobView = struct { kind: []const u8 = "", progress: f32 = 0 };

/// D111 render dialog → app: load this project's saved settings, render (the app asks where),
/// or cancel the running render. `go.tracks` points into View memory (valid until next frame).
pub const RenderDialogReq = union(enum) { load, go: core.render_opts.Request, cancel };

/// D120 missing media dialog (missing_ui.zig): what the app shows, one row per missing file.
pub const MissingRow = struct {
    media: core.MediaId = 0,
    name_buf: [48]u8 = undefined,
    name_len: u8 = 0,
    /// missing: not found yet; choose: several candidates (`sel` of `n`); found: relinked.
    state: enum { missing, choose, found } = .missing,
    n: u16 = 0,
    sel: u16 = 0,
    /// The candidate / found file (shown cut to fit).
    detail_buf: [160]u8 = undefined,
    detail_len: u8 = 0,

    pub fn name(r: *const MissingRow) []const u8 {
        return r.name_buf[0..r.name_len];
    }
    pub fn detail(r: *const MissingRow) []const u8 {
        return r.detail_buf[0..r.detail_len];
    }
};

pub const max_missing_rows = 24;

pub const MissingView = struct {
    rows: [max_missing_rows]MissingRow = undefined,
    n: usize = 0,
    /// All missing media (rows show the first `max_missing_rows`) and missing plug-ins.
    total: usize = 0,
    found: usize = 0,
    plugins: usize = 0,
    searching: bool = false,
    files_seen: u64 = 0,
};

pub const MissingReq = union(enum) {
    /// The folder panel, then a recursive search there.
    search_folder,
    /// Project folder and around it, the user library, recent folders.
    auto_search,
    /// The open panel for one file: it becomes that media (Locate keeps its name).
    locate: core.MediaId,
    /// Another file in its place (any name or length).
    replace: core.MediaId,
    /// Use candidate `idx` of a row that has several.
    pick: struct { media: core.MediaId, idx: u16 },
    /// Show candidate `idx` of a row (‹ ›).
    select: struct { media: core.MediaId, idx: u16 },
    close,
};

/// D119: the answer to "recover the unsaved work of the session that crashed?".
pub const RecoveryAnswer = enum { recover, discard };

/// D119: what the recovery dialog shows (set by the app at launch).
pub const RecoveryOffer = struct {
    name_buf: [96]u8 = undefined,
    name_len: usize = 0,
    when_buf: [32]u8 = undefined,
    when_len: usize = 0,
    /// Undo steps that come back with it.
    steps: u32 = 0,
    /// D124: older undo steps the backup did not keep (it holds the last 30).
    dropped: u32 = 0,
    untitled: bool = false,

    pub fn setName(o: *RecoveryOffer, s: []const u8) void {
        o.name_len = copyCut(&o.name_buf, s);
    }
    pub fn setWhen(o: *RecoveryOffer, s: []const u8) void {
        o.when_len = copyCut(&o.when_buf, s);
    }
    pub fn name(o: *const RecoveryOffer) []const u8 {
        return o.name_buf[0..o.name_len];
    }
    pub fn when(o: *const RecoveryOffer) []const u8 {
        return o.when_buf[0..o.when_len];
    }
    fn copyCut(dst: []u8, s: []const u8) usize {
        var n = @min(dst.len, s.len);
        while (n > 0 and n < s.len and (s[n] & 0xc0) == 0x80) n -= 1; // whole UTF-8 characters
        @memcpy(dst[0..n], s[0..n]);
        return n;
    }
};

pub const Request = union(enum) {
    /// `coalesce` != 0 for continuous drags: one drag = one undo step (core.History).
    edit: struct { cmd: core.Command, coalesce: u64 = 0 },
    /// M5 MIDI: play (`on`) / release a note on a track's instrument now (piano-roll audition).
    audition: struct { track: core.Id, key: u8, velocity: f32 = 0.8, on: bool },
    transport: Transport,
    /// Settings ▸ Audio / Record / MIDI (R25).
    settings: SettingsReq,
    /// D75: Session view launching (the app forwards it to the engine).
    session: SessionReq,
    /// Live-style arrangement edit (docs/live-workflow.md): one undo step. Slices point into
    /// View-owned memory and stay valid until the next frame.
    arrange: core.arrange.Request,
    /// R: reverse these audio clips (the shell renders the reversed sample, then swaps it in).
    /// D118: with a valid `range` the clips of `tracks` are first cut at its edges and the
    /// audio parts inside it reversed (Live 12 manual §6.9: a time selection can be reversed).
    reverse: struct { clips: []const core.Id, tracks: []const core.Id = &.{}, range: core.arrange.Range = .{ .start = 0, .end = 0 } },
    undo,
    redo,
    /// Files dropped on the window (or injected). `paths` stay valid until the next frame.
    /// `track` = track under the drop point (null → new track), `at` = timeline position.
    import: struct { paths: []const []const u8, track: ?core.Id, at: core.Tick },
    /// Native instruments: audio files dropped on a sampler's zone map or a drum pad (each file
    /// a zone; on a drum rack the files fill `pad`, then the next pads).
    inst_sample: struct { device: core.Id, pad: ?u8 = null, note: ?u8 = null, start: ?u8 = null, paths: []const []const u8 },
    /// D117 browser Places ▸ Add Folder…: the app asks for a folder (open panel, folders only)
    /// and hands it back with `live_browser_ui.addFolder`, which indexes it under Places.
    browser_add_folder,
    /// Sampler Rack: "Pick files…" (the open panel, several files or folders) → fill empty pads
    /// from `start`, or replace the pad at `note`.
    rack_pick: struct { device: core.Id, note: ?u8 = null, start: u8 = 36 },
    /// D110 3MAGIC: load a factory / user instrument preset into a native instrument (a drums
    /// output gets a kit). `name` points into View memory (valid until the next frame).
    inst_preset: struct { device: core.Id, name: []const u8 },
    /// The newest undo step, made of edits under `key` (several commands), is named `label`
    /// (snake_case; the History panel shows it with spaces), e.g. the Lab's "breed_specimen".
    label_step: struct { key: u64, label: []const u8 },
    /// D142 Specimen Lab: export (`save`) or import (`open`) a `.specimen.json` (file dialog).
    specimen_file: struct { device: core.Id, op: enum { save, open } },
    /// ⌘S (Untitled: asks where), ⇧⌘S, ⌘O: the file dialogs (platform.file_dialog).
    /// D177 J2: the File menu's (and ⌘N / ⌘O / ⌘S / ⇧⌘S) file actions.
    file_action: enum { save, save_as, open, new, save_copy, export_als, import_dawproject, export_dawproject },
    /// R39 Helix ATG Slice: sonify PDB 8EE9's 5'-ATG-3' duplex into a MIDI clip on the selected/new MIDI track.
    sonify_helix: struct { scale: u8 },
    /// D111 ⌘R render dialog.
    render_dialog: RenderDialogReq,
    /// D130: the track header menu's Freeze Track / Unfreeze Track / Flatten (Live's): freeze
    /// renders on a worker and keeps the audio as project media.
    track_render: struct { track: core.Id, op: enum { freeze, unfreeze, flatten } },
    /// D119 crash recovery dialog: recover or discard the crashed session's unsaved work.
    recovery: RecoveryAnswer,
    /// D120 missing media dialog.
    missing_media: MissingReq,
    /// Sampler Rack: a browser row (local sample) dropped on the rack: like a file drop.
    rack_item: struct { device: core.Id, note: ?u8 = null, start: u8 = 36, section: PaletteSection, key: u64 },

    // ---- M2
    /// ⌘K: run the item (⏎ / click). The app maps it: action → its command, device → add_device,
    /// plugin → add_plugin, track → select/reveal, sound → import at the playhead on `track`.
    palette_run: struct { section: PaletteSection, key: u64, track: ?core.Id },
    /// ⌘K result dragged onto the timeline (null track = new track).
    palette_drop: struct { section: PaletteSection, key: u64, track: ?core.Id, at: core.Tick },
    /// D188: a browser sample let go on a Session slot (null track = a new audio track).
    slot_drop: struct { section: PaletteSection, key: u64, track: ?core.Id, scene: core.Id },
    /// D188: a browser sample started to be dragged: the app answers with its length and
    /// waveform (`drop_ui.setPeek`) for the preview under the pointer.
    drag_peek: struct { section: PaletteSection, key: u64 },
    /// Preview the selected sound row (D33); `preview_stop` when selection leaves it or ⌘K closes.
    preview: struct { key: u64 },
    preview_stop,
    /// Generic plugin parameter (plugin params are not in core.Project; the app forwards to the
    /// plugin instance). `gesture` brackets a drag for automation/undo grouping.
    plugin_param: struct { device: core.Id, param: u32, value: f32, gesture: Gesture },
    open_plugin_editor: struct { device: core.Id },
    /// Collaboration (D14/D15): start sharing (app creates the ticket and passes it back in
    /// `Presence.ticket`), join with a pasted ticket, leave, copy text to the clipboard.
    share,
    join: struct { ticket: []const u8 },
    leave_session,
    /// Collab polish: post to the session chat, replace the shared notes, mark chat as read,
    /// work offline / reconnect.
    chat_send: struct { text: []const u8 },
    notes_set: struct { text: []const u8 },
    chat_seen,
    go_offline: struct { on: bool },
    copy_text: struct { text: []const u8 },
    /// D77: the top-bar look toggle — Classic (Live-style default) ⇄ Console.
    toggle_theme,
    /// D78: switch the whole UI to a theme by id (a workspace that brings its own look).
    set_look: struct { id: []const u8 },

    // ---- M3
    /// A control bound to `addr` is being dragged (built-ins: alongside their edits; plugin params
    /// use `plugin_param.gesture`). The app writes touch/latch automation from these.
    param_gesture: struct { addr: core.project.ParamAddr, value: f32, gesture: Gesture },
    /// Transport AUTO button: arm/disarm automation recording.
    automation_record: struct { on: bool },
    /// "Save as panel" (D53): a starter ZON for the plugin, built from its parameters. The app
    /// writes `<uid>.zon` into the user panels folder (then hot reload picks it up).
    save_panel: struct { device: core.Id, uid: []const u8, zon: []const u8 },
    /// D94 pattern library: import `.zon` pattern files (`paths` empty = ask with the open
    /// panel; the app reads them and calls `patlib_ui.importText`), or save one (ZON text, the
    /// save panel asks where, `name` suggested).
    pattern_file: union(enum) { import: []const []const u8, export_zon: struct { name: []const u8, zon: []const u8 } },
    /// D54: host the in-process plugin's editor in this rect (window points, top-left origin),
    /// or remove it (`rect == null`). Sent when the docked area appears, moves/resizes or closes.
    dock_editor: struct { device: core.Id, rect: ?Rect4 },
    // M4 mixer: multi-command edits (the new track's id is only known to the app), one undo step
    /// Put `track` into a new group track created where it is (⌘G). D121: `tracks` (when not
    /// empty) = the whole selection (core.tracks.group); it points into View memory (one frame).
    group_track: struct { track: core.Id, tracks: []const core.Id = &.{} },
    /// A new return track at the bottom.
    add_return,
    // ---- EQ v2
    /// Band solo (listen) on an EQ device: the band index, or null to stop. Not an edit.
    eq_solo: struct { device: core.Id, band: ?u8 },
    /// Tune (D82/D87): analyse the device's clips into graph notes (`clip` = none: every clip),
    /// learn the singer's voicing curve from them, or go back to the default curve.
    tune_analyse: struct { device: core.Id, clip: core.Id = core.project.none },
    tune_learn: struct { device: core.Id },
    tune_forget: struct { device: core.Id },
    // ---- developer panels (src/ui/devtools): the app runs these
    /// Command line: run an MCP tool in-process; the result goes back via devtools.cmdOutput.
    dt_call: struct { tool: []const u8, args_json: []const u8 },
    /// Inspector: live theme patch (theme file JSON; "{}" = reset), or save it as a theme file.
    dt_theme: struct { json: []const u8, save: bool },
    /// Share a panel as a ticket (scrubbed, screenshot + version + OS added by the app).
    dt_share: struct { panel: DtPanel, note: []const u8, content: []const u8, screenshot: bool = true },
    /// D157: "Report an issue…" from a right-click: the note, the panel it was opened on (its id
    /// and bounds in window points), and the screenshot the user picked (none / just that panel,
    /// cropped to `crop` / the whole window). Sent as a ticket like `dt_share`, only on Send.
    dt_report: struct { panel: []const u8, note: []const u8, content: []const u8, shot: ReportShot = .panel, crop: [4]f32 = .{ 0, 0, 0, 0 } },
    /// Inspector: open the source file at a line in the user's editor.
    dt_open_source: struct { file: []const u8, line: u32 },
    /// R27 H3 History panel.
    history: HistoryReq,
    /// Native OS window snapping / fill / restore (double-click frame, ⌃⌥←/→/↩, View ▸ Window).
    window_snap: WindowSnap,
};

pub const WindowSnap = enum(u8) { fill_toggle, left_half, right_half, center };

/// R27 H3 History panel (history_ui.zig): the shell runs these on the project history.
pub const HistoryOp = enum(u8) {
    /// The project becomes the state at `node` (⌘Z right after jumps back).
    jump,
    /// ⌥⌘Z / ⇧⌥⌘Z: the state recorded just before / after, in time order across branches.
    chrono_back,
    chrono_fwd,
    /// Make branch `branch` current (the head goes to its tip).
    switch_branch,
    /// A new branch named `name` at `node` (empty = "Fork n"); the next edit grows it.
    fork,
    /// Name the version at `node` (empty = remove the name).
    name,
    rename_branch,
    /// D132: open the linked project `branch` (an index into the links).
    open_link,
    /// D132/D133: the linked project `branch` is missing: point to it (a folder dialog).
    locate_link,
    /// D133: search for the missing linked project `branch` by its id (near both projects).
    search_link,
    // ---- R27 H4
    /// Compare `node` (A; nil = the head) with `node_b` (B): the diff opens in the panel.
    compare,
    /// The plan for merging `node_b` into the head (conflicts listed in the panel).
    merge_plan,
    /// The plan for cherry-picking the change `node` → `node_b` (`node` nil = `node_b`'s parent).
    pick_plan,
    /// Apply the open plan: `choices[i]` = 't' takes theirs for conflict i (else mine). One undo step.
    apply_plan,
    /// Close the compare view / the plan.
    close_compare,
    /// A/B audio (the shell renders both nodes offline): render, select A (`node` 0) / B (1),
    /// play / stop through the normal output (only on the user's press).
    ab_render,
    ab_select,
    ab_play,
    ab_stop,
};
pub const HistoryReq = struct { op: HistoryOp, node: u32 = std.math.maxInt(u32), node_b: u32 = std.math.maxInt(u32), branch: u32 = std.math.maxInt(u32), name: []const u8 = "", choices: []const u8 = "" };

/// R27 H4: the A/B audio state the History panel shows (the shell fills it every frame).
pub const HistAb = struct {
    a: u32 = std.math.maxInt(u32),
    b: u32 = std.math.maxInt(u32),
    /// Both renders are in memory.
    ready: bool = false,
    /// 0 = A plays / would play, 1 = B.
    which: u8 = 0,
    playing: bool = false,
    seconds: f32 = 0,
    rms_db: [2]f32 = .{ -150, -150 },
    /// Peak of A − B (dBFS; −150 = identical).
    diff_db: f32 = -150,
};

/// The developer panels that can Share a ticket.
pub const DtPanel = enum(u8) { inspector, cmdline, syslog };
/// D157: what a report's screenshot shows (none: the D98 screenshot toggle is off).
pub const ReportShot = enum(u8) { none, panel, window };

pub const Rect4 = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Gesture = enum { begin, change, end };

pub const Mods = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    cmd: bool = false,
    _pad: u4 = 0,
};

/// M5 layout: `equal` is the =/+ key (zoom in), `minus` zooms out, `tab` (Shift+Tab collapses
/// the bottom area).
pub const Key = enum { v, space, delete, backspace, z, t, l, k, f, g, a, c, d, u, j, escape, enter, home, left, right, up, down, digit0, digit1, digit2, digit3, digit4, digit5, digit6, equal, minus, tab, other, b, e, h, i, m, n, o, p, r, s, w, x, digit7, digit8, digit9, slash, bracket_left, bracket_right, f12, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, page_up, page_down, y, semicolon, quote };

/// Mouse cursor the window shows (M5: resize over dividers/edges, hand over controls).
/// `stretch` (D118): Shift over a clip edge / a clip stretch (the OS shows its left-right arrows).
/// `copy`: an ⌥-drag that copies (macOS dragCopyCursor: the arrow with a "+").
pub const Cursor = enum { arrow, resize_ew, resize_ns, pointing_hand, open_hand, closed_hand, stretch, copy };

pub const Button = enum { left, right };

/// Input, from the OS or injected over MCP: both go through the same queue (R8).
/// Coordinates are window points, top-left origin.
pub const Event = union(enum) {
    pointer_down: struct { x: f32, y: f32, button: Button = .left, mods: Mods = .{}, clicks: u8 = 1 },
    pointer_move: struct { x: f32, y: f32, mods: Mods = .{} },
    pointer_up: struct { x: f32, y: f32, mods: Mods = .{} },
    scroll: struct { x: f32, y: f32, dx: f32, dy: f32, mods: Mods = .{} },
    /// Trackpad pinch (NSEvent magnification: + = spread = zoom in), at the pointer.
    magnify: struct { x: f32, y: f32, amount: f32 },
    key: struct { key: Key, mods: Mods = .{}, repeat: bool = false },
    /// A key released (the computer MIDI keyboard's note-offs).
    key_up: struct { key: Key },
    /// Paths are copied into the queue on `inject`.
    file_drop: struct { x: f32, y: f32, paths: []const []const u8 },
    /// Typed or pasted UTF-8 (only used while a text field has focus). Copied on `inject`.
    text: struct { text: []const u8 },
};

// ---- ⌘K palette (D32–D34)

pub const PaletteSection = enum { action, device, plugin, track, sound, clip, sample };

/// D50: ⌘K scopes. `all` = everything local (actions, devices, plugins, tracks, clips, local
/// samples), never online sounds; `online` = sound libraries only.
pub const PaletteScope = enum {
    all,
    actions,
    devices, // devices + plugins
    tracks, // tracks + clips
    samples, // local samples
    online, // sound libraries (D33)

    /// Whether a section belongs in this scope (the UI enforces it on every provider result).
    pub fn admits(s: PaletteScope, sec: PaletteSection) bool {
        return switch (s) {
            .all => sec != .sound,
            .actions => sec == .action,
            .devices => sec == .device or sec == .plugin,
            .tracks => sec == .track or sec == .clip,
            .samples => sec == .sample,
            .online => sec == .sound,
        };
    }
};

/// Licence classes shown as badges on sound rows (D34). Colours: cc0 → state.play,
/// cc_by/cc_by_sa → accent, cc_by_nc/other → state.warn (non-commercial/unknown warns on export).
pub const Licence = enum { cc0, cc_by, cc_by_sa, cc_by_nc, other };

pub const PaletteItem = struct {
    section: PaletteSection,
    /// The provider's own key; comes back in palette_run / palette_drop / preview.
    key: u64,
    title: []const u8,
    /// Author for sounds, format for plugins, shortcut or hint for actions.
    detail: []const u8 = "",
    licence: ?Licence = null,
    duration_s: f32 = 0,
    /// Relevance; in scope `all` the highest one is shown first as the top hit (ties: first).
    score: f32 = 0,
    /// D117 browser Places: a file or folder of a user folder (`key >= place_key`; `detail` is
    /// its absolute path): bytes, modification time (seconds since 1970) and whether a folder.
    size: u64 = 0,
    mtime_s: i64 = 0,
    is_dir: bool = false,
};

/// D117: keys at or above this are files / folders of the browser's Places (user folders),
/// indexed by the app (`key - place_key` = its index); run / drop imports the file.
pub const place_key: u64 = 1 << 62;

/// Strings are copied by the UI; the sink lives only during `query`.
pub const PaletteSink = struct {
    ctx: *anyopaque,
    addFn: *const fn (ctx: *anyopaque, item: PaletteItem) void,
    pub fn add(s: *const PaletteSink, item: PaletteItem) void {
        s.addFn(s.ctx, item);
    }
};

pub const PaletteProvider = struct {
    ctx: ?*anyopaque = null,
    /// D50: fill `sink` with `scope`'s results for `text` (prefix already stripped). Called when
    /// the text or scope changes and whenever `revision` changes (async results arrived).
    /// Return online sounds only for scope `online`; the UI drops anything outside the scope.
    query_scoped: ?*const fn (ctx: ?*anyopaque, text: []const u8, scope: PaletteScope, sink: *const PaletteSink) void = null,
    /// Deprecated (M2 B1): unscoped query; the UI filters its results by section.
    query: ?*const fn (ctx: ?*anyopaque, text: []const u8, sink: *const PaletteSink) void = null,
    revision: *const fn (ctx: ?*anyopaque) u64,
};

// ---- Plugins

pub const PluginParam = struct {
    id: u32,
    name: []const u8,
    /// Normalised 0..1.
    value: f32,
    display: []const u8 = "",
    /// 0 = continuous; n = n discrete steps.
    steps: u32 = 0,
};

/// Generic parameter list of a plugin device (R5: from the host instance).
pub const PluginParams = struct {
    ctx: ?*anyopaque = null,
    count: *const fn (ctx: ?*anyopaque, device: core.Id) u32,
    get: *const fn (ctx: ?*anyopaque, device: core.Id, index: u32) ?PluginParam,
    /// Whether the device's plug-in is running (null: unknown, treated as running).
    loaded: ?*const fn (ctx: ?*anyopaque, device: core.Id) bool = null,
};

// ---- Presence (D14, A5)

/// A position in model terms (peers scroll and zoom differently).
pub const PeerCursor = struct { track: core.Id, tick: core.Tick, y_frac: f32 = 0.5 };

/// The arrangement range a peer is looking at (collab polish: drawn as a band on the ruler,
/// and what "follow" copies).
pub const PeerView = struct { start: core.Tick, end: core.Tick, track: ?core.Id = null, ppq: f32 = 0 };

/// Which editor has a peer's focus (same order as collab.Presence.Editor).
pub const PeerEditor = enum(u8) { arrangement, session, mixer, piano, device, other };

pub const Peer = struct {
    /// Stable per user identity.
    id: u64,
    name: []const u8,
    /// 1..8 → tokens presence.1..8 (A5: hash of identity, re-picked on collision by collab).
    color: u8,
    cursor: ?PeerCursor = null,
    /// Selected entities: clips, MIDI clips, notes, scenes (ids are unique project-wide).
    selected_clips: []const core.Id = &.{},
    selected_track: ?core.Id = null,
    /// No input for presence.idle.fade → drawn at 40 % (instant, D36).
    idle: bool = false,
    /// The peer's own transport position (drawn as a playhead line in their colour).
    playhead: ?core.Tick = null,
    playing: bool = false,
    view: ?PeerView = null,
    editor: PeerEditor = .arrangement,
    /// MIDI clip open in the peer's piano roll.
    focus_clip: ?core.Id = null,
};

/// Link to the session host as this peer sees it.
pub const LinkState = enum { none, up, reconnecting, offline };

/// A media file referenced by the project that is not playable here yet.
pub const MediaWait = struct {
    id: core.MediaId,
    state: enum { fetching, failed, missing },
    done: u64 = 0,
    total: u64 = 0,
    /// Next automatic retry (ms), 0 = none scheduled.
    retry_ms: u32 = 0,
};

pub const ChatLine = struct { name: []const u8, color: u8 = 0, mine: bool = false, ts_ms: i64 = 0, text: []const u8 };

pub const Presence = struct {
    peers: []const Peer = &.{},
    sharing: bool = false,
    /// D177 J3: this user joined someone else's session (a guest); else they started sharing.
    guest: bool = false,
    /// Ticket for the Share dialog once the app created it.
    ticket: ?[]const u8 = null,
    // ---- collab polish
    link: LinkState = .none,
    /// Own changes not yet confirmed by any peer (shown while the link is down).
    pending: u64 = 0,
    media: []const MediaWait = &.{},
    chat: []const ChatLine = &.{},
    notes: []const u8 = "",
    notes_by: []const u8 = "",
    /// Chat messages from others not seen since the chat panel was last open.
    unread: u32 = 0,
};

/// What this user shows to peers (the app sends it through collab each frame it changes).
pub const LocalPresence = struct {
    cursor: ?PeerCursor = null,
    selected_clips: []const core.Id = &.{},
    selected_track: ?core.Id = null,
    editor: PeerEditor = .arrangement,
    view: PeerView = .{ .start = 0, .end = 0 },
    focus_clip: ?core.Id = null,
};

/// Shape evaluation for drawing (`dsp.shaper` should pass its own so UI and audio match;
/// default: built-in power-curve bend, see shaper_ui.zig).
pub const ShapeEval = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, shape: *const core.project.Shape, u: f32) f32,
};

/// D62: a shaper module's before/after scope from the engine (peaks folded over one cycle).
pub const shaper_scope_bins = 64;
pub const ShaperScope = struct {
    ctx: ?*anyopaque = null,
    /// [0] = input peaks, [1] = output peaks; false when the module has no running state.
    read: *const fn (ctx: ?*anyopaque, id: core.Id, out: *[2][shaper_scope_bins]f32) bool,
};

/// D194: a Synth Station's output (mono, oldest first) and its live sources per scene.
pub const StationLive = struct {
    pub const scope_len = 2048;
    pub const n_src = 41;
    ctx: ?*anyopaque = null,
    /// This build has the synth engine.
    available: bool = false,
    read: *const fn (ctx: ?*anyopaque, id: core.Id, out: *[scope_len]f32, src: *[2][n_src]f32) bool,
};

/// One mip level of a media summary (layout of `io.summary.Level`).
pub const SummaryLevel = struct {
    /// 2 per slice: peak | rms<<8 | centroid<<16, low | mid<<8 | high<<16.
    words: []const u32,
    /// 16 per slice: 64 log-frequency bins, u8 each.
    spectrum: []const u32,
};

pub const SummaryInfo = struct { sample_rate: f64, hop: u32, levels: u32 };

/// The app hands summaries to the UI per MediaId (backed by `io.summary.Summary`).
/// Both callbacks return null while a summary is not ready yet; the UI asks again later.
pub const SummaryProvider = struct {
    ctx: ?*anyopaque = null,
    info: *const fn (ctx: ?*anyopaque, media: core.MediaId) ?SummaryInfo,
    level: *const fn (ctx: ?*anyopaque, media: core.MediaId, k: u32) ?SummaryLevel,
};

/// D192: a track's audio after its shaper tools, summarised in pieces of song time.
pub const HeardPiece = struct {
    /// New for every new picture.
    gen: u64,
    sample_rate: f64,
    hop: u32,
    levels: u32,
    ctx: *const anyopaque,
    /// Valid until the end of the frame.
    level: *const fn (ctx: *const anyopaque, k: u32) SummaryLevel,
};

pub const HeardProvider = struct {
    ctx: ?*anyopaque = null,
    /// Song samples per piece.
    piece_frames: i64,
    /// null = no tool acts there, or the picture is not ready yet (ask again next frame).
    get: *const fn (ctx: ?*anyopaque, track: core.Id, k: u32) ?HeardPiece,
};

/// Clip view: the detected transients (onsets) of a media, source frames sorted, first = 0
/// (the app runs `dsp.stretch.detectOnsets`, the engine's Beats detector, on the summary worker).
/// Null while not ready (or none known: the web build); the UI asks again next frame.
pub const OnsetProvider = struct {
    ctx: ?*anyopaque = null,
    get: *const fn (ctx: ?*anyopaque, media: core.MediaId) ?[]const f64,
};

/// EQ response for the device panel (the app wraps `dsp.eq.curveDb`; the UI never imports dsp).
pub const ResponseFn = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, sample_rate: f64, freqs: []const f64, out_db: []f64) void,
};

// ---- EQ v2 (D61): curves and live analyzer data for the EQ editor (eq_ui.zig).

pub const eq_max_cols = 512;

/// One analyzer frame of an EQ device: log columns 10 Hz – 30 kHz (dB, tilted), the other
/// track's spectrum and the collision strength (0..1), live dynamic gains, the output peak.
pub const EqFrame = struct {
    cols: u16 = 0,
    has_pre: bool = false,
    has_post: bool = false,
    has_other: bool = false,
    pre: [eq_max_cols]f32 = @splat(-150),
    post: [eq_max_cols]f32 = @splat(-150),
    peak: [eq_max_cols]f32 = @splat(-150),
    other: [eq_max_cols]f32 = @splat(-150),
    collide: [eq_max_cols]f32 = @splat(0),
    dyn_db: [core.project.eq_bands]f32 = @splat(0),
    /// Linear output peak per channel since the last frame.
    out_peak: [2]f32 = .{ 0, 0 },
};

/// Tune graph editor: one analysed pitch frame of a clip (source frame, MIDI pitch, voicing).
pub const TunePt = struct { frame: i64, midi: f32, conf: f32 };

/// Tune graph editor data (appcore `tune_ctl`): the analysed pitch curve of a clip.
pub const TuneProvider = struct {
    ctx: *anyopaque,
    curve: *const fn (ctx: *anyopaque, device: core.Id, clip: core.Id) ?[]const TunePt,
};

pub const EqProvider = struct {
    ctx: ?*anyopaque = null,
    /// Summed response (stereo + mid + left bands) and each band's own response; `per_band` is
    /// eq_bands × freqs.len (band-major).
    curve: *const fn (ctx: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, scale: f32, sample_rate: f64, freqs: []const f64, total: []f64, per_band: []f64) void,
    /// Fill `out` for a device (false = no engine box / nothing new). `freeze` keeps the spectrum.
    frame: *const fn (ctx: ?*anyopaque, device: core.Id, cfg: *const core.project.EqConfig, cols: u16, freeze: bool, out: *EqFrame) bool,
};

pub const Options = struct {
    width: f32 = 1440,
    height: f32 = 900,
    title: [:0]const u8 = "3DAW",
    transparent: bool = false,
    /// Non-activating floating panel (benchmarks/CI: composited even over a full-screen app).
    float_panel: bool = false,
    /// `--offscreen`: the window exists (layout, input, offscreen screenshots) but is never
    /// shown, activated or presented to (tests that must not bring a window to the front).
    hidden: bool = false,
    /// Directory with `fonts/Inter-Regular.ttf`, `fonts/Inter-Medium.ttf` (see fetch-deps.sh).
    assets_dir: [:0]const u8 = "src/ui/deps",
    /// tokens.json variant used when no theme file loads ("dark" / "light").
    theme: []const u8 = "dark",
    /// D59/D76 theme id from `<tokens dir>/themes/<id>.json` ("" = tokens.json only).
    /// Classic (Live-style, R18 palette) is the default look (D77); Console a toggle away (D76).
    look: []const u8 = "classic",
    /// Theme folder; null = `themes/` next to the tokens file.
    themes_dir: ?[]const u8 = null,
    summaries: ?SummaryProvider = null,
    onsets: ?OnsetProvider = null,
    response: ?ResponseFn = null,
    eq_provider: ?EqProvider = null,
    tune_provider: ?TuneProvider = null,
    palette: ?PaletteProvider = null,
    plugin_params: ?PluginParams = null,
    shape_eval: ?ShapeEval = null,
    param_info: ?ParamInfo = null,
    shaper_scope: ?ShaperScope = null,
    station_live: ?StationLive = null,
    /// D192: clips as they sound after the tools (null: always the plain waveform).
    heard: ?HeardProvider = null,
};
