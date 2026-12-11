//! The subset of the CLAP 1.2 C ABI (free-audio/clap, MIT) that 3DAW hosts, declared by hand.
//! Hand-written instead of translate-c: no SDK checkout needed, and it sidesteps Zig 0.16's
//! pragma-once bug with CLAP's "../x.h" includes (R5 §2.2). Field order mirrors the headers.
pub const clap_id = u32;
pub const INVALID_ID: clap_id = 0xffff_ffff;
pub const NAME_SIZE = 256;
pub const PATH_SIZE = 1024;

pub const Version = extern struct { major: u32 = 1, minor: u32 = 2, revision: u32 = 10 };

pub const PluginEntry = extern struct {
    clap_version: Version,
    init: *const fn (plugin_path: [*:0]const u8) callconv(.c) bool,
    deinit: *const fn () callconv(.c) void,
    get_factory: *const fn (factory_id: [*:0]const u8) callconv(.c) ?*const anyopaque,
};

pub const PLUGIN_FACTORY_ID = "clap.plugin-factory";
pub const PluginFactory = extern struct {
    get_plugin_count: *const fn (f: *const PluginFactory) callconv(.c) u32,
    get_plugin_descriptor: *const fn (f: *const PluginFactory, index: u32) callconv(.c) ?*const PluginDescriptor,
    create_plugin: *const fn (f: *const PluginFactory, host: *const Host, plugin_id: [*:0]const u8) callconv(.c) ?*const Plugin,
};

pub const PluginDescriptor = extern struct {
    clap_version: Version,
    id: [*:0]const u8,
    name: [*:0]const u8,
    vendor: ?[*:0]const u8,
    url: ?[*:0]const u8,
    manual_url: ?[*:0]const u8,
    support_url: ?[*:0]const u8,
    version: ?[*:0]const u8,
    description: ?[*:0]const u8,
    features: ?[*:null]const ?[*:0]const u8,
};

pub const Plugin = extern struct {
    desc: *const PluginDescriptor,
    plugin_data: ?*anyopaque,
    init: *const fn (p: *const Plugin) callconv(.c) bool,
    destroy: *const fn (p: *const Plugin) callconv(.c) void,
    activate: *const fn (p: *const Plugin, sr: f64, min_frames: u32, max_frames: u32) callconv(.c) bool,
    deactivate: *const fn (p: *const Plugin) callconv(.c) void,
    start_processing: *const fn (p: *const Plugin) callconv(.c) bool,
    stop_processing: *const fn (p: *const Plugin) callconv(.c) void,
    reset: *const fn (p: *const Plugin) callconv(.c) void,
    process: *const fn (p: *const Plugin, pr: *const Process) callconv(.c) ProcessStatus,
    get_extension: *const fn (p: *const Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque,
    on_main_thread: *const fn (p: *const Plugin) callconv(.c) void,
};

pub const Host = extern struct {
    clap_version: Version = .{},
    host_data: ?*anyopaque,
    name: [*:0]const u8,
    vendor: [*:0]const u8,
    url: [*:0]const u8,
    version: [*:0]const u8,
    get_extension: *const fn (h: *const Host, id: [*:0]const u8) callconv(.c) ?*const anyopaque,
    request_restart: *const fn (h: *const Host) callconv(.c) void,
    request_process: *const fn (h: *const Host) callconv(.c) void,
    request_callback: *const fn (h: *const Host) callconv(.c) void,
};

pub const ProcessStatus = i32;
pub const PROCESS_ERROR: ProcessStatus = 0;

pub const AudioBuffer = extern struct {
    data32: ?[*]const [*]f32,
    data64: ?*anyopaque = null,
    channel_count: u32,
    latency: u32 = 0,
    constant_mask: u64 = 0,
};

pub const Process = extern struct {
    steady_time: i64,
    frames_count: u32,
    transport: ?*const anyopaque,
    audio_inputs: ?*const AudioBuffer,
    audio_outputs: ?*AudioBuffer,
    audio_inputs_count: u32,
    audio_outputs_count: u32,
    in_events: *const InputEvents,
    out_events: *const OutputEvents,
};

pub const EventHeader = extern struct {
    size: u32,
    time: u32,
    space_id: u16 = 0,
    type: u16,
    flags: u32 = 0,
};
/// clap_event_transport (CLAP_EVENT_TRANSPORT = 9), handed to `process` as `transport`.
pub const EventTransport = extern struct {
    header: EventHeader,
    flags: u32,
    song_pos_beats: i64,
    song_pos_seconds: i64,
    tempo: f64,
    tempo_inc: f64,
    loop_start_beats: i64,
    loop_end_beats: i64,
    loop_start_seconds: i64,
    loop_end_seconds: i64,
    bar_start: i64,
    bar_number: i32,
    tsig_num: u16,
    tsig_denom: u16,
};
pub const EVENT_TRANSPORT: u16 = 9;
pub const TRANSPORT_HAS_TEMPO: u32 = 1 << 0;
pub const TRANSPORT_HAS_BEATS_TIMELINE: u32 = 1 << 1;
pub const TRANSPORT_HAS_SECONDS_TIMELINE: u32 = 1 << 2;
pub const TRANSPORT_HAS_TIME_SIGNATURE: u32 = 1 << 3;
pub const TRANSPORT_IS_PLAYING: u32 = 1 << 4;
pub const BEATTIME: f64 = 2147483648.0;
pub const SECTIME: f64 = 2147483648.0;

pub const EVENT_NOTE_ON: u16 = 0;
pub const EVENT_NOTE_OFF: u16 = 1;
pub const EVENT_NOTE_EXPRESSION: u16 = 4;
pub const EVENT_MIDI: u16 = 10;
pub const EVENT_IS_LIVE: u32 = 1 << 0;
pub const EventNote = extern struct {
    header: EventHeader,
    note_id: i32 = -1,
    port_index: i16 = 0,
    channel: i16 = 0,
    key: i16 = 0,
    velocity: f64 = 0,
};
pub const EventNoteExpression = extern struct {
    header: EventHeader,
    expression_id: i32,
    note_id: i32 = -1,
    port_index: i16 = 0,
    channel: i16 = 0,
    key: i16 = 0,
    value: f64 = 0,
};
pub const EventMidi = extern struct {
    header: EventHeader,
    port_index: u16 = 0,
    data: [3]u8,
};
pub const EXT_NOTE_PORTS = "clap.note-ports";
pub const NOTE_DIALECT_CLAP: u32 = 1 << 0;
pub const NOTE_DIALECT_MIDI: u32 = 1 << 1;
pub const NotePortInfo = extern struct {
    id: clap_id,
    supported_dialects: u32,
    preferred_dialect: u32,
    name: [256]u8,
};
pub const PluginNotePorts = extern struct {
    count: *const fn (p: *const Plugin, is_input: bool) callconv(.c) u32,
    get: *const fn (p: *const Plugin, index: u32, is_input: bool, info: *NotePortInfo) callconv(.c) bool,
};
pub const EVENT_PARAM_VALUE: u16 = 5;
pub const EVENT_PARAM_MOD: u16 = 6;
pub const EVENT_PARAM_GESTURE_BEGIN: u16 = 7;
pub const EVENT_PARAM_GESTURE_END: u16 = 8;

pub const EventParamValue = extern struct {
    header: EventHeader,
    param_id: clap_id,
    cookie: ?*anyopaque,
    note_id: i32 = -1,
    port_index: i16 = -1,
    channel: i16 = -1,
    key: i16 = -1,
    value: f64,
};

/// clap_event_param_mod has the same layout as EventParamValue with `amount` for `value`.
pub const EventParamGesture = extern struct { header: EventHeader, param_id: clap_id };

pub const InputEvents = extern struct {
    ctx: ?*anyopaque,
    size: *const fn (l: *const InputEvents) callconv(.c) u32,
    get: *const fn (l: *const InputEvents, index: u32) callconv(.c) ?*const EventHeader,
};
pub const OutputEvents = extern struct {
    ctx: ?*anyopaque,
    try_push: *const fn (l: *const OutputEvents, ev: *const EventHeader) callconv(.c) bool,
};

pub const IStream = extern struct {
    ctx: ?*anyopaque,
    read: *const fn (s: *const IStream, buf: ?*anyopaque, size: u64) callconv(.c) i64,
};
pub const OStream = extern struct {
    ctx: ?*anyopaque,
    write: *const fn (s: *const OStream, buf: ?*const anyopaque, size: u64) callconv(.c) i64,
};

// ---- plugin extensions
pub const EXT_PARAMS = "clap.params";
pub const PARAM_IS_STEPPED: u32 = 1 << 0;
pub const PARAM_IS_HIDDEN: u32 = 1 << 2;
pub const PARAM_IS_READONLY: u32 = 1 << 3;
pub const ParamInfo = extern struct {
    id: clap_id,
    flags: u32,
    cookie: ?*anyopaque,
    name: [NAME_SIZE]u8,
    module: [PATH_SIZE]u8,
    min_value: f64,
    max_value: f64,
    default_value: f64,
};
pub const PluginParams = extern struct {
    count: *const fn (p: *const Plugin) callconv(.c) u32,
    get_info: *const fn (p: *const Plugin, index: u32, info: *ParamInfo) callconv(.c) bool,
    get_value: *const fn (p: *const Plugin, id: clap_id, out: *f64) callconv(.c) bool,
    value_to_text: *const fn (p: *const Plugin, id: clap_id, v: f64, out: [*]u8, cap: u32) callconv(.c) bool,
    text_to_value: *const fn (p: *const Plugin, id: clap_id, text: [*:0]const u8, out: *f64) callconv(.c) bool,
    flush: *const fn (p: *const Plugin, in: *const InputEvents, out: *const OutputEvents) callconv(.c) void,
};

pub const EXT_STATE = "clap.state";
pub const PluginState = extern struct {
    save: *const fn (p: *const Plugin, s: *const OStream) callconv(.c) bool,
    load: *const fn (p: *const Plugin, s: *const IStream) callconv(.c) bool,
};

pub const EXT_LATENCY = "clap.latency";
pub const PluginLatency = extern struct { get: *const fn (p: *const Plugin) callconv(.c) u32 };
pub const EXT_TAIL = "clap.tail";
pub const PluginTail = extern struct { get: *const fn (p: *const Plugin) callconv(.c) u32 };

pub const EXT_AUDIO_PORTS = "clap.audio-ports";
pub const AudioPortInfo = extern struct {
    id: clap_id,
    name: [NAME_SIZE]u8,
    flags: u32,
    channel_count: u32,
    port_type: ?[*:0]const u8,
    in_place_pair: clap_id,
};
pub const PluginAudioPorts = extern struct {
    count: *const fn (p: *const Plugin, is_input: bool) callconv(.c) u32,
    get: *const fn (p: *const Plugin, index: u32, is_input: bool, info: *AudioPortInfo) callconv(.c) bool,
};

pub const EXT_GUI = "clap.gui";
pub const WINDOW_API_COCOA = "cocoa";
pub const WINDOW_API_X11 = "x11";
pub const WINDOW_API_WIN32 = "win32";
pub const WINDOW_API_WAYLAND = "wayland";
pub const Window = extern struct { api: [*:0]const u8, handle: ?*anyopaque };
pub const PluginGui = extern struct {
    is_api_supported: *const fn (p: *const Plugin, api: [*:0]const u8, floating: bool) callconv(.c) bool,
    get_preferred_api: *const fn (p: *const Plugin, api: *[*:0]const u8, floating: *bool) callconv(.c) bool,
    create: *const fn (p: *const Plugin, api: [*:0]const u8, floating: bool) callconv(.c) bool,
    destroy: *const fn (p: *const Plugin) callconv(.c) void,
    set_scale: *const fn (p: *const Plugin, scale: f64) callconv(.c) bool,
    get_size: *const fn (p: *const Plugin, w: *u32, h: *u32) callconv(.c) bool,
    can_resize: *const fn (p: *const Plugin) callconv(.c) bool,
    get_resize_hints: *const fn (p: *const Plugin, hints: *anyopaque) callconv(.c) bool,
    adjust_size: *const fn (p: *const Plugin, w: *u32, h: *u32) callconv(.c) bool,
    set_size: *const fn (p: *const Plugin, w: u32, h: u32) callconv(.c) bool,
    set_parent: *const fn (p: *const Plugin, win: *const Window) callconv(.c) bool,
    set_transient: *const fn (p: *const Plugin, win: *const Window) callconv(.c) bool,
    suggest_title: *const fn (p: *const Plugin, title: [*:0]const u8) callconv(.c) void,
    show: *const fn (p: *const Plugin) callconv(.c) bool,
    hide: *const fn (p: *const Plugin) callconv(.c) bool,
};

// ---- host extensions
pub const HostLatency = extern struct { changed: *const fn (h: *const Host) callconv(.c) void };
pub const HostTail = extern struct { changed: *const fn (h: *const Host) callconv(.c) void };
pub const HostLog = extern struct { log: *const fn (h: *const Host, sev: i32, msg: [*:0]const u8) callconv(.c) void };
pub const HostThreadCheck = extern struct {
    is_main_thread: *const fn (h: *const Host) callconv(.c) bool,
    is_audio_thread: *const fn (h: *const Host) callconv(.c) bool,
};
pub const HostParams = extern struct {
    rescan: *const fn (h: *const Host, flags: u32) callconv(.c) void,
    clear: *const fn (h: *const Host, id: clap_id, flags: u32) callconv(.c) void,
    request_flush: *const fn (h: *const Host) callconv(.c) void,
};
pub const HostState = extern struct { mark_dirty: *const fn (h: *const Host) callconv(.c) void };
pub const HostGui = extern struct {
    resize_hints_changed: *const fn (h: *const Host) callconv(.c) void,
    request_resize: *const fn (h: *const Host, w: u32, hh: u32) callconv(.c) bool,
    request_show: *const fn (h: *const Host) callconv(.c) bool,
    request_hide: *const fn (h: *const Host) callconv(.c) bool,
    closed: *const fn (h: *const Host, was_destroyed: bool) callconv(.c) void,
};
