//! The 3DAW M1 UI, headless part: layout, hit-testing, input → requests, draw list, MCP tree.
//!
//! The view never edits `core.Project`. Each `update(project, status)`:
//!   1. drains the input queue (OS events and `inject`ed ones, R8: same queue), hit-testing
//!      against the node table of the frame the user saw, and turns gestures into `Request`s
//!      (`core.Command` edits with coalesce keys for drags, transport, undo/redo, import);
//!   2. lays out and draws the fixed M1 workspace from the project and the engine status:
//!      transport bar · ruler + loop brace + playhead · track headers + clip lanes (D49 modes)
//!      · device panel with the selected track's EQ;
//!   3. records the node table (target, role, bounds) used for the next hit-test.
//! `writeTree` serialises the same geometry for MCP (R8 schema, stable dotted ids).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const shaper = @import("shaper_ui.zig");
const palette = @import("palette.zig");
pub const panels = @import("layout/panels.zig");
const automation = @import("automation_ui.zig");
const takes = @import("takes_ui.zig");
pub const rows = @import("rows_ui.zig"); // D192
const heard_ui = @import("heard_ui.zig"); // D192 step 3
const mixer = @import("mixer_ui.zig");
pub const pui = @import("params_ui.zig");
pub const presence = @import("presence_ui.zig");
const collab_ui = @import("collab_ui.zig");
pub const devices = @import("devices_ui.zig");
const glass_slider = @import("glass_slider.zig");
pub const eq = @import("eq_ui.zig");
const fxui = @import("fx_ui.zig");
const reverb = @import("reverb_ui.zig");
const tune_ui = @import("tune_ui.zig");
const warp_ui = @import("warp_ui.zig");
const stretch_ui = @import("stretch_ui.zig");
const seldrag = @import("seldrag_ui.zig");
const trackorg = @import("trackorg_ui.zig");
/// Live-style Clip View for audio clips: property boxes + sample editor (docs/clip-view.md).
pub const clip_view = @import("clip_view_ui.zig");
pub const values = @import("values_ui.zig");
pub const plooks = @import("panel_looks.zig");
pub const wg = @import("layout/widgets.zig");
pub const main_meter = @import("main_meter_ui.zig");
pub const clip_view_midi = @import("clip_view_midi.zig");
pub const piano = @import("piano_ui.zig");
/// D94 genre pattern library (the list beside the step sequencer).
pub const patlib = @import("patlib_ui.zig");
pub const areas = @import("areas_ui.zig");
pub const zoom = @import("zoom_ui.zig");
pub const arrsel = @import("arrsel_ui.zig");
pub const live_hdr = @import("live_hdr_ui.zig");
/// D117 Live browser (Collections, Places): the app indexes its folders and adds new ones.
pub const live_br = @import("live_browser_ui.zig");
pub const states = @import("states_ui.zig");
/// D59 / D76: theme-driven drawing (Console look) of shared pieces and of the main view.
pub const skin = @import("skin.zig");
pub const console = @import("console_ui.zig");
const live_ui = @import("live_ui.zig");
/// D27/D68 area tree, workspace presets, floating/detached areas (docs/workspaces/README.md).
pub const area_tree = @import("area_tree.zig");
pub const workspace = @import("workspace.zig");
pub const av = @import("areas_view.zig");
pub const editors = @import("editors_ui.zig");
/// D81 panel context menus (list / radial).
pub const ctx_menu = @import("ctx_menu.zig");
pub const help_ui = @import("help_ui.zig");
pub const guide_ui = @import("guide_ui.zig");
pub const devtools = @import("devtools/panels.zig");
/// R27 H3: the History panel (a timeline of the project history with its branches).
pub const history_ui = @import("history_ui.zig");
pub const helix_ui = @import("helix_ui.zig");
/// R20 Edit + Mix (edit modes, clip gain line, clip list …) and R19 Patterns + Playlist.
pub const edit_ui = @import("edit_ui.zig");
pub const pattern_ui = @import("pattern_ui.zig");
pub const session_ui = @import("session_ui.zig");
pub const drop_ui = @import("drop_ui.zig");
pub const autoedit = @import("autoedit_ui.zig");
pub const aero = @import("aero_ui.zig");
pub const magic = @import("magic_ui.zig");
pub const lab = @import("lab_ui.zig");
pub const station = @import("station_ui.zig");
/// D201: Effect Layer timeline regions, scope brackets, and 1-click track tagging.
pub const fx_layer = @import("fx_layer_ui.zig");
/// D202: Compact power topbar navigation (Track/View dropdowns + preset tab buttons).
pub const topbar_nav = @import("topbar_nav_ui.zig");

/// M4 (D27): the editor shown in the bottom area. A17: until areas split/join, the bottom area
/// switches between the device panel and the piano roll.
pub const Bottom = enum { devices, piano };
pub const PrTool = enum { draw, select };
/// MIDI depth: the piano roll's tools-strip actions (docs/ux/midi-depth.md).
pub const PrAct = enum { quantize, swing, humanize, legato, glue, split, strum, arp, arp_style, lane, steps, color };
pub const lay = @import("layout/kit.zig");

const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const tpq = core.time.ticks_per_quarter;
const n_bands = core.project.eq_bands;

/// Where a media's summary sits in the GPU storage buffers (filled by the window layer).
pub const MediaGpu = struct {
    sample_rate: f64,
    hop: u32,
    levels: u32,
    base: [32]u32 = @splat(0),
    len: [32]u32 = @splat(0),
};

pub const MediaLookup = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, media: core.MediaId) ?*const MediaGpu,
};

pub const BandRef = struct { dev: Id, band: u8 };
pub const PointRef = struct { target: Id, idx: u8 };
pub const ParamRef = struct { dev: Id, index: u32 };

pub const SendRef = struct { track: Id, ret: Id };

pub const Target = union(enum) {
    none,
    transport_bar,
    play,
    stop,
    record,
    loop_toggle,
    /// Live's Punch-In / Punch-Out switches (either side of Loop), Tap Tempo, Capture MIDI.
    punch_in_toggle,
    punch_out_toggle,
    tap_tempo,
    capture_midi,
    position,
    tempo,
    master_meter,
    ruler,
    loop_body,
    loop_l,
    loop_r,
    arrangement,
    add_track,
    lane: Id,
    track_header: Id,
    /// D121: a mixer strip's / Session column's title (drag = reorder, trackorg_ui).
    strip_title: Id,
    mute: Id,
    solo: Id,
    arm: Id,
    gain: Id,
    pan: Id,
    /// D155: the stereo Width box under Pan.
    width: Id,
    track_meter: Id,
    /// D174: Main's wide header meter (a click resets the hold and the over latch).
    main_meter: Id,
    // M4 mixer (mixer_ui.zig)
    fold: Id, // group track
    send: SendRef,
    add_return,
    /// D201: Effect Layer controls and timeline Effect Regions.
    add_fx_layer,
    fx: fx_layer.Hit,
    clip: Id,
    clip_l: Id,
    clip_r: Id,
    device_panel,
    add_eq: Id, // track
    eq_bypass: Id, // device
    eq_curve: Id, // device
    eq_band: BandRef,
    eq_band_toggle: BandRef,
    // ---- EQ v2 (eq_ui.zig): band panel control, bottom-bar control, band menu item
    eq_ctl: struct { dev: Id, band: u8, ctl: u8 },
    eq_cfg: struct { dev: Id, ctl: u8 },
    eq_menu: struct { dev: Id, band: u8, item: u8 },
    // M2
    fade_in: Id, // clip
    fade_out: Id,
    shape_area: Id, // lane or shaper device
    shape_point: PointRef,
    shape_select: Id,
    shape_toggle: Id,
    shape_chip_target: Id,
    shape_chip_rate: Id,
    shape_depth: Id,
    shape_phase: Id,
    // ---- Shaper modules (D62, shaper_ui.zig)
    shaper_param: struct { target: Id, param: u8 }, // a module param slider
    shaper_add: Id, // device: open/close the module menu
    shaper_add_kind: struct { device: Id, kind: core.project.ShapeTarget },
    shaper_module_remove: Id, // hosted module lane
    /// D192: tool rows under a track (rows_ui.zig).
    row: rows.Hit,
    // ---- D63
    shaper_preset_menu: Id, // module: open/close the preset curves menu
    shaper_preset_cat: Id, // module: next preset category
    shaper_preset: struct { target: Id, preset: u16 },
    shaper_input: Id, // module: cycle its curve input (own → lanes → LFOs → automation lanes)
    device_tab: Id,
    add_shaper: Id, // track
    plugin_sandbox: Id,
    plugin_editor: Id,
    plugin_param: ParamRef,
    panel_param: struct { dev: Id, param: u32, kind: panels.Kind }, // D53 ZON panel widget
    panel_xy: struct { dev: Id, x: u32, y: u32 },
    // M5 FX (fx_ui.zig)
    fx_param: struct { dev: Id, param: u32 },
    fx_key: Id, // compressor: cycle the sidechain
    loud_apply: Id, // loudness assistant: 1-click Apply Gain to track
    // ---- native instruments (inst_ui.zig)
    inst_pad: struct { dev: Id, index: u8 },
    pad_param: struct { pad: Id, param: u8 },
    inst_orb: Id,
    inst_zones: Id,
    // ---- Sampler Rack (inst_ui.zig, docs/sampler-rack.md)
    rack_cell: struct { dev: Id, note: u8 }, // an empty grid cell (no pad there yet)
    rack_bank: struct { dev: Id, bank: u8 },
    rack_pick: Id, // "Pick files…"
    rack_keys: Id, // computer MIDI keyboard on/off
    rack_choke: Id, // the selected pad's choke group (pad id)
    rack_wave: Id, // the selected pad's waveform (pad id)
    // ---- Reverb (reverb_ui.zig)
    rv_knob: struct { dev: Id, param: u32 },
    rv_set: struct { dev: Id, param: u32, value: f32 }, // style segment, toggles
    rv_handle: struct { dev: Id, which: u8 }, // decay-rate / post-EQ handle on the display
    rv_display: Id,
    // ---- Tune graph editor (tune_ui.zig)
    tune_btn: struct { dev: Id, op: u8 }, // 0 analyse, 1 learn voicing, 2 default voicing
    tune_note: struct { dev: Id, note: Id, part: u8 }, // part 0 body, 1 start edge, 2 end edge
    tune_grid: struct { dev: Id, clip: Id }, // empty graph space (draw a note)
    // M3 (automation_ui.zig)
    auto_toggle: Id, // track: show automation lanes + modulator strip
    auto_record,
    add_mod: struct { track: Id, kind: core.project.ModulatorKind },
    mod_card: Id,
    mod_on: Id,
    mod_remove: Id,
    mod_handle: Id,
    mod_macro: Id,
    mod_source: Id,
    auto_lane: Id,
    auto_lane_on: Id,
    auto_lane_remove: Id,
    auto_point: Id,
    save_panel: Id, // plugin device
    editor_area: Id, // plugin device (D54 docked editor)
    // M4 stretch (devices_ui.clipWarpBar)
    clip_warp: Id, // clip: warp on/off
    clip_warp_mode: Id, // clip: cycle the warp mode
    clip_transpose: struct { clip: Id, delta: i8 },
    /// Beats mode: what 0 cycles Preserve, 1 cycles Transient Loop Mode, 2 steps Transient
    /// Envelope by 10 × delta (double-click: 100).
    clip_beats: struct { clip: Id, what: u8, delta: i8 = 0 },
    clip_gain_step: struct { clip: Id, delta: i8 }, // clip bar: gain ±1 dB (double-click: 0 dB)
    loop_seam: Tick, // a looped clip's pass boundary (display; MCP tree)
    warp_marker: Id, // a warp marker's handle on a warped clip (warp_ui)
    cv: clip_view.Hit, // the Clip View: boxes, sample editor parts (clip_view_ui)
    cvm: clip_view_midi.Hit, // the MIDI Clip View: boxes, the note editor's loop bar (clip_view_midi)
    clip_loop: Id, // clip bar: Loop switch (audio or MIDI clip)
    clip_loop_step: struct { clip: Id, what: u8, delta: i8 }, // clip bar: 0 position, 1 loop start, 2 loop end ± a beat
    overlay_backdrop,
    palette,
    palette_field,
    palette_item: u32,
    /// D79 3die orb launcher hub: hold, drag toward a ring dot, release to run it
    palette_orb,
    palette_chip: T.PaletteScope,
    /// D103 one collaboration button (share + join); D106 Settings dropdown.
    collab_button,
    settings_button,
    /// D199: 1-click top-bar pill shown once an update is pre-staged and ready to resume.
    update_button,
    /// R25: the top bar's Layouts menu button.
    layouts_button,
    /// R25 Audio panel: test tone, open Settings ▸ Audio.
    audio_tone,
    audio_menu,
    /// D111 render dialog: one control (render_ui.Ctl) and its value.
    render_ctl: struct { ctl: u8, val: u8 },
    /// D191 Layout & Look sheet: op << 16 | value (layout_look_ui.code).
    ll: u32,
    /// D119 recovery dialog buttons.
    recovery_ctl: T.RecoveryAnswer,
    /// Offer of a larger audio buffer after dropouts (dropout_ui.zig).
    dropout: @import("dropout_ui.zig").Ctl,
    /// D120 missing media dialog controls (missing_ui.Op) for one media (0 = the whole dialog).
    missing_ctl: struct { op: u8, media: core.MediaId = 0 },
    /// D120: an audio clip whose file is missing ("Offline" label; MCP tree).
    clip_offline: Id,
    dialog,
    dialog_field,
    dialog_copy,
    dialog_start,
    dialog_stop,
    dialog_join,
    dialog_close,
    // developer panels (devtools/panels.zig)
    // History panel (history_ui.zig)
    hist_node: u32,
    hist_seg: u32,
    hist_branch: u32,
    /// D132: a link marker (index into the graph's links).
    hist_link: u32,
    hist_btn: u8,
    hist_canvas,
    /// R27 H4: a conflict's Mine (even) / Theirs (odd) choice: index << 1 | theirs.
    hist_conf: u32,
    // R39 Helix ATG Slice panel (helix_ui.zig)
    helix_btn: u8,
    helix_canvas,
    dt_field: u8,
    dt_btn: u8,
    dt_token: u16,
    dt_hit: u8,
    peer: u64,
    // collab polish (collab_ui.zig)
    chat_button,
    chat_tab: u8,
    chat_send,
    chat_field,
    notes_field,
    notes_save,
    link_chip,
    follow_chip,
    // M4 (piano_ui.zig)
    midi_clip: Id,
    midi_clip_l: Id,
    midi_clip_r: Id,
    add_midi_track,
    area_editor: Bottom,
    piano_area,
    pr_tool: PrTool,
    pr_root,
    pr_mode,
    pr_chord,
    pr_ghosts,
    pr_others,
    piano_grid,
    piano_keys,
    piano_note: Id,
    piano_note_r: Id,
    piano_vel: Id,
    piano_vel_lane,
    // MIDI depth
    pr_fold,
    pr_act: PrAct,
    pr_curve_pt: struct { note: Id, idx: u8 },
    pr_cc_pt: Id,
    // M5 layout (areas_ui.zig, zoom_ui.zig)
    divider: areas.Divider,
    track_resize: Id,
    dev_resize: Id,
    device_body: Id,
    rack,
    pr_ruler,
    // ---- Linked clips + playlists (takes_ui.zig)
    takes_toggle: Id, // track: show/hide take lanes
    take_lane: Id, // playlist: drag to comp a range
    link_badge: Id, // clip: make unique
    take_btn: struct { playlist: Id, btn: takes.LaneBtn }, // lane header: rate, promote, remove, flatten, add
    // D27/D68 areas (areas_view.zig, editors_ui.zig); u16 = area node index
    area_corner: u32, // node << 2 | corner (0 top-left, 1 top-right)
    area_split: u32, // horiz << 31 | a << 16 | b: divider between two sibling areas
    area_header: u16,
    area_chip: u16,
    area_body: u16,
    area_here: u16,
    area_menu_item: u16, // 0xffff = backdrop
    float_header: u16,
    float_button: u32, // node << 4 | 0 dock, 1 window/float, 2 close
    browser_row: u32,
    browser_folder: u8,
    overview,
    info_body,
    session_slot: u16,
    tool_pick: u16,
    // D75 Session view (session_ui.zig): slots and their launch buttons (track index << 16 |
    // scene index), track stop buttons (track index), scene launchers (scene index), controls
    sess_slot: u32,
    sess_launch: u32,
    sess_stop: u16,
    sess_scene: u16,
    sess_ctl: u8,
    // D81 context menu (ctx_menu.zig)
    ctx_item: u8,
    ctx_backdrop,
    // "?" shortcuts overlay (help_ui.zig)
    help_backdrop,
    /// D166: the top bar's ? button, a guide card's buttons (guide_ui.Btn) and the card itself.
    help_button,
    /// D177 J2: the top bar's File menu button.
    file_button,
    /// D177 J2: the Edit menu button (edit_menu_ui).
    edit_button,
    /// D202: Track & View dropdown buttons + 1-click preset navigation pills.
    track_button,
    view_button,
    preset_tab: u8,
    preset_more,
    guide_btn: u8,
    guide_card,
    // R19/R20 workspaces (pattern_ui.zig, edit_ui.zig, editors_ui mixer)
    step_cell: u32, // row << 8 | step
    /// D93: step-sequencer chips (pattern actions, pages, the pattern library) and row labels.
    step_act: u8,
    step_row: u8,
    /// D94: a pattern-library pattern (flat index into the library), its audition button, the
    /// list's controls (patlib_ui.Ctl).
    pattern_preset: u16,
    pat_play: u16,
    pat_ctl: u8,
    pattern_row: u16,
    clip_gain: Id, // audio clip: its gain line
    // Live-style headers (live_hdr_ui): fold triangle, view switch (I/O S R M), I/O row, clip bar gain slider
    lane_fold: Id,
    /// D130: a frozen track's lane (drawn iced, as Live; for the UI tree only, never hit).
    frozen: Id,
    view_switch: u8,
    track_io: Id,
    clip_gain_bar: Id,
    /// D117 Live layout controls (live_ui.zig): control row, locators, bottom strip, I/O column.
    live: live_ui.Hit,
    /// D117 Live browser controls (live_browser_ui.zig).
    live_br: @import("live_browser_ui.zig").Hit,
    gain_point: Id,
    edit_mode_chip: u8,
    gain_line_toggle,
    win_config: u8,
    clip_list_row: u16,
    mix_fader: Id, // track
    mix_insert: Id, // device
    mix_insert_add: Id, // track
    mix_xfade: struct { track: Id, side: core.project.XfadeSide }, // Live's crossfader A/B assign
    mix_crossfader: Id, // Main's crossfader (main track id)
    // D31 automation editing (autoedit_ui.zig)
    ae_backdrop,
    ae_pick: u16,
    ae_button: u32, // button << 24 | track id low bits
    ae_shape: Id, // lane
    ae_stretch: struct { lane: Id, right: bool },
    // D78 Alien Studio (aero_ui.zig)
    orb_spec: u16, // organism: specimen index
    orb_act: u8, // organism toolbar: 0 grow, 1 keep, 2 set B, 3 prune, 4 replant, 5 morph slider, 6 motion
    orb_pond: u8,
    sample_orb: u32, // sample orbs: media index
    // D107/D108 3MAGIC (magic_ui.zig)
    magic_tool: u8, // toolbar: tools index, 100 = module type, 101 = flip, 102 = Specimen Lab (D149)
    magic_map: u8,
    // D142 Specimen Lab (lab_ui.zig): `lab.code(hit, index)`
    lab: u16,
    station: struct { dev: Id, code: u32 }, // D194: station_ui.code
};

pub const Node = struct { target: Target, rect: Rect, clip: Rect };

/// The layout kit (D55) as used by the view: hit targets are view `Target`s.
pub const LK = lay.Kit(Target);

/// Fixed default workspace (M1: no area splitting).
pub const Layout = struct {
    w: f32,
    h: f32,
    top: Rect, // transport bar (under the transparent title bar)
    ruler: Rect,
    arr: Rect, // headers + lanes
    headers: Rect,
    lanes: Rect,
    panel: Rect, // device panel
    track_h: f32,
    /// macOS: how far the window buttons (close / minimise / zoom, over the transparent title
    /// bar) reach into the control bar from its left edge; 0 in fullscreen and elsewhere. Nothing
    /// is drawn there: the transport starts right of them, and the framed looks' ident gives way.
    lead: f32 = 0,
    /// D117 (Arrange + Session): the track headers sit right of the lanes, a locator row sits
    /// under the bar ruler and Live's control row sits under the title row (`live_bar`).
    /// false / empty in every other workspace.
    hdr_right: bool = false,
    locators: Rect = .{},
    live_bar: Rect = .{},
    /// MIDI Clip View (clip_view_midi): the clip boxes take this much of the detail area's left
    /// edge; the piano roll is embedded right of them (its toolbar in the Clip View's title row,
    /// a loop bar over its ruler). 0 / false: the plain piano roll.
    pr_inset: f32 = 0,
    pr_embed: bool = false,

    pub const top_h: f32 = 40;
    /// D117: Live's locator row under the bar ruler, and its control row.
    pub const locator_h: f32 = 18;
    pub const live_bar_h: f32 = 30;
    /// Width of the macOS window buttons from the window's left edge (plus a margin).
    pub const traffic_inset: f32 = 78;
    pub const ruler_h: f32 = 22;
    /// Default track-header column width (the user drags it, `View.header_w`).
    pub const header_w_default: f32 = 220;
    pub const header_w_min: f32 = 150;
    pub const header_w_max: f32 = 600;
    pub const panel_title_h: f32 = 22;
    pub const add_row_h: f32 = 26;

    pub fn compute(w: f32, h: f32, t: *const tk.Tokens) Layout {
        return computeWith(w, h, t.device_h + panel_title_h, t);
    }

    /// Same workspace with a bottom area `panel_h` tall (M4: the piano roll wants more room).
    pub fn computeWith(w: f32, h: f32, panel_h: f32, t: *const tk.Tokens) Layout {
        return computeFull(w, h, panel_h, header_w_default, t.track_h, t);
    }

    /// D27: the legacy editors' rects from the area tree (areas_view.layout): the control bar,
    /// the arrangement area (ruler on top, track headers on the left) and the bottom area. A
    /// missing editor gets an empty rect at the origin of nothing (w = h = 0).
    pub fn fromAreas(w: f32, h: f32, top: Rect, main: Rect, panel: Rect, header_w: f32, track_h: f32) Layout {
        const rh = @min(ruler_h, main.h);
        const hw = std.math.clamp(header_w, 0, main.w);
        const arr = Rect{ .x = main.x, .y = main.y + rh, .w = main.w, .h = @max(0, main.h - rh) };
        return .{
            .w = w,
            .h = h,
            .top = top,
            .ruler = .{ .x = main.x + hw, .y = main.y, .w = @max(0, main.w - hw), .h = rh },
            .arr = arr,
            .headers = .{ .x = main.x, .y = arr.y, .w = hw, .h = arr.h },
            .lanes = .{ .x = main.x + hw, .y = arr.y, .w = @max(0, main.w - hw), .h = arr.h },
            .panel = panel,
            .track_h = track_h,
        };
    }

    /// D117: Live's arrangement: bar ruler and locator row over the lanes, the track headers
    /// (`header_w` = the whole column) on the right of the lanes.
    pub fn fromAreasLive(w: f32, h: f32, top: Rect, main: Rect, panel: Rect, header_w: f32, track_h: f32) Layout {
        const rh = @min(ruler_h, main.h);
        const lh = @min(locator_h, @max(0, main.h - rh));
        const hw = std.math.clamp(header_w, 0, main.w);
        const lw = @max(0, main.w - hw);
        const arr = Rect{ .x = main.x, .y = main.y + rh + lh, .w = main.w, .h = @max(0, main.h - rh - lh) };
        return .{
            .w = w,
            .h = h,
            .top = top,
            .ruler = .{ .x = main.x, .y = main.y, .w = lw, .h = rh },
            .locators = .{ .x = main.x, .y = main.y + rh, .w = lw, .h = lh },
            .arr = arr,
            .headers = .{ .x = main.x + lw, .y = arr.y, .w = hw, .h = arr.h },
            .lanes = .{ .x = main.x, .y = arr.y, .w = lw, .h = arr.h },
            .panel = panel,
            .track_h = track_h,
            .hdr_right = true,
        };
    }

    /// The workspace with the user's sizes (docs/m5/layout.md): bottom area height, header
    /// column width and the default track height. Every size is view state, not project state.
    pub fn computeFull(w: f32, h: f32, panel_h: f32, header_w: f32, track_h: f32, t: *const tk.Tokens) Layout {
        _ = t;
        const arr_y = top_h + ruler_h;
        const ph = std.math.clamp(panel_h, 0, @max(0, h - arr_y - 1));
        const arr_h = @max(0, h - arr_y - ph - 1);
        const hw = std.math.clamp(header_w, 0, w);
        const arr = Rect{ .x = 0, .y = arr_y, .w = w, .h = arr_h };
        return .{
            .w = w,
            .h = h,
            .top = .{ .x = 0, .y = 0, .w = w, .h = top_h },
            .ruler = .{ .x = hw, .y = top_h, .w = @max(0, w - hw), .h = ruler_h },
            .arr = arr,
            .headers = .{ .x = 0, .y = arr_y, .w = hw, .h = arr_h },
            .lanes = .{ .x = hw, .y = arr_y, .w = @max(0, w - hw), .h = arr_h },
            .panel = .{ .x = 0, .y = h - ph, .w = w, .h = ph },
            .track_h = track_h,
        };
    }
};

pub const TransportRects = struct { play: Rect, stop: Rect, record: Rect, capture: Rect, punch_in: Rect, loop: Rect, punch_out: Rect, position: Rect, tap: Rect, tempo: Rect, auto: Rect, meter: Rect, cpu: Rect };

/// Right edge of the transport cluster (AUTO), from the control bar's left edge: 562 with the
/// Live-gap keys (Capture, Punch-In/Out, Tap), 510 on a bar narrower than `transport_full_w`,
/// where they give way (they stay on keys, ⌘K and MCP).
pub fn transportEnd(top_w: f32) f32 {
    return if (top_w >= transport_full_w) 562 else 510;
}
pub const transport_full_w: f32 = 1180;

/// Status line: between the view-mode label and the Share/Join buttons.
pub fn statusRect(L: Layout) Rect {
    if (L.live_bar.h > 0) { // D117/D202: title row, after left dropdowns
        const x0 = @import("topbar_nav_ui.zig").menusEnd(L) + 8;
        const right = L.top.x + L.top.w;
        return .{ .x = x0, .y = L.top.y + @round(L.top.h / 2) - 11, .w = @max(0, @min(L.top.w * 0.30, (right - x0) / 2 - 70)), .h = 22 };
    }
    const x0 = @max(L.top.x + transportEnd(L.top.w) + 140, @import("topbar_nav_ui.zig").menusEnd(L) + 6);
    return .{ .x = x0, .y = L.top.y + @round(L.top.h / 2) - 10, .w = @max(0, L.top.x + L.top.w - 392 - 12 - x0 - 70), .h = 22 };
}

/// D96: the top bar's right-hand cluster is compact below this width.
pub fn compactTop(L: Layout) bool {
    return L.top.w < 920;
}

pub fn transportRects(L: Layout) TransportRects {
    if (L.live_bar.h > 0) { // D117: Live's control row under the title row
        var c = transportRectsFull(L); // meter, CPU and the look toggle stay in the title row
        const B = live_ui.barRects(L);
        c.play = B.play;
        c.stop = B.stop;
        c.record = B.record;
        c.capture = B.capture;
        c.punch_in = B.punch_in;
        c.loop = B.loop;
        c.punch_out = B.punch_out;
        c.position = B.position;
        c.tap = B.tap;
        c.tempo = B.tempo;
        c.auto = B.auto;
        return c;
    }
    // centred in the control bar (40 pt by default, 30 in the Live-style preset)
    const y = L.top.y + @round((L.top.h - 24) / 2);
    const x = L.top.x;
    const r = L.top.x + L.top.w;
    if (L.top.w < transport_full_w) { // narrow: progressive compaction so extreme widths never collide with right-hand controls
        var c = transportRectsFull(L);
        const none = Rect{ .x = x + 182, .y = y, .w = 0, .h = 0 };
        c.capture = none;
        c.punch_in = none;
        c.punch_out = none;
        c.tap = none;
        const limit = r - 266; // clear of compact right cluster (Collab at r - 260)
        c.loop = if (x + 236 <= limit) .{ .x = x + 192, .y = y, .w = 44, .h = 24 } else none;
        c.position = if (x + 352 <= limit) .{ .x = x + 248, .y = y, .w = 104, .h = 24 } else none;
        c.tempo = if (x + 456 <= limit) .{ .x = x + 360, .y = y, .w = 96, .h = 24 } else none;
        c.auto = if (x + transportEnd(L.top.w) <= limit) .{ .x = x + transportEnd(L.top.w) - 46, .y = y, .w = 46, .h = 24 } else none;
        return c;
    }
    return transportRectsFull(L);
}

fn transportRectsFull(L: Layout) TransportRects {
    const y = L.top.y + @round((L.top.h - 24) / 2);
    const x = L.top.x;
    const r = L.top.x + L.top.w;
    return .{
        .play = .{ .x = x + 84, .y = y, .w = 30, .h = 24 },
        .stop = .{ .x = x + 118, .y = y, .w = 30, .h = 24 },
        .record = .{ .x = x + 152, .y = y, .w = 30, .h = 24 },
        // Live's Capture MIDI sits right of Record; the punch switches flank Loop; Tap left of
        // the tempo
        .capture = .{ .x = x + 186, .y = y, .w = 22, .h = 24 },
        .punch_in = .{ .x = x + 212, .y = y, .w = 14, .h = 24 },
        .loop = .{ .x = x + 228, .y = y, .w = 40, .h = 24 },
        .punch_out = .{ .x = x + 270, .y = y, .w = 14, .h = 24 },
        .position = .{ .x = x + 292, .y = y, .w = 92, .h = 24 },
        .tap = .{ .x = x + 390, .y = y, .w = 28, .h = 24 },
        .tempo = .{ .x = x + 422, .y = y, .w = 88, .h = 24 },
        .auto = .{ .x = x + transportEnd(L.top.w) - 46, .y = y, .w = 46, .h = 24 },
        // D96: below 920 pt the right cluster compacts (meter 80 pt, no CPU readout) so Collab
        // and Settings stop running into Auto / tempo (they overlapped at 800 pt)
        .meter = if (compactTop(L)) .{ .x = r - 96, .y = L.top.y + @round((L.top.h - 14) / 2), .w = 80, .h = 14 } else .{ .x = r - 196, .y = L.top.y + @round((L.top.h - 14) / 2), .w = 180, .h = 14 },
        .cpu = if (compactTop(L)) .{ .x = r - 96, .y = y, .w = 0, .h = 0 } else .{ .x = r - 260, .y = y, .w = 56, .h = 24 },
    };
}

/// Punch-In / Punch-Out switch glyph: a bar with a short line leading into it (in) or out of it.
pub fn punchIcon(e: *draw.Emitter, r: Rect, in: bool, col: tk.Rgba, clip: Rect) void {
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const bx = if (in) cx + 1.5 else cx - 2.5;
    e.rect(.{ .x = bx, .y = cy - 5, .w = 1.5, .h = 10 }, col, 0, clip);
    e.rect(.{ .x = if (in) cx - 4 else cx - 1, .y = cy - 0.75, .w = 5, .h = 1.5 }, col, 0, clip);
}

/// Capture MIDI glyph: a ring of dots around a small dot (what was played, gathered).
pub fn captureIcon(e: *draw.Emitter, r: Rect, col: tk.Rgba, clip: Rect) void {
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const k = [_][2]f32{ .{ 0, -5 }, .{ 4.3, -2.5 }, .{ 4.3, 2.5 }, .{ 0, 5 }, .{ -4.3, 2.5 }, .{ -4.3, -2.5 } };
    for (k) |d| e.rect(.{ .x = cx + d[0] - 1, .y = cy + d[1] - 1, .w = 2, .h = 2 }, col, 1, clip);
    e.rect(.{ .x = cx - 1.5, .y = cy - 1.5, .w = 3, .h = 3 }, col, 1.5, clip);
}

/// Draws `s`, cut with "…" when wider than `max_w` (points), so a long label never runs under
/// the control next to it (UX audit F1).
pub fn textFit(e: *draw.Emitter, face: draw.Face, s: []const u8, x: f32, baseline: f32, color: tk.Rgba, max_w: f32, clip: Rect) void {
    const cut = fitPrefix(e, face, s, max_w);
    e.text(face, cut, x, baseline, color, clip);
    if (cut.len < s.len) e.text(face, "\u{2026}", x + e.measure(face, cut), baseline, color, clip);
}

/// Longest prefix of `s` (whole code points) that fits `max_w` with an ellipsis after it; all of
/// `s` when it fits as it is.
pub fn fitPrefix(e: *const draw.Emitter, face: draw.Face, s: []const u8, max_w: f32) []const u8 {
    if (e.measure(face, s) <= max_w) return s;
    const room = max_w - e.measure(face, "\u{2026}");
    var i: usize = 0;
    var last: usize = 0;
    while (i < s.len) {
        const start = i;
        _ = draw.nextCp(s, &i);
        if (e.measure(face, s[0..i]) > room) return std.mem.trimEnd(u8, s[0..start], " -_");
        last = i;
    }
    return s[0..last];
}

/// Value drags read both axes (UX audit F6): right or up raises the value, left or down lowers
/// it. The header gain/pan bars looked horizontal but Live's habit (A4) is vertical drag, and
/// tempo was vertical only; now either gesture works on each.
/// D177 J4: a "Select a track first"-style hint is a message ending in "first".
pub fn isHint(msg: []const u8) bool {
    const m = std.mem.trimEnd(u8, msg, " .!");
    return m.len >= 5 and std.ascii.eqlIgnoreCase(m[m.len - 5 ..], "first");
}

/// What a hint can ask for: the selected track / clip, the time selection, the open clips.
fn selSig(v: *const View) u64 {
    var h = std.hash.Wyhash.init(0x4a34);
    const sel = [_]u64{ v.sel_track orelse 0, v.sel_clip orelse 0, @intFromBool(v.arr.on), @bitCast(v.arr.t0), @bitCast(v.arr.t1), v.arr.tr_anchor, v.arr.tr_end, v.pr.clip orelse 0, v.cv.clip orelse 0, v.sel_device orelse 0 };
    h.update(std.mem.asBytes(&sel));
    return h.final();
}

/// D177 J4: hints clear as soon as they stop being true. A message seen for the first time
/// records the selection; a hint whose selection has changed since is no longer shown (until a
/// new message, the same hint posted again included).
fn staleHint(v: *View) void {
    const key = std.hash.Wyhash.hash(v.status.message_seq, v.status.message);
    if (key != v.hint_key) {
        v.hint_key = key;
        v.hint_sel = selSig(v);
        v.hint_hidden = false;
    } else if (!v.hint_hidden and isHint(v.status.message) and selSig(v) != v.hint_sel) v.hint_hidden = true;
    if (v.hint_hidden) v.status.message = "";
}

pub fn dragDelta(x0: f32, y0: f32, x: f32, y: f32) f32 {
    return (x - x0) + (y0 - y);
}

/// Text colour that reads on the fill `bg` (theme.zig `inkOn`).
pub fn inkOn(t: *const tk.Tokens, bg: tk.Rgba) tk.Rgba {
    return @import("theme.zig").inkOn(t, bg);
}

/// Header parts for a track (D117: the right-hand Live header in the Arrange + Session layout).
pub fn headerPartsFor(v: *const View, L: Layout, row: Rect, role: core.project.TrackRole) HeaderParts {
    if (L.hdr_right) return live_hdr.parts(v, row, L.headers.w, role);
    return headerParts(row, L.headers.w);
}

/// `r` cut to `lanes` horizontally only (D117: a clip's MCP rect never reaches the headers on
/// the right; its height stays).
pub fn hclip(r: Rect, lanes: Rect) Rect {
    const x0 = @max(r.x, lanes.x);
    const x1 = @min(r.x + r.w, lanes.x + lanes.w);
    if (x1 <= x0) return r;
    return .{ .x = x0, .y = r.y, .w = x1 - x0, .h = r.h };
}

pub const HeaderParts = struct {
    row: Rect,
    name: Rect,
    mute: Rect,
    solo: Rect,
    arm: Rect,
    gain: Rect,
    pan: Rect,
    /// D155: the stereo Width box, right under Pan (same size).
    width: Rect,
    meter: Rect,
    /// D117: the right-hand Live header; `strip_end` = the name strip's right edge (the A / T
    /// toggles sit there).
    right: bool = false,
    strip_end: f32 = 0,
};

/// Parts of a track header `hw` wide (the user can drag the column, D27).
pub fn headerParts(row: Rect, hw: f32) HeaderParts {
    const bx = row.x + hw - 84;
    const avail = @max(0, hw - 40); // gain + pan share what the name row leaves (180 at 220)
    const gw = @round(avail * 116 / 180);
    return .{
        .row = row,
        .name = .{ .x = row.x + 12, .y = row.y + 4, .w = @max(0, hw - 104), .h = 16 },
        .mute = .{ .x = bx, .y = row.y + 5, .w = 20, .h = 15 },
        .solo = .{ .x = bx + 22, .y = row.y + 5, .w = 20, .h = 15 },
        .arm = .{ .x = bx + 44, .y = row.y + 5, .w = 20, .h = 15 },
        .gain = .{ .x = row.x + 12, .y = row.y + 26, .w = gw, .h = 14 },
        .pan = .{ .x = row.x + 12 + gw + 8, .y = row.y + 26, .w = @max(0, avail - gw - 8), .h = 14 },
        .width = .{ .x = row.x + 12 + gw + 8, .y = row.y + 42, .w = @max(0, avail - gw - 8), .h = 12 },
        .meter = .{ .x = row.x + hw - 12, .y = row.y + 4, .w = 6, .h = @max(4, row.h - 8) },
    };
}

/// D155: "100%" for a width of 1.
pub fn widthText(buf: []u8, w: f32) []const u8 {
    return std.fmt.bufPrint(buf, "{d:.0}%", .{w * 100}) catch "";
}

/// D155: the stereo Width box under Pan, in the Pan box's look: `bar` = a fill from the 100 %
/// tick (centre) to the value (0 % at the left edge, 200 % at the right), else a number box;
/// the value as text when the box is tall enough. Registers the `.width` hit target.
pub fn emitWidthBox(v: *View, e: *draw.Emitter, r: Rect, id: Id, w: f32, bg: tk.Rgba, bar: ?tk.Rgba, ink: tk.Rgba, centred: bool, clip: Rect) void {
    const t = &v.tok;
    if (r.w <= 0 or r.h <= 0) return;
    e.rect(r, bg, if (r.h >= 10) t.radius_sm else 2, clip);
    if (bar) |c| {
        const cx = r.x + r.w / 2;
        const px = r.x + r.w * std.math.clamp(w, 0, 2) / 2;
        const inset: f32 = if (r.h >= 10) 2 else 1;
        e.rect(.{ .x = @min(cx, px), .y = r.y + inset, .w = @max(1, @abs(px - cx)), .h = r.h - 2 * inset }, c, 0, clip);
        e.rect(.{ .x = cx, .y = r.y, .w = 1, .h = r.h }, t.text_dim, 0, clip);
    }
    if (r.h >= 10) {
        var b: [16]u8 = undefined;
        const s = widthText(&b, w);
        const tx = if (centred) r.x + (r.w - e.measure(.micro, s)) / 2 else r.x + 3;
        e.text(.micro, s, tx, r.y + r.h / 2 + 3.5, ink, r.intersect(clip));
    }
    v.node(.{ .width = id }, if (r.h < 12) .{ .x = r.x, .y = r.y, .w = r.w, .h = 12 } else r, clip); // D96: ≥ 12 pt
}

pub const DeviceParts = struct { title: Rect, bypass: Rect, add_eq: Rect, graph: Rect, bar: Rect };

/// EQ device geometry (EQ v2: the display is `graph`, see eq_ui.parts).
pub fn deviceParts(L: Layout) DeviceParts {
    const p = L.panel;
    const body_y = p.y + Layout.panel_title_h;
    const ep = eq.parts(L);
    return .{
        .title = .{ .x = p.x, .y = p.y, .w = p.w, .h = Layout.panel_title_h },
        .bypass = .{ .x = p.x + 10, .y = p.y + 4, .w = 30, .h = 14 },
        .add_eq = .{ .x = p.x + 12, .y = body_y + 12, .w = 96, .h = 24 },
        .graph = ep.display,
        .bar = ep.bar,
    };
}

/// Display range of a default EQ (±12 dB); a device's own is `eq.displayRange(&cfg)`.
pub const eq_db_range: f32 = 12;
pub fn graphX(g: Rect, f: f64) f32 {
    return eq.xOf(g, f);
}
pub fn graphFreq(g: Rect, x: f32) f64 {
    return eq.freqAt(g, x);
}
pub fn graphY(g: Rect, db: f32) f32 {
    return eq.yOf(g, db, eq_db_range);
}
pub fn graphDb(g: Rect, y: f32) f32 {
    return eq.dbAt(g, y, eq_db_range);
}

pub fn bandHandle(g: Rect, b: core.EqBand) Rect {
    return eq.nodeRect(g, b, eq_db_range);
}

/// Where a new band lands when it is added without a position: 24 slots, log-spaced 30 Hz–16 kHz.
pub const default_band_hz: [n_bands]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var o: [n_bands]f32 = undefined;
    for (0..n_bands) |i| o[i] = 30 * std.math.pow(f32, 16000.0 / 30.0, @as(f32, @floatFromInt(i)) / (n_bands - 1));
    break :blk o;
};

/// Fader law: −60..+6 dB linear in dB across the fader.
pub const gain_min: f32 = -60;
pub const gain_max: f32 = 6;

pub fn nextMode(m: core.ViewMode) core.ViewMode {
    return @enumFromInt((@as(u8, @intFromEnum(m)) + 1) % 4);
}
/// none → clip colour → rainbow → 3-band → spectrogram → none
pub fn cycleOverride(m: ?core.ViewMode) ?core.ViewMode {
    const v = m orelse return .clip_colour;
    return if (v == .spectrogram) null else nextMode(v);
}
pub fn modeId(m: core.ViewMode) []const u8 {
    return switch (m) {
        .clip_colour => "clip",
        .rainbow => "rainbow",
        .three_band => "3band",
        .spectrogram => "spectrogram",
    };
}
pub fn modeLabelPub(m: core.ViewMode) []const u8 {
    return modeLabel(m);
}
pub fn modeBadgePub(m: core.ViewMode) []const u8 {
    return modeBadge(m);
}
fn modeLabel(m: core.ViewMode) []const u8 {
    return switch (m) {
        .clip_colour => "Clip colour",
        .rainbow => "Rainbow",
        .three_band => "3-band",
        .spectrogram => "Spectrogram",
    };
}
fn modeBadge(m: core.ViewMode) []const u8 {
    return switch (m) {
        .clip_colour => "C",
        .rainbow => "R",
        .three_band => "3",
        .spectrogram => "S",
    };
}

const Drag = union(enum) {
    none,
    row: rows.Drag, // D192
    comp: struct { playlist: Id, track: Id, t0: Tick, t1: Tick }, // takes_ui
    tempo: struct { x0: f32 = 0, y0: f32, bpm0: f64, last: f64 },
    gain: struct { track: Id, x0: f32, y0: f32 = 0, db0: f32, w: f32 },
    send: struct { track: Id, ret: Id, x0: f32, y0: f32 = 0, db0: f32, w: f32, pre: bool },
    pan: struct { track: Id, x0: f32, y0: f32 = 0, p0: f32, w: f32 },
    /// D155: Width dragged (0..2, like the Pan box).
    width: struct { track: Id, x0: f32, y0: f32 = 0, w0: f32, w: f32 },
    clip_move: struct { clip: Id, x0: f32, start0: Tick, track0: Id, last_start: Tick, last_track: Id, below: bool = false },
    tsel: struct {}, // arrsel_ui: time selection on the lanes
    stretch: struct {}, // stretch_ui (D118): Shift-drag at clip edges; state in View.stretch
    /// seldrag_ui: selected clips / a time selection dragged (⌥ = copy); state in View.sd.
    sel_drag,
    /// D121: track titles dragged to reorder / into a group; state in View.tm (trackorg_ui).
    track_move,
    /// warp_ui: a warp marker moved in time (`base` = clip start − its left-edge content tick).
    warp_marker: struct { marker: Id, x0: f32, tick0: Tick, frame: i64, lo: Tick, hi: Tick, base: Tick, last: Tick },
    /// clip_view_ui: a value, marker, transient, gain point, loop / start / end drag or a pan.
    cv: clip_view.Drag,
    /// clip_view_midi: a per-note value or a start / end / loop marker drag.
    cvm: clip_view_midi.Drag,
    trim_l: struct { clip: Id, x0: f32, start0: Tick, len0: Tick, off0: u64, sr: f64, last: Tick },
    trim_r: struct { clip: Id, x0: f32, start0: Tick, len0: Tick, max_len: Tick, last: Tick },
    loop: struct { part: enum { body, l, r }, x0: f32, s0: Tick, e0: Tick },
    band: struct { dev: Id, band: u8, value0: core.EqBand },
    eq_ctl: struct { dev: Id, band: u8, ctl: u8, y0: f32, u0: f32, value0: core.EqBand },
    eq_cfg: struct { dev: Id, ctl: u8, y0: f32, x0: f32, cfg0: core.project.EqConfig },
    fade: struct { clip: Id, out: bool, x0: f32, f0: Tick, other: Tick, len: Tick, shape: core.project.FadeShape },
    shape_point: struct { target: Id, idx: u8, rect: Rect, shape0: core.project.Shape, bend: bool, y0: f32 },
    shape_param: struct { target: Id, phase: bool, x0: f32, v0: f32, w: f32, shape0: core.project.Shape },
    shaper_param: struct { target: Id, param: u8, x0: f32, v0: f32, w: f32, key: u64 },
    plugin_param: struct { dev: Id, param: u32, x0: f32, v0: f32, w: f32, last: f32 },
    panel_xy: struct { dev: Id, px: u32, py: u32, rect: Rect, last: [2]f32 },
    fx_param: struct { dev: Id, param: u32, x0: f32, y0: f32 = 0, v0: f32, w: f32, key: u64 },
    pad_param: struct { pad: Id, param: u8, x0: f32, y0: f32, v0: f32, key: u64 },
    inst_orb: struct { dev: Id, x0: f32, y0: f32, morph: f32, grow: f32, mutate: f32, shift: bool, key: u64 },
    /// Sampler Rack: a pad dragged onto another (swap; ⌥ copy). `over` = the note under the pointer.
    rack_pad: struct { dev: Id, note: u8, x0: f32, y0: f32, moved: bool = false, over: ?u8 = null, copy: bool = false },
    // ---- Reverb
    rv_knob: struct { dev: Id, param: u32, y0: f32, v0: f32, key: u64 },
    rv_handle: struct { dev: Id, which: u8, rect: Rect, key: u64 },
    // ---- Tune graph editor
    tune_note: struct { dev: Id, part: u8, x0: f32, y0: f32, n0: core.project.TuneNote, key: u64 },
    tune_draw: struct { dev: Id, clip: Id, x0: f32, y0: f32, x: f32 },
    auto_point: struct { point: Id, body: Rect, tick0: Tick, v0: f32, b0: f32, x0: f32, y0: f32, bend: bool },
    route_depth: struct { route: Id, y0: f32, d0: f32, bipolar: bool },
    macro: struct { modulator: Id, x0: f32, v0: f32, w: f32 },
    mod_route: struct { modulator: Id, from: [2]f32 },
    palette_item: struct { idx: u32, x0: f32, y0: f32, dragging: bool },
    palette_orb: struct { cx: f32, cy: f32, pick: ?u32 },
    // M4 (piano_ui.zig)
    midi_move: struct { clip: Id, x0: f32, start0: Tick, track0: Id, last_start: Tick, last_track: Id, below: bool = false },
    midi_trim_l: struct { clip: Id, x0: f32, start0: Tick, len0: Tick, off0: Tick, last: Tick },
    midi_trim_r: struct { clip: Id, x0: f32, start0: Tick, len0: Tick, off0: Tick, last: Tick },
    /// D203: double-click & drag on an empty MIDI lane to draw a clip of any length.
    midi_create: struct { track: Id, x0: f32, t0: Tick, t1: Tick, dragged: bool = false },
    pr_move: struct { x0: f32, y0: f32, last_dt: Tick, last_dk: i32, anchor: Id },
    pr_resize: struct { x0: f32, last: Tick, anchor: Id },
    /// D93: a note just placed; dragging right stretches it (same undo step as the placement).
    pr_place: struct { clip: Id, tick: core.Tick, x0: f32, len0: core.Tick, keys: [4]u8, n_keys: u8, last: core.Tick },
    /// D93: alt-drag duplicates the selection (copies land on release; ghosts while dragging).
    pr_dup: struct { x0: f32, y0: f32, dt: core.Tick = 0, dk: i32 = 0 },
    pr_vel: struct { lane: Rect, anchor: Id, last: f32 },
    pr_box: struct { x0: f32, y0: f32, x1: f32, y1: f32 },
    pr_curve: struct { note: Id, idx: u8, lane: Rect },
    pr_cc: struct { point: Id, lane: Rect },
    // M5 layout
    divider: struct { which: areas.Divider, p0: f32, size0: f32, moved: bool, was_collapsed: bool, h_before: ?f32 },
    track_resize: struct { track: Id, y0: f32, h0: f32, all: bool = false },
    dev_resize: struct { dev: Id, x0: f32, w0: f32 },
    rack_pan: struct { x0: f32, s0: f32 },
    ruler_zoom: struct { x0: f32, y0: f32, at: f64, ppq0: f32, moved: bool },
    pr_ruler_zoom: struct { x0: f32, y0: f32, at: f64, ppq0: f32, moved: bool },
    // D27/D68 areas
    area_split: struct { a: u16, b: u16, last: f32, horiz: bool },
    area_corner: struct { node: u16, x0: f32, y0: f32, moved: bool },
    area_tear: struct { node: u16, x0: f32, y0: f32 },
    float_move: struct { node: u16, dx: f32, dy: f32, moved: bool, detached: bool = false, x0: f32 = 0, y0: f32 = 0, px: f32 = 0, py: f32 = 0 },
    browser_item: struct { idx: u32, x0: f32, y0: f32, dragging: bool },
    /// D78 organism morph slider.
    orb_morph,
    /// D142 Specimen Lab: a star, range ring, slider or held branch audition.
    lab_drag,
    station_drag, // D194: station_ui.State.drag
    /// D108 3MAGIC: routing a waterway / cable.
    magic_route,
    /// D110 step editor: painting step velocities.
    magic_vel,
    overview_seek,
    pattern_drag: struct { clip: Id, x0: f32, y0: f32, dragging: bool },
    /// D94: a library pattern carried toward a clip, lane, step grid or Sampler Rack.
    patlib_drag: struct { index: u16, x0: f32, y0: f32, dragging: bool },
    /// D93: painting step cells (the first cell decided on / off).
    step_paint: struct { on: bool, last: u32 },
    /// D75: a session clip pressed (`held`: its launch button, released on pointer up) or
    /// dragged to another slot.
    sess_clip: struct { clip: Id, x0: f32, y0: f32, held: bool, dragging: bool = false, copy: bool = false },
    clip_list_drag: struct { clip: Id, x0: f32, y0: f32, dragging: bool },
    /// D109: a glass switch pressed / dragged (acts on release; glass_switch.zig).
    gswitch: @import("glass_switch.zig").Drag(Target),
    clip_gain: struct { clip: Id, y0: f32, db0: f32, h: f32 },
    clip_gain_bar: struct { clip: Id, x0: f32, y0: f32, db0: f32, w: f32, moved: bool },
    live: live_ui.DragS,
    gain_point: struct { point: Id },
    mix_fader: struct { track: Id, y0: f32, db0: f32, h: f32 },
    crossfader: struct { x0: f32, v0: f32, w: f32 },
    ae_draw: struct { lane: Id, last_x: f32 },
    ae_box: struct { lane: Id, x0: f32, y0: f32, x1: f32, y1: f32 },
    ae_group: struct { x0: f32, y0: f32 },
    ae_stretch: struct { lane: Id, right: bool, lo: Tick, hi: Tick },
    /// D201: Effect Region move / trim / fade / mix drag.
    fx: fx_layer.Drag,
    /// R27 H3: drag-panning the History timeline canvas.
    hist_pan: struct { x0: f32, y0: f32, sx0: f32, sy0: f32 },
    helix_orbit: struct { x0: f32, y0: f32, yaw0: f32, pitch0: f32 },
};

/// D103: `collab` is the one Share + Join dialog.
/// D119 `recovery`: recover unsaved work after a crash (recovery_ui.zig).
/// D120 `missing`: audio files not found / plug-ins not installed (missing_ui.zig).
pub const Dialog = enum { none, collab, chat, audio, render, recovery, missing, layout_look };

pub const View = struct {
    gpa: std.mem.Allocator,
    tok: tk.Tokens,
    glyphs: ?draw.Glyphs = null,
    media: ?MediaLookup = null,
    /// D192: the clips after the track's tools (heard_ui.zig).
    heard: ?heard_ui.Lookup = null,
    response: ?T.ResponseFn = null,
    /// EQ v2: per-band curves and analyzer frames from the app (eq_ui.zig).
    eq_provider: ?T.EqProvider = null,
    tune_provider: ?T.TuneProvider = null,
    /// Clip view: detected transients per media (app; null in tests and the web build).
    onsets: ?T.OnsetProvider = null,
    /// Tune graph editor: the last drawn graph's mapping and the selected note.
    tune_geo: ?tune_ui.Geo = null,
    tune_geo_pending: bool = false,
    tune_sel: ?Id = null,
    /// True while `devices_ui.emitTool` lays out a device in a D67 tool area.
    tool_emit: bool = false,
    tune_preset_n: u64 = 0,
    eq_states: std.AutoHashMapUnmanaged(Id, *eq.State) = .empty,

    // viewport (points) and scroll/zoom
    w: f32 = 1440,
    h: f32 = 900,
    scale: f32 = 2,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    ppq: f32 = 20, // points per quarter note

    // UI-only state (not in the project)
    sel_track: ?Id = null,
    sel_clip: ?Id = null,
    /// warp_ui: the selected warp marker (Delete removes it).
    warp_sel: ?Id = null,
    /// D118 Shift-drag clip stretch in progress (stretch_ui).
    stretch: stretch_ui.State = .{},
    /// Selected material dragged (⌥ copies) in progress (seldrag_ui).
    sd: seldrag.State = .{},
    /// D121 track drag / group state (trackorg_ui).
    tm: trackorg.State = .{},
    /// Modifier keys held at the last pointer / key event (the stretch cursor needs Shift).
    held: T.Mods = .{},
    /// The Clip View (clip_view_ui): shown clip, editor zoom / scroll, boxes, selection.
    cv: clip_view.State = .{},
    /// The MIDI Clip View (clip_view_midi): boxes shown / folded, the Notes box expanded.
    cvm: clip_view_midi.State = .{},
    /// Live workflow (arrsel_ui): time selection / insert marker, multi-selection, clipboard, grid.
    arr: arrsel.State = .{},
    /// Live-style track headers (Arrange + Session): dock, view switches, header selection.
    lh: live_hdr.State = .{},
    /// D193: values: typing, the last one copied, the confirmation (values_ui).
    val: values.State = .{},
    /// D167: the value control being dragged is collapsed to a glyph (horizontal fine, vertical coarse).
    glyph_drag: bool = false,
    /// D177 J4: the message last seen (text hash ^ seq), the selection when it appeared, and
    /// whether a "… first" hint has stopped being true (the status line then shows nothing).
    hint_key: u64 = 0,
    hint_sel: u64 = 0,
    hint_hidden: bool = false,
    /// D174: Main's wide meter (hold, over latch, ballistics).
    main_meter: main_meter.State = .{},
    /// D117 Live layout state (live_ui.zig).
    lv: live_ui.State = .{},
    /// D201 Effect Layer UI state.
    fx: fx_layer.State = .{},
    lv_br: @import("live_browser_ui.zig").State = .{},
    /// D96 dwell tooltip: the control under a still pointer and for how many frames.
    dwell: struct {
        target: Target = .none,
        frames: u32 = 0,
        x: f32 = -1,
        y: f32 = -1,
        /// The shown tip (MCP lists it as node "tooltip"): its text, looked up once, and rect.
        text: [96]u8 = undefined,
        len: usize = 0,
        rect: Rect = .{},
        keyboard: bool = false,
    } = .{},
    sel_band: ?u8 = null,
    sel_device: ?Id = null,
    /// Native drum rack: the selected pad (its chain shows beside the pads) and the pad note
    /// sounding while the pointer is down.
    inst_pad_sel: ?Id = null,
    inst_audition: ?struct { track: Id, key: u8 } = null,
    /// Sampler Rack: the visible bank (16 notes from 4 + 16 × bank; bank 2 = C1, as in Live),
    /// the pad being renamed, the computer MIDI keyboard (M).
    rack_bank: u8 = 2,
    rack_rename: ?struct { pad: Id, buf: [32]u8 = undefined, len: u8 = 0 } = null,
    kbd: @import("inst_ui.zig").Kbd = .{},
    /// Active shaper (lane id or shaper device id): its points are editable.
    sel_shape: ?Id = null,
    sel_point: ?u8 = null,
    palette_provider: ?T.PaletteProvider = null,
    plugin_params: ?T.PluginParams = null,
    shape_eval: ?T.ShapeEval = null,
    /// D62: before/after scopes of shaper modules (the app reads them from the engine).
    shaper_scope: ?T.ShaperScope = null,
    station_live: ?T.StationLive = null,
    /// D62: the shaper device whose "+ Module" menu is open.
    shaper_menu: ?Id = null,
    /// D63: the module whose preset menu is open, and the category it shows.
    shaper_preset_for: ?Id = null,
    shaper_preset_cat: u8 = 0,
    pal: palette.State = .{},
    /// D53 plugin panels by uid (hot-reloaded when `watch`ed).
    panels: panels.Store,
    // M3
    param_info: ?T.ParamInfo = null,
    /// Tracks showing their automation lanes + modulator strip (UI state, not in the project).
    auto_open: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// D192: tool rows (open row, selection, folded tracks).
    rows: rows.State = .{},
    /// M4: folded group tracks (view state, per person).
    folded: std.AutoHashMapUnmanaged(Id, void) = .empty,
    /// Content-space row tops when some track is open (else rows are uniform).
    row_top: std.ArrayList(f32) = .empty,
    sel_mod: ?Id = null,
    sel_lane: ?Id = null,
    sel_auto_point: ?Id = null,
    /// Control being dragged, for `param_gesture` begin/change/end (touch/latch recording).
    gest: ?struct { addr: core.project.ParamAddr, last: f32 } = null,
    param_vals: std.ArrayList(T.ParamValue) = .empty,
    mod_vals: std.ArrayList(T.ModValue) = .empty,
    /// D54: plugin whose editor is docked in the device panel, and the rect last sent to the app.
    dock_dev: ?Id = null,
    dock_sent: ?struct { dev: Id, rect: Rect } = null,
    dialog: Dialog = .none,
    /// D111 ⌘R render dialog (render_ui.zig).
    render: @import("render_ui.zig").State = .{},
    /// D191 Layout & Look sheet (layout_look_ui.zig).
    ll: @import("layout_look_ui.zig").State = .{},
    /// D119 crash recovery offer (recovery_ui.zig).
    recovery: T.RecoveryOffer = .{},
    /// D120: media whose file is missing (app-owned; their clips draw as offline) and the
    /// missing media dialog's rows.
    offline: []const core.MediaId = &.{},
    missing: T.MissingView = .{},
    /// Developer panels: Inspector, Command line, System log (devtools/panels.zig)
    dt: devtools.State = .{},
    /// R27 H3 History panel state (the shell sets `hist.graph` every frame).
    hist: history_ui.State = .{},
    helix: helix_ui.State = .{},
    /// macOS native fullscreen (the window layer sets it): no window buttons to keep clear of.
    fullscreen: bool = false,
    join_text: [512]u8 = undefined,
    join_len: usize = 0,
    param_scroll: u32 = 0,
    presence: T.Presence = .{},
    peers: std.ArrayList(T.Peer) = .empty,
    presence_arena: std.heap.ArenaAllocator = undefined,
    local_sel: [32]Id = @splat(0),
    /// Collab polish: the peer whose view this one follows (their scroll, zoom, open clip).
    follow: ?u64 = null,
    chat_tab: u8 = 0, // 0 chat, 1 notes
    chat_text: [1024]u8 = undefined,
    chat_len: usize = 0,
    notes_text: [4096]u8 = undefined,
    notes_len: usize = 0,
    /// The notes field holds unsaved edits (else it mirrors the shared notes).
    notes_dirty: bool = false,
    message_buf: [512]u8 = undefined,
    /// D55 layout kit: device panel, ⌘K and dialogs are laid out with it each frame.
    lk: LK,
    drag: Drag = .none,
    drag_serial: u32 = 1,
    /// The pointer went down with the right button (EQ band menu).
    right_down: bool = false,
    pointer: [2]f32 = .{ -1, -1 },
    /// D187: Settings ▸ Glass off — floating panels are solid (float_glass.zig).
    glass_off: bool = false,
    /// D187: macOS Reduce Transparency (re-read every ~2 s with Reduce motion): solid panels.
    os_reduce_transparency: bool = false,

    events: std.ArrayList(T.Event) = .empty,
    arenas: [2]std.heap.ArenaAllocator,
    arena_in: u1 = 0,
    requests: std.ArrayList(T.Request) = .empty,
    /// M5 MIDI: payloads of batch commands in `requests` (reset with them each frame).
    batch: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    instances: []draw.Instance,
    n_instances: usize = 0,
    /// R14 §6: samples of this frame's Kind.plot curves (uploaded with the draw list).
    plot: draw.PlotData,
    meters: std.ArrayList(T.Meter) = .empty,
    status: T.Status = .{},
    project: ?*const core.Project = null,

    curve_freqs: []f64 = &.{},
    curve_db: []f64 = &.{},
    curve_key: u64 = 0,
    // M4
    bottom: Bottom = .devices,
    pr: piano.State = .{},

    // ---- M5 layout (docs/m5/layout.md): sizes are per-user view state, never in the project.
    // No prefs file exists yet, so they last for the session.
    /// Bottom-area height per editor (null = the editor's default).
    bottom_h: [2]?f32 = .{ null, null },
    /// Bottom area collapsed to its header strip (drag below `collapse_at`, Shift+Tab).
    bottom_collapsed: bool = false,
    /// Track-header column width.
    header_w: f32 = Layout.header_w_default,
    /// Scale of the default track height (Option+wheel over the headers).
    track_scale: f32 = 1,
    /// Per-track main-row height (dragging a track's bottom edge).
    track_hs: std.AutoHashMapUnmanaged(Id, f32) = .empty,
    /// Main-row height per track index, filled by `automation.computeRows` with `row_top`.
    row_h: std.ArrayList(f32) = .empty,
    /// Device width in the rack (dragging its right edge).
    dev_w: std.AutoHashMapUnmanaged(Id, f32) = .empty,
    /// Horizontal scroll of the device rack.
    rack_scroll: f32 = 0,
    /// The selected device the rack last scrolled into view.
    rack_revealed: ?Id = null,
    /// Track the rack scroll belongs to (another track starts at 0).
    rack_track: ?Id = null,
    /// Hit target under the pointer when nothing is dragged (states_ui: overlay, cursor, tree).
    hover: Target = .none,
    /// Bumped only when `hover` changes (redraw hint for hosts that skip idle frames).
    hover_serial: u32 = 0,
    /// Target the pointer went down on, until release.
    pressed: Target = .none,
    /// ---- Reverb: the panel's strip is compact this frame (short device panel).
    rv_compact: bool = false,
    /// Keyboard focus (Tab walks controls, Return activates); ring shown only after Tab.
    focus: Target = .none,
    focus_visible: bool = false,
    /// Bumped by `setTokens` (the window re-derives its clear colour).
    theme_gen: u32 = 0,
    /// D196: panels with their own look (panel_looks.zig).
    plook: plooks.State = .{},
    /// D65 animation clock (window.zig ticks it; headless stays at t = 0).
    anim: @import("anim.zig").Clock = .{},
    /// D109: the Liquid Glass switches' springs, per control id (Aero and 3die looks).
    gsw: @import("glass_switch.zig").Cache = .{},
    /// D123: the dragged slider's glass bubble (glass_slider.zig).
    gsl: @import("glass_slider.zig").State(Target) = .{},
    /// D78 Alien Studio state: organism colony, sample-orb stats, workspace look.
    aero: aero.State = .{},
    /// D107/D108 3MAGIC grid workspace state (tile map, tool, flip, balls).
    magic: magic.State = .{},
    /// D142 Specimen Lab.
    lab: lab.State = .{},
    station: station.State = .{}, // D194
    /// Last organism morph slider rect (pointer mapping).
    aero_morph_rect: Rect = .{},
    /// D76 Console FX displays: per-device gain-reduction history (UI state).
    console_hist: @import("console_fx.zig").History = .{},
    /// D27/D68: workspaces (D122 menu), the area tree, floating/detached areas (areas_view.zig).
    ws: av.State,
    /// D81: the open context menu (style = the list/radial setting).
    ctx: ctx_menu.State = .{},
    /// ⌘? shortcuts overlay (help_ui.zig)
    help: help_ui.State = .{},
    /// D166 workflow guides (guide_ui.zig)
    guide: guide_ui.State = .{},
    /// A track this view asked to add (`edit(.add_track)`): the first track with a higher id is
    /// selected when it arrives.
    new_track_after: ?Id = null,
    /// ⇧⌘M asked for a MIDI clip: the first MIDI clip with a higher id opens in the Clip View.
    new_midi_after: ?Id = null,
    /// D80: Shift+Space opened ⌘K; the space it also typed is dropped.
    pal_eat_space: bool = false,
    /// R20/A54 edit modes per track (view state per user) and the default for the others.
    edit_modes: std.AutoHashMapUnmanaged(Id, edit_ui.EditMode) = .empty,
    edit_default: edit_ui.EditMode = .grid,
    /// Clip gain line on audio clips: null = what the workspace's sections say.
    clip_gain_line: ?bool = null,
    /// D31 automation editing: tool, point selection, clipboard, follow clips, picker.
    ae: autoedit.State = .{},
    /// D75 Session view.
    sess: session_ui.State = .{},
    /// D188: the dragged browser sample's length and waveform (drop_ui).
    drop: drop_ui.State = .{},

    pub const max_instances = 400_000;
    pub const max_plot = 1 << 18;

    pub fn init(gpa: std.mem.Allocator, tok: tk.Tokens) !View {
        var v: View = .{
            .gpa = gpa,
            .tok = tok,
            .arenas = .{ std.heap.ArenaAllocator.init(gpa), std.heap.ArenaAllocator.init(gpa) },
            .batch = std.heap.ArenaAllocator.init(gpa),
            .instances = try gpa.alloc(draw.Instance, max_instances),
            .plot = .{ .buf = try gpa.alloc(f32, max_plot) },
            .presence_arena = std.heap.ArenaAllocator.init(gpa),
            .pal = palette.State.init(gpa),
            .lk = LK.init(gpa, .{ .width = kitWidth, .line_h = kitLineH }),
            .panels = panels.Store.init(gpa),
            .ws = av.State.init(gpa),
        };
        av.initDefault(&v);
        return v;
    }

    pub fn deinit(v: *View) void {
        guide_ui.deinit(v);
        v.arr.deinit(v.gpa);
        v.lv_br.deinit(v.gpa);
        v.events.deinit(v.gpa);
        v.edit_modes.deinit(v.gpa);
        v.ae.deinit(v.gpa);
        v.arenas[0].deinit();
        v.arenas[1].deinit();
        v.batch.deinit();
        v.requests.deinit(v.gpa);
        v.nodes.deinit(v.gpa);
        v.val.labels.deinit(v.gpa);
        v.plook.deinit(v.gpa);
        v.meters.deinit(v.gpa);
        v.gpa.free(v.instances);
        v.gpa.free(v.plot.buf);
        v.gpa.free(v.curve_freqs);
        v.gpa.free(v.curve_db);
        eq.deinitStates(v);
        v.peers.deinit(v.gpa);
        v.presence_arena.deinit();
        v.pal.deinit();
        v.lk.deinit();
        v.panels.deinit();
        v.auto_open.deinit(v.gpa);
        v.rows.deinit(v.gpa);
        v.folded.deinit(v.gpa);
        v.row_top.deinit(v.gpa);
        v.lh.deinit(v.gpa);
        v.row_h.deinit(v.gpa);
        v.track_hs.deinit(v.gpa);
        v.dev_w.deinit(v.gpa);
        v.param_vals.deinit(v.gpa);
        v.mod_vals.deinit(v.gpa);
        v.pr.deinit(v.gpa);
        v.ws.deinit();
        v.aero.deinit(v.gpa);
        v.magic.deinit(v.gpa);
        v.* = undefined;
    }

    /// Swap the theme (D59): colours and look change, layout never does (theme.lockLayout).
    pub fn setTokens(v: *View, t: tk.Tokens) void {
        plooks.setApp(v, &t); // D196: with the app's palette
    }

    pub fn resize(v: *View, w: f32, h: f32, scale: f32) void {
        const shrank = h < v.h;
        const changed = w != v.w or h != v.h;
        v.w = w;
        v.h = h;
        v.scale = scale;
        if (shrank) v.fitSizes() else if (changed) av.fitFloats(v); // D96: floats grow back too
    }

    /// Bottom-area heights that came from elsewhere (a workspace restored from workspaces.zon,
    /// a tab switch, a taller window) are fitted to this window: the main area keeps at least
    /// 120 pt or 22 % of the height. A live drag may still go up to the ruler (M5). Polish
    /// pass: a 570 pt device area saved in a tall window left 29 pt of arrangement at 640.
    pub fn fitSizes(v: *View) void {
        const most = @max(Layout.panel_title_h, v.h - Layout.top_h - Layout.ruler_h - @max(120, @round(v.h * 0.22)));
        for (&v.bottom_h) |*b| if (b.*) |x| if (x > most) {
            b.* = most;
        };
        av.fitFloats(v); // preset floats sized for a bigger window (polish-2)
    }

    /// Queue an input event (OS or MCP). File-drop paths are copied.
    pub fn inject(v: *View, ev: T.Event) !void {
        var e = ev;
        if (e == .text) e.text.text = try v.arenas[v.arena_in].allocator().dupe(u8, ev.text.text);
        if (e == .file_drop) {
            const a = v.arenas[v.arena_in].allocator();
            const paths = try a.alloc([]const u8, ev.file_drop.paths.len);
            for (ev.file_drop.paths, 0..) |p, i| paths[i] = try a.dupe(u8, p);
            e.file_drop.paths = paths;
        }
        try v.events.append(v.gpa, e);
    }

    /// Select a track, show its devices, and scroll it into view (⌘K track rows, MCP). The
    /// row is centred when it is off-screen; nothing scrolls when it is already fully visible.
    /// A different project was installed (open, new, .als import). Its ids restart at 1, so
    /// view state keyed by ids (open automation strips, folded groups, track heights, device
    /// widths, selections) would land on unrelated tracks of the new project (UX audit F11:
    /// opening a set showed the previous set's automation strip on its first track). Layout
    /// sizes the user chose (header width, bottom height, zoom) stay.
    pub fn forgetProject(v: *View) void {
        v.auto_open.clearRetainingCapacity();
        v.rows.forget();
        v.folded.clearRetainingCapacity();
        v.track_hs.clearRetainingCapacity();
        v.dev_w.clearRetainingCapacity();
        v.sel_track = null;
        v.sel_clip = null;
        v.sel_band = null;
        v.sel_device = null;
        v.sel_shape = null;
        v.sel_point = null;
        v.sel_mod = null;
        v.sel_lane = null;
        v.sel_auto_point = null;
        v.rack_revealed = null;
        v.rack_track = null;
        v.scroll_x = 0;
        v.scroll_y = 0;
        v.rack_scroll = 0;
        v.drag = .none;
        v.hover = .none;
        v.focus = .none;
        v.focus_visible = false;
        v.pr.clip = null;
        v.pr.sel_clip = null;
        v.pr.sel.clearRetainingCapacity();
        v.pr.centred_for = null;
        v.cv = .{ .collapsed = v.cv.collapsed, .env = v.cv.env };
        if (v.bottom == .piano) v.bottom = .devices;
    }

    /// Scroll the arrangement up or down, only as far as needed to show track `ti`.
    pub fn scrollToTrack(v: *View, ti: usize) void {
        const L = v.layout();
        if (live_hdr.dockOff(v, ti) != null) return;
        const top = v.rowTop(L, ti);
        const view_h = L.arr.h - live_hdr.reserve(v, L);
        if (top < v.scroll_y) v.scroll_y = top else if (top + L.track_h > v.scroll_y + view_h) v.scroll_y = @max(0, @min(top, top + L.track_h - view_h));
    }

    pub fn revealTrack(v: *View, p: *const core.Project, id: Id) bool {
        const ti = p.trackIndex(id) orelse return false;
        v.sel_track = id;
        v.sel_clip = null;
        v.sel_device = null;
        v.sel_shape = null;
        v.sel_point = null;
        const L = v.layout();
        const top = v.rowTop(L, ti);
        const view_h = L.arr.h - live_hdr.reserve(v, L);
        if (live_hdr.dockOff(v, ti) == null and (top < v.scroll_y or top + L.track_h > v.scroll_y + view_h))
            v.scroll_y = @max(0, top - (view_h - L.track_h) / 2);
        v.clampScroll(L, p);
        // bring its first clip into view horizontally if it is off-screen
        const tr = &p.tracks.items[ti];
        if (tr.clips.items.len > 0) {
            var first_start = tr.clips.items[0].start;
            for (tr.clips.items) |c| first_start = @min(first_start, c.start);
            const x = v.tickToX(L, first_start);
            if (x < L.lanes.x or x > L.lanes.x + L.lanes.w - 40) v.scroll_x = @max(0, x - L.lanes.x + v.scroll_x - 40);
        }
        return true;
    }

    /// What to send to peers (D14): pointer over the arrangement in model terms + selection.
    pub fn localPresence(v: *View) T.LocalPresence {
        return presence.local(v);
    }

    pub fn drawList(v: *const View) []const draw.Instance {
        return v.instances[0..v.n_instances];
    }

    /// The legacy editors' rects from the active workspace's area tree (D27).
    pub fn layout(v: *const View) Layout {
        return av.layout(v);
    }

    // ------------------------------------------------------------------ M5 sizes

    /// Below this height a dragged bottom area collapses to its header strip.
    pub const collapse_at: f32 = 72;
    pub const track_h_max: f32 = 400;

    /// Default bottom-area height of the current editor (M4: the piano roll wants ~45 %).
    pub fn bottomDefault(v: *const View) f32 {
        const dev = v.tok.device_h + Layout.panel_title_h;
        return if (v.bottom == .piano) @max(dev, @round(v.h * 0.45)) else dev;
    }
    pub fn bottomMax(v: *const View) f32 {
        return av.detailMax(v);
    }
    /// Wanted bottom-area height (the area tree clamps it to the room it has).
    pub fn bottomWant(v: *const View) f32 {
        if (v.bottom_collapsed) return Layout.panel_title_h;
        return @max(Layout.panel_title_h, v.bottom_h[@intFromEnum(v.bottom)] orelse v.bottomDefault());
    }
    /// Effective bottom-area height (header strip when collapsed).
    pub fn bottomH(v: *const View) f32 {
        if (v.bottom_collapsed) return Layout.panel_title_h;
        const want = v.bottom_h[@intFromEnum(v.bottom)] orelse v.bottomDefault();
        return std.math.clamp(want, Layout.panel_title_h, v.bottomMax());
    }
    pub fn trackHDefault(v: *const View) f32 {
        return std.math.clamp(@round(v.tok.track_h * v.track_scale), v.tok.track_h_min, track_h_max);
    }
    /// Main-row height of a track (its own size, else the scaled default).
    pub fn trackH(v: *const View, id: Id) f32 {
        return v.track_hs.get(id) orelse v.trackHDefault();
    }
    /// A divider target is under the pointer or being dragged (accent highlight).
    pub fn dividerActive(v: *const View, target: Target) bool {
        const dragged: Target = switch (v.drag) {
            .divider => |d| .{ .divider = d.which },
            .track_resize => |d| .{ .track_resize = d.track },
            .dev_resize => |d| .{ .dev_resize = d.dev },
            .none => v.hover,
            else => .none,
        };
        return std.meta.eql(dragged, target);
    }

    /// Mouse cursor the window should show (resize cursors over dividers).
    pub fn cursor(v: *const View) T.Cursor {
        return states.cursor(v);
    }

    pub fn toggleBottom(v: *View) void {
        v.bottom_collapsed = !v.bottom_collapsed;
        if (!v.bottom_collapsed) if (v.bottom_h[@intFromEnum(v.bottom)]) |h| if (h < collapse_at) {
            v.bottom_h[@intFromEnum(v.bottom)] = null;
        };
    }

    // ------------------------------------------------------------------ time/geometry

    pub fn tickToX(v: *const View, L: Layout, t: Tick) f32 {
        return L.lanes.x + @as(f32, @floatCast(@as(f64, @floatFromInt(t)) / @as(f64, @floatFromInt(tpq)))) * v.ppq - v.scroll_x;
    }
    pub fn xToTick(v: *const View, L: Layout, x: f32) Tick {
        return core.time.quarters(@as(f64, (x - L.lanes.x + v.scroll_x) / v.ppq));
    }
    pub fn dxToTicks(v: *const View, dx: f32) Tick {
        return core.time.quarters(@as(f64, dx / v.ppq));
    }
    pub fn snap(v: *const View, t: Tick, mods: T.Mods) Tick {
        if (mods.cmd or arrsel.snapOff(v)) return t; // Live: Cmd bypasses snapping, ⌘4 turns it off
        const grid = arrsel.gridTicks(v, v.beatsPerBar());
        return @divFloor(t + @divFloor(grid, 2), grid) * grid;
    }
    fn beatsPerBar(v: *const View) u32 {
        const p = v.project orelse return 4;
        return @max(1, p.beats_per_bar);
    }

    pub fn trackRow(v: *const View, L: Layout, i: usize) Rect {
        const h = if (i < v.row_h.items.len) v.row_h.items[i] else L.track_h;
        // D117: with the headers on the right a row starts at the header column (header parts
        // are laid out from row.x; lanes always use L.lanes)
        const x = if (L.hdr_right) L.headers.x else L.arr.x;
        const w = if (L.hdr_right) L.headers.w else L.arr.w;
        if (live_hdr.dockOff(v, i)) |off| return .{ .x = x, .y = live_hdr.dockTop(v, L) + off, .w = w, .h = h }; // Returns + Main docked
        return .{ .x = x, .y = L.arr.y + v.rowTop(L, i) - v.scroll_y, .w = w, .h = h };
    }
    /// Content-space top of track `i` (variable when automation is shown, M3).
    pub fn rowTop(v: *const View, L: Layout, i: usize) f32 {
        const rt = v.row_top.items;
        if (rt.len == 0) return @as(f32, @floatFromInt(i)) * L.track_h;
        if (i < rt.len) return rt[i];
        return rt[rt.len - 1] + @as(f32, @floatFromInt(i + 1 - rt.len)) * L.track_h;
    }
    /// Track whose block (main row + automation) contains content-space `cy`.
    fn rowAt(v: *const View, L: Layout, n: usize, cy: f32) ?usize {
        if (cy < 0) return null;
        const rt = v.row_top.items;
        if (rt.len == 0) {
            const i: usize = @intFromFloat(cy / L.track_h);
            return if (i < n) i else null;
        }
        if (rt.len < n + 1 or cy >= rt[n]) return null;
        var lo: usize = 0;
        var hi: usize = n;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (rt[mid] <= cy) lo = mid else hi = mid;
        }
        return lo;
    }

    pub fn clipRect(v: *const View, L: Layout, i: usize, c: *const core.Clip) Rect {
        const row = v.trackRow(L, i);
        const x0 = v.tickToX(L, c.start);
        const x1 = v.tickToX(L, c.start + c.length);
        return .{ .x = x0, .y = row.y + 1, .w = @max(1, x1 - x0), .h = row.h - 2 };
    }

    pub fn addRow(v: *const View, L: Layout, n_tracks: usize) Rect {
        const row = v.trackRow(L, n_tracks);
        return .{ .x = L.headers.x + 8, .y = row.y + 3, .w = 64, .h = Layout.add_row_h - 6 }; // + Track, + MIDI, + Return fit the 220 pt header
    }

    pub fn trackAtY(v: *const View, L: Layout, p: *const core.Project, y: f32) ?usize {
        if (y < L.arr.y or y >= L.arr.y + L.arr.h) return null;
        if (v.lh.docking) {
            if (y >= live_hdr.dockTop(v, L)) return live_hdr.trackAtY(v, L, p, y);
        }
        return v.rowAt(L, p.tracks.items.len, y - L.arr.y + v.scroll_y);
    }

    pub fn clampScroll(v: *View, L: Layout, p: *const core.Project) void {
        const content_h = v.rowTop(L, p.tracks.items.len) + Layout.add_row_h;
        v.scroll_y = std.math.clamp(v.scroll_y, 0, @max(0, content_h - (L.arr.h - live_hdr.reserve(v, L))));
        v.scroll_x = @max(0, v.scroll_x);
    }

    /// Smallest comfortable pointer target (design/tokens.json size.hit.target).
    pub const hit_target: f32 = 24;
    /// Most a compact button's hit area grows on each side (keeps neighbours apart).
    pub const hit_slop_max: f32 = 3;

    /// The arrangement clip (audio or MIDI) whose rect holds (x, y), whatever is drawn on it.
    pub fn clipUnder(v: *const View, x: f32, y: f32) ?Id {
        var i = v.nodes.items.len;
        while (i > 0) {
            i -= 1;
            const n = v.nodes.items[i];
            if (!n.rect.contains(x, y)) continue;
            switch (n.target) {
                .clip, .midi_clip => |id| return id,
                else => {},
            }
        }
        return null;
    }

    pub fn hitTest(v: *const View, x: f32, y: f32) Target {
        const exact = v.hitExact(x, y);
        switch (exact) { // D193: a number drawn beside its control acts on the control
            .none, .device_body, .track_header => if (values.labelAt(v, x, y)) |t| return t,
            else => {},
        }
        // UX audit F9: a press that just misses a compact button (M/S/R are 20×15, the A and
        // fold chips 16×15) lands on the header or panel behind it and does nothing visible.
        // Over such a container, the nearest small button within its slop takes the press.
        switch (exact) {
            .none, .track_header, .device_body => {},
            else => return exact,
        }
        var best: Target = exact;
        var best_d: f32 = std.math.inf(f32);
        for (v.nodes.items) |n| {
            if (states.kind(n.target) != .button) continue;
            switch (n.target) {
                .track_header, .auto_lane => continue, // containers themselves
                else => {},
            }
            const r = n.rect.intersect(n.clip);
            if (r.w <= 0 or r.h <= 0 or !n.clip.contains(x, y)) continue;
            const px = std.math.clamp((hit_target - r.w) / 2, 0, hit_slop_max);
            const py = std.math.clamp((hit_target - r.h) / 2, 0, hit_slop_max);
            if (x < r.x - px or x >= r.x + r.w + px or y < r.y - py or y >= r.y + r.h + py) continue;
            const dx = @max(r.x - x, 0, x - (r.x + r.w));
            const dy = @max(r.y - y, 0, y - (r.y + r.h));
            const d = dx * dx + dy * dy;
            if (d < best_d) {
                best_d = d;
                best = n.target;
            }
        }
        return best;
    }

    fn hitExact(v: *const View, x: f32, y: f32) Target {
        var i = v.nodes.items.len;
        while (i > 0) {
            i -= 1;
            const n = v.nodes.items[i];
            if (n.target == .frozen) continue; // a marker, not a control
            if (n.rect.contains(x, y) and n.clip.contains(x, y)) return n.target;
        }
        return .none;
    }

    pub fn findNode(v: *const View, target: Target) ?Node {
        for (v.nodes.items) |n| if (std.meta.eql(n.target, target)) return n;
        return null;
    }

    pub const DevSel = struct { track: *const core.Track, dev: *const core.Device };

    /// The device shown in the panel: the selected tab if it is on the selected track, else the
    /// track's first device.
    pub fn selectedDevice(v: *const View, p: *const core.Project) ?DevSel {
        const ti = p.trackIndex(v.sel_track orelse return null) orelse return null;
        const t = &p.tracks.items[ti];
        if (v.sel_device) |sd| for (t.devices.items) |*d| if (d.id == sd) return .{ .track = t, .dev = d };
        if (t.devices.items.len > 0) return .{ .track = t, .dev = &t.devices.items[0] };
        return null;
    }

    fn selectedEq(v: *const View, p: *const core.Project) ?DevSel {
        const s = v.selectedDevice(p) orelse return null;
        return if (s.dev.kind == .eq) s else null;
    }

    // ------------------------------------------------------------------ requests

    pub fn edit(v: *View, cmd: core.Command, coalesce: u64) void {
        v.requests.append(v.gpa, .{ .edit = .{ .cmd = cmd, .coalesce = coalesce } }) catch {};
        rows.autos.noteEdit(v, cmd); // D192: last touched parameters
        if (coalesce != 0) v.val.press_key = coalesce; // D193: a reset joins its first click's step
        // D166 UX review: a track the user adds gets selected (as Live), so the next step (load
        // a kit, double-click a device) acts on it instead of answering "Select a track first"
        if (cmd == .add_track) if (v.project) |p| {
            var top: Id = 0;
            for (p.tracks.items) |tr| top = @max(top, tr.id);
            v.new_track_after = top;
        };
    }
    pub fn req(v: *View, r: T.Request) void {
        if (r == .plugin_param) v.rows.touched.note(.{ .owner = r.plugin_param.device, .param = r.plugin_param.param });
        v.requests.append(v.gpa, r) catch {};
    }
    /// Several events can arrive in one frame (MCP bursts, fast double presses) while the model
    /// only changes after the app applies this frame's requests. Toggles and cycles therefore
    /// start from the latest pending edit for the same target, not from the (stale) model.
    pub fn pendingBool(v: *const View, comptime tag: std.meta.Tag(core.Command), id: Id, model: bool) bool {
        var i = v.requests.items.len;
        while (i > 0) {
            i -= 1;
            const r = v.requests.items[i];
            if (r != .edit or r.edit.cmd != tag) continue;
            const a = @field(r.edit.cmd, @tagName(tag));
            const rid = if (@hasField(@TypeOf(a), "track")) a.track else a.device;
            if (rid == id) return a.on;
        }
        return model;
    }

    /// The view mode a clip draws in: its own, its track's, else the project's — except in the
    /// Arrange + Session workspace (D117), whose own mode (Live: clip colour) replaces the
    /// project's.
    pub fn clipMode(v: *const View, p: *const core.Project, tr: *const core.Track, c: *const core.Clip) core.ViewMode {
        if (live_hdr.on(v)) return c.view_mode orelse tr.view_mode orelse v.lv.view_mode;
        return p.effectiveViewMode(tr, c);
    }

    pub fn currentViewMode(v: *const View, p: *const core.Project) core.ViewMode {
        if (live_hdr.on(v)) return v.lv.view_mode;
        return v.pendingMode(.global, core.project.none, p.view_mode) orelse p.view_mode;
    }

    pub fn setGlobalViewMode(v: *View, p: *const core.Project, m: core.ViewMode) void {
        _ = p;
        v.lv.view_mode = m;
        av.say(v, "Waveform view: {s} (V)", .{modeLabel(m)});
        if (!live_hdr.on(v)) v.edit(.{ .set_view_mode = .{ .target = .global, .mode = m } }, 0);
    }

    fn pendingMode(v: *const View, target: anytype, id: Id, model: ?core.ViewMode) ?core.ViewMode {
        var i = v.requests.items.len;
        while (i > 0) {
            i -= 1;
            const r = v.requests.items[i];
            if (r != .edit or r.edit.cmd != .set_view_mode) continue;
            const a = r.edit.cmd.set_view_mode;
            if (a.target == target and a.id == id) return a.mode;
        }
        return model;
    }

    pub fn pendingBand(v: *const View, dev: Id, band: u8, model: core.EqBand) core.EqBand {
        var i = v.requests.items.len;
        while (i > 0) {
            i -= 1;
            const r = v.requests.items[i];
            if (r != .edit or r.edit.cmd != .set_eq_band) continue;
            const a = r.edit.cmd.set_eq_band;
            if (a.device == dev and a.band == band) return a.value;
        }
        return model;
    }

    /// The value change of a drag on a value control: `dragDelta` (right and up raise it), or
    /// for a control collapsed to a glyph (D167) horizontal = fine, vertical = coarse.
    pub fn valueDelta(v: *const View, x0: f32, y0: f32, x: f32, y: f32) f32 {
        if (v.glyph_drag) return (x - x0) * wg.glyph_fine + (y0 - y) * wg.glyph_coarse;
        return dragDelta(x0, y0, x, y);
    }

    pub fn dragKey(v: *const View, tag: u64, id: Id) u64 {
        return ((@as(u64, v.drag_serial) << 40) ^ (id *% 0x9E3779B97F4A7C15) ^ (tag << 8)) | 1;
    }

    // ------------------------------------------------------------------ frame

    /// Processes queued input, then lays out and draws. Returned requests (and import paths)
    /// stay valid until the next `update`.
    pub fn update(v: *View, p: *const core.Project, status: T.Status, pres: T.Presence) []const T.Request {
        v.requests.clearRetainingCapacity();
        _ = v.batch.reset(.retain_capacity);
        presence.copyIn(v, pres);
        v.project = p;
        av.sync(v);
        const L = v.layout();
        v.project = p;
        v.status = status;
        arrsel.followPlayhead(v);
        arrsel.followCopies(v, p); // ⌘D on clips: the copies become the selection once they exist
        v.meters.clearRetainingCapacity();
        v.meters.appendSlice(v.gpa, status.meters) catch {};
        v.status.meters = v.meters.items;
        const ml = @min(status.message.len, v.message_buf.len);
        @memcpy(v.message_buf[0..ml], status.message[0..ml]);
        v.status.message = v.message_buf[0..ml];
        staleHint(v);
        v.param_vals.clearRetainingCapacity();
        v.param_vals.appendSlice(v.gpa, status.param_values) catch {};
        v.status.param_values = v.param_vals.items;
        v.mod_vals.clearRetainingCapacity();
        v.mod_vals.appendSlice(v.gpa, status.mod_values) catch {};
        v.status.mod_values = v.mod_vals.items;
        rows.sync(v, p);
        automation.computeRows(v, p);
        trackorg.tick(v, L, p); // D121: auto-scroll while a track drag rests near an edge
        aero.syncLook(v); // D78: a workspace may bring its own look
        magic.tick(v); // D108: essence balls flow along the waterways
        v.gsw.frame +%= 1; // D109: glass switches (glass_switch.zig)
        @import("patlib_ui.zig").tick(v, p); // D94: pattern audition, a pattern waiting for its new clip

        // selection may point at deleted things (undo, MCP); a ⌘D's copies taken back by ⌘Z
        // hand the selection back to what was copied
        const sel_gone = (if (v.sel_clip) |c| p.findClip(c) == null else false) or
            (if (v.pr.sel_clip) |id| core.project.findMidiClip(p, id) == null else false);
        if (sel_gone and arrsel.copiesGone(v, p)) {} else if (v.sel_clip) |c| if (p.findClip(c) == null) {
            v.sel_clip = null;
        };
        if (v.sel_track) |t| if (p.trackIndex(t) == null) {
            v.sel_track = null;
        };
        if (v.sel_shape) |sid| if (shaper.shapeOf(p, sid) == null) {
            v.sel_shape = null;
            v.sel_point = null;
        };
        if (v.sel_mod) |id| if (p.findModulator(id) == null) {
            v.sel_mod = null;
        };
        if (v.sel_lane) |id| if (p.findAutoLane(id) == null) {
            v.sel_lane = null;
        };
        if (v.sel_auto_point) |id| if (p.findAutoPoint(id) == null) {
            v.sel_auto_point = null;
        };
        if (v.pr.sel_clip) |id| if (core.project.findMidiClip(p, id) == null) {
            v.pr.sel_clip = null;
        };
        if (v.fx.sel_clip) |id| if (core.fx_layer.find(p, id) == null) {
            v.fx.sel_clip = null;
        };
        // Track the last selected device so the Tool editor panel stays populated by default
        if (v.selectedDevice(p)) |ds| v.ws.last_tool_dev = ds.dev.id;
        if (v.ws.last_tool_dev != 0 and p.findDevice(v.ws.last_tool_dev) == null) v.ws.last_tool_dev = 0;
        {
            var i: usize = 0;
            while (i < v.pr.sel.count()) {
                if (core.project.findNote(p, v.pr.sel.keys()[i]) == null) v.pr.sel.swapRemoveAt(i) else i += 1;
            }
        }

        if (v.new_track_after) |top| for (p.tracks.items) |tr| if (tr.id > top and (tr.role == .normal or tr.role == .fx_layer)) {
            v.new_track_after = null;
            _ = v.revealTrack(p, tr.id); // D166: the track this view just added, in view
            arrsel.clearSel(v); // and nothing else, so S, C, ⇧⌘M mean this track
            v.pr.sel_clip = null;
            if (av.liveStyle(v)) live_hdr.selectHeader(v, p, tr.id, .{});
            break;
        };
        if (v.new_midi_after) |top| for (p.tracks.items) |*tr| for (tr.midi_clips.items) |c| if (c.id > top) {
            piano.open(v, p, c.id); // D166: the clip ⇧⌘M just inserted
            v.new_midi_after = null;
            break;
        };
        for (v.events.items) |ev| v.handle(L, p, ev);
        v.events.clearRetainingCapacity();
        palette.refresh(v, p);
        v.arena_in +%= 1;
        _ = v.arenas[v.arena_in].reset(.retain_capacity);

        automation.computeRows(v, p); // lanes added/removed by this frame's events show next frame
        collab_ui.applyFollow(v, p); // collab polish: mirror the followed peer's view
        av.sync(v); // an event may have changed the area tree or the bottom area's editor
        const L2 = v.layout(); // M4: an event may have switched the bottom area's editor (size)
        rows.reveal(v, L2, p); // D192: an opened tool row is seen whole
        v.clampScroll(L2, p);
        rows.holdDraft(v, p);
        v.emit(L2, p);
        return v.requests.items;
    }

    fn handle(v: *View, L: Layout, p: *const core.Project, ev: T.Event) void {
        // overlays (⌘K, dialogs) take keys and text first
        switch (ev) {
            .key => |e| {
                v.pal_eat_space = false;
                // D188: Esc cancels a browser drag in flight (nothing lands, no new track)
                if (e.key == .escape and v.drag == .browser_item) {
                    v.drag = .none;
                    v.pressed = .none;
                    return;
                }
                // D190: Esc leaves a guide unless its step uses Esc (then that Esc comes first)
                const guide_esc = v.guide.active and e.key == .escape and !e.mods.cmd and !e.mods.shift and !e.mods.alt and !e.mods.ctrl;
                const step_esc = guide_esc and guide_ui.stepTakesEsc(v);
                if (v.guide.active) guide_ui.observeKey(v, e.key, e.mods); // D166: a step's key chord
                // ⌘? shortcuts overlay: Esc / ⌘? close it; any other key closes it and goes on
                if (v.help.open) {
                    if (help_ui.keyDown(v, e.key, e.mods)) return;
                } else if (help_ui.isChord(e.key, e.mods)) return help_ui.open(v);
                if (history_ui.hasFocus(v) and history_ui.key(v, e.key, e.mods)) return; // the History name field
                // a focused devtools field (or the Inspector's pick mode) takes keys first
                if ((devtools.hasFocus(v) or (v.dt.picking and e.key == .escape)) and devtools.key(v, e.key, e.mods)) return;
                if (v.ctx.open) return ctx_menu.key(v, e.key); // D81
                if (v.arr.rename != null) return arrsel.renameKey(v, e.key, e.mods); // ⌘R field
                if (values.editing(v)) { // D154 H.52, D193: a value being typed; ⌘ chords still work
                    if (!e.mods.cmd) return values.editKey(v, p, e.key);
                    if (e.key == .v) return; // its text comes next
                    values.cancel(v);
                }
                if (rows.typing(v)) return rows.typeKey(v, p, e.key); // D192 a point's value
                if (live_ui.editing(v)) return live_ui.key(v, e.key); // D117 locator name
                if (@import("live_browser_ui.zig").typing(v)) return @import("live_browser_ui.zig").keyDown(v, e.key); // D117 browser search
                if ((e.key == .delete or e.key == .backspace) and !e.mods.cmd and live_ui.deleteSelected(v, p)) return; // D117 selected locator
                if (v.rack_rename != null) return @import("inst_ui.zig").renameKey(v, e.key, e.mods); // pad rename
                if (v.station.ren != null) return station.renameKey(v, e.key, e.mods); // D195 a saved arrangement
                if (!e.mods.cmd and @import("station_curve.zig").keyDown(v, e.key)) return; // D194 a point of a drawn LFO
                // D80: Shift+Space opens the palette (⌘K too); inside it Shift+Space types a space
                if (v.paletteChord(e.key, e.mods) and !(v.pal.open and e.key == .space)) {
                    const was = v.pal.open;
                    palette.toggle(v);
                    v.pal_eat_space = !was and e.key == .space;
                    return;
                }
                if (v.pal.open) return palette.key(v, p, e.key, e.mods);
                if (v.dialog != .none) return presence.dialogKey(v, e.key, e.mods);
                if (guide_esc and guide_ui.escape(v, step_esc)) return;
                if (e.key == .escape and v.follow != null) { // Esc stops "follow" first
                    v.follow = null;
                    return;
                }
            },
            .text => |e| {
                if (v.pal_eat_space) {
                    v.pal_eat_space = false;
                    if (std.mem.eql(u8, e.text, " ")) return;
                }
                if (v.pal.open) return palette.text(v, e.text);
                if (v.arr.rename != null) return arrsel.renameText(v, e.text);
                if (values.textInput(v, p, e.text)) return; // D193: typing or pasting a value
                if (rows.typing(v)) return rows.typeText(v, e.text);
                if (live_ui.editing(v)) return live_ui.text(v, e.text);
                if (@import("live_browser_ui.zig").typing(v)) return @import("live_browser_ui.zig").text(v, e.text);
                if (v.rack_rename != null) return @import("inst_ui.zig").renameText(v, e.text);
                if (v.station.ren != null) return station.renameText(v, e.text);
                if (v.dialog == .collab and !v.presence.sharing) return presence.joinText(v, e.text);
                if (v.dialog == .chat) return collab_ui.text(v, e.text);
                if (devtools.hasFocus(v)) return devtools.text(v, e.text);
                if (history_ui.hasFocus(v)) return history_ui.text(v, e.text);
                return;
            },
            else => {},
        }
        switch (ev) {
            .text => {},
            .pointer_down => |e0| {
                values.commit(v, p); // a click anywhere takes what was typed into a value
                if (e0.clicks <= 1) v.val.press_key = 0;
                // macOS: Control-click is a right-click (Live too)
                var e = e0;
                if (e.button == .left and e.mods.ctrl and !e.mods.cmd) {
                    e.button = .right;
                    e.mods.ctrl = false;
                }
                v.right_down = e.button == .right;
                v.pointer = .{ e.x, e.y };
                v.held = e0.mods;
                if (guide_ui.observeDown(v, p, e.x, e.y)) return; // D166: the guide card's buttons
                if (v.help.open) return help_ui.close(v); // the click that closes it does nothing else
                if (v.ctx.open) { // D81: the open menu takes the pointer
                    ctx_menu.pointerDown(v, e.x, e.y, e.button == .right);
                    return;
                }
                v.pressed = v.hitTest(e.x, e.y);
                v.focus_visible = false;
                if (v.follow != null and v.dialog == .none and collab_ui.endsFollow(v.pressed)) v.follow = null;
                if (e.button == .left and devtools.pickClick(v, v.pressed)) return; // Inspector: pin, nothing else
                switch (v.pressed) {
                    .dt_field, .dt_btn, .dt_token, .dt_hit => {},
                    else => v.dt.focus = .none,
                }
                v.pointerDown(L, p, e.x, e.y, e.mods, e.clicks);
            },
            .pointer_move => |e| {
                v.pointer = .{ e.x, e.y };
                v.held = e.mods;
                if (v.ctx.open) {
                    ctx_menu.pointerMove(v, e.x, e.y);
                    states.setHover(v, v.hitTest(e.x, e.y));
                    return;
                }
                if (v.drag == .none) states.setHover(v, v.hitTest(e.x, e.y));
                if (v.pal.open) palette.hover(v, L, e.x, e.y);
                if (v.dialog == .layout_look) @import("layout_look_ui.zig").pointerMove(v, e.x, e.y);
                v.pointerDrag(L, p, e.x, e.y, e.mods);
            },
            .pointer_up => |e| {
                if (v.ctx.open or v.ctx.pressed) {
                    if (v.ctx.open) ctx_menu.pointerUp(v, e.x, e.y);
                    v.ctx.pressed = false;
                    v.drag = .none;
                    v.pressed = .none;
                    return;
                }
                v.pointerDrag(L, p, e.x, e.y, e.mods);
                v.pointerUp(L, p, e.x, e.y, e.mods);
                if (v.drag != .none) v.drag_serial +%= 1;
                v.drag = .none;
                v.pressed = .none;
            },
            .scroll => |e| {
                if (v.dialog == .none) v.follow = null; // own navigation ends "follow"
                v.scrolled(L, p, e.x, e.y, e.dx, e.dy, e.mods);
            },
            .magnify => |e| if (!v.pal.open and v.dialog != .collab) {
                v.follow = null;
                zoom.magnify(v, v.layout(), e.x, e.y, e.amount);
            },
            .key => |e| {
                v.held = e.mods;
                if (@import("inst_ui.zig").keyMidi(v, p, e.key, e.mods, e.repeat)) return;
                if (!values.keyDown(v, p, e.key, e.mods)) v.keyDown(p, e.key, e.mods);
            },
            .key_up => |e| @import("inst_ui.zig").keyMidiUp(v, e.key),
            .file_drop => |e| {
                if (@import("patlib_ui.zig").dropFiles(v, e.x, e.y, e.paths)) return; // D94: .zon onto the pattern list
                // native instruments: onto a drum pad / a sampler's zone map = its samples
                if (@import("inst_ui.zig").dropTarget(v.hitTest(e.x, e.y))) |dt| {
                    v.req(.{ .inst_sample = .{ .device = dt.dev, .pad = dt.pad, .note = dt.note, .start = if (dt.fill) @import("inst_ui.zig").bankStart(v.rack_bank) else null, .paths = e.paths } });
                    return;
                }
                const ti = v.trackAtY(L, p, e.y);
                const at = if (e.x >= L.lanes.x) @max(0, v.snap(v.xToTick(L, e.x), .{})) else 0;
                v.req(.{ .import = .{ .paths = e.paths, .track = if (ti) |i| p.tracks.items[i].id else null, .at = at } });
            },
        }
    }

    fn pointerDown(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods, clicks: u8) void {
        arrsel.focusAt(v, x, y); // Live: a click focuses its panel, its selection stays
        const target = v.hitTest(x, y);
        v.drag = .none;
        // D193: the second click of a double-click puts any value back to its initial one
        if (clicks >= 2 and !v.right_down and v.dialog == .none and !v.pal.open and values.doubleClick(v, p, target)) return;
        if (!v.right_down and values.labelDown(v, p, target)) return;
        // D167: a value control drawn as a glyph (too narrow for its value) drags fine / coarse
        v.glyph_drag = false;
        if (states.kind(target) == .value) if (v.findNode(target)) |n| {
            v.glyph_drag = wg.collapsed(n.rect);
        };
        // D81: right-click on an empty part of a panel opens its context menu
        if (v.right_down and !mods.ctrl) switch (target) {
            // Right-clicking the unified Layout & Look button opens the quick .layouts dropdown
            .layouts_button => {
                if (v.ctx.open and v.ctx.panel == .layouts) {
                    ctx_menu.close(v);
                } else {
                    av.openWorkspaceMenu(v);
                    v.ctx.pressed = true;
                    v.ctx.x0 = x;
                    v.ctx.y0 = y;
                }
                return;
            },
            // D117 browser: a Place's menu (Remove from Sidebar)
            .live_br => |h| if (@import("live_browser_ui.zig").rightClick(v, h)) {
                v.ctx.pressed = true;
                return;
            },
            // Live workflow: right-click on a clip opens its menu (rename, colour, split …)
            .clip, .midi_clip, .clip_l, .clip_r, .midi_clip_l, .midi_clip_r, .fade_in, .fade_out => |id| {
                // inside a time selection: Live's selection menu (with this clip under Clip ▸)
                if (core.project.findAnyClip(p, id)) |any| {
                    const ti = switch (any) {
                        .audio => |l| l.track,
                        .midi => |l| l.track,
                    };
                    if (!v.arr.from_clip and arrsel.inSelection(v, p, p.tracks.items[ti].id, x)) {
                        ctx_menu.open(v, .selection, @import("area_tree.zig").nil, x, y);
                        ctx_menu.addClipSub(v, id);
                        v.ctx.pressed = true;
                        return;
                    }
                }
                ctx_menu.openClip(v, id, x, y);
                v.ctx.pressed = true;
                return;
            },
            // Session: a slot with a clip opens that clip's menu (Live)
            .sess_slot, .sess_launch => |k| {
                const u = session_ui.unpack(k);
                if (u.track < p.tracks.items.len and u.scene < p.scenes.items.len) {
                    const cid = core.project.session.slotClipId(p, u.track, p.scenes.items[u.scene].id);
                    if (cid != core.project.none) {
                        ctx_menu.openClip(v, cid, x, y);
                        v.ctx.pressed = true;
                        return;
                    }
                }
            },
            // the Clip View's sample editor: Warp From Here, transients … (clip_view_ui)
            .cv => |h| if (clip_view.contextMenu(v, p, h, x, y)) {
                v.ctx.pressed = true;
                return;
            },
            // the detail view's clip bar / piano roll toolbar: the shown clip's menu
            .clip_warp, .clip_warp_mode, .clip_transpose, .clip_beats, .clip_gain_step, .clip_loop, .clip_loop_step => {
                const cid = v.sel_clip orelse v.pr.clip orelse core.project.none;
                if (cid != core.project.none) {
                    ctx_menu.openClip(v, cid, x, y);
                    v.ctx.pressed = true;
                    return;
                }
            },
            // Sampler Rack: a pad's menu (rename, clear, duplicate, reverse, choke group)
            .inst_pad => |ip| {
                if (@import("inst_ui.zig").padIdAt(p, ip.dev, ip.index)) |pid| {
                    v.inst_pad_sel = pid;
                    ctx_menu.openPad(v, pid, x, y);
                    v.ctx.pressed = true;
                    return;
                }
            },
            // an empty lane: Live's selection menu. Outside the selection the click first
            // moves the insert marker there; inside it the selection stays.
            .lane => |tid| if (x >= L.lanes.x and v.trackAtY(L, p, y) != null and p.tracks.items[v.trackAtY(L, p, y).?].id == tid) {
                if (!arrsel.inSelection(v, p, tid, x)) arrsel.markAt(v, L, tid, x);
                ctx_menu.open(v, .selection, @import("area_tree.zig").nil, x, y);
                v.ctx.pressed = true;
                return;
            },
            // a track header: the tracks menu for that track (add tracks, track colour)
            .track_header => |id| {
                v.sel_track = id;
                ctx_menu.open(v, .headers, @import("area_tree.zig").nil, x, y);
                v.ctx.pressed = true;
                return;
            },
            // anything drawn over a clip (gain line, clip lanes, a loop seam, badges): the clip
            else => if (L.lanes.contains(x, y)) if (clipUnder(v, x, y)) |cid| {
                ctx_menu.openClip(v, cid, x, y);
                v.ctx.pressed = true;
                return;
            },
        };
        if (v.right_down and !mods.ctrl and ctx_menu.openAt(v, target, x, y, true)) return;
        if (av.pointerDown(v, target, x, y, mods, clicks, v.right_down)) return;
        if (target != .station) v.station.curve_pt = null; // its keys are for what was clicked last
        if (rows.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // D192
        if (fx_layer.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // D201
        if (!v.right_down and clicks < 2 and stretch_ui.pointerDown(v, L, p, target, x, mods)) return; // D118
        if (edit_ui.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // R20
        if (autoedit.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // D31
        if (editors.mixPointerDown(v, p, target, y)) return;
        switch (target) {
            .step_cell, .pattern_row, .step_act, .step_row => return pattern_ui.pointerDown(v, p, target, x, y, clicks), // R19, D93
            .pattern_preset, .pat_play, .pat_ctl => return @import("patlib_ui.zig").pointerDown(v, p, target, x, y, clicks), // D94
            else => {},
        }
        if (session_ui.pointerDown(v, p, target, x, y, mods, clicks)) return; // D75
        if (!v.right_down and clip_view.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // Clip View
        if (!v.right_down and clip_view_midi.pointerDown(v, L, p, target, x, y, mods)) return; // MIDI Clip View
        if (!v.right_down and warp_ui.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // warp markers
        // D111: double-click a track name to rename it (⌘R too, D115)
        if (!v.right_down and clicks >= 2) switch (target) {
            .track_header => |id| if (arrsel.renameTrack(v, p, id)) return,
            else => {},
        };
        if (!v.right_down and trackorg.pointerDown(v, p, target, x, y, mods, clicks)) return; // D121
        switch (target) { // D117 Live layout controls
            .live => |h| {
                if (!v.right_down) live_ui.pointerDown(v, L, p, h, x, y, mods, clicks);
                return;
            },
            .live_br => |h| {
                if (!v.right_down) @import("live_browser_ui.zig").pointerDown(v, h);
                return;
            },
            else => {
                if (v.lv.loc_sel != 0) v.lv.loc_sel = 0;
                if (v.lv.loc_edit != null) live_ui.pointerDown(v, L, p, .{ .kind = .loc_row }, x, y, mods, 1);
            },
        }
        if (!v.right_down and live_hdr.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // Live headers
        if (!v.right_down and arrsel.pointerDown(v, L, p, target, x, y, mods, clicks)) return; // Live selection
        switch (target) {
            else => {},
        }
        if (automation.intercept(v, L, p, target, x, y, mods)) return;
        if (takes.intercept(v, L, p, target, x, mods)) return;
        if (piano.intercept(v, L, p, target, x, y, mods, clicks)) return;
        if (mixer.pointerDown(v, L, p, target, x, y, clicks)) return;
        if (areas.pointerDown(v, L, p, target, x, y, clicks)) {
            if (v.drag == .track_resize) v.drag.track_resize.all = mods.alt and live_hdr.on(v); // Live: ⌥-drag sizes every track
            return;
        }
        switch (target) {
            .play => v.req(.{ .transport = .play }),
            .stop => v.req(.{ .transport = .stop }),
            .record => v.req(.{ .transport = .record }),
            .loop_toggle => v.req(.{ .transport = .toggle_loop }),
            .punch_in_toggle => v.req(.{ .transport = .{ .punch_in = null } }),
            .punch_out_toggle => v.req(.{ .transport = .{ .punch_out = null } }),
            .tap_tempo => v.req(.{ .transport = .tap_tempo }),
            .capture_midi => v.req(.{ .transport = .{ .capture_midi = v.captureTarget(p) } }),
            .tempo => v.drag = .{ .tempo = .{ .x0 = x, .y0 = y, .bpm0 = p.tempo_bpm, .last = p.tempo_bpm } },
            .ruler => zoom.rulerDown(v, L, p, x, y, clicks), // click locates on release, drag zooms
            .pr_ruler => zoom.prRulerDown(v, L, p, x, y, clicks),
            .position => {},
            .loop_body => v.drag = .{ .loop = .{ .part = .body, .x0 = x, .s0 = v.status.loop_start, .e0 = v.status.loop_end } },
            .loop_l => v.drag = .{ .loop = .{ .part = .l, .x0 = x, .s0 = v.status.loop_start, .e0 = v.status.loop_end } },
            .loop_r => v.drag = .{ .loop = .{ .part = .r, .x0 = x, .s0 = v.status.loop_start, .e0 = v.status.loop_end } },
            .add_track => v.addAudioTrack(p),
            .main_meter => main_meter.reset(v),
            .track_header, .lane, .track_meter => |id| {
                v.sel_track = id;
                v.sel_clip = null;
            },
            .mute => |id| if (p.trackIndex(id)) |i| v.edit(.{ .set_track_mute = .{ .track = id, .on = !v.pendingBool(.set_track_mute, id, p.tracks.items[i].mute) } }, 0),
            .solo => |id| if (p.trackIndex(id)) |i| arrsel.exclusive(v, p, .solo, id, !v.pendingBool(.set_track_solo, id, p.tracks.items[i].solo), mods),
            .arm => |id| if (p.trackIndex(id)) |i| arrsel.exclusive(v, p, .arm, id, !v.pendingBool(.set_track_arm, id, p.tracks.items[i].arm), mods),
            .gain => |id| if (p.trackIndex(id)) |i| {
                v.sel_track = id;
                {
                    const r = headerPartsFor(v, L, v.trackRow(L, i), p.tracks.items[i].role).gain;
                    v.drag = .{ .gain = .{ .track = id, .x0 = x, .y0 = y, .db0 = @max(gain_min, p.tracks.items[i].gain_db), .w = if (L.hdr_right) 132 else @max(r.w, 80) } }; // D167 floor: a glyph keeps the normal speed; D117 number fields drag slower
                    v.gestureBegin(.{ .owner = id, .param = core.project.params.track_gain }, pui.fromReal(.gain_db, p.tracks.items[i].gain_db));
                }
            },
            .pan => |id| if (p.trackIndex(id)) |i| {
                v.sel_track = id;
                {
                    const r = headerPartsFor(v, L, v.trackRow(L, i), p.tracks.items[i].role).pan;
                    v.drag = .{ .pan = .{ .track = id, .x0 = x, .y0 = y, .p0 = p.tracks.items[i].pan, .w = if (L.hdr_right) 100 else @max(r.w, 80) } };
                    v.gestureBegin(.{ .owner = id, .param = core.project.params.track_pan }, pui.fromReal(.pan, p.tracks.items[i].pan));
                }
            },
            .width => |id| if (p.trackIndex(id)) |i| { // D155: drag like Pan, double-click = 100 % (D193)
                v.sel_track = id;
                {
                    const r = headerPartsFor(v, L, v.trackRow(L, i), p.tracks.items[i].role).width;
                    v.drag = .{ .width = .{ .track = id, .x0 = x, .y0 = y, .w0 = p.tracks.items[i].width, .w = if (L.hdr_right) 100 else @max(20, r.w) } };
                    v.gestureBegin(.{ .owner = id, .param = core.project.params.track_width }, pui.fromReal(.width, p.tracks.items[i].width));
                }
            },
            .clip => |id| if (p.findClip(id)) |loc| {
                const t = &p.tracks.items[loc.track];
                const c = t.clips.items[loc.clip];
                v.sel_clip = id;
                v.sel_track = t.id;
                // Live: double-clicking a clip opens it in the Clip View (a warped waveform's
                // double-click adds a warp marker instead: warp_ui, above)
                if (clicks >= 2 and !v.right_down) return clip_view.open(v, p, id);
                v.drag = .{ .clip_move = .{ .clip = id, .x0 = x, .start0 = c.start, .track0 = t.id, .last_start = c.start, .last_track = t.id } };
            },
            .clip_l => |id| if (p.findClip(id)) |loc| {
                const c = p.tracks.items[loc.track].clips.items[loc.clip];
                v.sel_clip = id;
                v.sel_track = p.tracks.items[loc.track].id;
                const sr = if (p.findMedia(c.media)) |m| m.sample_rate else p.sample_rate;
                v.drag = .{ .trim_l = .{ .clip = id, .x0 = x, .start0 = c.start, .len0 = c.length, .off0 = c.offset, .sr = sr, .last = c.start } };
            },
            .clip_r => |id| if (p.findClip(id)) |loc| {
                const c = p.tracks.items[loc.track].clips.items[loc.clip];
                v.sel_clip = id;
                v.sel_track = p.tracks.items[loc.track].id;
                var max_len: Tick = std.math.maxInt(Tick) / 4;
                if (!c.loop.active()) if (p.findMedia(c.media)) |m| { // a looped clip repeats: no limit
                    const remain: f64 = @floatFromInt(m.frames -| c.offset);
                    max_len = core.time.sampleToTick(remain, p.tempo_bpm, m.sample_rate);
                };
                v.drag = .{ .trim_r = .{ .clip = id, .x0 = x, .start0 = c.start, .len0 = c.length, .max_len = max_len, .last = c.length } };
            },
            .add_eq => |track| v.edit(.{ .add_device = .{ .track = track, .kind = .eq } }, 0),
            .eq_bypass => |dev| if (p.findDevice(dev)) |loc| {
                const d = p.tracks.items[loc.track].devices.items[loc.device];
                v.edit(.{ .set_device_bypass = .{ .device = dev, .on = !v.pendingBool(.set_device_bypass, dev, d.bypass) } }, 0);
            },
            .eq_band_toggle => |b| if (p.findDevice(b.dev)) |loc| {
                // legacy toggle (MCP, tests): switch a band slot on/off
                const d = p.tracks.items[loc.track].devices.items[loc.device];
                v.sel_band = b.band;
                const cur = v.pendingBand(b.dev, b.band, d.eq[b.band]);
                var val = if (cur.on) cur else enableBand(cur, b.band);
                if (cur.on) val.on = false;
                v.edit(.{ .set_eq_band = .{ .device = b.dev, .band = b.band, .value = val } }, 0);
                if (eq.state(v, b.dev)) |st| st.sel = if (val.on) b.band else null;
            },
            .eq_band, .eq_curve, .eq_ctl, .eq_cfg, .eq_menu => _ = eq.pointerDown(v, L, p, target, x, y, mods, clicks, v.right_down),
            .arrangement => {
                v.sel_clip = null;
            },
            .fade_in, .fade_out => |id| if (p.findClip(id)) |loc| {
                const c = p.tracks.items[loc.track].clips.items[loc.clip];
                v.sel_clip = id;
                const out = target == .fade_out;
                if (clicks >= 2) {
                    const next: core.project.FadeShape = @enumFromInt((@as(u8, @intFromEnum(c.fade_shape)) + 1) % 3);
                    v.edit(.{ .set_clip_fades = .{ .clip = id, .fade_in = c.fade_in, .fade_out = c.fade_out, .shape = next } }, 0);
                } else v.drag = .{ .fade = .{ .clip = id, .out = out, .x0 = x, .f0 = if (out) c.fade_out else c.fade_in, .other = if (out) c.fade_in else c.fade_out, .len = c.length, .shape = c.fade_shape } };
            },
            .shape_area, .shape_point, .shape_select, .shape_toggle, .shape_chip_target, .shape_chip_rate, .shape_depth, .shape_phase, .shaper_param, .shaper_add, .shaper_add_kind, .shaper_module_remove, .shaper_preset_menu, .shaper_preset_cat, .shaper_preset, .shaper_input => shaper.pointerDown(v, L, p, target, x, y, mods, clicks),
            .auto_toggle, .auto_record, .add_mod, .mod_card, .mod_on, .mod_remove, .mod_handle, .mod_macro, .mod_source, .auto_lane, .auto_lane_on, .auto_lane_remove, .auto_point => automation.pointerDown(v, L, p, target, x, y, mods, clicks),
            .device_tab, .add_shaper, .plugin_sandbox, .plugin_editor, .plugin_param, .panel_param, .panel_xy, .save_panel, .editor_area, .clip_warp, .clip_warp_mode, .clip_transpose, .clip_beats, .clip_gain_step, .clip_loop, .clip_loop_step => {
                // D109: in the glass looks a switch acts on release, so it can be dragged
                if (!v.right_down and @import("glass_switch.zig").enabled(&v.tok)) if (devices.switchValue(p, target)) |on| if (v.findNode(target)) |n| {
                    v.drag = .{ .gswitch = .start(target, on, x, n.rect, v.anim.t) };
                    return;
                };
                devices.pointerDown(v, L, p, target, x, y, clicks);
            },
            .fx_param, .fx_key, .loud_apply => fxui.pointerDown(v, p, target, x, y),
            .inst_pad, .pad_param, .inst_orb, .inst_zones, .rack_cell, .rack_bank, .rack_pick, .rack_keys, .rack_choke, .rack_wave => @import("inst_ui.zig").pointerDown(v, p, target, x, y, mods),
            .rv_knob, .rv_set, .rv_handle => reverb.pointerDown(v, p, target, x, y, clicks),
            .tune_btn, .tune_note, .tune_grid => tune_ui.pointerDown(v, p, target, x, y, mods, clicks),
            .overlay_backdrop, .palette, .palette_field, .palette_item, .palette_chip, .palette_orb => palette.pointerDown(v, target, x, y),
            .help_button => guide_ui.pressButton(v), // D166
            .file_button => @import("file_menu_ui.zig").press(v), // D177 J2
            .edit_button => @import("edit_menu_ui.zig").press(v), // D177 J2: Edit
            .track_button => topbar_nav.pressTrack(v), // D202: Track
            .view_button => topbar_nav.pressView(v), // D202: View
            .preset_tab => |k| topbar_nav.pressPreset(v, k), // D202: 1-click preset button
            .preset_more => topbar_nav.pressMore(v), // D202: workspace overflow
            .guide_btn => |k| guide_ui.button(v, k),
            .guide_card => {},
            .collab_button, .settings_button, .update_button, .layouts_button, .dialog, .dialog_field, .dialog_copy, .dialog_start, .dialog_stop, .dialog_join, .dialog_close => presence.pointerDown(v, target),
            .dt_field, .dt_btn, .dt_token, .dt_hit => devtools.pointerDown(v, target),
            .hist_node, .hist_seg, .hist_branch, .hist_link, .hist_btn, .hist_canvas, .hist_conf => history_ui.pointerDown(v, target, x, y, clicks, mods),
            .helix_btn, .helix_canvas => helix_ui.pointerDown(v, target, x, y),
            .audio_tone, .audio_menu => @import("audio_prefs_ui.zig").pointerDown(v, target),
            .render_ctl => @import("render_ui.zig").pointerDown(v, target),
            .ll => @import("layout_look_ui.zig").pointerDown(v, target, x, y, clicks),
            .recovery_ctl => @import("recovery_ui.zig").pointerDown(v, target),
            .dropout => |c| @import("dropout_ui.zig").pointerDown(v, c),
            .missing_ctl => @import("missing_ui.zig").pointerDown(v, target),
            .peer, .chat_button, .chat_tab, .chat_send, .chat_field, .notes_field, .notes_save, .link_chip, .follow_chip => collab_ui.pointerDown(v, target),
            .midi_clip, .midi_clip_l, .midi_clip_r, .add_midi_track, .area_editor, .pr_tool, .pr_root, .pr_mode, .pr_chord, .pr_ghosts, .pr_others, .piano_grid, .piano_keys, .piano_note, .piano_note_r, .piano_vel, .piano_vel_lane, .pr_fold, .pr_act, .pr_curve_pt, .pr_cc_pt => piano.pointerDown(v, L, p, target, x, y, mods, clicks),
            else => {},
        }
    }

    /// D152: a clip dropped onto another wins, as in Live: the part of the other clip it covers
    /// goes and the uncovered sides stay as separate clips (nothing comes back when it is moved
    /// away again; only Undo does). Folded into the drag's own undo step (`key`).
    /// `below`: released on the empty space below the last track: onto a new track of its kind
    /// (draft B.16, as in Live).
    fn settleDrop(v: *View, clip: Id, track0: Id, start0: Tick, track: Id, start: Tick, below: bool, key: u64) void {
        if (track == track0 and start == start0 and !below) return; // a click, or dropped where it was
        const ba = v.batch.allocator();
        const ids = ba.dupe(Id, &.{clip}) catch return;
        const trs = ba.dupe(Id, &.{track}) catch return;
        v.req(.{ .arrange = .{ .op = .move, .clips = ids, .tracks = trs, .delta = 0, .group = key, .new_tracks = below } });
    }

    /// `y` is on the lanes but below the last track (the empty space where Live drops material
    /// onto a new track), not on the docked Main row.
    pub fn belowTracks(v: *const View, L: Layout, p: *const core.Project, y: f32) bool {
        if (!L.arr.contains(L.lanes.x + 1, y) or y >= L.arr.y + L.arr.h - live_hdr.reserve(v, L)) return false;
        if (v.trackAtY(L, p, y) != null) return false;
        return y - L.arr.y + v.scroll_y >= v.rowTop(L, p.tracks.items.len);
    }

    fn pointerUp(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
        @import("layout_look_ui.zig").pointerUp(v, x, y); // D191: a panel dragged in the map
        @import("inst_ui.zig").pointerUp(v, p, mods); // drum pad audition note-off, pad swap
        if (v.gest) |g| {
            v.req(.{ .param_gesture = .{ .addr = g.addr, .value = g.last, .gesture = .end } });
            v.gest = null;
        }
        switch (v.drag) {
            .mod_route => automation.pointerUp(v, p, x, y),
            .gswitch => |d| devices.setSwitch(v, p, d.target, d.release()),
            .tune_draw => tune_ui.pointerUp(v, x, y),
            .plugin_param => |d| v.req(.{ .plugin_param = .{ .device = d.dev, .param = d.param, .value = d.last, .gesture = .end } }),
            .panel_xy => |d| {
                v.req(.{ .plugin_param = .{ .device = d.dev, .param = d.px, .value = d.last[0], .gesture = .end } });
                v.req(.{ .plugin_param = .{ .device = d.dev, .param = d.py, .value = d.last[1], .gesture = .end } });
            },
            .palette_item => |d| palette.release(v, L, p, d.idx, d.dragging, x, y),
            .palette_orb => |d| if (d.pick) |i| palette.run(v, i),
            .pr_box, .pr_dup, .midi_create => piano.pointerUp(v, L, p),
            .comp => takes.pointerUp(v),
            .row => rows.pointerUp(v, L, p, x, mods),
            .ruler_zoom => zoom.rulerUp(v, L, mods),
            .divider => areas.pointerUp(v),
            .area_corner, .float_move, .area_split, .area_tear => av.pointerUp(v, x, y),
            .browser_item => editors.pointerUp(v, L, p, x, y),
            .pattern_drag => pattern_ui.pointerUp(v, L, p, x, y),
            .patlib_drag => @import("patlib_ui.zig").pointerUp(v, L, p, x, y),
            .sess_clip => session_ui.pointerUp(v, p, x, y, mods),
            .clip_list_drag => edit_ui.pointerUp(v, L, p, x, y),
            // D154 H.52: a click on a volume / pan field without a drag starts typing a value
            .gain => |d| if (@abs(x - d.x0) + @abs(y - d.y0) < 3) {
                _ = values.begin(v, p, .{ .gain = d.track });
            },
            .pan => |d| if (@abs(x - d.x0) + @abs(y - d.y0) < 3) {
                _ = values.begin(v, p, .{ .pan = d.track });
            },
            // R20 Shuffle: trims move the later clips, moves butt against a neighbour
            .trim_r => |d| edit_ui.rippleTrim(v, p, d.clip, d.start0 + d.len0, d.start0 + d.last),
            .clip_move => |d| {
                const key = v.dragKey(4, d.clip);
                edit_ui.butt(v, p, d.clip, d.last_track, d.last_start, key);
                // D31: the clip's automation follows it on its own track (unless locked)
                if (d.last_track == d.track0) if (p.findClip(d.clip)) |l| {
                    autoedit.followClip(v, p, d.track0, d.start0, p.tracks.items[l.track].clips.items[l.clip].length, d.last_start - d.start0, key);
                };
                settleDrop(v, d.clip, d.track0, d.start0, d.last_track, d.last_start, d.below, key);
            },
            .midi_move => |d| settleDrop(v, d.clip, d.track0, d.start0, d.last_track, d.last_start, d.below, v.dragKey(50, d.clip)),
            .ae_draw, .ae_box => autoedit.pointerUp(v, L, p, mods),
            .tsel => arrsel.up(v),
            .stretch => stretch_ui.pointerUp(v),
            .sel_drag => seldrag.up(v, L, p, x, y, mods),
            .track_move => trackorg.pointerUp(v, p),
            .clip_gain_bar => live_hdr.gainUp(v, p),
            .orb_morph => aero.pointerUp(v),
            .lab_drag => lab.pointerUp(v),
            .station_drag => station.pointerUp(v, x, y),
            .magic_route => magic.pointerUp(v, x, y),
            .live => live_ui.pointerUp(v),
            .fx => fx_layer.pointerUp(v),
            else => {},
        }
        piano.releaseAudition(v);
        eq.pointerUp(v);
    }

    fn enableBand(b: core.EqBand, i: u8) core.EqBand {
        var val = b;
        val.on = true;
        if (val.freq_hz == 1000 and val.gain_db == 0) val.freq_hz = default_band_hz[i]; // untouched band: spread
        if (i == 0 and b.kind == .bell and !b.on and b.freq_hz == 1000) val.kind = .low_cut;
        if (i == n_bands - 1 and b.kind == .bell and !b.on and b.freq_hz == 1000) val.kind = .high_shelf;
        return val;
    }

    fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
        switch (v.drag) {
            .none => {},
            .gswitch => |*d| d.move(x, v.anim.t),
            .comp => takes.pointerDrag(v, L, x, mods),
            .row => rows.pointerDrag(v, L, p, x, y, mods),
            .tempo => |*d| {
                const step: f64 = if (mods.shift) 0.05 else 0.5;
                const bpm = std.math.clamp(@round((d.bpm0 + @as(f64, v.valueDelta(d.x0, d.y0, x, y)) * step) * 100) / 100, 20, 999);
                if (bpm != d.last) {
                    d.last = bpm;
                    v.edit(.{ .set_tempo = .{ .bpm = bpm } }, v.dragKey(1, 0));
                }
            },
            .gain => |d| {
                const k: f32 = if (mods.shift) 0.1 else 1;
                const db = std.math.clamp(d.db0 + v.valueDelta(d.x0, d.y0, x, y) / d.w * (gain_max - gain_min) * k, gain_min, gain_max);
                v.edit(.{ .set_track_gain = .{ .track = d.track, .db = @round(db * 10) / 10 } }, v.dragKey(2, d.track));
                v.gestureChange(pui.fromReal(.gain_db, @round(db * 10) / 10));
            },
            .send => |d| mixer.dragSend(v, d, x, y, mods),
            .pan => |d| {
                const k: f32 = if (mods.shift) 0.1 else 1;
                const pan = std.math.clamp(d.p0 + v.valueDelta(d.x0, d.y0, x, y) / d.w * 2 * k, -1, 1);
                v.edit(.{ .set_track_pan = .{ .track = d.track, .pan = @round(pan * 100) / 100 } }, v.dragKey(3, d.track));
                v.gestureChange(pui.fromReal(.pan, @round(pan * 100) / 100));
            },
            .width => |d| {
                const k: f32 = if (mods.shift) 0.1 else 1;
                const w = @round(std.math.clamp(d.w0 + v.valueDelta(d.x0, d.y0, x, y) / d.w * 2 * k, 0, 2) * 100) / 100;
                v.edit(.{ .set_track_width = .{ .track = d.track, .width = w } }, v.dragKey(79, d.track));
                v.gestureChange(pui.fromReal(.width, w));
            },
            .tsel => arrsel.drag(v, L, p, x, y, mods),
            .stretch => stretch_ui.pointerDrag(v, p, x, mods),
            .sel_drag => seldrag.drag(v, L, p, x, y, mods),
            .track_move => trackorg.pointerDrag(v, L, p, x, y),
            .clip_move => |*d| {
                // ⌥ during the drag: copy instead (Live); take-lane clips keep ⌥-drag = move (takes_ui)
                if (mods.alt) if (p.findClip(d.clip)) |l| if (p.tracks.items[l.track].clips.items[l.clip].lane == core.project.none)
                    return seldrag.fromLive(v, L, p, d.clip, false, d.x0, d.start0, d.track0, d.last_start, d.last_track, v.dragKey(4, d.clip), x, y, mods);
                const start = @max(0, edit_ui.snapOn(v, d.track0, d.start0 + v.dxToTicks(x - d.x0), mods));
                const track = if (v.trackAtY(L, p, y)) |i| p.tracks.items[i].id else d.last_track;
                d.below = v.belowTracks(L, p, y); // draft B.16: dropped there = a new track
                if (start != d.last_start or track != d.last_track) {
                    d.last_start = start;
                    d.last_track = track;
                    v.edit(.{ .move_clip = .{ .clip = d.clip, .track = track, .start = start } }, v.dragKey(4, d.clip));
                }
            },
            .trim_l => |*d| {
                const end = d.start0 + d.len0;
                const off0_ticks = core.time.sampleToTick(@floatFromInt(d.off0), p.tempo_bpm, d.sr);
                const min_len = @divTrunc(tpq, 16);
                const start = std.math.clamp(edit_ui.snapClip(v, d.clip, d.start0 + v.dxToTicks(x - d.x0), mods), @max(0, d.start0 - off0_ticks), end - min_len);
                if (start != d.last) {
                    d.last = start;
                    const delta_frames = core.time.tickToSample(start - d.start0, p.tempo_bpm, d.sr);
                    var off: u64 = @intFromFloat(@max(0, @round(@as(f64, @floatFromInt(d.off0)) + delta_frames)));
                    // M4 stretch: a warped clip's new left edge reads the source through its markers
                    if (p.findClip(d.clip)) |loc| {
                        const tr = &p.tracks.items[loc.track];
                        var c0 = tr.clips.items[loc.clip];
                        c0.offset = d.off0;
                        if (warpView(p, tr, &c0)) |w| {
                            const f = core.project.warpFrameAt(w.m[0..w.n], w.tau0 + @as(f64, @floatFromInt(start - d.start0)));
                            off = @intFromFloat(@max(0, @round(f)));
                        }
                    }
                    v.edit(.{ .trim_clip = .{ .clip = d.clip, .start = start, .length = end - start, .offset = off } }, v.dragKey(5, d.clip));
                }
            },
            .trim_r => |*d| {
                const min_len = @divTrunc(tpq, 16);
                const end = edit_ui.snapClip(v, d.clip, d.start0 + d.len0 + v.dxToTicks(x - d.x0), mods);
                const len = std.math.clamp(end - d.start0, min_len, @max(min_len, d.max_len));
                if (len != d.last) {
                    d.last = len;
                    const loc = p.findClip(d.clip) orelse return;
                    const off = p.tracks.items[loc.track].clips.items[loc.clip].offset;
                    v.edit(.{ .trim_clip = .{ .clip = d.clip, .start = d.start0, .length = len, .offset = off } }, v.dragKey(6, d.clip));
                }
            },
            .loop => |d| {
                const dt = v.snap(v.dxToTicks(x - d.x0), mods);
                var s = d.s0;
                var e = d.e0;
                switch (d.part) {
                    .body => {
                        s = @max(0, d.s0 + dt);
                        e = s + (d.e0 - d.s0);
                    },
                    .l => s = std.math.clamp(d.s0 + dt, 0, d.e0 - @divTrunc(tpq, 4)),
                    .r => e = @max(d.s0 + @divTrunc(tpq, 4), d.e0 + dt),
                }
                v.req(.{ .transport = .{ .set_loop = .{ .start = s, .end = e, .coalesce = v.dragKey(61, 0) } } });
            },
            .warp_marker => warp_ui.pointerDrag(v, x, mods),
            .cv => clip_view.pointerDrag(v, p, x, y, mods),
            .cvm => clip_view_midi.pointerDrag(v, L, p, x, y, mods),
            .fade => |d| {
                const f = std.math.clamp(d.f0 + v.dxToTicks(if (d.out) d.x0 - x else x - d.x0), 0, d.len - d.other);
                const fi = if (d.out) d.other else f;
                const fo = if (d.out) f else d.other;
                v.edit(.{ .set_clip_fades = .{ .clip = d.clip, .fade_in = fi, .fade_out = fo, .shape = d.shape } }, v.dragKey(8, d.clip));
            },
            .shape_point, .shape_param, .shaper_param => shaper.pointerDrag(v, p, x, y, mods),
            .auto_point, .route_depth, .macro => automation.pointerDrag(v, L, x, y, mods),
            .mod_route => {},
            .fx_param => fxui.pointerDrag(v, p, x, y, mods.shift),
            .pad_param, .inst_orb, .rack_pad => @import("inst_ui.zig").pointerDrag(v, x, y, mods.shift),
            .rv_knob, .rv_handle => reverb.pointerDrag(v, p, x, y, mods.shift),
            .tune_note, .tune_draw => tune_ui.pointerDrag(v, p, x, y, mods.shift),
            .plugin_param => |*d| {
                const k: f32 = if (mods.shift) 0.1 else 1;
                const val = std.math.clamp(d.v0 + (x - d.x0) / d.w * k, 0, 1);
                if (val != d.last) {
                    d.last = val;
                    v.req(.{ .plugin_param = .{ .device = d.dev, .param = d.param, .value = val, .gesture = .change } });
                }
            },
            .panel_xy => |*d| {
                const nx = std.math.clamp((x - d.rect.x) / d.rect.w, 0, 1);
                const ny = std.math.clamp(1 - (y - d.rect.y) / d.rect.h, 0, 1);
                if (nx != d.last[0]) v.req(.{ .plugin_param = .{ .device = d.dev, .param = d.px, .value = nx, .gesture = .change } });
                if (ny != d.last[1]) v.req(.{ .plugin_param = .{ .device = d.dev, .param = d.py, .value = ny, .gesture = .change } });
                d.last = .{ nx, ny };
            },
            .palette_item => |*d| {
                if (@abs(x - d.x0) + @abs(y - d.y0) > 4) d.dragging = true;
            },
            .palette_orb => |*d| palette.orbDrag(v, d, x, y),
            .midi_move, .midi_trim_l, .midi_trim_r, .midi_create, .pr_move, .pr_resize, .pr_vel, .pr_box, .pr_curve, .pr_cc, .pr_place, .pr_dup => piano.pointerDrag(v, L, p, x, y, mods),
            .divider, .track_resize, .dev_resize, .rack_pan => areas.pointerDrag(v, L, p, x, y),
            .ruler_zoom => zoom.rulerDrag(v, L, x, y),
            .pr_ruler_zoom => zoom.prRulerDrag(v, L, x, y),
            .band, .eq_ctl, .eq_cfg => eq.pointerDrag(v, L, p, x, y, mods),
            .area_split, .area_corner, .area_tear, .float_move => av.pointerDrag(v, x, y),
            .pattern_drag, .step_paint => pattern_ui.pointerDrag(v, p, x, y),
            .patlib_drag => @import("patlib_ui.zig").pointerDrag(v, x, y),
            .sess_clip => session_ui.pointerDrag(v, x, y, mods),
            .clip_gain, .gain_point, .clip_list_drag => edit_ui.pointerDrag(v, L, p, x, y, mods),
            .clip_gain_bar => live_hdr.gainDrag(v, x, y, mods),
            .live => live_ui.pointerDrag(v, L, p, x, y, mods),
            .mix_fader => editors.mixDrag(v, y, mods),
            .crossfader => editors.crossfaderDrag(v, x, mods),
            .ae_draw, .ae_box, .ae_group, .ae_stretch => autoedit.pointerDrag(v, L, p, x, y, mods),
            .browser_item, .overview_seek => editors.pointerDrag(v, x, y),
            .orb_morph => aero.pointerDrag(v, x),
            .lab_drag => lab.pointerDrag(v, x, y),
            .station_drag => station.pointerDrag(v, x, y, mods.shift),
            .magic_route => magic.pointerDrag(v, x, y, mods),
            .magic_vel => magic.velDrag(v, x, y),
            .fx => fx_layer.pointerDrag(v, p, x, y, mods),
            .hist_pan => |d| history_ui.pointerDrag(v, d.x0, d.y0, d.sx0, d.sy0, x, y),
            .helix_orbit => |d| helix_ui.pointerDrag(v, d.x0, d.y0, d.yaw0, d.pitch0, x, y),
        }
    }

    fn scrolled(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) void {
        if (v.status.playing and dx != 0) v.arr.follow_hold = true; // Live: a manual scroll pauses Follow
        if (v.pal.open) return palette.scroll(v, dy);
        if (v.dialog == .layout_look) return @import("layout_look_ui.zig").scrolled(v, dy);
        if (v.ae.picker != null) return autoedit.scrollPicker(v, p, dy);
        if (v.dialog == .collab) return; // the chat panel is not modal
        if (magic.scrolled(v, x, y, dx, dy, mods)) return; // 3MAGIC: Shift+wheel = route height
        if (@import("patlib_ui.zig").scrolled(v, x, y, dy)) return; // D94 pattern list
        switch (v.hitTest(x, y)) { // R27 H3: the History timeline scrolls / zooms in time
            .hist_node, .hist_seg, .hist_canvas, .hist_branch, .hist_link => if (history_ui.wheel(v, x, dx, dy, mods)) return,
            .helix_canvas => return helix_ui.wheel(v, dy),
            else => {},
        }
        if (editors.mixerWheel(v, x, y, dx, dy, mods)) return;
        if (station.scrolled(v, x, y, dx, dy, mods)) return; // D194 the patch view pans
        if (av.scrolled(v, x, y, dy, mods)) return; // 3DAW editors: lists, ⌘+wheel = area zoom
        if (clip_view.scrolled(v, p, x, y, dx, dy, mods)) return; // the sample editor's own zoom / scroll
        if (piano.scrolled(v, L, p, x, y, dx, dy, mods)) return;
        // Q on an EQ band handle, value controls of the band panel
        switch (v.hitTest(x, y)) {
            .plugin_param => {
                if (dy > 0) v.param_scroll += 1 else if (dy < 0) v.param_scroll -|= 1;
                return;
            },
            .fx_param => |fp| return fxui.wheel(v, p, fp, dy, mods.shift),
            .pad_param => |pp| return @import("inst_ui.zig").wheel(v, p, pp, dy, mods.shift),
            .rack_choke => |pid| return @import("inst_ui.zig").wheel(v, p, pid, dy, mods.shift),
            .rv_knob, .rv_handle => {
                _ = reverb.wheel(v, p, v.hitTest(x, y), dy, mods.shift);
                return;
            },
            .tune_note => if (tune_ui.wheel(v, p, v.hitTest(x, y), dy, mods.shift)) return,
            .panel_param => |pp| if (pp.kind == .knob or pp.kind == .slider) {
                const cur = panels.paramValue(v.plugin_params, pp.dev, pp.param) orelse return;
                const nv = std.math.clamp(cur - dy * (if (mods.shift) @as(f32, 0.001) else 0.005), 0, 1);
                v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = nv, .gesture = .begin } });
                v.req(.{ .plugin_param = .{ .device = pp.dev, .param = pp.param, .value = nv, .gesture = .end } });
                return;
            },
            .eq_band, .eq_ctl => if (eq.scrolled(v, p, v.hitTest(x, y), dy, mods)) return,
            else => {},
        }
        if (areas.scrolled(v, L, p, x, y, dx, dy, mods)) return; // M5: rack scroll, track heights
        if (!L.arr.contains(x, y) and !L.ruler.contains(x, y)) return;
        if (mods.alt or mods.cmd) { // zoom around the pointer
            zoom.zoomAt(v, L, @max(x, L.lanes.x), @exp(-dy * 0.01));
            return;
        }
        if (mods.shift) { // D154 / draft H.47: Shift+wheel scrolls the timeline sideways (Live)
            v.scroll_x = @max(0, v.scroll_x + dy + dx);
            return;
        }
        v.scroll_x += dx;
        v.scroll_y += dy;
    }

    fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) void {
        // R27 H3: ⌥⌘Z / ⇧⌥⌘Z step through every state in time order (across branches); ⇧⌘H
        // shows / hides the History panel
        if (mods.cmd and mods.alt and !mods.ctrl and key == .z) return v.req(.{ .history = .{ .op = if (mods.shift) .chrono_fwd else .chrono_back } });
        if (mods.cmd and mods.shift and !mods.alt and !mods.ctrl and key == .h) return @import("settings_menu.zig").toggleHistory(v);
        if (magic.keyDown(v, key, mods)) return; // D108: R rotate, [ ] flip over a 3MAGIC area
        if (warp_ui.keyDown(v, p, key, mods)) return; // a selected warp marker: Delete
        if (clip_view.keyDown(v, p, key, mods)) return; // Clip View: transients, gain points, ⌘I
        // Native window snapping shortcuts: ⌃⌥← Left Half, ⌃⌥→ Right Half, ⌃⌥↩ Fill / Restore
        if (mods.ctrl and mods.alt and !mods.cmd and !mods.shift) switch (key) {
            .left => return v.req(.{ .window_snap = .left_half }),
            .right => return v.req(.{ .window_snap = .right_half }),
            .enter => return v.req(.{ .window_snap = .fill_toggle }),
            else => {},
        };
        // ⌘S save (asks where while Untitled), ⇧⌘S save as, ⌘O open: the file dialogs
        if (mods.cmd and !mods.alt and !mods.ctrl) switch (key) {
            .s => return v.req(.{ .file_action = if (mods.shift) .save_as else .save }),
            .n => if (!mods.shift) return v.req(.{ .file_action = .new }), // D177 J2: Live's New Live Set
            .o => if (!mods.shift) return v.req(.{ .file_action = .open }),
            .f => if (!mods.shift and live_br.focusSearch(v)) return, // Live: ⌘F searches the browser
            else => {},
        };
        if (rows.keyDown(v, p, key, mods)) return; // D192 the open tool row
        if (fx_layer.keyDown(v, p, key, mods)) return; // D201 selected Effect Region keys
        if (av.keyDown(v, key, mods)) return; // workspace keymap (⌥0–⌥8, show/hide, view swaps)
        if (arrsel.browserKey(v, key, mods)) return; // the focused browser: ↑↓ highlight, ←→ folders
        if (session_ui.keyDown(v, p, key, mods)) return; // D75: ⏎ launch, ⌫ delete, ⌘D scene
        if (autoedit.keyDown(v, p, key, mods)) return; // D31: ⌘C/⌘V, Delete, B draw, S shape
        if (piano.keyDown(v, p, key, mods)) return;
        if (arrsel.keyDown(v, key, mods)) return; // Live's arrangement keys (rebindable per preset)
        if (zoom.keyDown(v, p, key, mods)) return;
        switch (key) {
            .v => if (mods.cmd) {} else if (mods.shift) {
                if (v.sel_clip) |id| if (p.findClip(id)) |loc| {
                    const c = p.tracks.items[loc.track].clips.items[loc.clip];
                    v.edit(.{ .set_view_mode = .{ .target = .clip, .id = id, .mode = cycleOverride(v.pendingMode(.clip, id, c.view_mode)) } }, 0);
                };
            } else if (mods.alt) {
                if (v.sel_track) |id| if (p.trackIndex(id)) |i| {
                    v.edit(.{ .set_view_mode = .{ .target = .track, .id = id, .mode = cycleOverride(v.pendingMode(.track, id, p.tracks.items[i].view_mode)) } }, 0);
                };
            } else v.setGlobalViewMode(p, nextMode(v.currentViewMode(p))),
            .space => v.req(.{ .transport = .toggle_play }),
            .enter => if (states.focusPoint(v)) |c| { // keyboard focus: Return = click
                const L = v.layout();
                v.pointerDown(L, p, c[0], c[1], .{}, 1);
                v.pointerUp(L, p, c[0], c[1], .{});
                v.drag = .none;
            } else v.req(.{ .transport = .{ .locate = 0 } }),
            .home => v.req(.{ .transport = .{ .locate = 0 } }),
            .l => if (mods.cmd and mods.shift) shaper.addLaneForSelection(v, p) else if (mods.cmd) v.req(.{ .transport = .toggle_loop }),
            .z => if (mods.cmd) v.req(if (mods.shift) .redo else .undo),
            .t => if (mods.cmd) v.addAudioTrack(p),
            .g => _ = trackorg.groupKey(v, p, mods), // D121
            .tab => if (mods.shift and !mods.cmd) v.toggleBottom() else if (!mods.cmd) states.focusNext(v), // Shift+Tab: collapse / restore the bottom area; Tab: next control
            .delete, .backspace => {
                if (automation.deleteSelected(v, p)) {} else if (tune_ui.deleteSelected(v, p)) {} else if (v.sel_shape != null and v.sel_point != null) {
                    shaper.deleteSelectedPoint(v, p);
                } else if (v.sel_clip) |id| {
                    v.edit(.{ .remove_clip = .{ .clip = id } }, 0);
                    v.sel_clip = null;
                    if (p.findClip(id)) |loc| { // R20 Shuffle: the gap closes
                        const c = p.tracks.items[loc.track].clips.items[loc.clip];
                        edit_ui.rippleDelete(v, p, p.tracks.items[loc.track].id, c.start, c.length);
                    }
                } else if (mods.cmd) if (v.sel_track) |id| {
                    v.edit(.{ .remove_track = .{ .track = id } }, 0);
                    v.sel_track = null;
                };
            },
            .escape => {
                if (arrsel.keyPanel(v) == .browser) av.focusMain(v); // Esc leaves the browser: the keys are the timeline's again
                arrsel.clearSel(v);
                v.focus = .none;
                v.focus_visible = false;
                v.sel_clip = null;
                v.pr.sel_clip = null; // Live: Esc deselects everything in the focused view
                v.sel_band = null;
                v.sel_shape = null;
                v.sel_point = null;
            },
            else => {},
        }
    }

    /// A menu entry that does what its shortcut does (Edit ▸ Undo = ⌘Z …): the chord goes to
    /// the focused panel as a key press would, after the menu has closed.
    pub fn menuChord(v: *View, key: T.Key, mods: T.Mods) void {
        const p = v.project orelse return;
        v.keyDown(p, key, mods);
    }

    pub fn addAudioTrack(v: *View, p: *const core.Project) void {
        v.edit(.{ .add_track = .{ .name = trackName(nextTrackNumber(p)), .color = defaultTrackColor(p.tracks.items.len), .index = mixer.newTrackIndex(p) } }, 0);
    }

    /// D80: the keys that open the command palette — Shift+Space (unless the workspace binds
    /// it to something else), ⌘K (alias), and any workspace binding of `palette.open`.
    pub fn paletteChord(v: *const View, key: T.Key, mods: T.Mods) bool {
        if (key == .k and mods.cmd and !mods.alt and !mods.ctrl) return true;
        const w = av.cur(v);
        for (w.keys) |b| if (b.key == key and workspace.modsEql(b.mods, mods)) return b.action.eql("palette.open");
        return key == .space and mods.shift and !mods.cmd and !mods.alt and !mods.ctrl;
    }

    /// D166 UX review: "Track N" counts the tracks a user sees as numbered (as Live): returns and
    /// Main do not count, so the first track added to a new set is "Track 1", not "Track 2".
    fn nextTrackNumber(p: *const core.Project) usize {
        var n: usize = 1;
        for (p.tracks.items) |tr| n += @intFromBool(tr.role == .normal or tr.role == .group);
        return n;
    }

    fn trackName(n: usize) core.Name {
        var b: [24]u8 = undefined;
        return core.Name.from(std.fmt.bufPrint(&b, "Track {d}", .{n}) catch "Track");
    }

    fn defaultTrackColor(i: usize) u32 {
        const d = tk.defaults();
        const c = d.clip_colors[(i * 5) % 16];
        return (c & 0xff) << 16 | (c & 0xff00) | ((c >> 16) & 0xff);
    }

    // ------------------------------------------------------------------ drawing

    pub fn gestureBegin(v: *View, addr: core.project.ParamAddr, value: f32) void {
        v.gest = .{ .addr = addr, .last = value };
        v.req(.{ .param_gesture = .{ .addr = addr, .value = value, .gesture = .begin } });
    }
    pub fn gestureChange(v: *View, value: f32) void {
        const g = &(v.gest orelse return);
        if (g.last == value) return;
        g.last = value;
        v.req(.{ .param_gesture = .{ .addr = g.addr, .value = value, .gesture = .change } });
    }

    pub fn node(v: *View, target: Target, r: Rect, clip: Rect) void {
        v.nodes.append(v.gpa, .{ .target = target, .rect = r, .clip = clip }) catch {};
    }

    fn kitWidth(ctx: ?*const anyopaque, face: draw.Face, str: []const u8) f32 {
        const v: *const View = @ptrCast(@alignCast(ctx));
        return v.emitter(&.{}).measure(face, str);
    }
    fn kitLineH(ctx: ?*const anyopaque, face: draw.Face) f32 {
        const v: *const View = @ptrCast(@alignCast(ctx));
        return @round(v.emitter(&.{}).face_pt[@intFromEnum(face)] * 1.35);
    }

    pub fn emitter(v: *const View, out: []draw.Instance) draw.Emitter {
        return .{ .out = out, .s = v.scale, .glyphs = v.glyphs, .face_pt = .{ v.tok.font_sm, v.tok.font_xs, v.tok.font_micro, v.tok.font_xl }, .aero_bubbles = v.tok.look.aeroOn() };
    }

    fn sinkNode(ctx: *anyopaque, tag: Target, r: Rect, clip: Rect) void {
        const v: *View = @ptrCast(@alignCast(ctx));
        v.node(tag, r, clip);
    }
    fn sinkLabel(ctx: *anyopaque, tag: Target, r: Rect, clip: Rect) void {
        const v: *View = @ptrCast(@alignCast(ctx));
        v.val.labels.append(v.gpa, .{ .target = tag, .rect = r, .clip = clip }) catch {};
    }
    /// Hit nodes from kit elements go into the same table as hand-laid ones (paint order).
    pub fn kitSink(v: *View) LK.Sink {
        return .{ .ctx = v, .node = sinkNode, .label = sinkLabel };
    }

    /// Every kit element with an id, as MCP tree nodes (bounds/visibility from the same layout).
    fn writeKitTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: TreeFilter) !void {
        const k: *LK = @constCast(&v.lk);
        for (k.elems.items, 0..) |*el, i| {
            if (el.o.id == null) continue;
            try put(w, first, filter, .{
                .id = k.idString(el),
                .parent = if (k.parentId(@intCast(i)).len == 0) "app" else k.parentId(@intCast(i)),
                .role = el.o.role,
                .name = el.o.name,
                .rect = LK.rectOf(el),
                .visible = k.visible(el),
                .extra = el.o.states,
                .value = el.o.value,
                .actions = el.o.actions,
            });
        }
    }

    fn emit(v: *View, L: Layout, p: *const core.Project) void {
        // D123: the held control's box from the last frame: a slider drawn there gets the bubble
        const held_rect: ?Rect = if (v.pressed != .none) (if (v.findNode(v.pressed)) |n| n.rect else null) else null;
        const glass_knob = v.gsl.step(v.pressed, held_rect, v.anim.dt, v.anim.springs(true));
        v.nodes.clearRetainingCapacity();
        v.val.labels.clearRetainingCapacity();
        values.beginFrame(v, p);
        v.station.rec_dev = @splat(core.project.none); // drawn again below, if shown
        v.lk.reset();
        v.lk.measure.ctx = v;
        v.panels.poll(false);
        v.plot.reset();
        var e = draw.Emitter{ .out = v.instances, .s = v.scale, .glyphs = v.glyphs, .face_pt = .{ v.tok.font_sm, v.tok.font_xs, v.tok.font_micro, v.tok.font_xl }, .plot_data = &v.plot, .glass_knob = glass_knob };
        const t = &v.tok;
        const full = Rect{ .w = L.w, .h = L.h };
        av.arrive(v, p); // D160
        plooks.tick(v); // D196: the look under the pointer in the Layout & Look sheet
        e.rect(full, t.bg_app, 0, full);
        aero.emitBackdrop(v, &e, full); // D78: sky-to-sea backdrop + floaters (Alien Studio look only)
        aero.emitGlass(v, &e); // D78: glass panels under the areas
        e.aero_bubbles = v.tok.look.aeroOn(); // All-bubbles Frutiger Aero UI rects & value fields
        trackorg.beginFrame(v); // D121: mixer / Session titles register again
        av.emitAreas(v, &e, L, p); // browser, info, mixer, session … (D27)
        trackorg.emit(v, &e, L, p, false); // D121 drop line over the mixer / Session
        if (L.arr.w > 0 and L.ruler.h > 0) {
            v.node(.arrangement, L.arr, L.arr);
            const pl = plooks.beginDocked(v, &e, v.ws.arr); // D196: its own look
            defer plooks.end(v, pl);
            v.emitArrangement(&e, L, p);
            arrsel.emit(v, &e, L, p); // time selection, insert marker, multi-selection
            stretch_ui.emit(v, &e, L, p); // D118 Shift-drag stretch preview
            seldrag.emit(v, &e, L, p); // where dragged material lands (⌥: a copy)
            drop_ui.emit(v, &e, L, p); // D188: where a dragged browser sample lands
            trackorg.emit(v, &e, L, p, true); // D121 drop line / group outline
            rows.grips.emit(v, &e, L, p); // D192 the handle on the selected audio
            arrsel.emitRename(v, &e, L, p);
            edit_ui.emitGainLines(v, &e, L, p); // R20/A54 clip gain line
            autoedit.emitBox(v, &e, L);
            v.emitRuler(&e, L, p);
            if (L.hdr_right) live_ui.emitLocators(v, &e, L, p); // D117 locator row, Set ← →
            arrsel.emitMarkers(v, &e, L, p); // start / end markers (⌘F9, ⌘F12)
            collab_ui.emitArrangement(v, &e, L, p); // peers' playheads, view bands, media waits
        }
        if (L.top.h > 0) {
            const pl = plooks.beginDocked(v, &e, v.ws.bar);
            defer plooks.end(v, pl);
            v.emitTransport(&e, L, p);
        }
        if (L.panel.h > 0 and L.panel.w > 0) {
            const pl = plooks.beginDocked(v, &e, v.ws.detail);
            defer plooks.end(v, pl);
            clip_view.sync(v, p); // the Clip slot follows the selected clip (audio here, MIDI in the piano roll)
            if (clip_view.shown(v)) clip_view.emit(v, &e, L, p) else if (L.pr_embed and clip_view_midi.embedded(v)) clip_view_midi.emit(v, &e, L, p) else if (v.bottom == .piano) piano.emit(v, &e, L, p) else devices.emitPanel(v, &e, L, p);
        }
        if (L.arr.w > 0) automation.emitRings(v, &e, L, p);
        devices.syncDock(v, L, p);
        if (L.arr.w > 0) presence.emitCursors(v, &e, L, p);
        if (L.arr.w > 0 or L.panel.w > 0) areas.emit(v, &e, L, p); // dividers on top of what they border, under overlays
        av.emitChrome(v, &e, L); // area dividers, corners, focus outline, drag previews
        av.emitFloats(v, &e, L, p); // floating + detached areas (D68)
        av.emitMenu(v, &e);
        ctx_menu.emit(v, &e); // D81 panel context menu
        devtools.report.emit(v, &e); // D157 Report an issue (inline, where the menu was)
        if (v.project) |pp| autoedit.emitPicker(v, &e, pp); // D31 parameter picker
        palette.emit(v, &e, L);
        help_ui.emit(v, &e); // ⌘? shortcuts, over everything
        presence.emitDialog(v, &e, L);
        @import("dropout_ui.zig").emit(v, &e, L); // the audio keeps dropping out
        @import("audio_prefs_ui.zig").emit(v, &e, L); // R25 Settings ▸ Audio panel
        @import("render_ui.zig").emit(v, &e, L); // D111 ⌘R render dialog
        @import("layout_look_ui.zig").emit(v, &e, L); // D191 Layout & Look
        @import("recovery_ui.zig").emit(v, &e, L); // D119 crash recovery
        @import("missing_ui.zig").emit(v, &e, L); // D120 missing media
        presence.emitDwell(v, &e, L, p); // D96 dwell tooltips: any named control, pointer or focus
        collab_ui.emitChat(v, &e, L);
        guide_ui.emit(v, &e, p); // D166: the outlined control and the step card, over everything
        states.refreshHover(v); // the UI may have moved under a still pointer
        station.emitDrag(v, &e, .{ .w = L.w, .h = L.h });
        states.emit(v, &e); // hover / pressed / focus, instant (D36)
        values.emit(v, &e); // D193: the typing field and the copied / pasted / reset note
        { // Inspector: the element under the pointer while picking, outlined over everything
            var inside = false;
            for ([_][]const u8{ "devtools.inspector", "devtools.cmd", "devtools.log" }) |id| if (v.lk.byId(id, null)) |el| {
                if (LK.rectOf(el).contains(v.pointer[0], v.pointer[1])) inside = true;
            };
            devtools.updatePick(v, p, inside);
            devtools.emitOutline(v, &e, full);
        }
        v.n_instances = e.n;
    }

    fn meterColor(t: *const tk.Tokens, db: f32) tk.Rgba {
        var c = t.meter_stops[0].color;
        for (t.meter_stops) |s| if (db >= s.db) {
            c = s.color;
        };
        return c;
    }

    /// The workspace has a status bar area (the status message goes there, not the control bar).
    pub fn statusInBar(v: *const View) bool {
        var s: area_tree.Solution = .{};
        av.solve(v, &s);
        return av.statusInBar(v, &s);
    }

    /// Meter bar(s); horizontal when wider than tall. −60..+6 dB.
    pub fn meterPub(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, m: T.Meter, clip: Rect) void {
        meter(e, t, r, m, clip);
    }
    fn meter(e: *draw.Emitter, t: *const tk.Tokens, r: Rect, m: T.Meter, clip: Rect) void {
        if (t.look.control.meter == .led) {
            var db: [2]f32 = undefined;
            for (0..2) |ch| db[ch] = if (m.peak[ch] <= 1e-6) -120 else 20 * std.math.log10(m.peak[ch]);
            return skin.meterLed(e, t, r, db, 2, clip);
        }
        e.rect(r, t.surface_inset, 1, clip);
        const horiz = r.w > r.h;
        for (0..2) |ch| {
            const lin = m.peak[ch];
            const db: f32 = if (lin <= 1e-6) -120 else 20 * std.math.log10(lin);
            const u = std.math.clamp((db + 60) / 66, 0, 1);
            if (u <= 0) continue;
            const c = meterColor(t, db);
            if (horiz) {
                const hh = (r.h - 3) / 2;
                e.rect(.{ .x = r.x + 1, .y = r.y + 1 + @as(f32, @floatFromInt(ch)) * (hh + 1), .w = (r.w - 2) * u, .h = hh }, c, 0, clip);
            } else {
                const ww = (r.w - 3) / 2;
                const hgt = (r.h - 2) * u;
                e.rect(.{ .x = r.x + 1 + @as(f32, @floatFromInt(ch)) * (ww + 1), .y = r.y + r.h - 1 - hgt, .w = ww, .h = hgt }, c, 0, clip);
            }
        }
    }

    pub fn button(v: *View, e: *draw.Emitter, r: Rect, label: []const u8, on: bool, on_color: tk.Rgba, clip: Rect) void {
        const t = &v.tok;
        if (t.look.aeroOn()) return aero.gelKey(v, e, r, label, on, on_color, clip); // D78 gel keys
        if (skin.framed(t)) return skin.key(e, t, r, label, on, on_color, clip);
        wg.drawButtonChrome(e, t, r, on, on_color, clip);
        const lw = e.measure(.micro, label);
        e.text(.micro, label, r.x + (r.w - lw) / 2, r.y + r.h / 2 + 3.5, wg.buttonTextColor(t, on, on_color), clip);
    }

    /// Capture MIDI's target: the selected track when it is a MIDI track (else the core picks
    /// the armed / first MIDI track).
    pub fn captureTarget(v: *const View, p: *const core.Project) ?Id {
        const id = v.sel_track orelse return null;
        const i = p.trackIndex(id) orelse return null;
        return if (p.tracks.items[i].kind == .midi) id else null;
    }

    fn emitTransport(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
        const t = &v.tok;
        // the Live control row has controls the instrument transport lacks: a look never hides them
        if (skin.framed(t) and L.live_bar.h <= 0) return console.transport(v, e, L, p);
        const s = v.status;
        const R = transportRects(L);
        const full = Rect{ .w = L.w, .h = L.h };
        e.rect(L.top, t.surface_panel, 0, full);
        e.rect(.{ .x = L.top.x, .y = L.top.y + L.top.h - 1, .w = L.top.w, .h = 1 }, t.line_divider, 0, full);
        v.node(.transport_bar, L.top, full);
        if (L.live_bar.h > 0) return v.emitTitleRow(e, L, p); // D117
        // play / stop / record / loop
        e.rect(R.play, if (s.playing) t.state_play else t.surface_hover, t.radius_sm, full);
        e.triangle(.{ .x = R.play.x + 11, .y = R.play.y + 6, .w = 10, .h = 12 }, if (s.playing) inkOn(t, t.state_play) else t.text_primary, full);
        v.node(.play, R.play, full);
        e.rect(R.stop, t.surface_hover, t.radius_sm, full);
        e.rect(.{ .x = R.stop.x + 10, .y = R.stop.y + 7, .w = 10, .h = 10 }, t.text_primary, 1, full);
        v.node(.stop, R.stop, full);
        e.rect(R.record, if (s.recording) t.state_record else t.surface_hover, t.radius_sm, full);
        e.rect(.{ .x = R.record.x + 9, .y = R.record.y + 6, .w = 12, .h = 12 }, if (s.recording) inkOn(t, t.state_record) else t.state_record, 6, full);
        v.node(.record, R.record, full);
        if (R.loop.w > 0) {
            v.button(e, R.loop, "LOOP", s.loop_on, t.accent, full);
            v.node(.loop_toggle, R.loop, full);
        }
        if (R.tap.w > 0) {
            v.button(e, R.punch_in, "", s.punch_in, t.state_record, full);
            punchIcon(e, R.punch_in, true, if (s.punch_in) inkOn(t, t.state_record) else t.text_primary, full);
            v.node(.punch_in_toggle, R.punch_in, full);
            v.button(e, R.punch_out, "", s.punch_out, t.state_record, full);
            punchIcon(e, R.punch_out, false, if (s.punch_out) inkOn(t, t.state_record) else t.text_primary, full);
            v.node(.punch_out_toggle, R.punch_out, full);
            v.button(e, R.capture, "", false, t.accent, full);
            captureIcon(e, R.capture, t.state_record, full);
            v.node(.capture_midi, R.capture, full);
            v.button(e, R.tap, "TAP", v.pressed == .tap_tempo, t.accent, full);
            v.node(.tap_tempo, R.tap, full);
        }
        if (R.auto.w > 0) {
            v.button(e, R.auto, "AUTO", s.auto_record, t.state_record, full); // M3: automation record
            v.node(.auto_record, R.auto, full);
        }
        // position + tempo
        var buf: [48]u8 = undefined;
        const b = core.time.toBbs(s.playhead, p.beats_per_bar);
        if (R.position.w > 0) {
            e.rect(R.position, t.surface_inset, t.radius_sm, full);
            const pos = std.fmt.bufPrint(&buf, "{d:>4}. {d}. {d}", .{ @as(u64, @intCast(b.bar)), @as(u64, @intCast(b.beat)), @as(u64, @intCast(b.six)) }) catch "";
            e.text(.sm, pos, R.position.x + 10, R.position.y + 16, t.text_primary, R.position);
            v.node(.position, R.position, full);
        }
        if (R.tempo.w > 0) {
            e.rect(R.tempo, if (v.drag == .tempo) t.surface_hover else t.surface_inset, t.radius_sm, full);
            const tempo = std.fmt.bufPrint(&buf, "{d:.2} BPM", .{p.tempo_bpm}) catch "";
            e.text(.sm, tempo, R.tempo.x + 10, R.tempo.y + 16, t.text_primary, R.tempo);
            v.node(.tempo, R.tempo, full);
        }
        // view mode + cpu + master meter
        const vm = std.fmt.bufPrint(&buf, "View: {s} (V)", .{modeLabel(p.view_mode)}) catch "";
        {
            // UX audit F10: on a narrow window the label ran under Share/Join; it now stops
            // before them (and before the status message when one shows)
            const vx = R.auto.x + R.auto.w + 12;
            var end = presence.shareRect(L).x - 8;
            if (s.message.len > 0 and statusRect(L).w > 40) end = @min(end, statusRect(L).x - 8);
            if (end - vx >= 24) textFit(e, .xs_medium, vm, vx, 25, t.text_secondary, end - vx, full);
        }
        if (s.message.len > 0 and !v.statusInBar()) {
            const mr = statusRect(L);
            const col = switch (s.severity) {
                .info => t.text_secondary,
                .warn => t.state_warn,
                .err => t.state_record,
            };
            e.rect(.{ .x = mr.x, .y = mr.y + 8, .w = 6, .h = 6 }, col, 3, full);
            // cut with an ellipsis instead of mid-word at the clip (UX audit F10); the full text
            // stays in the tree (transport.status value)
            textFit(e, .xs_medium, s.message, mr.x + 12, mr.y + 15, if (s.severity == .info) t.text_primary else col, mr.w - 12, mr);
        }
        if (s.cpu > 0 and R.cpu.w > 0) {
            const cpu = std.fmt.bufPrint(&buf, "CPU {d:.0}%", .{s.cpu * 100}) catch "";
            e.text(.micro, cpu, R.cpu.x, R.cpu.y + 15, if (s.cpu > 0.8) t.state_warn else t.text_dim, full);
        }
        meter(e, t, R.meter, s.master, full);
        v.node(.master_meter, R.meter, full);
        presence.emitTransport(v, e, L);
    }

    /// D117: the title row (status, CPU, main meter, collaboration, workspace menu) and Live's
    /// control row under it.
    fn emitTitleRow(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
        const t = &v.tok;
        const s = v.status;
        const R = transportRects(L);
        const full = Rect{ .w = L.w, .h = L.h };
        if (s.message.len > 0 and !v.statusInBar()) {
            const mr = statusRect(L);
            const col = switch (s.severity) {
                .info => t.text_secondary,
                .warn => t.state_warn,
                .err => t.state_record,
            };
            e.rect(.{ .x = mr.x, .y = mr.y + 8, .w = 6, .h = 6 }, col, 3, full);
            textFit(e, .xs_medium, s.message, mr.x + 12, mr.y + 15, if (s.severity == .info) t.text_primary else col, mr.w - 12, mr);
        }
        var buf: [24]u8 = undefined;
        if (s.cpu > 0 and R.cpu.w > 0) {
            const cpu = std.fmt.bufPrint(&buf, "CPU {d:.0}%", .{s.cpu * 100}) catch "";
            e.text(.micro, cpu, R.cpu.x, R.cpu.y + 15, if (s.cpu > 0.8) t.state_warn else t.text_dim, full);
        }
        meter(e, t, R.meter, s.master, full);
        v.node(.master_meter, R.meter, full);
        presence.emitTransport(v, e, L);
        live_ui.emitBar(v, e, L, p);
    }

    fn emitRuler(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
        const t = &v.tok;
        const full = Rect{ .w = L.w, .h = L.h };
        e.rect(.{ .x = L.arr.x, .y = L.ruler.y, .w = L.arr.w, .h = L.ruler.h }, t.surface_panel, 0, full);
        e.rect(.{ .x = L.arr.x, .y = L.ruler.y + L.ruler.h - 1, .w = L.arr.w, .h = 1 }, t.line_divider, 0, full);
        v.node(.ruler, L.ruler, L.ruler);
        const bpb: Tick = p.beats_per_bar;
        const bar_ticks = tpq * bpb;
        const every: i64 = zoom.labelEvery(v.ppq, p.beats_per_bar);
        if (v.ppq >= 12) { // beat ticks while zoomed in
            var b: i64 = @divFloor(v.xToTick(L, L.lanes.x), tpq);
            while (true) : (b += 1) {
                const x = v.tickToX(L, b * tpq);
                if (x > L.ruler.x + L.ruler.w) break;
                if (@mod(b, bpb) != 0) e.rect(.{ .x = x, .y = L.ruler.y + 16, .w = 1, .h = 5 }, t.line_grid_bar, 0, L.ruler);
            }
        }
        var bar: i64 = @divFloor(v.xToTick(L, L.lanes.x), bar_ticks);
        bar -= @mod(bar, every);
        var buf: [16]u8 = undefined;
        while (true) : (bar += every) {
            const x = v.tickToX(L, bar * bar_ticks);
            if (x > L.ruler.x + L.ruler.w) break;
            e.rect(.{ .x = x, .y = L.ruler.y + 11, .w = 1, .h = 10 }, t.text_dim, 0, L.ruler);
            const s = std.fmt.bufPrint(&buf, "{d}", .{bar + 1}) catch "";
            e.text(.micro, s, x + 3, L.ruler.y + 19, t.text_secondary, L.ruler);
        }
        // loop brace (top of the ruler)
        const st = v.status;
        if (st.loop_end > st.loop_start) {
            const x0 = v.tickToX(L, st.loop_start);
            const x1 = v.tickToX(L, st.loop_end);
            const br = Rect{ .x = x0, .y = L.ruler.y + 2, .w = x1 - x0, .h = 7 };
            e.rect(br, if (st.loop_on) (if (t.loop_bar != 0) t.loop_bar else t.accent) else t.text_dim, 1, L.ruler);
            const edge = t.hit_edge;
            v.node(.loop_body, br, L.ruler);
            v.node(.loop_l, .{ .x = x0 - edge / 2, .y = br.y, .w = edge, .h = br.h }, L.ruler);
            v.node(.loop_r, .{ .x = x1 - edge / 2, .y = br.y, .w = edge, .h = br.h }, L.ruler);
        }
        const px = v.tickToX(L, st.playhead);
        e.rect(.{ .x = px - 4, .y = L.ruler.y + L.ruler.h - 7, .w = 9, .h = 6 }, t.accent, 1, L.ruler);
    }

    fn emitArrangement(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
        const t = &v.tok;
        e.rect(L.lanes, if (t.arrangement_lane != 0) t.arrangement_lane else t.surface_inset, 0, L.lanes);
        // D79 3die: giant outlined dot letters behind the lanes (decoration, fixed to the view)
        if (t.look.isDie() and t.look.die.watermark.len > 0 and t.look.die.watermark_alpha > 0) {
            const wm = t.look.die.watermark.slice();
            const die = @import("die.zig");
            const h = @min(L.lanes.h * 0.55, L.lanes.w / (@as(f32, @floatFromInt(wm.len)) * 6 / 7) * 0.8);
            const w = die.dotWidth(wm, h);
            die.dotsOutline(e, L.lanes.x + L.lanes.w - w - 24, L.lanes.y + L.lanes.h - h - 24, h, wm, tk.withAlpha(t.accent, @intFromFloat(std.math.clamp(t.look.die.watermark_alpha, 0, 1) * 255)), L.lanes);
        }
        // grid
        const grid_ticks: Tick = arrsel.gridTicks(v, p.beats_per_bar); // ⌘1/⌘2/⌘3/⌘5
        var g: i64 = @divFloor(v.xToTick(L, L.lanes.x), grid_ticks);
        const bar_ticks: Tick = tpq * @as(Tick, p.beats_per_bar);
        while (true) : (g += 1) {
            const x = v.tickToX(L, g * grid_ticks);
            if (x > L.lanes.x + L.lanes.w) break;
            const is_bar = @mod(g * grid_ticks, bar_ticks) == 0;
            e.rect(.{ .x = x, .y = L.lanes.y, .w = 1 / v.scale, .h = L.lanes.h }, if (is_bar) t.line_grid_bar else t.line_grid, 0, L.lanes);
        }
        // loop region tint
        if (v.status.loop_on and v.status.loop_end > v.status.loop_start) {
            const x0 = v.tickToX(L, v.status.loop_start);
            e.rect(.{ .x = x0, .y = L.lanes.y, .w = v.tickToX(L, v.status.loop_end) - x0, .h = L.lanes.h }, tk.withAlpha(t.accent, 14), 0, L.lanes);
        }
        const n = p.tracks.items.len;
        const first: usize = v.rowAt(L, n, v.scroll_y) orelse if (v.scroll_y <= 0) 0 else n;
        // Live layout: the scrolling tracks clip above the dock (Returns + Main at the bottom)
        const Ls = live_hdr.scrollL(v, L);
        var i = first;
        while (i < n) : (i += 1) {
            if (live_hdr.dockOff(v, i) != null) continue;
            const row = v.trackRow(L, i);
            if (row.y > Ls.lanes.y + Ls.lanes.h) break;
            v.emitRow(e, Ls, p, i, row);
        }
        presence.emitOutlines(v, e, L, p);
        // add-track row (Live: the drop area after the last track, above Returns and Main)
        const add = v.addRow(L, n);
        // D117: in the Live layout only a whole row (not one half under the dock)
        if (if (L.hdr_right) add.y + add.h <= Ls.headers.y + Ls.headers.h else add.y < Ls.headers.y + Ls.headers.h) {
            v.button(e, add, "+ Track", false, t.accent, Ls.headers);
            v.node(.add_track, add, Ls.headers);
            const am = piano.addMidiRect(add);
            v.button(e, am, "+ MIDI", false, t.accent, Ls.headers);
            v.node(.add_midi_track, am, Ls.headers);
            mixer.emitAddRow(v, e, Ls, am); // after "+ MIDI"
            fx_layer.emitAddRow(v, e, Ls, mixer.addReturnRect(am)); // after "+ Return" (when header fits)
        }
        if (v.lh.docking) {
            live_hdr.emitDockBack(v, e, L);
            const Ld = live_hdr.dockL(v, L);
            for (0..n) |k| if (live_hdr.dockOff(v, k) != null) v.emitRow(e, Ld, p, k, v.trackRow(L, k));
            if (L.hdr_right) live_ui.emitBottom(v, e, L, p); // D117 min:sec ruler, grid, zoom, H W
            live_hdr.emitSwitches(v, e, L);
        }
        e.rect(.{ .x = if (L.hdr_right) L.headers.x else L.headers.x + L.headers.w - 1, .y = L.arr.y, .w = 1, .h = L.arr.h }, t.line_divider, 0, L.arr);
        // playhead (audio-bound: never eased)
        const px = v.tickToX(L, v.status.playhead);
        e.rect(.{ .x = px, .y = L.lanes.y, .w = 1, .h = L.lanes.h - live_hdr.reserve(v, L) + live_hdr.dockH(v, L) }, if (v.status.recording) t.state_record else t.accent, 0, L.lanes);
        // scrollbar (over the scrolling part only)
        const content_h = v.rowTop(L, n) + Layout.add_row_h;
        const view_h = L.arr.h - live_hdr.reserve(v, L);
        if (content_h > view_h and view_h > 0) {
            const th = @max(24, view_h * view_h / content_h);
            const ty = L.arr.y + (view_h - th) * (v.scroll_y / (content_h - view_h));
            const sx = if (L.hdr_right) L.lanes.x + L.lanes.w - 6 else L.arr.x + L.arr.w - 6;
            e.rect(.{ .x = sx, .y = ty, .w = 4, .h = th }, tk.withAlpha(t.text_dim, 180), 2, L.arr);
        }
    }

    /// One track's lane and header. `L` carries the clip rects of the part it is drawn in (the
    /// scrolling tracks or the Live layout's dock).
    fn emitRow(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, i: usize, row: Rect) void {
        const t = &v.tok;
        if (mixer.hidden(v, p, i)) return; // inside a folded group
        const tr = &p.tracks.items[i];
        const lane = Rect{ .x = L.lanes.x, .y = row.y, .w = L.lanes.w, .h = row.h };
        const sel_t = live_hdr.isSelected(v, tr.id); // D121: multi-selection in every layout
        if (sel_t) e.rect(lane.intersect(L.lanes), tk.withAlpha(t.text_primary, t.sel_lane_alpha), 0, L.lanes);
        v.node(.{ .lane = tr.id }, lane, L.lanes);
        if (tr.role == .group) trackorg.emitGroupLane(v, e, L, p, i, row); // D121 members' clips in summary
        e.rect(.{ .x = lane.x, .y = row.y + row.h - 1 / v.scale, .w = lane.w, .h = 1 / v.scale }, t.line_divider, 0, L.lanes);
        for (tr.clips.items) |*c| {
            if (c.lane != core.project.none) continue; // D69: take-lane clips draw in their lane
            const r = v.clipRect(L, i, c);
            if (r.x > L.lanes.x + L.lanes.w or r.x + r.w < L.lanes.x) continue;
            v.emitClip(e, L, p, tr, c, r);
        }
        @import("live_rec_ui.zig").emitTrack(v, e, L, tr, i); // the take being recorded, growing
        piano.emitArrangeClips(v, e, L, p, tr, i);
        fx_layer.emitLane(v, e, L, p, tr, i, row); // D201 Effect Layer regions
        if (tr.freeze.media != 0) emitFrozen(v, e, L, p, tr, lane);
        if (v.rows.all_hidden) shaper.emitTrackLanes(v, e, L, p, tr, i, row) else if (rows.shown(v, tr)) rows.emitOver(v, e, L, p, tr, row);
        if (L.hdr_right) live_hdr.emitHeaderRight(v, e, L, p, tr, i, row, sel_t) else { // D117
            v.emitHeader(e, L, tr, i, row, sel_t);
            mixer.emitHeader(v, e, L, p, tr, row);
            live_hdr.emitIo(v, e, p, tr, row, L.headers, L.headers.w);
        }
        fx_layer.emitHeaderOverlay(v, e, L, p, tr, i, row); // D201 scope pill, wet-only, 1-click track tagging
        rows.emitTrack(v, e, L, p, tr, i);
        automation.emitTrack(v, e, L, p, tr, i, row);
        @import("takes_ui.zig").emitTrack(v, e, L, p, tr, i, row);
    }

    /// D130: Live draws a frozen track's clips iced over (light blue, the clips still visible
    /// below) and leaves its devices greyed: the same here, over the frozen audio's span (the
    /// clips it replaces) on the main lane.
    pub const frozen_ice = tk.rgba(150, 205, 255, 90);
    fn emitFrozen(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, lane: Rect) void {
        const m = p.findMedia(tr.freeze.media) orelse return;
        const secs = @as(f64, @floatFromInt(m.frames)) / m.sample_rate;
        const len = core.time.sampleToTick(secs * p.sample_rate, p.tempo_bpm, p.sample_rate);
        const x0 = v.tickToX(L, tr.freeze.start);
        const x1 = v.tickToX(L, tr.freeze.start + len);
        const r = Rect{ .x = x0, .y = lane.y, .w = @max(1, x1 - x0), .h = lane.h - 1 / v.scale };
        e.rect(r.intersect(L.lanes), frozen_ice, 0, L.lanes);
        // the iced edge Live draws along the top of a frozen clip
        e.rect((Rect{ .x = r.x, .y = r.y, .w = r.w, .h = 2 }).intersect(L.lanes), tk.rgba(190, 228, 255, 200), 0, L.lanes);
        v.node(.{ .frozen = tr.id }, r, L.lanes);
    }

    fn emitHeader(v: *View, e: *draw.Emitter, L: Layout, tr: *const core.Track, i: usize, row: Rect, sel: bool) void {
        const t = &v.tok;
        if (skin.framed(t)) return console.header(v, e, L, tr, i, row, sel);
        const H = headerParts(row, L.headers.w);
        const clip = L.headers;
        const hr = Rect{ .x = L.headers.x, .y = row.y, .w = L.headers.w - 1, .h = row.h - 1 / v.scale };
        e.rect(hr, if (sel) t.surface_hover else t.surface_raised, 0, clip);
        v.node(.{ .track_header = tr.id }, hr, clip);
        e.rect(.{ .x = L.headers.x, .y = row.y, .w = 4, .h = hr.h }, skin.trackColor(t, tr.color), 0, clip);
        // Live layout: fold triangle left of the name; activator (track number, lit while it
        // plays), solo, arm; returns have no arm, Main none of the three (Live §18.4)
        const live = live_hdr.on(v);
        var name_x = H.name.x;
        if (live and tr.role != .main) {
            const fr = live_hdr.foldRect(row);
            const folded = if (tr.role == .group) v.folded.contains(tr.id) else live_hdr.isFolded(v, tr.id);
            v.button(e, fr, if (folded) ">" else "v", false, t.accent, clip);
            v.node(if (tr.role == .group) .{ .fold = tr.id } else .{ .lane_fold = tr.id }, fr, clip);
            name_x = fr.x + fr.w + 5;
        }
        const name_w = @max(0, mixer.nameRight(tr.role, row, L.headers.w) - name_x);
        textFit(e, .sm, tr.name.slice(), name_x, H.name.y + 12, t.text_primary, name_w, (Rect{ .x = name_x, .y = H.name.y, .w = name_w, .h = H.name.h }).intersect(clip));
        if (!live) {
            v.button(e, H.mute, "M", tr.mute, t.state_warn, clip);
            v.node(.{ .mute = tr.id }, H.mute, clip);
        } else if (tr.role != .main) {
            var ab: [8]u8 = undefined;
            v.button(e, H.mute, live_hdr.activatorLabel(v.project.?, tr, &ab), !tr.mute, t.accent, clip);
            v.node(.{ .mute = tr.id }, H.mute, clip);
        }
        if (!live or tr.role != .main) {
            v.button(e, H.solo, "S", tr.solo, t.modulation, clip);
            trackorg.emitSoloHalf(v, e, v.project.?, tr, H.solo, clip); // D121
            v.node(.{ .solo = tr.id }, H.solo, clip);
        }
        if (!live or tr.role == .normal) {
            v.button(e, H.arm, if (live) "" else "R", tr.arm, t.state_record, clip);
            if (live) e.rect(.{ .x = H.arm.x + H.arm.w / 2 - 3.5, .y = H.arm.y + H.arm.h / 2 - 3.5, .w = 7, .h = 7 }, if (tr.arm) inkOn(t, t.state_record) else t.text_secondary, 3.5, clip); // Live's record dot
            v.node(.{ .arm = tr.id }, H.arm, clip);
        }
        if (row.h >= 40 and live_hdr.shown(v, .mixer)) {
            // gain fader
            const gu = std.math.clamp((tr.gain_db - gain_min) / (gain_max - gain_min), 0, 1);
            var buf: [24]u8 = undefined;
            const gs = std.fmt.bufPrint(&buf, "{d:.1} dB", .{tr.gain_db}) catch "";
            if (wg.collapsed(H.gain)) wg.drawGlyph(e, t, H.gain, gu, "V", tk.withAlpha(t.text_dim, 200), clip) else if (glass_slider.enabled(t)) glass_slider.slider(e, t, H.gain, gu, .{ .label = gs }, clip) else { // D167 glyph; D123
                e.rect(H.gain, t.surface_inset, t.radius_sm, clip);
                const fill = tk.withAlpha(t.text_dim, 200);
                e.rect(.{ .x = H.gain.x, .y = H.gain.y, .w = H.gain.w * gu, .h = H.gain.h }, fill, t.radius_sm, clip);
                // the readout sits on the fill once the fill passes it: then it needs the ink that
                // reads on the fill (a light text.dim, as in Alien Studio, made white text vanish)
                const on_fill = H.gain.w * gu >= 4 + e.measure(.micro, gs);
                e.text(.micro, gs, H.gain.x + 4, H.gain.y + 10.5, if (on_fill) inkOn(t, tk.mix(t.surface_inset, t.text_dim, 200.0 / 255.0)) else t.text_primary, H.gain.intersect(clip));
            }
            v.node(.{ .gain = tr.id }, H.gain, clip);
            // pan
            if (wg.collapsed(H.pan)) {
                wg.drawGlyph(e, t, H.pan, (tr.pan + 1) / 2, "P", tk.withAlpha(t.accent, 170), clip); // D167
            } else {
            e.rect(H.pan, t.surface_inset, t.radius_sm, clip);
            const cx = H.pan.x + H.pan.w / 2;
            const px = cx + tr.pan * H.pan.w / 2;
            e.rect(.{ .x = @min(cx, px), .y = H.pan.y + 2, .w = @max(1, @abs(px - cx)), .h = H.pan.h - 4 }, t.accent, 0, clip);
            e.rect(.{ .x = cx, .y = H.pan.y, .w = 1, .h = H.pan.h }, t.text_dim, 0, clip);
            const ps = if (tr.pan == 0) "C" else std.fmt.bufPrint(&buf, "{d:.0}{s}", .{ @abs(tr.pan) * 50, if (tr.pan < 0) "L" else "R" }) catch "";
            e.text(.micro, ps, H.pan.x + 3, H.pan.y + 10.5, t.text_secondary, H.pan.intersect(clip));
            }
            v.node(.{ .pan = tr.id }, H.pan, clip);
            // D155: Width, right under Pan
            if (row.h >= 54) emitWidthBox(v, e, H.width, tr.id, tr.width, t.surface_inset, t.accent, t.text_secondary, false, clip);
        }
        if (tr.view_mode) |m| { // track override chip, left of the M/S/R buttons
            const chip = Rect{ .x = H.mute.x - 16, .y = H.mute.y + 1, .w = 13, .h = 13 };
            e.rect(chip, t.accent_soft, 2, clip);
            e.text(.micro, modeBadge(m), chip.x + 3.5, chip.y + 10, t.accent, clip);
        }
        const m: T.Meter = if (i < v.status.meters.len) v.status.meters[i] else .{};
        meter(e, t, H.meter, m, clip);
        v.node(.{ .track_meter = tr.id }, H.meter, clip);
    }

    pub fn emitClip(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, c: *const core.Clip, r: Rect) void {
        const t = &v.tok;
        const lc = L.lanes;
        const col = skin.trackColor(t, c.color);
        const mode = v.clipMode(p, tr, c);
        const sel = v.sel_clip != null and v.sel_clip.? == c.id;
        const strip_h: f32 = 13;
        const framed = skin.framed(t);
        // R32: a clip a newer 3DAW made (a value this build does not know): label it, no audio
        const foreign = p.isForeign(c.id);
        const label = if (foreign) "Needs a newer 3DAW" else c.name.slice();
        if (framed) {
            console.clipChrome(v, e, r, col, sel, label, lc, strip_h);
        } else {
            if (sel) e.rect(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, t.focus_ring, t.radius_sm + 1, lc);
            e.rect(r, if (mode == .spectrogram) t.waveform_body else tk.mix(col, t.waveform_body, 0.74), t.radius_sm, lc);
            e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = strip_h }, col, t.radius_sm, lc);
        }
        var name_right = r.x + r.w - 3;
        const ov: ?core.ViewMode = c.view_mode orelse tr.view_mode;
        if (ov) |m| if (r.w > 30) {
            const own = c.view_mode != null;
            const bx = Rect{ .x = r.x + r.w - 14, .y = r.y + 2, .w = 11, .h = 9 };
            e.rect(bx, if (own) t.accent else tk.mix(col, 0xff000000, 0.45), 2, lc);
            const lw = e.measure(.micro, modeBadge(m));
            e.text(.micro, modeBadge(m), bx.x + (bx.w - lw) / 2, bx.y + 7.5, if (own) inkOn(t, t.accent) else skin.legibleAt(t, col, tk.mix(col, 0xff000000, 0.45), 4.5), lc);
            name_right = bx.x - 2;
        };
        if (c.gain_db != 0 and r.w > 64) { // clip gain in the title bar (Live shows it in Clip View)
            var gb: [16]u8 = undefined;
            const gs = std.fmt.bufPrint(&gb, "{s}{d:.1} dB", .{ if (c.gain_db > 0) "+" else "", c.gain_db }) catch "";
            const gw = e.measure(.micro, gs);
            const gx = name_right - gw - 2;
            e.text(.micro, gs, gx, r.y + 9.5, if (framed) t.text_secondary else @import("theme.zig").titleInk(col), (Rect{ .x = gx - 1, .y = r.y, .w = gw + 3, .h = strip_h }).intersect(lc));
            name_right = gx - 4;
        }
        const nc = Rect{ .x = r.x + 3, .y = r.y, .w = name_right - r.x - 3, .h = strip_h };
        if (!framed) e.text(.xs_medium, label, @max(r.x, lc.x) + 4, r.y + 10, @import("theme.zig").titleInk(col), nc.intersect(lc));
        // audio body
        const body = Rect{ .x = r.x, .y = r.y + strip_h + 1, .w = r.w, .h = r.h - strip_h - 2 };
        if (foreign) {
            e.rect(body, tk.mix(col, t.surface_inset, 0.85), t.radius_sm, lc);
            if (body.h > 14) e.text(.micro, "silent here · move or delete only", @max(body.x, lc.x) + 4, body.y + 11, t.text_dim, body.intersect(lc));
            return;
        }
        const wm = warpView(p, tr, c);
        if (c.loop.active()) { // Live's clip loop: each pass draws as its own window
            var pb: [256]core.project.LoopPass = undefined;
            const passes = core.project.audioPasses(v.batch.allocator(), p, c, &pb);
            if (body.h >= 4) for (passes, 0..) |ps, k| {
                var z = c.*;
                z.start = ps.start;
                z.length = ps.length;
                z.offset = @intCast(ps.offset);
                z.loop = .{};
                z.fade_in = if (k == 0) @min(c.fade_in, ps.length) else 0;
                z.fade_out = if (k == passes.len - 1) @min(c.fade_out, ps.length - z.fade_in) else 0;
                const x0 = v.tickToX(L, ps.start);
                const pr = Rect{ .x = x0, .y = r.y, .w = v.tickToX(L, ps.start + ps.length) - x0, .h = r.h };
                if (pr.x > lc.x + lc.w or pr.x + pr.w < lc.x) continue;
                emitAudioBody(v, e, L, p, tr, &z, pr, .{ .x = pr.x, .y = body.y, .w = pr.w, .h = body.h }, mode, col, framed);
            };
            loopSeams(v, e, L, passes, r, col);
        } else emitAudioBody(v, e, L, p, tr, c, r, body, mode, col, framed);
        v.node(.{ .clip = c.id }, r, lc);
        const edge = t.hit_edge;
        if (r.w > edge * 3) {
            v.node(.{ .clip_l = c.id }, .{ .x = r.x - edge / 2, .y = r.y, .w = edge, .h = r.h }, lc);
            v.node(.{ .clip_r = c.id }, .{ .x = r.x + r.w - edge / 2, .y = r.y, .w = edge, .h = r.h }, lc);
        }
        if (wm) |w| warp_ui.emit(v, e, L, c, w.m[0..w.n], w.tau0, r, body);
        shaper.emitFades(v, e, L, p, c, r, body);
        if (v.rows.all_hidden) shaper.emitClipLanes(v, e, L, p, tr, c, body);
        takes.emitBadge(v, e, p, c.id, r, lc);
    }

    /// Live's loop seams: where a looped clip starts a pass again, a notch in the title bar and a
    /// faint line down the body.
    pub fn loopSeams(v: *View, e: *draw.Emitter, L: Layout, passes: []const core.project.LoopPass, r: Rect, col: tk.Rgba) void {
        if (passes.len < 2) return;
        const lc = L.lanes;
        for (passes[1..]) |ps| {
            const x = v.tickToX(L, ps.start);
            if (x < lc.x or x > lc.x + lc.w) continue;
            e.rect(.{ .x = x - 0.5, .y = r.y + 13, .w = 1, .h = r.h - 13 }, tk.withAlpha(tk.mix(col, 0xff000000, 0.6), 150), 0, lc);
            e.rect(.{ .x = x - 3, .y = r.y, .w = 6, .h = 4 }, tk.mix(col, 0xff000000, 0.7), 1, lc);
            v.node(.{ .loop_seam = ps.start }, .{ .x = x - 1, .y = r.y, .w = 2, .h = 4 }, lc);
        }
    }

    /// One audio body (a whole clip, or one loop pass of it as a plain clip `c` at `r`).
    fn emitAudioBody(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const core.Track, c: *const core.Clip, r: Rect, body: Rect, mode: core.ViewMode, col: tk.Rgba, framed: bool) void {
        const t = &v.tok;
        const lc = L.lanes;
        // D120: the file is missing: silence, drawn as offline (hatched, labelled)
        if (std.mem.indexOfScalar(core.MediaId, v.offline, c.media) != null) {
            const bc = body.intersect(lc);
            e.rect(body, tk.withAlpha(t.state_warn, 40), 0, bc);
            var x = body.x - body.h;
            while (x < body.x + body.w) : (x += 10) e.rect(.{ .x = x + body.h * 0.5, .y = body.y, .w = 2, .h = body.h }, tk.withAlpha(t.state_warn, 60), 0, bc);
            if (body.h >= 12 and body.w > 40) e.text(.micro, "Offline: file missing", body.x + 6, body.y + @min(body.h - 3, 14), t.state_warn, bc);
            v.node(.{ .clip_offline = c.id }, .{ .x = r.x, .y = body.y, .w = r.w, .h = @min(body.h, 16) }, bc);
            return;
        }
        const wm = warpView(p, tr, c);
        if (body.h >= 4) if (v.media) |ml| if (ml.get(ml.ctx, c.media)) |mg| {
            const sec = @as(f64, @floatFromInt(c.length)) / @as(f64, @floatFromInt(tpq)) * 60.0 / p.tempo_bpm;
            // M4 stretch: a warped clip shows the source span its markers put under it (drawn
            // linearly between the clip's edges; bent warps are approximate)
            const frames = if (wm) |w| w.frames_end - @as(f64, @floatFromInt(c.offset)) else sec * mg.sample_rate;
            const hop: f64 = @floatFromInt(mg.hop);
            const fpp = frames / @max(1, @as(f64, r.w * e.s));
            var k: u32 = 0;
            var span = hop;
            while (k + 1 < mg.levels and span * 2 <= fpp) : (k += 1) span *= 2;
            const s0 = @as(f64, @floatFromInt(c.offset)) / span;
            const prm = [4]f32{ @floatCast(s0), @floatCast(s0 + frames / span), @floatFromInt(mg.base[k]), @floatFromInt(mg.len[k]) };
            const kind: draw.Kind = switch (mode) {
                .clip_colour => .audio_clip,
                .rainbow => .audio_rainbow,
                .three_band => .audio_band3,
                .spectrogram => .audio_spectrogram,
            };
            heard_ui.emit(v, e, L, p, tr, c, .{ .body = body, .prm = prm, .col = col, .kind = kind, .framed = framed }, body.intersect(lc)); // D192
        };
    }

    /// The clip's waveform scaled by its gain and shaped by its fades (live while a fade or the
    /// gain is dragged: the pending value is what `c` holds next frame). Unity gain without fades
    /// is one instance; each fade is drawn in narrow slices whose amplitude follows the curve.
    pub fn shapedAudio(v: *const View, e: *draw.Emitter, body: Rect, prm: [4]f32, clip: Rect, col: tk.Rgba, kind: draw.Kind, alpha: f32, framed: bool, c: *const core.Clip) void {
        const g = std.math.pow(f32, 10, c.gain_db / 20);
        const len: f32 = @floatFromInt(@max(1, c.length));
        const fi = std.math.clamp(@as(f32, @floatFromInt(c.fade_in)) / len, 0, 1);
        const fo = std.math.clamp(@as(f32, @floatFromInt(c.fade_out)) / len, 0, 1 - fi);
        const Seg = struct {
            fn put(vv: *const View, ee: *draw.Emitter, b: Rect, pr: [4]f32, cl: Rect, co: tk.Rgba, k: draw.Kind, a: f32, fr: bool, f0: f32, f1: f32, amp: f32) void {
                const r = Rect{ .x = b.x + b.w * f0, .y = b.y, .w = b.w * (f1 - f0), .h = b.h };
                if (r.w <= 0) return;
                const sp = pr[1] - pr[0];
                const q = [4]f32{ pr[0] + sp * f0, pr[0] + sp * f1, pr[2], pr[3] };
                const before = ee.n;
                if (fr) console.audio(vv, ee, r, q, cl, co, k, a) else ee.audio(r, q, cl, co, k, a);
                const units: u32 = @intFromFloat(std.math.clamp(amp * 4096, 0, 65535));
                for (ee.out[before..ee.n]) |*inst| inst.kind |= (1 << 9) | (units << 16);
            }
        };
        if (fi == 0 and fo == 0) {
            if (g == 1) {
                if (framed) console.audio(v, e, body, prm, clip, col, kind, alpha) else e.audio(body, prm, clip, col, kind, alpha);
            } else Seg.put(v, e, body, prm, clip, col, kind, alpha, framed, 0, 1, g);
            return;
        }
        // slices about 2 pt wide, at most 48 per fade
        for ([_]struct { a: f32, b: f32, out: bool }{ .{ .a = 0, .b = fi, .out = false }, .{ .a = 1 - fo, .b = 1, .out = true } }) |f| {
            if (f.b <= f.a) continue;
            const n: usize = @intFromFloat(std.math.clamp(body.w * (f.b - f.a) / 2, 1, 48));
            for (0..n) |k| {
                const x0 = f.a + (f.b - f.a) * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
                const x1 = f.a + (f.b - f.a) * @as(f32, @floatFromInt(k + 1)) / @as(f32, @floatFromInt(n));
                const m = ((@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(n)));
                const fg = shaper.fadeGain(c.fade_shape, if (f.out) 1 - m else m);
                Seg.put(v, e, body, prm, clip, col, kind, alpha, framed, x0, x1, g * fg);
            }
        }
        if (1 - fo > fi) Seg.put(v, e, body, prm, clip, col, kind, alpha, framed, fi, 1 - fo, g);
    }

    // ---- M4 stretch: warp markers on clips (drawn and edited in warp_ui.zig)

    const WarpView = struct {
        m: [max_drawn_markers]core.project.WarpMarker,
        n: usize,
        /// Content tick at the clip's left edge.
        tau0: f64,
        /// Source frame at the clip's right edge.
        frames_end: f64,
    };
    const max_drawn_markers = 256;

    /// The clip's markers (sorted, first 256) and its edges through them; null if not warped.
    fn warpView(p: *const core.Project, tr: *const core.Track, c: *const core.Clip) ?WarpView {
        if (!c.warp.on) return null;
        var w: WarpView = .{ .m = undefined, .n = 0, .tau0 = 0, .frames_end = 0 };
        // D69: a linked clip's markers are its group's, on the group's home track
        const key = core.project.contentKey(c.link, c.id);
        const mt = if (c.link == core.project.none) tr else &p.tracks.items[core.project.homeTrack(p, key) orelse return null];
        for (mt.warp_markers.items) |m| {
            if (m.clip != key or w.n == max_drawn_markers) continue;
            var i = w.n;
            while (i > 0 and w.m[i - 1].tick > m.tick) : (i -= 1) w.m[i] = w.m[i - 1];
            w.m[i] = m;
            w.n += 1;
        }
        if (w.n < 2) return null;
        w.tau0 = core.project.warpTickAt(w.m[0..w.n], @floatFromInt(c.offset));
        w.frames_end = core.project.warpFrameAt(w.m[0..w.n], w.tau0 + @as(f64, @floatFromInt(c.length)));
        return w;
    }

    /// EQ v2: keep `curve_db` (the selected EQ's summed curve) for tests and tools.
    pub fn curveMirror(v: *View, total: []const f64) void {
        if (v.curve_db.len != total.len) {
            v.gpa.free(v.curve_db);
            v.curve_db = v.gpa.alloc(f64, total.len) catch &.{};
            if (v.curve_db.len != total.len) return;
        }
        @memcpy(v.curve_db, total);
    }

    pub fn curveFor(v: *View, dev: *const core.Device, sample_rate: f64, g: Rect) void {
        const n: usize = @intFromFloat(std.math.clamp(@round(g.w), 32, 2048));
        var h = std.hash.Wyhash.init(n);
        h.update(std.mem.asBytes(&dev.eq));
        h.update(std.mem.asBytes(&sample_rate));
        h.update(std.mem.asBytes(&dev.bypass));
        const key = h.final() | 1;
        if (key == v.curve_key and v.curve_freqs.len == n) return;
        if (v.curve_freqs.len != n) {
            v.gpa.free(v.curve_freqs);
            v.gpa.free(v.curve_db);
            v.curve_freqs = v.gpa.alloc(f64, n) catch &.{};
            v.curve_db = v.gpa.alloc(f64, n) catch &.{};
            if (v.curve_freqs.len != n or v.curve_db.len != n) return;
        }
        for (v.curve_freqs, 0..) |*f, i| f.* = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1)));
        if (v.response) |r| {
            r.call(r.ctx, &dev.eq, sample_rate, v.curve_freqs, v.curve_db);
        } else @memset(v.curve_db, 0);
        v.curve_key = key;
    }

    // ------------------------------------------------------------------ MCP tree (R8)

    pub fn jsonStrPub(w: *std.Io.Writer, s: []const u8) !void {
        return jsonStr(w, s);
    }

    fn jsonStr(w: *std.Io.Writer, s: []const u8) !void {
        try w.writeByte('"');
        for (s) |ch| switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            0...9, 11...31 => try w.print("\\u{x:0>4}", .{ch}),
            else => try w.writeByte(ch),
        };
        try w.writeByte('"');
    }

    pub const NodeOut = struct {
        id: []const u8,
        parent: []const u8,
        role: []const u8,
        name: []const u8,
        rect: Rect,
        visible: bool,
        extra: []const u8 = "", // extra ,"k":v pairs inside states
        value: []const u8 = "", // JSON object or ""
        actions: []const u8 = "[]",
    };

    /// R8: agents usually want what is on screen, or one subtree.
    pub const TreeFilter = struct {
        visible_only: bool = false,
        /// Only nodes whose id equals or starts with "<root>." (e.g. "arrangement.track.12").
        root: []const u8 = "",
        /// Filled by `writeTree`: ids that get "hovered" / "pressed" / "focused" states.
        hovered: []const u8 = "",
        pressed: []const u8 = "",
        focused: []const u8 = "",
        /// Filled by `writeTree`: tracks inside a folded group. Every node of theirs
        /// ("arrangement.track.<id>…") is listed with visible=false (UX audit F7).
        hidden_tracks: []const Id = &.{},
    };

    /// Whether `id` belongs to a track in `hidden` ("arrangement.track.<id>" or below).
    fn inHiddenTrack(hidden: []const Id, id: []const u8) bool {
        if (hidden.len == 0) return false;
        const pre = "arrangement.track.";
        if (!std.mem.startsWith(u8, id, pre)) return false;
        const rest = id[pre.len..];
        const end = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
        const tid = std.fmt.parseInt(Id, rest[0..end], 10) catch return false;
        return std.mem.indexOfScalar(Id, hidden, tid) != null;
    }

    fn keep(f: TreeFilter, n: NodeOut) bool {
        if (f.visible_only and !n.visible) return false;
        if (f.root.len == 0) return true;
        return std.mem.eql(u8, n.id, f.root) or (std.mem.startsWith(u8, n.id, f.root) and n.id.len > f.root.len and n.id[f.root.len] == '.');
    }

    pub fn put(w: *std.Io.Writer, first: *bool, f: TreeFilter, n_in: NodeOut) !void {
        var n = n_in;
        if (n.visible and inHiddenTrack(f.hidden_tracks, n.id)) n.visible = false;
        // a node with no area cannot be seen or hit: the status line with no message, and the
        // ruler / header divider while the Session view replaces the arrangement, were listed
        // visible at size 0 (polish-3). Lines 1 pt thin (playhead) keep their area.
        if (n.visible and (n.rect.w <= 0 or n.rect.h <= 0)) n.visible = false;
        if (!keep(f, n)) return;
        if (!first.*) try w.writeByte(',');
        first.* = false;
        try w.writeAll("{\"id\":");
        try jsonStr(w, n.id);
        try w.writeAll(",\"parent\":");
        try jsonStr(w, n.parent);
        try w.print(",\"role\":\"{s}\",\"name\":", .{n.role});
        try jsonStr(w, n.name);
        var sb: [64]u8 = undefined;
        // D167: a value control too narrow for its value is drawn as a glyph
        const glyph = std.mem.eql(u8, n.role, "slider") and wg.collapsed(n.rect);
        try w.print(",\"bounds\":[{d:.1},{d:.1},{d:.1},{d:.1}],\"states\":{{\"visible\":{}{s}{s}{s}}}", .{ n.rect.x, n.rect.y, n.rect.w, n.rect.h, n.visible, n.extra, states.extra(f, n.id, &sb), if (glyph) ",\"glyph\":true" else "" });
        if (n.value.len > 0) try w.print(",\"value\":{s}", .{n.value});
        try w.print(",\"actions\":{s}}}", .{n.actions});
    }

    pub fn vis(r: Rect, area: Rect) bool {
        return r.intersect(area).w > 0 and r.intersect(area).h > 0;
    }

    /// The whole UI as a flat node table (`3daw.ui-tree/1`, R8 §10.5): stable dotted ids from
    /// model ids, ARIA-style roles, bounds in window points, states, values, actions.
    /// Off-screen tracks and clips are included (visible=false) so MCP can reach them.
    pub fn writeTree(v: *const View, w: *std.Io.Writer, p: *const core.Project, filter_in: TreeFilter) !void {
        const L = v.layout();
        var hb: [128]u8 = undefined;
        var pb: [128]u8 = undefined;
        var fb: [128]u8 = undefined;
        var filter = filter_in;
        filter.hovered = states.treeId(v, v.hover, &hb);
        filter.pressed = states.treeId(v, v.pressed, &pb);
        filter.focused = if (v.focus_visible) states.treeId(v, v.focus, &fb) else "";
        var hidden_buf: [512]Id = undefined;
        var n_hidden: usize = 0;
        for (p.tracks.items, 0..) |tr, i| if (n_hidden < hidden_buf.len and mixer.hidden(v, p, i)) {
            hidden_buf[n_hidden] = tr.id;
            n_hidden += 1;
        };
        filter.hidden_tracks = hidden_buf[0..n_hidden];
        const s = v.status;
        const R = transportRects(L);
        var first = true;
        var b1: [160]u8 = undefined;
        var b2: [160]u8 = undefined;
        var b3: [256]u8 = undefined;
        var b4: [96]u8 = undefined;
        const F = std.fmt.bufPrint;
        try w.print("{{\"schema\":\"3daw.ui-tree/1\",\"revision\":{d},\"window\":{{\"w\":{d:.0},\"h\":{d:.0},\"scale\":{d:.1}}},\"scroll\":{{\"x\":{d:.1},\"y\":{d:.1},\"ppq\":{d:.4},\"piano_ppq\":{d:.4},\"rack_x\":{d:.1}}},\"layout\":{{\"bottom_h\":{d:.0},\"bottom_editor\":\"{s}\",\"bottom_collapsed\":{},\"header_w\":{d:.0},\"track_h\":{d:.0}}},\"pointer\":{{\"x\":{d:.1},\"y\":{d:.1},\"cursor\":\"{s}\"}},\"nodes\":[", .{ p.revision, L.w, L.h, v.scale, v.scroll_x, v.scroll_y, v.ppq, v.pr.ppq, v.rack_scroll, L.panel.h, @tagName(v.bottom), v.bottom_collapsed, L.headers.w, L.track_h, v.pointer[0], v.pointer[1], @tagName(v.cursor()) });
        const full = Rect{ .w = L.w, .h = L.h };
        try put(w, &first, filter, .{ .id = "app", .parent = "", .role = "window", .name = p.name.slice(), .rect = full, .visible = true, .extra = try F(&b1, ",\"view_mode\":\"{s}\"", .{modeId(p.view_mode)}) });
        try put(w, &first, filter, .{ .id = "transport", .parent = "app", .role = "toolbar", .name = "Transport", .rect = L.top, .visible = L.top.h > 0 });
        try put(w, &first, filter, .{ .id = "transport.play", .parent = "transport", .role = "toggle", .name = "Play", .rect = R.play, .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{s.playing}), .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.stop", .parent = "transport", .role = "button", .name = "Stop", .rect = R.stop, .visible = true, .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.record", .parent = "transport", .role = "toggle", .name = "Record", .rect = R.record, .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{s.recording}), .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.auto_record", .parent = "transport", .role = "toggle", .name = "Automation record", .rect = R.auto, .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{s.auto_record}), .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.punch_in", .parent = "transport", .role = "toggle", .name = "Punch-In", .rect = R.punch_in, .visible = R.punch_in.w > 0, .extra = try F(&b1, ",\"checked\":{}", .{s.punch_in}), .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.punch_out", .parent = "transport", .role = "toggle", .name = "Punch-Out", .rect = R.punch_out, .visible = R.punch_out.w > 0, .extra = try F(&b1, ",\"checked\":{}", .{s.punch_out}), .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.tap", .parent = "transport", .role = "button", .name = "Tap Tempo (T)", .rect = R.tap, .visible = R.tap.w > 0, .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.capture_midi", .parent = "transport", .role = "button", .name = "Capture MIDI", .rect = R.capture, .visible = R.capture.w > 0, .actions = "[\"click\"]" });
        try put(w, &first, filter, .{ .id = "transport.loop", .parent = "transport", .role = "toggle", .name = "Loop", .rect = R.loop, .visible = true, .extra = try F(&b1, ",\"checked\":{}", .{s.loop_on}), .actions = "[\"click\"]" });
        const bbs = core.time.toBbs(s.playhead, p.beats_per_bar);
        try put(w, &first, filter, .{ .id = "transport.position", .parent = "transport", .role = "textfield", .name = "Position", .rect = R.position, .visible = true, .value = try F(&b2, "{{\"current\":{d},\"unit\":\"tick\",\"display\":\"{d}.{d}.{d}\"}}", .{ s.playhead, bbs.bar, bbs.beat, bbs.six }) });
        try put(w, &first, filter, .{ .id = "transport.tempo", .parent = "transport", .role = "slider", .name = "Tempo", .rect = R.tempo, .visible = true, .value = try F(&b2, "{{\"current\":{d:.2},\"min\":20,\"max\":999,\"unit\":\"bpm\"}}", .{p.tempo_bpm}), .actions = "[\"drag\"]" });
        {
            var mb: [640]u8 = undefined;
            var mw: std.Io.Writer = .fixed(&mb);
            try mw.writeAll("{\"current\":");
            try jsonStr(&mw, s.message);
            try mw.print(",\"severity\":\"{s}\"}}", .{@tagName(s.severity)});
            try put(w, &first, filter, .{ .id = "transport.status", .parent = "transport", .role = "status", .name = "Status", .rect = statusRect(L), .visible = s.message.len > 0, .value = mw.buffered() });
        }
        try put(w, &first, filter, .{ .id = "transport.meter", .parent = "transport", .role = "meter", .name = "Master", .rect = R.meter, .visible = true, .value = try F(&b2, "{{\"current\":[{d:.4},{d:.4}],\"unit\":\"linear\"}}", .{ s.master.peak[0], s.master.peak[1] }) });

        try av.writeTree(v, w, &first, filter, L); // workspace tabs, areas, dividers, corners (D27)
        try ctx_menu.writeTree(v, w, &first, filter); // D81
        try station.writeTree(v, w, &first, filter, "app", 1); // D194 the rack's station
        try devtools.report.writeTree(v, w, &first, filter); // D157
        try values.writeTree(v, w, &first, filter); // D193
        try help_ui.writeTree(v, w, &first, filter);
        try guide_ui.writeTree(@constCast(v), w, &first, filter); // D166
        try drop_ui.writeTree(v, w, &first, filter); // D188 drag preview
        try edit_ui.writeGainTree(v, w, &first, filter); // R20
        try clip_view.writeTree(v, w, &first, filter); // Clip View editor handles
        try clip_view_midi.writeTree(v, w, &first, filter); // MIDI Clip View loop bar handles
        try autoedit.writeTree(v, w, &first, filter); // D31
        try takes.writeTree(v, w, &first, filter); // D69 take lanes
        try arrsel.writeTree(v, w, &first, filter, L);
        try seldrag.writeTree(v, w, &first, filter, L);
        try put(w, &first, filter, .{ .id = "arrangement", .parent = "app", .role = "panel", .name = "Arrangement", .rect = L.arr, .visible = L.arr.w > 0 and L.arr.h > 0, .extra = try F(&b1, ",\"view_mode\":\"{s}\"", .{modeId(if (live_hdr.on(v)) v.lv.view_mode else p.view_mode)}), .value = try F(&b2, "{{\"tracks\":{d}}}", .{p.tracks.items.len}) });
        try put(w, &first, filter, .{ .id = "arrangement.ruler", .parent = "arrangement", .role = "ruler", .name = "Ruler", .rect = L.ruler, .visible = true, .actions = "[\"click\"]" });
        if (s.loop_end > s.loop_start) {
            const x0 = v.tickToX(L, s.loop_start);
            const lr = Rect{ .x = x0, .y = L.ruler.y + 2, .w = v.tickToX(L, s.loop_end) - x0, .h = 7 };
            try put(w, &first, filter, .{ .id = "arrangement.loop", .parent = "arrangement.ruler", .role = "region", .name = "Loop", .rect = lr, .visible = vis(lr, L.ruler), .extra = try F(&b1, ",\"checked\":{}", .{s.loop_on}), .value = try F(&b2, "{{\"start\":{d},\"end\":{d},\"unit\":\"tick\"}}", .{ s.loop_start, s.loop_end }), .actions = "[\"drag\"]" });
        }
        const phx = v.tickToX(L, s.playhead);
        try put(w, &first, filter, .{ .id = "arrangement.playhead", .parent = "arrangement", .role = "playhead", .name = "Playhead", .rect = .{ .x = phx, .y = L.lanes.y, .w = 1, .h = L.lanes.h }, .visible = phx >= L.lanes.x and phx < L.lanes.x + L.lanes.w, .value = try F(&b2, "{{\"current\":{d},\"unit\":\"tick\"}}", .{s.playhead}) });

        for (p.tracks.items, 0..) |*tr, i| {
            const row = v.trackRow(L, i);
            const H = headerPartsFor(v, L, row, tr.role);
            const rv = vis(row, live_hdr.headerClip(v, L, i)) and !mixer.hidden(v, p, i);
            const tid = try F(&b4, "arrangement.track.{d}", .{tr.id});
            var idb: [128]u8 = undefined;
            var pidb: [128]u8 = undefined;
            const ov = if (tr.view_mode) |m| try F(&b3, "\"{s}\"", .{modeId(m)}) else "null";
            try put(w, &first, filter, .{ .id = tid, .parent = "arrangement", .role = "track", .name = tr.name.slice(), .rect = row, .visible = rv, .extra = try F(&b1, ",\"selected\":{},\"muted\":{},\"soloed\":{},\"armed\":{},\"view_override\":{s}", .{ live_hdr.isSelected(v, tr.id), tr.mute, tr.solo, tr.arm, ov }), .value = try F(&b2, "{{\"index\":{d},\"color\":\"#{x:0>6}\"}}", .{ i, tr.color }) });
            const hid = try F(&pidb, "{s}.header", .{tid});
            try put(w, &first, filter, .{ .id = hid, .parent = tid, .role = "track_header", .name = tr.name.slice(), .rect = .{ .x = L.headers.x, .y = row.y, .w = L.headers.w, .h = row.h }, .visible = rv, .actions = "[\"click\"]" });
            const live = live_hdr.on(v);
            const toggles = [_]struct { []const u8, []const u8, bool, Rect }{ .{ "mute", if (live) "Track activator" else "Mute", if (live) !tr.mute else tr.mute, H.mute }, .{ "solo", "Solo", tr.solo, H.solo }, .{ "arm", "Arm", tr.arm, H.arm } };
            const hc = live_hdr.headerClip(v, L, i);
            for (toggles, 0..) |tg, k| if (!live or (tr.role != .main and (k < 2 or tr.role == .normal))) try put(w, &first, filter, .{ .id = try F(&idb, "{s}.{s}", .{ hid, tg[0] }), .parent = hid, .role = "toggle", .name = tg[1], .rect = tg[3], .visible = rv and live_hdr.fullVis(tg[3], hc), .extra = try F(&b1, ",\"checked\":{}", .{tg[2]}), .actions = "[\"click\"]" });
            try put(w, &first, filter, .{ .id = try F(&idb, "{s}.gain", .{hid}), .parent = hid, .role = "slider", .name = "Gain", .rect = H.gain, .visible = rv and (row.h >= 40 or (L.hdr_right and row.h >= (if (tr.role == .main) @as(f32, 20) else 37))) and live_hdr.shown(v, .mixer) and live_hdr.fullVis(H.gain, hc), .value = try F(&b2, "{{\"current\":{d:.2},\"min\":{d},\"max\":{d},\"unit\":\"dB\"}}", .{ tr.gain_db, gain_min, gain_max }), .actions = "[\"drag\",\"double_click\"]" });
            try put(w, &first, filter, .{ .id = try F(&idb, "{s}.pan", .{hid}), .parent = hid, .role = "slider", .name = "Pan", .rect = H.pan, .visible = rv and (row.h >= 40 or (L.hdr_right and row.h >= (if (tr.role == .main) @as(f32, 20) else 37))) and live_hdr.shown(v, .mixer) and live_hdr.fullVis(H.pan, hc), .value = try F(&b2, "{{\"current\":{d:.2},\"min\":-1,\"max\":1}}", .{tr.pan}), .actions = "[\"drag\",\"double_click\"]" });
            try put(w, &first, filter, .{ .id = try F(&idb, "{s}.width", .{hid}), .parent = hid, .role = "slider", .name = "Width", .rect = H.width, .visible = rv and row.h >= 54 and live_hdr.shown(v, .mixer) and live_hdr.fullVis(H.width, hc), .value = try F(&b2, "{{\"current\":{d:.2},\"min\":0,\"max\":2,\"unit\":\"x\"}}", .{tr.width}), .actions = "[\"drag\",\"double_click\"]" });
            if (live and tr.role == .main) if (main_meter.rect(live_hdr.cols(v, row, L.headers.w).meter, row)) |mr| {
                var mb: [256]u8 = undefined;
                try put(w, &first, filter, .{ .id = try F(&idb, "{s}.main_meter", .{hid}), .parent = hid, .role = "meter", .name = "Main meter (click: reset the hold)", .rect = mr, .visible = rv and live_hdr.fullVis(mr, hc), .value = main_meter.value(v, &mb), .actions = "[\"click\"]" });
            };
            const m: T.Meter = if (i < s.meters.len) s.meters[i] else .{};
            try put(w, &first, filter, .{ .id = try F(&idb, "{s}.meter", .{hid}), .parent = hid, .role = "meter", .name = "Meter", .rect = H.meter, .visible = rv and live_hdr.fullVis(H.meter, hc), .value = try F(&b2, "{{\"current\":[{d:.4},{d:.4}],\"unit\":\"linear\"}}", .{ m.peak[0], m.peak[1] }) });
            for (tr.clips.items) |*c| {
                const r = v.clipRect(L, i, c);
                const cov = if (c.view_mode) |vm| try F(&b3, "\"{s}\"", .{modeId(vm)}) else "null";
                try put(w, &first, filter, .{
                    .id = try F(&idb, "{s}.clip.{d}", .{ tid, c.id }),
                    .parent = tid,
                    .role = "clip",
                    .name = if (p.isForeign(c.id)) "Needs a newer 3DAW" else c.name.slice(),
                    .rect = if (L.hdr_right) hclip(r, L.lanes) else r, // D117: never over the right-hand headers
                    .visible = vis(r, L.lanes),
                    .extra = try F(&b1, ",\"selected\":{},\"view_mode\":\"{s}\",\"view_override\":{s},\"offline\":{}", .{ v.sel_clip != null and v.sel_clip.? == c.id, modeId(v.clipMode(p, tr, c)), cov, std.mem.indexOfScalar(core.MediaId, v.offline, c.media) != null }),
                    .value = try F(&b2, "{{\"start\":{d},\"length\":{d},\"offset\":{d},\"media\":{d},\"gain_db\":{d:.2},\"unit\":\"tick\"}}", .{ c.start, c.length, c.offset, c.media, c.gain_db }),
                    .actions = "[\"click\",\"drag\",\"trim_start\",\"trim_end\"]",
                });
                var cidb: [128]u8 = undefined;
                try shaper.writeFadeTree(v, w, &first, filter, L, c, r, try F(&cidb, "{s}.clip.{d}", .{ tid, c.id }));
            }
        }
        for (p.tracks.items, 0..) |*tr, i| {
            var tb: [64]u8 = undefined;
            if (v.rows.all_hidden) try shaper.writeTrackTree(v, w, &first, filter, L, p, tr, i, try F(&tb, "arrangement.track.{d}", .{tr.id}));
            try automation.writeTrackTree(v, w, &first, filter, L, p, tr, i, try F(&tb, "arrangement.track.{d}", .{tr.id}));
            try rows.writeTrackTree(v, w, &first, filter, L, p, tr, i, try F(&tb, "arrangement.track.{d}", .{tr.id}));
        }
        const add = v.addRow(L, p.tracks.items.len);
        try put(w, &first, filter, .{ .id = "arrangement.add_track", .parent = "arrangement", .role = "button", .name = "Add track", .rect = add, .visible = vis(add, live_hdr.scrollL(v, L).headers), .actions = "[\"click\"]" });

        try piano.writeTree(v, w, &first, filter, L, p);
        try mixer.writeTree(v, w, &first, filter, L, p);
        try fx_layer.writeTree(v, w, &first, filter, L, p); // D201
        try live_hdr.writeTree(v, w, &first, filter, L, p);
        try live_ui.writeTree(v, w, &first, filter, L, p); // D117
        try areas.writeTree(v, w, &first, filter, L, p);
        try v.writeKitTree(w, &first, filter);
        try presence.writeTree(v, w, &first, filter, L, p);
        // D96: the dwell tooltip while it shows
        if (v.dwell.rect.w > 0 and v.dwell.len > 0) try put(w, &first, filter, .{ .id = "tooltip", .parent = "app", .role = "tooltip", .name = v.dwell.text[0..v.dwell.len], .rect = v.dwell.rect, .visible = true, .extra = if (v.dwell.keyboard) ",\"keyboard\":true" else "" });
        try w.writeAll("]}\n");
    }
};
