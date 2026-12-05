//! Public types of the 3DAW UI library (WS-D, M1). Pure data; no GPU, no OS.
const std = @import("std");
const core = @import("core");

/// What the engine reports each frame (the app fills it from `engine.snapshot()`).
pub const Meter = struct {
    /// Linear peak per channel, 0..1+ (values above 1 show as clipping).
    peak: [2]f32 = .{ 0, 0 },
};

pub const Status = struct {
    playhead: core.Tick = 0,
    playing: bool = false,
    recording: bool = false,
    loop_on: bool = false,
    loop_start: core.Tick = 0,
    loop_end: core.Tick = 0,
    /// One meter per track, in `project.tracks` order. Shorter slices are allowed (rest = silent).
    meters: []const Meter = &.{},
    master: Meter = .{},
    /// Optional engine load 0..1 shown in the transport bar.
    cpu: f32 = 0,
};

pub const Transport = union(enum) {
    play,
    stop,
    toggle_play,
    record,
    toggle_loop,
    locate: core.Tick,
    set_loop: struct { start: core.Tick, end: core.Tick },
};

/// What `Window.frame` / `View.update` returns. The UI never edits the model: every edit is an
/// `.edit` the app applies with `core.History.do(…, cmd, coalesce)`.
pub const Request = union(enum) {
    /// `coalesce` != 0 for continuous drags: one drag = one undo step (core.History).
    edit: struct { cmd: core.Command, coalesce: u64 = 0 },
    transport: Transport,
    undo,
    redo,
    /// Files dropped on the window (or injected). `paths` stay valid until the next frame.
    /// `track` = track under the drop point (null → new track), `at` = timeline position.
    import: struct { paths: []const []const u8, track: ?core.Id, at: core.Tick },
};

pub const Mods = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    cmd: bool = false,
    _pad: u4 = 0,
};

pub const Key = enum { v, space, delete, backspace, z, t, l, escape, enter, home, left, right, up, down, other };

pub const Button = enum { left, right };

/// Input, from the OS or injected over MCP: both go through the same queue (R8).
/// Coordinates are window points, top-left origin.
pub const Event = union(enum) {
    pointer_down: struct { x: f32, y: f32, button: Button = .left, mods: Mods = .{}, clicks: u8 = 1 },
    pointer_move: struct { x: f32, y: f32, mods: Mods = .{} },
    pointer_up: struct { x: f32, y: f32, mods: Mods = .{} },
    scroll: struct { x: f32, y: f32, dx: f32, dy: f32, mods: Mods = .{} },
    key: struct { key: Key, mods: Mods = .{} },
    /// Paths are copied into the queue on `inject`.
    file_drop: struct { x: f32, y: f32, paths: []const []const u8 },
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

/// EQ response for the device panel (the app wraps `dsp.eq.curveDb`; the UI never imports dsp).
pub const ResponseFn = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, sample_rate: f64, freqs: []const f64, out_db: []f64) void,
};

pub const Options = struct {
    width: f32 = 1440,
    height: f32 = 900,
    title: [:0]const u8 = "3DAW",
    transparent: bool = false,
    /// Non-activating floating panel (benchmarks/CI: composited even over a full-screen app).
    float_panel: bool = false,
    /// Directory with `fonts/Inter-Regular.ttf`, `fonts/Inter-Medium.ttf` (see fetch-deps.sh).
    assets_dir: [:0]const u8 = "src/ui/deps",
    theme: []const u8 = "dark",
    summaries: ?SummaryProvider = null,
    response: ?ResponseFn = null,
};
