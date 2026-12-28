//! The seam between the MCP thread and the app.
//!
//! The MCP thread never touches the project, UI or engine. It turns each tool call into a typed
//! `Request`, wraps it in a `Job` and posts it to a `Mailbox`. The UI thread calls `service` once
//! per frame (after OS input, before animation/layout), which executes jobs by calling the app's
//! `Host` and completes them. The audio thread is never involved.
//!
//! Long jobs (render_offline, project_save, project_open): a host with `beginLong` takes the job
//! over (`Job.deferred`), runs the work on its own worker thread and later calls `completeLong`
//! from the UI thread. The MCP call still returns only when the work is done, but frames keep
//! running meanwhile, and `status_get` reports the job and its progress.
const std = @import("std");
const core = @import("core");
const codec = @import("codec.zig");

const Io = std.Io;
const Tick = core.Tick;
const Stringify = std.json.Stringify;

// ------------------------------------------------------------------ Host interface types

pub const Transport = union(enum) {
    play,
    stop,
    /// Move the playhead (ticks).
    locate: Tick,
    /// Arm/disarm global record (record-armed tracks record while playing).
    record: bool,
    loop: struct { on: bool, start: ?Tick = null, end: ?Tick = null },
    /// Metronome on/off and its level (dB).
    metronome: struct { on: bool, level_db: ?f32 = null },
    // ---- D75 Session view
    /// Press (or release) a session clip's launch button; its launch mode and quantisation apply.
    clip_launch: struct { clip: core.Id, release: bool = false },
    /// A track's clip stop button (global quantisation).
    track_stop: core.Id,
    /// Launch every clip of a scene (tracks with an empty slot there stop).
    scene_launch: core.Id,
    session_stop_all,
    /// Every track follows the arrangement again.
    back_to_arrangement,
    /// Record what the session plays into the arrangement (on/off).
    session_capture: bool,
    /// Record into a slot (arms the track); called again on the same slot: stop at the next step.
    slot_record: struct { track: core.Id, scene: core.Id },
};

/// D75: one track's session state.
pub const SessionTrack = struct {
    track: core.Id,
    /// Playing session clip (null = none).
    playing: ?core.Id = null,
    /// Queued clip launch (null = none); `queued_stop` = a stop is queued.
    queued: ?core.Id = null,
    queued_stop: bool = false,
    /// Loop position 0..1 of the playing clip.
    phase: f32 = 0,
    /// The track plays the session (not the arrangement).
    on_session: bool = false,
};

/// Timeline range in ticks, `end` exclusive.
pub const Range = struct { start: Tick, end: Tick };

// ---- docs/export.md: rendering workflows
pub const ExportFormat = enum { wav16, wav24, wav32f };
pub const ExportOpts = struct {
    format: ExportFormat = .wav24,
    /// null = the project rate.
    sample_rate: ?u32 = null,
    /// TPDF dither for 16/24-bit.
    dither: bool = true,
    /// Peak normalisation target (dBFS); with `loudness_lufs` a ceiling.
    normalize_db: ?f32 = null,
    /// Integrated loudness target (LUFS).
    loudness_lufs: ?f32 = null,
    /// Tail after the range: `tail_auto` until silence (≤ `tail_s`, default 10 s), else `tail_s`.
    tail_s: ?f64 = null,
    tail_auto: bool = false,
};
/// Freeze a track, or bounce it (`clips` empty: the whole track with its devices when `with_fx`;
/// else just those clips, before the devices).
pub const TrackRender = struct {
    track: core.Id,
    op: enum { freeze, bounce },
    with_fx: bool = true,
    clips: []const core.Id = &.{},
};
/// M5 MIDI: what `midi_import` created.
pub const MidiImported = struct { tracks: usize = 0, clips: usize = 0, notes: usize = 0, first_clip: core.Id = 0 };
/// `.als` export (D71): what went into the set and what it could not carry.
pub const AlsExported = struct {
    tracks: usize = 0,
    audio_clips: usize = 0,
    midi_clips: usize = 0,
    notes: usize = 0,
    plugins: usize = 0,
    plugin_states: usize = 0,
    stand_ins: usize = 0,
    placeholders: usize = 0,
    /// One line per thing not exported or changed (allocated in the job arena).
    lines: []const []const u8 = &.{},
};

/// AAF export (A55): what went into the file and what it could not carry.
pub const AafExported = struct {
    tracks: usize = 0,
    clips: usize = 0,
    media: usize = 0,
    fades: usize = 0,
    clip_gain: usize = 0,
    gain_envelopes: usize = 0,
    markers: usize = 0,
    missing_media: usize = 0,
    /// One line per thing not exported or changed (allocated in the job arena).
    lines: []const []const u8 = &.{},
};

pub const Meter = struct { track: core.Id, peak_db: [2]f32 };

pub const Status = struct {
    playhead: Tick = 0,
    playing: bool = false,
    recording: bool = false,
    loop_on: bool = false,
    metronome: bool = false,
    loop_start: Tick = 0,
    loop_end: Tick = 0,
    /// Valid until the job completes (the UI thread serialises it immediately).
    meters: []const Meter = &.{},
    /// Running long job (render/save/open), if any.
    job: ?JobStatus = null,
    /// Last app message (status line), e.g. the outcome of an .als import or a sound drop.
    message: ?[]const u8 = null,
    /// Build id of this app (git hash + date).
    build_id: ?[]const u8 = null,
    /// Automation recording armed (null = unknown host).
    auto_record: ?bool = null,
    /// Live's punch switches.
    punch_in: bool = false,
    punch_out: bool = false,
    /// D75: per-track session state (tracks that play or queue something, or follow the session).
    session: []const SessionTrack = &.{},
    /// Some track follows the session: "back to arrangement" would change something.
    back_to_arrangement: bool = false,
    /// Session → arrangement capture is on; a slot is recording.
    session_capture: bool = false,
    slot_recording: ?struct { track: core.Id, scene: core.Id } = null,
    /// Settings ▸ Audio: what is open and whether input arrives (null = host without devices).
    audio: ?AudioStatus = null,
    /// D112: version, bundle, update state, microphone attribution (null = host without it).
    app: ?AppStatus = null,
    /// D119: the open project's saved state and its crash-recovery backup (null = host without it).
    project: ?ProjectStatus = null,
};

pub const ProjectStatus = struct {
    folder: []const u8 = "",
    /// Changes since the last save (a recovered project is unsaved until saved).
    unsaved: bool = false,
    /// Recovered after a crash and not saved since.
    recovered: bool = false,
    /// Backups are on (a recovery folder exists for this session).
    backup: bool = false,
    /// A backup of unsaved work is on disk; `backup_current`: it holds the state as it is now.
    backup_written: bool = false,
    backup_current: bool = false,
    /// When the last backup was written (ms since the epoch; 0 = none yet) and how many so far.
    backup_ms: i64 = 0,
    backups: u64 = 0,
    /// The last backup could not be written (read-only or full disk); it is retried.
    backup_failing: bool = false,
    /// Cost of the last backup: UI-thread time (cloning) and worker time (JSON, fsync, rename).
    backup_build_us: u64 = 0,
    backup_write_ms: f64 = 0,
    /// D120: media whose file was not found (their clips are offline) and plug-ins not installed.
    missing_media: u32 = 0,
    missing_plugins: u32 = 0,
    /// A crashed session's unsaved work waiting for recover / discard.
    /// `undo_steps` come back; `undo_dropped` older ones were not kept (D124: backups keep 30).
    offer: ?struct { name: []const u8, saved_ms: i64, undo_steps: u32, undo_dropped: u32 = 0 } = null,
};

pub const AppStatus = struct {
    version: []const u8 = "",
    build: u32 = 0,
    /// The running .app (null = a dev build from zig-out/bin).
    bundle: ?[]const u8 = null,
    /// off | idle | checking | up_to_date | available | too_new_macos | installing | ready | failed
    update: []const u8 = "off",
    update_found: []const u8 = "",
    update_note: []const u8 = "",
    update_auto: bool = false,
    update_url: []const u8 = "",
    /// Microphone permission as macOS reports it for this process (never asks).
    microphone: []const u8 = "unknown",
    /// The executable macOS holds responsible for this process's privacy prompts.
    responsible: []const u8 = "",
};

pub const AudioStatus = struct {
    output: []const u8 = "",
    input: []const u8 = "",
    sample_rate: f64 = 0,
    buffer: u32 = 0,
    in_latency_ms: f32 = 0,
    out_latency_ms: f32 = 0,
    /// Shift applied to recorded takes (round trip + driver error compensation).
    overall_ms: f32 = 0,
    /// Peak per input channel (dBFS) over the last ~100 ms.
    input_peak_db: []const f32 = &.{},
    /// "granted", "denied", "not_asked", "unknown".
    microphone: []const u8 = "unknown",
    /// What is wrong with input and how to fix it ("" = fine).
    problem: []const u8 = "",
    /// Device overloads + discontinuities since start; recorded frames lost to a full ring.
    xruns: u64 = 0,
    rec_dropped_frames: u64 = 0,
};

pub const JobStatus = struct {
    /// "render_offline", "project_save" or "project_open".
    kind: []const u8,
    /// 0..1
    progress: f32,
    /// Long jobs waiting behind this one.
    queued: u32 = 0,
};

pub const ClickTarget = union(enum) {
    /// Stable UI-tree node id; the host clicks the centre of its visible bounds.
    id: []const u8,
    /// Window-space logical px.
    point: struct { x: f32, y: f32 },
};

pub const ClickResult = struct {
    hit: ?[]const u8 = null,
    x: f32 = 0,
    y: f32 = 0,
    /// The view was scrolled (by this many logical px) to bring the target into view first.
    scrolled: ?[2]f32 = null,
};

pub const Mods = struct { shift: bool = false, ctrl: bool = false, alt: bool = false, cmd: bool = false };

pub const PanelScope = enum { user, project };

/// Native instruments (docs/instruments.md): samples, presets, live readouts.
pub const InstRequest = struct {
    op: enum { sample_add, preset_list, preset_load, preset_save, readout, advance, rack_load, rack_swap, rack_pad_set, rack_state, station_params },
    /// Sampler Rack (docs/sampler-rack.md): files / folders to load, the track for a new rack.
    paths: []const []const u8 = &.{},
    track: core.Id = 0,
    /// Sampler Rack: pad addressed by its note (36 = C1); `b` the second pad of a swap.
    note: ?u8 = null,
    b: u8 = 0,
    copy: bool = false,
    replace: bool = false,
    pad_set: RackPadSet = .{},
    /// advance: engine samples to run (headless only).
    samples: u32 = 0,
    device: core.Id = 0,
    path: []const u8 = "",
    name: []const u8 = "",
    kind: []const u8 = "",
    pad: ?u8 = null,
    root: ?u8 = null,
    lo_key: ?u8 = null,
    hi_key: ?u8 = null,
    lo_vel: ?u8 = null,
    hi_vel: ?u8 = null,
    rr: u8 = 0,
    loop: bool = false,
    xfade_ms: f32 = 0,
};

/// Sampler Rack: the simple per-pad controls `rack_pad_set` changes (null = unchanged).
pub const RackPadSet = struct {
    name: ?[]const u8 = null,
    clear: bool = false,
    choke: ?u8 = null,
    gain_db: ?f32 = null,
    pan: ?f32 = null,
    transpose: ?f32 = null,
    fine: ?f32 = null,
    start: ?f32 = null,
    end: ?f32 = null,
    attack_ms: ?f32 = null,
    decay_ms: ?f32 = null,
    release_ms: ?f32 = null,
    /// "one_shot" or "gate".
    mode: ?[]const u8 = null,
    reverse: ?bool = null,
};

pub const PanelRequest = struct {
    op: enum { get, set, suggest },
    uid: []const u8,
    zon: []const u8 = "",
    scope: PanelScope = .user,
};

pub const RecordMode = enum { touch, latch };

/// D59 themes over MCP: list the theme folder, read the current theme, switch, or lay a live
/// JSON patch (same keys as a theme file) over the current theme.
/// Live workflow gaps (docs/live-gaps.md): punch switches, tap tempo, Capture MIDI and live
/// MIDI input for tests.
pub const MidiEvent = struct { at_ms: f64 = 0, status: u8, data1: u8 = 0, data2: u8 = 0 };
pub const LiveRequest = union(enum) {
    punch: struct { in: ?bool = null, out: ?bool = null },
    /// `at_ms`: the tap's time (monotonic ms) for scripted taps; null = now.
    tap_tempo: ?f64,
    capture_midi: ?core.Id,
    /// Send messages to the live MIDI input as if played. Headless (--no-audio): the engine is
    /// run between them so each plays at its `at_ms` (from the first), then `tail_ms` more.
    midi_input: struct { events: []const MidiEvent, tail_ms: f64 = 0 },
    /// D117 control bar: Live's tempo Nudge held (-1 / +1) or released (0).
    nudge: i8,
    /// Live's MIDI Arrangement Overdub switch (null = toggle).
    overdub: ?bool,
    /// Live's Session Record button (scene: where to start looking for free slots).
    session_record: ?core.Id,
    /// D139 Ableton Link: switch it / Start Stop Sync (null = leave), report the session.
    link: struct { on: ?bool = null, start_stop: ?bool = null, drift_ms: ?f64 = null },
};

/// R27 H3: the project history graph and the History panel's actions. `branch` takes an index
/// or a name; strings live in the job arena.
pub const HistoryRequest = struct {
    op: enum { get, jump, back, forward, switch_branch, fork, name, rename_branch, save_copy, panel, compare, merge, pick, ab, open_link, locate_link, search_link } = .get,
    node: ?u32 = null,
    /// R27 H4 compare: B; merge: the node to merge (else `branch`'s tip); pick: the last node.
    node_b: ?u32 = null,
    /// merge / pick: indices of the conflicts that take theirs (the rest keep mine).
    theirs: []const u32 = &.{},
    all_theirs: bool = false,
    /// merge / pick: only show the plan (it opens in the panel; nothing changes).
    dry_run: bool = false,
    /// compare: most items listed.
    limit: u32 = 200,
    /// ab: render | select | play | stop | state.
    ab_op: []const u8 = "state",
    /// ab select: 0 = A, 1 = B.
    which: u8 = 0,
    /// ab render: the range (ticks); null = 0 / the end of the longer song.
    start: ?i64 = null,
    end: ?i64 = null,
    /// ab render: also write A.wav and B.wav (32-bit float) into this folder.
    out_dir: []const u8 = "",
    branch: ?[]const u8 = null,
    name: []const u8 = "",
    path: []const u8 = "",
    /// get: every node (else milestones, lanes and segments only).
    all: bool = false,
    /// panel: show (true) or hide (false) the History panel; null = toggle.
    show: ?bool = null,
};

/// D120 `media_missing`: list | search (folder, or automatic) | locate | replace | pick | open |
/// close | recheck. Strings live in the job arena.
pub const MissingRequest = struct {
    op: []const u8 = "list",
    media: ?core.MediaId = null,
    path: ?[]const u8 = null,
    folder: ?[]const u8 = null,
    index: ?usize = null,
    wait: bool = false,
};

pub const ThemeRequest = union(enum) {
    list,
    get,
    set: []const u8,
    patch: []const u8,
};

/// D27/D68 `area_*` and `workspace_*` tools: one shape, `op` = the tool name. Strings live in
/// the job arena. Mirrors `ui.view.av.Call`.
pub const AreaRequest = struct {
    op: []const u8,
    area: []const u8 = "",
    other: []const u8 = "",
    editor: []const u8 = "",
    dir: []const u8 = "",
    side: []const u8 = "",
    frac: f32 = 0.5,
    size: f32 = 0,
    zoom: f32 = 0,
    visible: ?bool = null,
    rect: ?[4]f32 = null,
    name: []const u8 = "",
    device: u64 = 0,
};

/// EQ v2 (D61) tools: `eq_add_band`, `eq_remove_band`, `eq_solo`, `eq_analyzer`.
pub const EqRequest = union(enum) {
    /// Put a band into the first free slot (unset fields: Pro-Q-like defaults for the shape).
    add: struct {
        device: core.Id,
        kind: core.project.EqBandKind = .bell,
        freq_hz: f32 = 1000,
        gain_db: f32 = 0,
        q: ?f32 = null,
        slope_db: u8 = 24,
        place: core.project.EqPlace = .stereo,
        dyn: bool = false,
        dyn_thresh_db: f32 = -30,
        dyn_range_db: f32 = -6,
    },
    remove: struct { device: core.Id, band: u8 },
    solo: struct { device: core.Id, band: ?u8 = null },
    analyzer: struct { device: core.Id, cols: u16 = 96 },
    /// `eq_set_config` with a partial `value` (merged over the device's config on the UI thread).
    config_patch: struct { device: core.Id, value: std.json.Value },
};

/// Tune (D82/D87): clip analysis, voicing calibration, the analysed pitch curve.
pub const TuneRequest = union(enum) {
    /// Analyse the device's clips (clip 0 = all) into graph notes (replaces those clips' notes).
    analyse: struct { device: core.Id, clip: core.Id = 0 },
    /// Learn the singer's voicing curve from the device's clips (stored in the device, D87).
    learn: struct { device: core.Id },
    /// Back to the default voicing curve.
    forget: struct { device: core.Id },
    /// The analysed pitch curve of a clip (run analyse first): frames, MIDI pitch, confidence.
    curve: struct { device: core.Id, clip: core.Id, max_points: u32 = 400 },
    /// Apply a factory preset (core.fx.tune_presets) by name.
    preset: struct { device: core.Id, name: []const u8 },
};

pub const max_drag_via = 8;
/// `via`: points the pointer passes through between `from` and `to` (one bent stroke).
/// `end_mods`: held on the last leg and at the release (a modifier changed mid-drag).
pub const DragRequest = struct { from: ClickTarget, to: ClickTarget, mods: Mods = .{}, end_mods: ?Mods = null, steps: u8 = 8, hold: bool = false, via: [max_drag_via][2]f32 = undefined, n_via: u8 = 0 };

pub const DragResult = struct { from: ClickResult, to: ClickResult };

/// `key` is a name like "space", "a", "delete", "left", "z".
pub const KeyEvent = struct { key: []const u8, mods: Mods = .{} };
/// D154: a scroll-wheel / trackpad scroll (dx, dy in points) or, with `magnify` ≠ 0, a pinch.
pub const WheelEvent = struct { x: f32, y: f32, dx: f32 = 0, dy: f32 = 0, magnify: f32 = 0, mods: Mods = .{} };

/// What the app implements. Every method runs on the UI thread, inside `service`.
/// Slices passed in (paths, ids) live in the job's arena and are valid only during the call.
pub const Host = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Apply one edit through the app's single edit path (History.do with coalesce 0 → one
        /// undo step). Returns what it created (track/clip/device id) or a core.ApplyError.
        applyCommand: *const fn (*anyopaque, core.Command) anyerror!core.project.Applied,
        /// Current state of one EQ band (for partial `eq_set_band` updates). Errors: NotFound
        /// (no such device), BadValue (band out of range).
        eqBand: *const fn (*anyopaque, device: core.Id, band: u8) anyerror!core.EqBand,
        /// One undo/redo step. false = nothing to undo/redo.
        undo: *const fn (*anyopaque) anyerror!bool,
        redo: *const fn (*anyopaque) anyerror!bool,
        /// Write a read-only snapshot of the project as one JSON value
        /// (normally just `mcp.codec.writeProjectJson(s, &project)`).
        projectJson: *const fn (*anyopaque, *Stringify) anyerror!void,
        /// Transport control; goes to the engine over its usual UI→audio queue.
        transport: *const fn (*anyopaque, Transport) anyerror!void,
        /// Playhead, play/record state and meters from the engine snapshot.
        status: *const fn (*anyopaque) Status,
        /// Copy/register an audio file into the project's media; returns the new media id.
        importAudio: *const fn (*anyopaque, path: []const u8) anyerror!core.MediaId,
        /// M5 MIDI: import a Standard MIDI File as clips (one undo step); export a clip or the song.
        midiImport: *const fn (*anyopaque, path: []const u8, track: ?core.Id, at: core.Tick) anyerror!MidiImported,
        midiExport: *const fn (*anyopaque, path: []const u8, clip: ?core.Id) anyerror!usize,
        /// D71: write the project as an Ableton Live set (`.als`); `arena` holds the report lines.
        alsExport: *const fn (*anyopaque, path: []const u8, arena: std.mem.Allocator) anyerror!AlsExported,
        /// A55: write the project as an AAF (Pro Tools and other editors); `embed` = media inside.
        aafExport: *const fn (*anyopaque, path: []const u8, embed: bool, arena: std.mem.Allocator) anyerror!AafExported,
        /// Render `range` of the current project to a WAV at `out_path` (blocking; used when the
        /// host has no `beginLong`).
        renderOffline: *const fn (*anyopaque, Range, out_path: []const u8) anyerror!void,
        /// Save to / open from a `name.3daw` project folder.
        saveProject: *const fn (*anyopaque, path: []const u8) anyerror!void,
        openProject: *const fn (*anyopaque, path: []const u8) anyerror!void,
        /// Replace the project with a new empty one in folder `path` (null = a fresh session folder).
        /// Writes the folder it chose into `out` and returns it.
        newProject: *const fn (*anyopaque, path: ?[]const u8, arena: std.mem.Allocator) anyerror![]const u8,
        /// Take over a long job (render/save/open): return true and later call `completeLong`
        /// (UI thread), or false to have it run inline (blocking).
        beginLong: *const fn (*anyopaque, *Job) anyerror!bool,
        /// Cancel the running long job (docs/export.md); false when none runs.
        cancelLong: *const fn (*anyopaque) anyerror!bool,
        /// Write the live UI tree (schema 3daw.ui-tree/1) as one JSON value.
        uiTree: *const fn (*anyopaque, *Stringify) anyerror!void,
        /// Inject pointer down+up through the OS input queue (source = mcp).
        click: *const fn (*anyopaque, ClickTarget) anyerror!ClickResult,
        /// M4: a double click (opens a MIDI clip in the piano roll, deletes a note, …).
        doubleClick: *const fn (*anyopaque, ClickTarget) anyerror!ClickResult,
        /// D81: a right-button press + release (panel context menus).
        rightClick: *const fn (*anyopaque, ClickTarget) anyerror!ClickResult,
        hover: *const fn (*anyopaque, ClickTarget) anyerror!ClickResult,
        /// D154: a wheel / trackpad scroll or a pinch at a window point.
        wheel: *const fn (*anyopaque, WheelEvent) anyerror!void,
        /// D53 panels: get / set (validated) / suggest; writes one JSON value.
        panel: *const fn (*anyopaque, PanelRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// Native instruments: sample add, presets, readouts; writes one JSON value.
        instrument: *const fn (*anyopaque, InstRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// D27/D68 areas and workspaces; writes one JSON value.
        area: *const fn (*anyopaque, AreaRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// EQ v2: add/remove a band, solo, analyzer snapshot; writes one JSON value.
        eq: *const fn (*anyopaque, EqRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// Tune: analyse / learn / forget / curve; writes one JSON value.
        tune: *const fn (*anyopaque, TuneRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// Arm/disarm automation recording (touch or latch).
        autoRecord: *const fn (*anyopaque, on: bool, mode: RecordMode) anyerror!void,
        /// R: reverse audio clips (render the reversed sample, swap it in); `wait` blocks.
        reverse: *const fn (*anyopaque, clips: []const core.Id, wait: bool) anyerror!usize,
        /// File dialogs (platform.file_dialog): queue an answer (`paths` empty = cancel) for the
        /// next stub dialog (MCP work always uses the stub); writes {queued, last}.
        dialogAnswer: *const fn (*anyopaque, paths: []const []const u8, *Stringify) anyerror!void,
        recoveryAnswer: *const fn (*anyopaque, recover: bool) anyerror!void,
        /// Live-style arrangement edit (core.arrange): one undo step.
        arrange: *const fn (*anyopaque, core.arrange.Request) anyerror!core.arrange.Outcome,
        /// Co-editing (D14/D15): start sharing and return the ticket (allocated in `arena`).
        sessionShare: *const fn (*anyopaque, arena: std.mem.Allocator) anyerror![]const u8,
        /// Leave the shared session; the current project continues locally.
        sessionLeave: *const fn (*anyopaque) anyerror!void,
        /// Role, ticket, peers and media progress as one JSON value.
        sessionStatus: *const fn (*anyopaque, *Stringify) anyerror!void,
        /// Collab polish: chat / notes / offline; writes one JSON value.
        sessionCollab: *const fn (*anyopaque, CollabRequest, *Stringify) anyerror!void,
        /// Pointer down at `from`, moves, up at `to` (with modifiers) through the OS input queue.
        drag: *const fn (*anyopaque, DragRequest) anyerror!DragResult,
        /// Inject a key press through the OS input queue.
        key: *const fn (*anyopaque, KeyEvent) anyerror!void,
        /// Inject typed text (UTF-8) through the OS input queue (focused field: ⌘K, Join).
        typeText: *const fn (*anyopaque, text: []const u8) anyerror!void,
        /// PNG of the last presented frame, or of one node's visible bounds; allocate in `arena`.
        screenshot: *const fn (*anyopaque, arena: std.mem.Allocator, node: ?[]const u8) anyerror![]u8,
        /// D59 themes: list / get / set / patch; writes one JSON value.
        theme: *const fn (*anyopaque, ThemeRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// D120 missing media; writes one JSON value.
        media_missing: *const fn (*anyopaque, MissingRequest, *Stringify) anyerror!void,
        live: *const fn (*anyopaque, LiveRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
        /// R27 H3 history graph + panel actions; writes one JSON value.
        history: *const fn (*anyopaque, HistoryRequest, arena: std.mem.Allocator, *Stringify) anyerror!void,
    };

    /// Builds a Host from any type with methods of the same names (first parameter `*T`).
    /// Missing methods answer `error.Unsupported` (status() answers a zero Status), so a test
    /// host or a headless app implements only what it has.
    pub fn of(comptime T: type, impl: *T) Host {
        const S = struct {
            fn self(p: *anyopaque) *T {
                return @ptrCast(@alignCast(p));
            }
            fn applyCommand(p: *anyopaque, c: core.Command) anyerror!core.project.Applied {
                if (!@hasDecl(T, "applyCommand")) return error.Unsupported;
                return self(p).applyCommand(c);
            }
            fn eqBand(p: *anyopaque, d: core.Id, b: u8) anyerror!core.EqBand {
                if (!@hasDecl(T, "eqBand")) return error.Unsupported;
                return self(p).eqBand(d, b);
            }
            fn undo(p: *anyopaque) anyerror!bool {
                if (!@hasDecl(T, "undo")) return error.Unsupported;
                return self(p).undo();
            }
            fn redo(p: *anyopaque) anyerror!bool {
                if (!@hasDecl(T, "redo")) return error.Unsupported;
                return self(p).redo();
            }
            fn projectJson(p: *anyopaque, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "projectJson")) return error.Unsupported;
                return self(p).projectJson(s);
            }
            fn transport(p: *anyopaque, t: Transport) anyerror!void {
                if (!@hasDecl(T, "transport")) return error.Unsupported;
                return self(p).transport(t);
            }
            fn status(p: *anyopaque) Status {
                if (!@hasDecl(T, "status")) return .{};
                return self(p).status();
            }
            fn importAudio(p: *anyopaque, path: []const u8) anyerror!core.MediaId {
                if (!@hasDecl(T, "importAudio")) return error.Unsupported;
                return self(p).importAudio(path);
            }
            fn midiImport(p: *anyopaque, path: []const u8, track: ?core.Id, at: core.Tick) anyerror!MidiImported {
                if (!@hasDecl(T, "importMidi")) return error.Unsupported;
                const r = try self(p).importMidi(path, track, at);
                return .{ .tracks = r.tracks, .clips = r.clips, .notes = r.notes, .first_clip = r.first_clip };
            }
            fn midiExport(p: *anyopaque, path: []const u8, clip: ?core.Id) anyerror!usize {
                if (!@hasDecl(T, "exportMidi")) return error.Unsupported;
                return self(p).exportMidi(path, clip);
            }
            fn alsExport(p: *anyopaque, path: []const u8, arena: std.mem.Allocator) anyerror!AlsExported {
                if (!@hasDecl(T, "exportAls")) return error.Unsupported;
                return self(p).exportAls(path, arena);
            }
            fn aafExport(p: *anyopaque, path: []const u8, embed: bool, arena: std.mem.Allocator) anyerror!AafExported {
                if (!@hasDecl(T, "exportAaf")) return error.Unsupported;
                return self(p).exportAaf(path, embed, arena);
            }
            fn renderOffline(p: *anyopaque, r: Range, out: []const u8) anyerror!void {
                if (!@hasDecl(T, "renderOffline")) return error.Unsupported;
                return self(p).renderOffline(r, out);
            }
            fn saveProject(p: *anyopaque, path: []const u8) anyerror!void {
                if (!@hasDecl(T, "saveProject")) return error.Unsupported;
                return self(p).saveProject(path);
            }
            fn openProject(p: *anyopaque, path: []const u8) anyerror!void {
                if (!@hasDecl(T, "openProject")) return error.Unsupported;
                return self(p).openProject(path);
            }
            fn newProject(p: *anyopaque, path: ?[]const u8, a: std.mem.Allocator) anyerror![]const u8 {
                if (!@hasDecl(T, "newProject")) return error.Unsupported;
                return self(p).newProject(path, a);
            }
            fn beginLong(p: *anyopaque, j: *Job) anyerror!bool {
                if (!@hasDecl(T, "beginLong")) return false;
                return self(p).beginLong(j);
            }
            fn cancelLong(p: *anyopaque) anyerror!bool {
                if (!@hasDecl(T, "cancelLong")) return false;
                return self(p).cancelLong();
            }
            fn panel(p: *anyopaque, r: PanelRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "panel")) return error.Unsupported;
                return self(p).panel(r, a, s);
            }
            fn instrument(p: *anyopaque, r: InstRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "instrument")) return error.Unsupported;
                return self(p).instrument(r, a, s);
            }
            fn area(p: *anyopaque, r: AreaRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "area")) return error.Unsupported;
                return self(p).area(r, a, s);
            }
            fn eq(p: *anyopaque, r: EqRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "eq")) return error.Unsupported;
                return self(p).eq(r, a, s);
            }
            fn tune(p: *anyopaque, r: TuneRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "tune")) return error.Unsupported;
                return self(p).tune(r, a, s);
            }
            fn autoRecord(p: *anyopaque, on: bool, m: RecordMode) anyerror!void {
                if (!@hasDecl(T, "autoRecord")) return error.Unsupported;
                return self(p).autoRecord(on, m);
            }
            fn dialogAnswer(p: *anyopaque, paths: []const []const u8, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "dialogAnswer")) return error.Unsupported;
                return self(p).dialogAnswer(paths, s);
            }
            fn recoveryAnswer(p: *anyopaque, recover: bool) anyerror!void {
                if (!@hasDecl(T, "recoveryAnswer")) return error.Unsupported;
                return self(p).recoveryAnswer(recover);
            }
            fn reverse(p: *anyopaque, clips: []const core.Id, wait: bool) anyerror!usize {
                if (!@hasDecl(T, "reverseClips")) return error.Unsupported;
                return self(p).reverseClips(clips, wait);
            }
            fn arrange(p: *anyopaque, r: core.arrange.Request) anyerror!core.arrange.Outcome {
                if (!@hasDecl(T, "arrange")) return error.Unsupported;
                return self(p).arrange(r);
            }
            fn sessionShare(p: *anyopaque, a: std.mem.Allocator) anyerror![]const u8 {
                if (!@hasDecl(T, "sessionShare")) return error.Unsupported;
                return self(p).sessionShare(a);
            }
            fn sessionLeave(p: *anyopaque) anyerror!void {
                if (!@hasDecl(T, "sessionLeave")) return error.Unsupported;
                return self(p).sessionLeave();
            }
            fn sessionStatus(p: *anyopaque, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "sessionStatus")) return error.Unsupported;
                return self(p).sessionStatus(s);
            }
            fn sessionCollab(p: *anyopaque, r: CollabRequest, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "sessionCollab")) return error.Unsupported;
                return self(p).sessionCollab(r, s);
            }
            fn drag(p: *anyopaque, d: DragRequest) anyerror!DragResult {
                if (!@hasDecl(T, "drag")) return error.Unsupported;
                return self(p).drag(d);
            }
            fn uiTree(p: *anyopaque, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "uiTree")) return error.Unsupported;
                return self(p).uiTree(s);
            }
            fn click(p: *anyopaque, t: ClickTarget) anyerror!ClickResult {
                if (!@hasDecl(T, "click")) return error.Unsupported;
                return self(p).click(t);
            }
            fn wheel(p: *anyopaque, e: WheelEvent) anyerror!void {
                if (!@hasDecl(T, "wheel")) return error.Unsupported;
                return self(p).wheel(e);
            }
            fn doubleClick(p: *anyopaque, t: ClickTarget) anyerror!ClickResult {
                if (!@hasDecl(T, "doubleClick")) return error.Unsupported;
                return self(p).doubleClick(t);
            }
            fn rightClick(p: *anyopaque, t: ClickTarget) anyerror!ClickResult {
                if (!@hasDecl(T, "rightClick")) return error.Unsupported;
                return self(p).rightClick(t);
            }
            fn hover(p: *anyopaque, t: ClickTarget) anyerror!ClickResult {
                if (!@hasDecl(T, "hover")) return error.Unsupported;
                return self(p).hover(t);
            }
            fn typeText(p: *anyopaque, t: []const u8) anyerror!void {
                if (!@hasDecl(T, "typeText")) return error.Unsupported;
                return self(p).typeText(t);
            }
            fn key(p: *anyopaque, k: KeyEvent) anyerror!void {
                if (!@hasDecl(T, "key")) return error.Unsupported;
                return self(p).key(k);
            }
            fn screenshot(p: *anyopaque, a: std.mem.Allocator, node: ?[]const u8) anyerror![]u8 {
                if (!@hasDecl(T, "screenshot")) return error.Unsupported;
                return self(p).screenshot(a, node);
            }
            fn media_missing(p: *anyopaque, r: MissingRequest, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "mediaMissing")) return error.Unsupported;
                return self(p).mediaMissing(r, s);
            }
            fn theme(p: *anyopaque, r: ThemeRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "theme")) return error.Unsupported;
                return self(p).theme(r, a, s);
            }
            fn live(p: *anyopaque, r: LiveRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "liveTools")) return error.Unsupported;
                return self(p).liveTools(r, a, s);
            }
            fn history(p: *anyopaque, r: HistoryRequest, a: std.mem.Allocator, s: *Stringify) anyerror!void {
                if (!@hasDecl(T, "historyTools")) return error.Unsupported;
                return self(p).historyTools(r, a, s);
            }
            const vt: VTable = .{
                .applyCommand = applyCommand,
                .eqBand = eqBand,
                .undo = undo,
                .redo = redo,
                .projectJson = projectJson,
                .transport = transport,
                .status = status,
                .importAudio = importAudio,
                .midiImport = midiImport,
                .midiExport = midiExport,
                .alsExport = alsExport,
                .aafExport = aafExport,
                .renderOffline = renderOffline,
                .saveProject = saveProject,
                .openProject = openProject,
                .newProject = newProject,
                .beginLong = beginLong,
                .cancelLong = cancelLong,
                .drag = drag,
                .panel = panel,
                .instrument = instrument,
                .area = area,
                .eq = eq,
                .tune = tune,
                .autoRecord = autoRecord,
                .arrange = arrange,
                .reverse = reverse,
                .dialogAnswer = dialogAnswer,
                .recoveryAnswer = recoveryAnswer,
                .sessionShare = sessionShare,
                .sessionLeave = sessionLeave,
                .sessionStatus = sessionStatus,
                .sessionCollab = sessionCollab,
                .uiTree = uiTree,
                .click = click,
                .doubleClick = doubleClick,
                .wheel = wheel,
                .rightClick = rightClick,
                .hover = hover,
                .key = key,
                .typeText = typeText,
                .screenshot = screenshot,
                .theme = theme,
                .media_missing = media_missing,
                .live = live,
                .history = history,
            };
        };
        return .{ .ptr = impl, .vtable = &S.vt };
    }
};

// ------------------------------------------------------------------ jobs and mailbox

pub const Request = union(enum) {
    command: core.Command,
    /// `eq_set_band` with a partial `value`: the UI thread reads the band (Host.eqBand), merges
    /// the sent fields over it, then applies `set_eq_band`. `value` was validated on the MCP
    /// thread and lives in the job arena.
    eq_band_patch: struct { device: core.Id, band: u8, value: std.json.Value },
    undo,
    redo,
    project_get,
    transport: Transport,
    status,
    import_audio: []const u8,
    midi_import: struct { path: []const u8, track: ?core.Id = null, at: core.Tick = 0 },
    midi_export: struct { path: []const u8, clip: ?core.Id = null },
    als_export: []const u8,
    aaf_export: struct { path: []const u8, embed: bool = true },
    render_offline: struct { range: Range, path: []const u8 },
    /// docs/export.md (Long jobs). `range.end` 0 = the end of the song.
    export_mixdown: struct { range: Range, path: []const u8, opts: ExportOpts = .{} },
    export_stems: struct { range: Range, dir: []const u8, tracks: []const core.Id = &.{}, fx: bool = true, post_fader: bool = true, include_mix: bool = false, opts: ExportOpts = .{} },
    render_track: TrackRender,
    /// D111 render dialog: Live's Export Audio options (core.render_opts). `path` = the file
    /// (Main) or the name individual files are named after (`<name> <Track>.<ext>` beside it);
    /// empty = ask with the save window (the stub under MCP: answer it with dialog_answer).
    render_export: core.render_opts.Request,
    /// Cancel the running long job (render / export / freeze / bounce). Not a long job itself.
    job_cancel,
    save: []const u8,
    open: []const u8,
    /// null = a fresh session folder.
    new_project: ?[]const u8,
    /// Import an Ableton Live set into a new project folder (`folder` null = next to the
    /// current project, named after the set) and open it. Long job.
    open_als: struct { path: []const u8, folder: ?[]const u8 = null },
    /// Import an AAF (Pro Tools and other editors) into a new project folder and open it. Long job.
    open_aaf: struct { path: []const u8, folder: ?[]const u8 = null },
    panel: PanelRequest,
    instrument: InstRequest,
    area: AreaRequest,
    eq: EqRequest,
    tune: TuneRequest,
    auto_record: struct { on: bool, mode: RecordMode = .touch },
    arrange: core.arrange.Request,
    clip_reverse: struct { clips: []const core.Id, wait: bool = true },
    dialog_answer: struct { paths: []const []const u8 = &.{} },
    recovery_answer: struct { recover: bool = true },
    session_share,
    /// Join a shared project into a new folder (`folder` null = next to the current project). Long job.
    session_join: struct { ticket: []const u8, folder: ?[]const u8 = null },
    session_leave,
    session_status,
    session_collab: CollabRequest,
    ui_tree,
    click: ClickTarget,
    double_click: ClickTarget,
    wheel: WheelEvent,
    right_click: ClickTarget,
    hover: ClickTarget,
    drag: DragRequest,
    key: KeyEvent,
    type_text: []const u8,
    screenshot: ?[]const u8,
    theme: ThemeRequest,
    media_missing: MissingRequest,
    live: LiveRequest,
    history: HistoryRequest,
};

pub const Result = union(enum) { pending, json: []u8, png: []u8, err: []const u8 };

pub const Job = struct {
    req: Request,
    /// Owned by the MCP thread; the UI thread uses it only while the MCP thread is blocked on
    /// `done`, so there is never concurrent use.
    arena: std.mem.Allocator,
    done: Io.Event = .unset,
    result: Result = .pending,
    /// Set by `execute` when the host took the job over (`beginLong`): `service` then leaves
    /// `done` unset and the host calls `completeLong` later.
    deferred: bool = false,

    pub fn isLong(j: *const Job) bool {
        return switch (j.req) {
            .render_offline, .export_mixdown, .export_stems, .render_track, .render_export, .save, .open, .open_als, .open_aaf, .session_join => true,
            else => false,
        };
    }

    /// Tool name of a long job (for status).
    pub fn kindName(j: *const Job) []const u8 {
        return switch (j.req) {
            .render_offline => "render_offline",
            .export_mixdown => "export_mixdown",
            .export_stems => "export_stems",
            .render_export => "render_export",
            .render_track => |r| if (r.op == .freeze) "track_freeze" else "bounce_in_place",
            .save => "project_save",
            .open => "project_open",
            .open_als => "project_open_als",
            .open_aaf => "project_open_aaf",
            .session_join => "session_join",
            else => @tagName(j.req),
        };
    }
};

/// UI thread: finish a job taken over with `beginLong` (`err` null = success) and wake the
/// waiting MCP call. The result JSON matches the blocking path.
pub fn completeLong(io: Io, job: *Job, err: ?anyerror) void {
    defer job.done.set(io);
    if (err) |e| {
        job.result = .{ .err = @errorName(e) };
        return;
    }
    var aw: Io.Writer.Allocating = .init(job.arena);
    var s: Stringify = .{ .writer = &aw.writer };
    writeLongOk(job, &s) catch |e| {
        job.result = .{ .err = @errorName(e) };
        return;
    };
    job.result = .{ .json = aw.written() };
}

/// Like `completeLong` with a result JSON the host built (copied into the job arena).
pub fn completeLongJson(io: Io, job: *Job, json: []const u8) void {
    defer job.done.set(io);
    job.result = if (job.arena.dupe(u8, json)) |j| .{ .json = j } else |e| .{ .err = @errorName(e) };
}

fn writeLongOk(job: *const Job, s: *Stringify) !void {
    switch (job.req) {
        .render_offline => |r| try s.write(.{ .ok = true, .path = r.path, .start = r.range.start, .end = r.range.end }),
        .save, .open => |path| try s.write(.{ .ok = true, .path = path }),
        .open_als => |a| try s.write(.{ .ok = true, .path = a.path }),
        .open_aaf => |a| try s.write(.{ .ok = true, .path = a.path }),
        .session_join => try s.write(.{ .ok = true }),
        .export_mixdown => |a| try s.write(.{ .ok = true, .path = a.path }),
        .export_stems => |a| try s.write(.{ .ok = true, .dir = a.dir }),
        .render_export => |a| try s.write(.{ .ok = true, .path = a.path }),
        .render_track => |a| try s.write(.{ .ok = true, .track = a.track }),
        else => unreachable,
    }
}

/// Bounded MPSC FIFO; the UI thread is the single consumer. A mutex is fine: neither side is the
/// audio thread, and the UI side only ever `tryLock`s, so it never blocks a frame.
pub const Mailbox = struct {
    pub const capacity = 256;
    mutex: Io.Mutex = .init,
    items: [capacity]*Job = undefined,
    head: usize = 0,
    len: usize = 0,

    pub fn post(m: *Mailbox, io: Io, job: *Job) error{Busy}!void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        if (m.len == capacity) return error.Busy;
        m.items[(m.head + m.len) % capacity] = job;
        m.len += 1;
    }

    /// UI thread: next job, or null if empty or the lock is held (try again next frame).
    pub fn pop(m: *Mailbox, io: Io) ?*Job {
        if (!m.mutex.tryLock()) return null;
        defer m.mutex.unlock(io);
        if (m.len == 0) return null;
        const j = m.items[m.head];
        m.head = (m.head + 1) % capacity;
        m.len -= 1;
        return j;
    }

    /// MCP thread: withdraw a job the UI thread has not taken yet (timeout). true = withdrawn.
    pub fn cancel(m: *Mailbox, io: Io, job: *Job) bool {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        var i: usize = 0;
        while (i < m.len) : (i += 1) {
            if (m.items[(m.head + i) % capacity] != job) continue;
            var k = i;
            while (k + 1 < m.len) : (k += 1) m.items[(m.head + k) % capacity] = m.items[(m.head + k + 1) % capacity];
            m.len -= 1;
            return true;
        }
        return false;
    }

    pub fn pending(m: *Mailbox, io: Io) usize {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        return m.len;
    }
};

/// Per-frame budget (R8 §10.2): at most `max_jobs` jobs or `max_ns` of work; the rest waits.
pub const Budget = struct { max_jobs: usize = 32, max_ns: i96 = 2 * std.time.ns_per_ms };

/// Call once per frame on the UI thread, after OS input and before animation/layout.
/// Returns the number of jobs completed. Never blocks.
pub fn service(mailbox: *Mailbox, io: Io, host: Host, budget: Budget) usize {
    const t0 = Io.Timestamp.now(io, .awake).nanoseconds;
    var n: usize = 0;
    while (n < budget.max_jobs) {
        if (n > 0 and Io.Timestamp.now(io, .awake).nanoseconds - t0 >= budget.max_ns) break;
        const job = mailbox.pop(io) orelse break;
        execute(host, job);
        if (!job.deferred) job.done.set(io);
        n += 1;
    }
    return n;
}

/// Runs one job against the host (UI thread). Sets `job.result`; does not signal `done`.
pub fn execute(host: Host, job: *Job) void {
    const h = host.vtable;
    const p = host.ptr;
    if (job.req == .screenshot) {
        job.result = if (h.screenshot(p, job.arena, job.req.screenshot)) |png| .{ .png = png } else |e| .{ .err = @errorName(e) };
        return;
    }
    if (job.isLong()) {
        if (h.beginLong(p, job)) |taken| {
            if (taken) {
                job.deferred = true;
                return;
            }
        } else |e| {
            job.result = .{ .err = @errorName(e) };
            return;
        }
    }
    var aw: Io.Writer.Allocating = .init(job.arena);
    var s: Stringify = .{ .writer = &aw.writer };
    writeResult(host, job, &s) catch |e| {
        job.result = .{ .err = @errorName(e) };
        return;
    };
    job.result = .{ .json = aw.written() };
}

fn writeResult(host: Host, job: *Job, s: *Stringify) anyerror!void {
    const h = host.vtable;
    const p = host.ptr;
    switch (job.req) {
        .command => |c| {
            const r = try h.applyCommand(p, c);
            try s.write(.{ .ok = true, .command = codec.commandName(c), .created = if (r.created == core.project.none) null else @as(?core.Id, r.created) });
        },
        .eq_band_patch => |pp| {
            var band = try h.eqBand(p, pp.device, pp.band);
            var diag: codec.Diag = .{};
            try codec.mergeValue(core.EqBand, &band, pp.value, &diag);
            const c: core.Command = .{ .set_eq_band = .{ .device = pp.device, .band = pp.band, .value = band } };
            const r = try h.applyCommand(p, c);
            try s.write(.{ .ok = true, .command = codec.commandName(c), .created = if (r.created == core.project.none) null else @as(?core.Id, r.created) });
        },
        .undo => try s.write(.{ .undone = try h.undo(p) }),
        .redo => try s.write(.{ .redone = try h.redo(p) }),
        .project_get => try h.projectJson(p, s),
        .transport => |t| {
            try h.transport(p, t);
            try s.write(.{ .ok = true, .action = @tagName(t) });
        },
        .status => {
            const st = h.status(p);
            try s.write(.{
                .playhead = st.playhead,
                .playing = st.playing,
                .recording = st.recording,
                .loop = .{ .on = st.loop_on, .start = st.loop_start, .end = st.loop_end },
                .punch = .{ .in = st.punch_in, .out = st.punch_out },
                .metronome = st.metronome,
                .meters = st.meters,
                .job = st.job,
                .message = st.message,
                .build_id = st.build_id,
                .auto_record = st.auto_record,
                .session = st.session,
                .back_to_arrangement = st.back_to_arrangement,
                .session_capture = st.session_capture,
                .slot_recording = st.slot_recording,
                .audio = st.audio,
                .app = st.app,
                .project = st.project,
            });
        },
        .import_audio => |path| try s.write(.{ .media = try h.importAudio(p, path) }),
        .midi_import => |a| {
            const r = try h.midiImport(p, a.path, a.track, a.at);
            try s.write(.{ .tracks = r.tracks, .clips = r.clips, .notes = r.notes, .clip = r.first_clip });
        },
        .midi_export => |a| try s.write(.{ .ok = true, .path = a.path, .notes = try h.midiExport(p, a.path, a.clip) }),
        .als_export => |path| {
            const r = try h.alsExport(p, path, job.arena);
            try s.write(.{ .ok = true, .path = path, .tracks = r.tracks, .audio_clips = r.audio_clips, .midi_clips = r.midi_clips, .notes = r.notes, .plugins = r.plugins, .plugin_states = r.plugin_states, .stand_ins = r.stand_ins, .placeholders = r.placeholders, .not_exported = r.lines });
        },
        .aaf_export => |a| {
            const r = try h.aafExport(p, a.path, a.embed, job.arena);
            try s.write(.{ .ok = true, .path = a.path, .media = if (a.embed) "embedded" else "linked", .tracks = r.tracks, .clips = r.clips, .media_files = r.media, .fades = r.fades, .clip_gain = r.clip_gain, .gain_envelopes = r.gain_envelopes, .markers = r.markers, .missing_media = r.missing_media, .not_exported = r.lines });
        },
        .render_offline => |r| {
            try h.renderOffline(p, r.range, r.path);
            try s.write(.{ .ok = true, .path = r.path, .start = r.range.start, .end = r.range.end });
        },
        .save => |path| {
            try h.saveProject(p, path);
            try s.write(.{ .ok = true, .path = path });
        },
        .open => |path| {
            try h.openProject(p, path);
            try s.write(.{ .ok = true, .path = path });
        },
        .open_als, .open_aaf, .session_join, .export_mixdown, .export_stems, .render_track, .render_export => return error.Unsupported, // needs a host with beginLong
        .job_cancel => try s.write(.{ .ok = true, .canceled = try h.cancelLong(p) }),
        .panel => |r| try h.panel(p, r, job.arena, s),
        .instrument => |r| try h.instrument(p, r, job.arena, s),
        .area => |r| try h.area(p, r, job.arena, s),
        .eq => |r| try h.eq(p, r, job.arena, s),
        .tune => |r| try h.tune(p, r, job.arena, s),
        .clip_reverse => |r| try s.write(.{ .ok = true, .clips = try h.reverse(p, r.clips, r.wait) }),
        .dialog_answer => |r| try h.dialogAnswer(p, r.paths, s),
        .recovery_answer => |r| {
            try h.recoveryAnswer(p, r.recover);
            try s.write(.{ .ok = true });
        },
        .arrange => |r| {
            const o = try h.arrange(p, r);
            if (o.range) |rg| try s.write(.{ .ok = true, .op = @tagName(r.op), .count = o.count, .start = rg.start, .end = rg.end }) else try s.write(.{ .ok = true, .op = @tagName(r.op), .count = o.count });
        },
        .auto_record => |r| {
            try h.autoRecord(p, r.on, r.mode);
            try s.write(.{ .ok = true, .recording_automation = r.on, .mode = @tagName(r.mode) });
        },
        .session_share => try s.write(.{ .ok = true, .ticket = try h.sessionShare(p, job.arena) }),
        .session_leave => {
            try h.sessionLeave(p);
            try s.write(.{ .ok = true });
        },
        .session_status => try h.sessionStatus(p, s),
        .session_collab => |r| try h.sessionCollab(p, r, s),
        .new_project => |path| try s.write(.{ .ok = true, .path = try h.newProject(p, path, job.arena) }),
        .ui_tree => try h.uiTree(p, s),
        .click => |t| try s.write(try h.click(p, t)),
        .double_click => |t| try s.write(try h.doubleClick(p, t)),
        .wheel => |e| {
            try h.wheel(p, e);
            try s.write(.{ .ok = true });
        },
        .right_click => |t| try s.write(try h.rightClick(p, t)),
        .hover => |t| try s.write(try h.hover(p, t)),
        .drag => |d| try s.write(try h.drag(p, d)),
        .key => |k| {
            try h.key(p, k);
            try s.write(.{ .ok = true, .key = k.key });
        },
        .type_text => |t| {
            try h.typeText(p, t);
            try s.write(.{ .ok = true, .typed = t.len });
        },
        .theme => |r| try h.theme(p, r, job.arena, s),
        .media_missing => |r| try h.media_missing(p, r, s),
        .live => |r| try h.live(p, r, job.arena, s),
        .history => |r| try h.history(p, r, job.arena, s),
        .screenshot => unreachable,
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "mailbox FIFO, bound, cancel" {
    const io = testing.io;
    var mb: Mailbox = .{};
    var jobs: [Mailbox.capacity + 1]Job = undefined;
    for (&jobs) |*j| j.* = .{ .req = .status, .arena = testing.allocator };
    for (jobs[0..Mailbox.capacity]) |*j| try mb.post(io, j);
    try testing.expectError(error.Busy, mb.post(io, &jobs[Mailbox.capacity]));
    try testing.expect(mb.cancel(io, &jobs[1]));
    try testing.expect(!mb.cancel(io, &jobs[1]));
    try testing.expectEqual(&jobs[0], mb.pop(io).?);
    try testing.expectEqual(&jobs[2], mb.pop(io).?);
    try testing.expectEqual(@as(usize, Mailbox.capacity - 3), mb.pending(io));
}

test "long jobs: a host with beginLong defers completion; without it they run inline" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const Long = struct {
        taken: ?*Job = null,
        pub fn beginLong(l: *@This(), j: *Job) !bool {
            l.taken = j;
            return true;
        }
    };
    var l: Long = .{};
    var mb: Mailbox = .{};
    var job: Job = .{ .req = .{ .save = "/x/S.3daw" }, .arena = arena_state.allocator() };
    try mb.post(io, &job);
    try testing.expectEqual(@as(usize, 1), service(&mb, io, Host.of(Long, &l), .{}));
    try testing.expect(job.deferred and !job.done.isSet());
    try testing.expectEqual(&job, l.taken.?);
    completeLong(io, &job, null);
    try testing.expect(job.done.isSet());
    try testing.expectEqualStrings("{\"ok\":true,\"path\":\"/x/S.3daw\"}", job.result.json);

    const Empty = struct {};
    var e: Empty = .{};
    var j2: Job = .{ .req = .{ .open = "/x" }, .arena = arena_state.allocator() };
    try mb.post(io, &j2);
    _ = service(&mb, io, Host.of(Empty, &e), .{});
    try testing.expect(j2.done.isSet() and !j2.deferred);
    try testing.expectEqualStrings("Unsupported", j2.result.err);
}

test "service respects job budget and Host.of defaults" {
    const io = testing.io;
    const Empty = struct {};
    var e: Empty = .{};
    const host = Host.of(Empty, &e);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var mb: Mailbox = .{};
    var jobs: [5]Job = undefined;
    for (&jobs) |*j| {
        j.* = .{ .req = .undo, .arena = arena_state.allocator() };
        try mb.post(io, j);
    }
    try testing.expectEqual(@as(usize, 3), service(&mb, io, host, .{ .max_jobs = 3 }));
    try testing.expectEqual(@as(usize, 2), service(&mb, io, host, .{}));
    try testing.expect(jobs[4].done.isSet());
    try testing.expectEqualStrings("Unsupported", jobs[0].result.err);
}

/// Collab polish (docs/collab/polish.md): MCP `session_chat`, `session_chat_send`,
/// `session_notes_set`, `session_offline`.
pub const CollabRequest = union(enum) {
    chat,
    chat_send: []const u8,
    notes_set: []const u8,
    offline: bool,
};
