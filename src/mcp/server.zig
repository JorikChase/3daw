//! MCP server: Streamable HTTP (JSON responses, no SSE) on 127.0.0.1 only, ported from R8.
//!
//! - Never binds a non-loopback interface (D43). Remote MCP will run over the iroh peer link.
//! - No token on localhost (D43). Host and Origin must be loopback, else 403 (DNS-rebinding
//!   defence, so browser pages cannot drive it).
//! - Protocol versions: 2026-07-28 (stateless, `server/discover`) and the initialize-handshake
//!   versions 2025-11-25 / 2025-06-18 / 2025-03-26.
//! - Threads: one accept thread plus one thread per connection. They parse JSON, build typed
//!   `Request`s, post `Job`s to the mailbox and wait; they never touch app state.
const std = @import("std");
const core = @import("core");
const codec = @import("codec.zig");
const hostmod = @import("host.zig");

const Io = std.Io;
const Stringify = std.json.Stringify;
const Request = hostmod.Request;
const Job = hostmod.Job;
const Mailbox = hostmod.Mailbox;

pub const protocol_versions = [_][]const u8{ "2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26" };
pub const server_version = "0.1.0-m1";
pub const default_port: u16 = 7480;

pub const Config = struct {
    /// 0 = ephemeral. If the port is taken and `fallback_ephemeral` is set, an ephemeral port is used.
    port: u16 = default_port,
    fallback_ephemeral: bool = true,
    /// design/tokens.json as loaded by the app; served as `design://tokens`. Must outlive the server.
    tokens_json: []const u8 = "{}",
    /// How long a call waits for the UI thread to *pick up* its job before answering "busy".
    /// Once picked up, the call waits for completion.
    pickup_timeout_ms: i64 = 10_000,
};

// ------------------------------------------------------------------ hand-written tools

const Hand = struct {
    name: []const u8,
    title: []const u8,
    desc: []const u8,
    Args: type,
    read_only: bool = false,
    destructive: bool = false,
    make: fn (*const anyopaque) Request,
};

fn hand(comptime name: []const u8, comptime title: []const u8, comptime desc: []const u8, comptime Args: type, comptime flags: struct { ro: bool = false, destructive: bool = false }, comptime f: anytype) Hand {
    return .{
        .name = name,
        .title = title,
        .desc = desc,
        .Args = Args,
        .read_only = flags.ro,
        .destructive = flags.destructive,
        .make = struct {
            fn m(p: *const anyopaque) Request {
                const a: *const Args = @ptrCast(@alignCast(p));
                return f(a.*);
            }
        }.m,
    };
}

const NoArgs = struct {};
const PathArgs = struct {
    path: []const u8,
    pub const docs = .{ .path = "Absolute path." };
};

const Endpoint = struct {
    id: ?[]const u8 = null,
    x: ?f32 = null,
    y: ?f32 = null,
    pub const docs = .{ .id = "UI-tree node id (centre of its bounds).", .x = "Window x in logical px.", .y = "Window y in logical px." };
};

const DragArgs = struct {
    from: Endpoint,
    to: Endpoint,
    modifiers: hostmod.Mods = .{},
    steps: u8 = 8,
    hold: bool = false,
    via: []const Endpoint = &.{},
    end_modifiers: ?hostmod.Mods = null,
    pub const docs = .{ .end_modifiers = "Keys held on the last leg and at the release instead of `modifiers` (a modifier pressed or let go mid-drag, e.g. ⌥ to switch a move into a copy).", .from = "Start: a node id string, {id}, or {x,y}.", .to = "End: a node id string, {id}, or {x,y}.", .modifiers = "Keys held during the drag: {shift, ctrl, alt, cmd}.", .steps = "Pointer moves between down and up (1..64).", .hold = "Keep the button down at `to` (no release): the gesture stays in progress, e.g. for a screenshot; the next pointer event ends it.", .via = "Waypoints {x,y} (at most 8) the pointer passes through between `from` and `to`, `steps` moves per leg: one bent stroke, e.g. a radial menu path (ctrl held = the right button)." };
};

fn endpoint(v: ?std.json.Value, diag: *codec.Diag) ParseError!hostmod.ClickTarget {
    const x = v orelse return error.MissingField;
    if (x == .string) return .{ .id = x.string };
    const e = try codec.decodeValue(Endpoint, x, diag);
    if (e.id) |id| return .{ .id = id };
    if (e.x == null or e.y == null) return error.BadArgs;
    return .{ .point = .{ .x = e.x.?, .y = e.y.? } };
}

fn parseDrag(args: std.json.Value, diag: *codec.Diag) ParseError!Request {
    if (args != .object) return error.WrongType;
    var it = args.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (!(std.mem.eql(u8, k, "from") or std.mem.eql(u8, k, "to") or std.mem.eql(u8, k, "modifiers") or std.mem.eql(u8, k, "steps") or std.mem.eql(u8, k, "hold") or std.mem.eql(u8, k, "via") or std.mem.eql(u8, k, "end_modifiers"))) {
            diag.field = k;
            return error.UnknownField;
        }
    }
    diag.field = "from";
    const from = try endpoint(args.object.get("from"), diag);
    diag.field = "to";
    const to = try endpoint(args.object.get("to"), diag);
    diag.field = "modifiers";
    const mods = if (args.object.get("modifiers")) |m| try codec.decodeValue(hostmod.Mods, m, diag) else hostmod.Mods{};
    diag.field = "steps";
    const steps = if (args.object.get("steps")) |m| try codec.decodeValue(u8, m, diag) else 8;
    if (steps < 1 or steps > 64) return error.OutOfRange;
    diag.field = "hold";
    const hold = if (args.object.get("hold")) |m| try codec.decodeValue(bool, m, diag) else false;
    diag.field = "via";
    var via: [hostmod.max_drag_via][2]f32 = undefined;
    var n_via: u8 = 0;
    if (args.object.get("via")) |vv| {
        if (vv != .array) return error.WrongType;
        if (vv.array.items.len > hostmod.max_drag_via) return error.OutOfRange;
        for (vv.array.items) |pt| {
            const e = try codec.decodeValue(Endpoint, pt, diag);
            if (e.x == null or e.y == null) return error.BadArgs;
            via[n_via] = .{ e.x.?, e.y.? };
            n_via += 1;
        }
    }
    diag.field = "end_modifiers";
    const end_mods = if (args.object.get("end_modifiers")) |m| try codec.decodeValue(hostmod.Mods, m, diag) else mods;
    return .{ .drag = .{ .from = from, .to = to, .mods = mods, .end_mods = end_mods, .steps = steps, .hold = hold, .via = via, .n_via = n_via } };
}

const hand_tools = [_]Hand{
    hand("project_get", "Get project", "Read-only JSON snapshot of the project: tempo, tracks (with clips and devices), media. Ticks are 705600 per quarter note.", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .project_get;
        }
    }.f),
    hand("project_undo", "Undo", "Undo one step. Returns {undone:false} when there is nothing to undo.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .undo;
        }
    }.f),
    hand("project_redo", "Redo", "Redo one step. Returns {redone:false} when there is nothing to redo.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .redo;
        }
    }.f),
    hand("project_new", "New project", "Replace the current project with a new empty one. `path` = the `name.3daw` folder it will live in (must not hold a project yet); omitted = a fresh session folder. Unsaved changes are discarded; undo history resets.", struct {
        path: ?[]const u8 = null,
        pub const docs = .{ .path = "Absolute `name.3daw` folder path; omitted = new session folder." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .new_project = a.path };
        }
    }.f),
    hand("project_open_als", "Open Ableton set", "Import an Ableton Live set (.als) into a new project folder and open it (tracks, audio clips, tempo, mixer, VST3/AU plug-ins with their saved settings; media copied/converted). Returns the import report: counts, skipped items, missing samples. Runs on a worker (progress in status_get).", struct {
        path: []const u8,
        folder: ?[]const u8 = null,
        pub const docs = .{ .path = "Absolute path of the .als file.", .folder = "New `name.3daw` project folder; omitted = next to the current project, named after the set." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .open_als = .{ .path = a.path, .folder = a.folder } };
        }
    }.f),
    hand("project_open_aaf", "Open AAF", "Import an AAF file (Pro Tools: File > Export > Selected Tracks as AAF; also Media Composer, Premiere, Resolve, Logic) into a new project folder and open it: the top-level sequence's audio tracks, clips with their source offsets, fades (crossfades become a cut with a fade each side), clip gain (constant and envelopes), track volume/pan, tempo/meter written by 3DAW; embedded media written to WAV, linked WAV/AIFF copied. Markers are listed in the report (3DAW has no markers yet). Returns counts, `skipped` lines and `missing` media. Runs on a worker (progress in status_get).", struct {
        path: []const u8,
        folder: ?[]const u8 = null,
        pub const docs = .{ .path = "Absolute path of the .aaf file.", .folder = "New `name.3daw` project folder; omitted = next to the current project, named after the file." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .open_aaf = .{ .path = a.path, .folder = a.folder } };
        }
    }.f),
    hand("panel_get", "Get panel", "The D53 panel (ZON text) for a plugin uid: the project's override if any, else the user's file. {found:false} when there is none (the generic grid is shown).", struct {
        uid: []const u8,
        pub const docs = .{ .uid = "Plugin uid: CLAP id, VST3 class id (32 hex), AU type:subtype:manufacturer." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .panel = .{ .op = .get, .uid = a.uid } };
        }
    }.f),
    hand("panel_set", "Set panel", "Write a D53 panel (ZON). Validated against the v1 schema first; errors come back as \"line:col: message\". scope user = ~/Library/Application Support/3DAW/panels, project = <project>/panels (synced).", struct {
        uid: []const u8,
        zon: []const u8,
        scope: hostmod.PanelScope = .user,
        pub const docs = .{ .uid = "Plugin uid.", .zon = "Panel ZON text: .{ .plugin = uid, .version = 1, .size = .{ w, h }, .sections = .{ .{ .title, .widgets = .{ .{ .knob = .{ .param, .label } }, … } } } }. Widgets: knob slider toggle menu xy curve meter label group spacer.", .scope = "user (default) or project." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .panel = .{ .op = .set, .uid = a.uid, .zon = a.zon, .scope = a.scope } };
        }
    }.f),
    hand("panel_suggest", "Suggest panel", "Parameters of a loaded plugin grouped by name prefix, plus a starter ZON panel with one section per group (edit it, then panel_set).", struct {
        uid: []const u8,
        pub const docs = .{ .uid = "Plugin uid of a plugin loaded in the project." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .panel = .{ .op = .suggest, .uid = a.uid } };
        }
    }.f),
    // ---- Native instruments (docs/instruments.md). Put one on a track with instrument_set
    // {track, kind: sampler | drums | specimen}; params with fx_set_param (device, param index);
    // zones/pads with zone_* / pad_* commands; these add samples, presets and live readouts.
    hand("instrument_sample_add", "Add a sample", "Make a zone from an audio file (WAV, or MP3/AIFF/FLAC/M4A decoded): on a sampler, a key/velocity zone (default: the whole keyboard, root C3 = 60); on a drum rack, on pad `pad` (default: the first pad without a sample). The same file is imported once per project and reused. Returns {zone, media, pad}.", struct {
        device: core.Id,
        path: []const u8,
        pad: ?u8 = null,
        root: ?u8 = null,
        lo_key: ?u8 = null,
        hi_key: ?u8 = null,
        lo_vel: ?u8 = null,
        hi_vel: ?u8 = null,
        rr: u8 = 0,
        loop: bool = false,
        xfade_ms: f32 = 0,
        pub const docs = .{ .device = "Sampler or drum rack device id.", .path = "Absolute audio file path.", .pad = "Drum rack pad index.", .loop = "Loop the whole sample (sustain loop).", .xfade_ms = "Loop crossfade (ms)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .sample_add, .device = a.device, .path = a.path, .pad = a.pad, .root = a.root, .lo_key = a.lo_key, .hi_key = a.hi_key, .lo_vel = a.lo_vel, .hi_vel = a.hi_vel, .rr = a.rr, .loop = a.loop, .xfade_ms = a.xfade_ms } };
        }
    }.f),
    // ---- Sampler Rack (docs/sampler-rack.md): a drum rack driven by pad notes (36 = C1).
    hand("rack_load", "Load samples into a Sampler Rack", "Load audio files and folders (each folder adds its audio files, sorted by name; WAV, AIFF, FLAC, MP3, M4A) into a Sampler Rack. With `device`: that rack; else with `track`: a new rack on that MIDI track (or its existing rack). Files fill empty pads in order from `note` (default C1 = 36), upward; `replace` makes the first file replace the pad at `note`. One undo step. Returns {device, loaded: [{note, path}], skipped}.", struct {
        paths: []const []const u8,
        device: core.Id = 0,
        track: core.Id = 0,
        note: ?u8 = null,
        replace: bool = false,
        pub const docs = .{ .paths = "Absolute file or folder paths.", .device = "Sampler Rack (drums) device id.", .track = "Track for a new rack when no device is given.", .note = "First pad note (default 36 = C1).", .replace = "Replace the pad at `note` with the first file." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .rack_load, .paths = a.paths, .device = a.device, .track = a.track, .note = a.note, .replace = a.replace } };
        }
    }.f),
    hand("rack_swap", "Swap Sampler Rack pads", "Swap the content (samples, name, choke, params) of the pads at notes `a` and `b`; `copy` copies a onto b instead. Notes stay put. One undo step.", struct {
        device: core.Id,
        a: u8,
        b: u8,
        copy: bool = false,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .rack_swap, .device = a.device, .note = a.a, .b = a.b, .copy = a.copy } };
        }
    }.f),
    hand("rack_pad_set", "Set a Sampler Rack pad", "Change one pad (by note) of a Sampler Rack: name, clear, choke group (0 none, 1-16), gain_db, pan (-1..1), transpose (st), fine (ct), start/end (0..1 of the sample), attack_ms, decay_ms, release_ms, mode (one_shot | gate), reverse. One undo step.", struct {
        device: core.Id,
        note: u8,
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
        mode: ?[]const u8 = null,
        reverse: ?bool = null,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .rack_pad_set, .device = a.device, .note = a.note, .pad_set = .{ .name = a.name, .clear = a.clear, .choke = a.choke, .gain_db = a.gain_db, .pan = a.pan, .transpose = a.transpose, .fine = a.fine, .start = a.start, .end = a.end, .attack_ms = a.attack_ms, .decay_ms = a.decay_ms, .release_ms = a.release_ms, .mode = a.mode, .reverse = a.reverse } } };
        }
    }.f),
    hand("rack_state", "Sampler Rack state", "Every pad of a Sampler Rack with a sample or a name: {device, track, pads: [{note, note_name, index, name, samples: [{media, path, frames}], choke, mode, gain_db, pan, transpose, fine, start, end, attack_ms, decay_ms, release_ms, reverse}]}.", struct {
        device: core.Id,
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .rack_state, .device = a.device } };
        }
    }.f),
    hand("instrument_preset_list", "List instrument presets", "Factory and user presets of a native instrument kind: [{name, kind, factory, category}].", struct {
        kind: []const u8 = "",
        pub const docs = .{ .kind = "sampler, drums, specimen or station (empty = all)." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .preset_list, .kind = a.kind } };
        }
    }.f),
    hand("instrument_preset_load", "Load instrument preset", "Load a preset into a native instrument device: params, zones (factory samples are generated once into the project's media) and pads. One undo step.", struct {
        device: core.Id,
        name: []const u8,
        pub const docs = .{ .name = "Preset name from instrument_preset_list." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .preset_load, .device = a.device, .name = a.name } };
        }
    }.f),
    hand("instrument_preset_save", "Save instrument preset", "Save a native instrument's params, zones and pads as a user preset (JSON in the user's presets folder; samples are referenced by file, not copied).", struct {
        device: core.Id,
        name: []const u8,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .preset_save, .device = a.device, .name = a.name } };
        }
    }.f),
    hand("station_params", "Synth Station parameters", "D194: the parameters of a Synth Station with their fx_set_param index, value, display text, range and choices. Without `query`: the ones the sound uses now; with it: every parameter whose name contains the text (of 965). `available` false = this build has no synth engine (the device is silent, its settings are kept). Oscillator / effect params are 0..1 and take their meaning from the type; setting a type resets them. Cable n: set `Cable n Source`, `Cable n Target` (= target param index + 1) and `Cable n Depth` (-1..1).", struct {
        device: core.Id,
        query: []const u8 = "",
        pub const docs = .{ .query = "Part of a parameter name, e.g. \"filter 1\", \"wavetable\", \"cable 1 \"." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .station_params, .device = a.device, .name = a.query } };
        }
    }.f),
    hand("engine_advance", "Advance the engine (headless)", "Without an audio device (--no-audio): run the engine for `samples` samples, silently, as if the device had pulled them — the playhead, meters and instrument readouts move. Unsupported while an audio device runs.", struct {
        samples: u32,
        pub const docs = .{ .samples = "Samples to run (≤ 10 s at the project rate)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .advance, .samples = a.samples } };
        }
    }.f),
    hand("instrument_readout", "Instrument readout", "Live engine values of a native instrument: sampler {level, voices, last_key}, drums {level, last_pad}, specimen {level, centroid_hz, lfo} (what the Alien Studio orbs draw), station {available, level, voices, last_key}.", struct {
        device: core.Id,
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .instrument = .{ .op = .readout, .device = a.device } };
        }
    }.f),
    // ---- D27/D68 areas + workspaces (areas_view.zig). Area ids are the ui_get_tree ids
    // `area.<name>` (or just `<name>`, or an editor name = the first area showing it).
    hand("area_list", "List areas", "The active workspace's area tree: splits, areas (editor, rect, zoom, focused/maximised) and floating/detached areas.", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .{ .area = .{ .op = "area_list" } };
        }
    }.f),
    hand("area_split", "Split area", "Split an area in two (D27). dir vertical = side by side, horizontal = stacked; the new area takes `frac` of the space, on the right/bottom (side left/top = before). Returns the new area id and the tree.", struct {
        area: []const u8,
        dir: []const u8 = "vertical",
        frac: f32 = 0.5,
        editor: []const u8 = "",
        side: []const u8 = "",
        pub const docs = .{ .area = "Area id (area.main) or editor name.", .dir = "vertical (side by side) or horizontal (stacked).", .frac = "Share of the new area, 0.05..0.95.", .editor = "Editor of the new area: arrangement session device_chain clip mixer browser info overview groove_pool tool empty (default: browser for singleton editors, else the same).", .side = "left/top = the new area goes first." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "area_split", .area = a.area, .dir = a.dir, .frac = a.frac, .editor = a.editor, .side = a.side } };
        }
    }.f),
    hand("area_join", "Join areas", "Blender-style join: `area` takes over the space of its neighbour `other` (siblings, next to each other).", struct {
        area: []const u8,
        other: []const u8,
        pub const docs = .{ .area = "The area that stays.", .other = "The neighbour that goes." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "area_join", .area = a.area, .other = a.other } };
        }
    }.f),
    hand("magic", "3MAGIC grid", "D107/D108 3MAGIC workspace (the alchemy grid; open it with workspace_switch \"3MAGIC\" or an area with editor \"magic\"). op: state | tool (name = module, waterway, cable, dam, raise, lower, erase, or a module type: cauldron, mortar, heat sink, filter, vial) | place (module at x,y) | route (name = waterway|cable, from x,y to x2,y2: an L path, auto-joining; z / z2 = piece base height at the start / end, default the ground, z2 defaults to z; slopes are inserted between them and raised pieces get pillars or poles) | lift (pump on the channel climb at x,y; name = off to remove; without a lift balls roll back down a climb) | height (n = the route end's height offset over the ground, like Shift-drag / PgUp / PgDn) | dam (toggle on the channel at x,y; name = n|e|s|w edge) | land (raise at x,y..x2,y2; name = lower to lower) | erase (top element at x,y) | flip | rotate | step (advance the essence balls n seconds) | preview (ghost of the current tool at x,y; with x2,y2 a ghost route from x,y; name = clear). D110 sound pipeline (balls are a view of DAW data, positions a pure function of song time; several sources and outputs per map): source (a pattern source on the channel tile x,y, new or the one there: its own MIDI track 3MAGIC Source [n] + a looping 1-bar pattern clip; name = steps in sixteenths, x hit / X accent / 1-9 velocity tenths, off removes; n = MIDI key) | output (output on the channel tile x,y = a real track 3MAGIC Out [n]; name = specimen | drums (the factory kit) | sampler, off removes; a ball plays at the first output it reaches) | vial (on the channel tile x,y: name = filter, n = Hz, a real EQ high-cut on the output | pitch, n = semitones | velocity, n = dB on the note velocity | delay, n = echo interval beats, z = repeats: echo balls | chord, n = 0 major, 1 minor, 2 power, 3 maj7, 4 min7, 5 sus4 | arp, n = notes per beat, z = steps | reverb, n = send dB to the 3MAGIC Reverb return | off) | flow (n = speed, 1 = cruise; name = off | half | beat | bar travel snap) | click (one ball now from the selected source or the one on x,y: a note at the playhead into its 3MAGIC live clip; n = key) | select (the source on x,y: the step editor shows it, its track is armed for MIDI keys) | steps (step editor: x = step 0..15, n = velocity 0..127, 0 = off; or name = 16 steps as text) | key (n = MIDI key, z = velocity: played as if from a hardware MIDI keyboard into the armed source) | transport (name = play | stop | start: stop returns to where play began | pause: stop stays put) | cauldron (stub synth panel: name = an ingredient ember | moss | frost | quartz | spore | bone | salt, or clear; brews the current patch) | patch (name = path of a ZON patch from the cauldron panel to load as the current patch, or save:<path>) | make_ball (the current patch becomes a ball type: a source on x,y and an output on x2,y2 playing the patch; name = steps) | balls (ball positions at song time n beats) | mode (name = locked | free: the old free-running balls, for A/B only). Each output's arrivals (emit + travel, through the vials passed) are written to its 3MAGIC arrivals clip. Tiles are map coordinates (20 x 16). Returns the map state with pipeline: sources (steps, travel, reaches), outputs (instrument, patch, arrivals, arrivals_hash, synced), vials, cauldron (ingredients, patch ZON), ball_positions.", struct {
        op: []const u8,
        name: []const u8 = "",
        x: i32 = 0,
        y: i32 = 0,
        x2: i32 = 0,
        y2: i32 = 0,
        n: f32 = 0,
        z: i32 = -1,
        z2: i32 = -1,
        pub const docs = .{ .op = "state | tool | place | route | lift | height | dam | land | erase | flip | rotate | step | preview | source | output | vial | flow | click | balls | mode | select | steps | key | transport | cauldron | patch | make_ball", .name = "Tool / module type, route kind, dam edge, lower, off, pattern steps, instrument, vial kind, snap or mode.", .x = "Tile x.", .y = "Tile y.", .x2 = "Route / land end x.", .y2 = "Route / land end y.", .n = "Seconds to step, the height offset, MIDI key, vial value (Hz / semitones), flow speed, or the song time in beats (balls).", .z = "Route start height (units; ground is 2, a terrace step is 2).", .z2 = "Route end height (units)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            var op_buf: []const u8 = "magic_state";
            inline for (.{ "state", "tool", "place", "route", "lift", "height", "dam", "land", "erase", "flip", "rotate", "step", "preview", "source", "output", "vial", "flow", "click", "balls", "mode", "select", "steps", "key", "transport", "cauldron", "patch", "make_ball" }) |o| {
                if (std.mem.eql(u8, a.op, o)) op_buf = "magic_" ++ o;
            }
            const zbits: u64 = @as(u64, @intCast(std.math.clamp(a.z + 1, 0, 255))) | @as(u64, @intCast(std.math.clamp(a.z2 + 1, 0, 255))) << 16;
            return .{ .area = .{ .op = op_buf, .name = a.name, .rect = .{ @floatFromInt(a.x), @floatFromInt(a.y), @floatFromInt(a.x2), @floatFromInt(a.y2) }, .size = a.n, .device = zbits } };
        }
    }.f),
    hand("area_set", "Set area", "Change one area: its editor, show/hide (also splits such as area.left), size in pt, per-area zoom (0.75..2), the device a tool area shows, or an action: focus, maximize (toggle), swap (alt editors), toggle (show/hide or collapse to its strip).", struct {
        area: []const u8,
        editor: []const u8 = "",
        visible: ?bool = null,
        size: f32 = 0,
        zoom: f32 = 0,
        device: core.Id = 0,
        action: []const u8 = "",
        pub const docs = .{ .area = "Area id.", .editor = "New editor.", .visible = "Show or hide.", .size = "Size along its split in pt.", .zoom = "Per-area zoom.", .device = "Device id for a tool area (0 = follow the selection).", .action = "focus | maximize | swap | toggle." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "area_set", .area = a.area, .editor = a.editor, .visible = a.visible, .size = a.size, .zoom = a.zoom, .device = a.device, .name = a.action } };
        }
    }.f),
    hand("area_float", "Float / detach / dock area", "D68: mode float = over the window at x,y,w,h; detach = its own OS window (w,h); dock = back into the tree next to `other` on `side` (left right top bottom center=swap), or where it came from when `other` is empty.", struct {
        area: []const u8,
        mode: []const u8 = "float",
        x: ?f32 = null,
        y: ?f32 = null,
        w: ?f32 = null,
        h: ?f32 = null,
        other: []const u8 = "",
        side: []const u8 = "",
        frac: f32 = 0.35,
        pub const docs = .{ .area = "Area id.", .mode = "float | detach | dock.", .x = "Float x (window pt).", .y = "Float y.", .w = "Width.", .h = "Height.", .other = "Dock target area.", .side = "Dock side.", .frac = "Share the docked area takes." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            const r: ?[4]f32 = if (a.w != null and a.h != null) .{ a.x orelse 60, a.y orelse 80, a.w.?, a.h.? } else null;
            return .{ .area = .{ .op = "area_float", .area = a.area, .name = a.mode, .rect = r, .other = a.other, .side = a.side, .frac = a.frac } };
        }
    }.f),
    hand("area_close", "Close area", "Remove an area (its neighbours grow into its space); the last area cannot be closed.", struct {
        area: []const u8,
        pub const docs = .{ .area = "Area id." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "area_close", .area = a.area } };
        }
    }.f),
    hand("workspace_list", "List workspaces", "Open workspaces (the shown one in `active`; D122: the top bar's workspace menu, ui_click transport.layouts, lists them all) and the presets on disk (design/presets, the user's workspaces folder). A fresh start shows arrange_session (D122).", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .{ .area = .{ .op = "workspace_list" } };
        }
    }.f),
    hand("workspace_switch", "Switch workspace", "Show a workspace, opening the preset if needed: id or label, e.g. arrange_session / \"Arrange + Session\", 3daw_default.", struct {
        name: []const u8,
        pub const docs = .{ .name = "Preset id or label." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "workspace_switch", .name = a.name } };
        }
    }.f),
    hand("workspace_save", "Save workspace", "Save the active workspace (tree, floats, sizes, keys) as a user preset in ~/Library/Application Support/3DAW/workspaces; it becomes a tab. Returns its id.", struct {
        name: []const u8 = "",
        pub const docs = .{ .name = "Label (default: the current tab's)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "workspace_save", .name = a.name } };
        }
    }.f),
    hand("workspace_reset", "Reset workspace", "Put the active workspace back to its preset file's layout.", NoArgs, .{ .destructive = true }, struct {
        fn f(_: NoArgs) Request {
            return .{ .area = .{ .op = "workspace_reset" } };
        }
    }.f),
    // ---- EQ v2 (D61)
    hand("eq_add_band", "EQ add band", "Add a band to an EQ device in its first free slot (24 slots). Returns {band}. Shapes: bell low_shelf high_shelf low_cut high_cut notch band_pass tilt_shelf flat_tilt; place: stereo left right mid side; dyn = dynamic band (threshold/range). Change it later with eq_set_band (partial).", @FieldType(hostmod.EqRequest, "add"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .eq = .{ .add = a } };
        }
    }.f),
    hand("eq_remove_band", "EQ remove band", "Remove (free) band slot `band` of an EQ device.", @FieldType(hostmod.EqRequest, "remove"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .eq = .{ .remove = a } };
        }
    }.f),
    hand("eq_solo", "EQ band solo", "Listen to one band (Pro-Q solo: the band-filtered input; a cut plays what it removes). band omitted = solo off. Not an edit, not saved.", @FieldType(hostmod.EqRequest, "solo"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .eq = .{ .solo = a } };
        }
    }.f),
    hand("eq_analyzer", "EQ analyzer snapshot", "Analyzer data of an EQ device as numbers: `cols` log-spaced columns 10 Hz–30 kHz with pre/post spectrum (dBFS, tilted by the device's analyzer tilt), peak hold, the collision track's spectrum and overlap 0..1, the summed EQ curve (dB), live dynamic gain per band, output peak, latency. The analyzer runs while asked: call twice ~0.2 s apart while audio plays for a fresh frame.", @FieldType(hostmod.EqRequest, "analyzer"), .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .eq = .{ .analyzer = a } };
        }
    }.f),
    // ---- Tune (D82, D87; docs/tune.md)
    hand("tune_analyse", "Tune analyse clips", "Analyse a Tune device's clips (clip 0 = every clip on its track) with SwiftF0: caches the pitch curve for the graph editor and replaces those clips' graph notes with the segmenter's notes (one undo step). Returns {clips, notes}. Edit notes with tune_note_set / tune_note_split / tune_note_remove / tune_note_add.", @FieldType(hostmod.TuneRequest, "analyse"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .tune = .{ .analyse = a } };
        }
    }.f),
    hand("tune_learn", "Tune learn voicing", "Learn this singer's voicing calibration (D87) from the Tune device's clips: SwiftF0 teaches the live detector which frames are voice. Stored in the device (hidden params), saved with the project and shared in collab; used by Live mode. Returns {learned, curve}.", @FieldType(hostmod.TuneRequest, "learn"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .tune = .{ .learn = a } };
        }
    }.f),
    hand("tune_forget", "Tune default voicing", "Put a Tune device back on the default voicing calibration.", @FieldType(hostmod.TuneRequest, "forget"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .tune = .{ .forget = a } };
        }
    }.f),
    hand("tune_curve", "Tune pitch curve", "The analysed pitch curve of one clip (run tune_analyse first): source frames, MIDI pitch (0 = none), voicing confidence 0..1, decimated to max_points; plus the clip's graph notes.", @FieldType(hostmod.TuneRequest, "curve"), .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .tune = .{ .curve = a } };
        }
    }.f),
    hand("tune_preset", "Tune preset", "Apply a Tune factory preset by name (one undo step): Hard tune, Natural, Gentle, Robot, Vibrato voice, Chipmunk. Key, scale, mode and the voicing curve stay.", @FieldType(hostmod.TuneRequest, "preset"), .{}, struct {
        fn f(a: anytype) Request {
            return .{ .tune = .{ .preset = a } };
        }
    }.f),
    hand("automation_record", "Automation record", "Arm/disarm automation recording: while playing, knob/fader drags (and plugin editor touches) write points into the parameter's automation lane, ≤ 1 point per 10 ms, one undo step per gesture. touch = only while touching; latch = keeps writing the last value until stop.", struct {
        on: bool,
        mode: hostmod.RecordMode = .touch,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .auto_record = .{ .on = a.on, .mode = a.mode } };
        }
    }.f),
    hand("dialog_answer", "Answer the next file dialog", "File dialogs (save as, open, export / render destination, import, Save as panel, the Sampler Rack's Pick files…) never block over MCP (a dialog raised by MCP work answers from a test stub, never a panel on screen): this queues the answer for the next one: `paths` (one for a save dialog, several for open) or none = cancel. Answers are used in order. Returns {queued, last: {save, kind, title, answered} of the latest dialog asked}.", struct {
        paths: []const []const u8 = &.{},
        pub const docs = .{ .paths = "Absolute paths the user \"chose\"; empty = Cancel." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .dialog_answer = .{ .paths = a.paths } };
        }
    }.f),
    // ---- R27 H3: the History panel (docs/tests/history-panel/report.md)
    hand("history_get", "History graph", "R27/D131: the project's history as the History panel draws it: branches (the project's own line, every Save As, every Save a Copy, every fork: name, kind, base node, tip node, current), milestones (saves, named versions, Save As / copy points, app sessions, recoveries, forks, merges, the head), lanes (one per line through the DAG; unnamed side lines are undone steps edited past) and the folded runs of actions between milestones. all=true also lists every node (id, parent, lane, label, time).", struct {
        all: bool = false,
        pub const docs = .{ .all = "List every node too (large histories: thousands)." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .get, .all = a.all } };
        }
    }.f),
    hand("history_jump", "Jump in history", "The project becomes the state at history node `node` (any node, on any branch). The next edit continues from there; from a node no branch reaches, it starts a new branch \"Fork n\". project_undo right after a jump jumps back (panel actions undo like Photoshop's History). Returns the graph summary.", struct {
        node: u32,
        pub const docs = .{ .node = "Node id (history_get)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .jump, .node = a.node } };
        }
    }.f),
    hand("history_travel", "Travel in time order", "⌥⌘Z / ⇧⌥⌘Z: the state recorded just before (back) or after (forward) the current one, in time order across every branch (Vim's g- / g+), so steps undone and edited past are reachable. Error at either end.", struct {
        forward: bool = false,
        pub const docs = .{ .forward = "false = back (⌥⌘Z), true = forward (⇧⌥⌘Z)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = if (a.forward) .forward else .back } };
        }
    }.f),
    hand("history_branch", "Switch / rename a branch", "Make a branch current (the project goes to its tip), or rename it (`rename` set). `branch` = index or name (history_get).", struct {
        branch: []const u8,
        rename: ?[]const u8 = null,
        pub const docs = .{ .branch = "Branch index (\"0\") or name.", .rename = "New name (then the branch is only renamed, not switched to)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            if (a.rename) |n| return .{ .history = .{ .op = .rename_branch, .branch = a.branch, .name = n } };
            return .{ .history = .{ .op = .switch_branch, .branch = a.branch } };
        }
    }.f),
    hand("history_fork", "Fork from a node", "Start a named branch at `node` (default: the current state) and continue there; the next edit grows the branch, every other branch keeps its steps.", struct {
        node: ?u32 = null,
        name: []const u8 = "",
        pub const docs = .{ .node = "Node id; omitted = the current state.", .name = "Branch name; empty = \"Fork n\"." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .fork, .node = a.node, .name = a.name } };
        }
    }.f),
    hand("history_name", "Name a version", "Name the state at `node` (default: the current one) as a version: a milestone on the timeline. An empty name removes it.", struct {
        node: ?u32 = null,
        name: []const u8,
        pub const docs = .{ .node = "Node id; omitted = the current state.", .name = "Version name (48 bytes at most)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .name, .node = a.node, .name = a.name } };
        }
    }.f),
    hand("project_save_copy", "Save a Copy", "D131/D132: write a complete project of its own to `path` (a new name.3daw folder: project, every media file the history uses, plug-in states, and its own history up to now; nothing shared by reference) and link the two: this history gets a branch stub named after the copy and a link to it, the copy's history a link to its origin (history_get `links`). The project stays where it is. Save As (project_save to another folder) is a branch too: the project continues as the new name.", struct {
        path: []const u8,
        pub const docs = .{ .path = "Absolute path of the copy's name.3daw folder." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .save_copy, .path = a.path } };
        }
    }.f),
    hand("history_link", "Linked projects (D132)", "A link of history_get `links` (`link` = index or name): open = open that project (it replaces this one), locate = it is at `path` now (checked by project id; both projects remember the new place), search = look for it by project id near both projects. A missing link shows greyed in the History panel.", struct {
        link: []const u8 = "0",
        op: []const u8 = "open",
        path: []const u8 = "",
        pub const docs = .{ .link = "Link index (\"0\") or the linked project's name.", .op = "open | locate | search", .path = "locate: the linked project's name.3daw folder." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            const op: @FieldType(hostmod.HistoryRequest, "op") = if (std.mem.eql(u8, a.op, "locate")) .locate_link else if (std.mem.eql(u8, a.op, "search")) .search_link else .open_link;
            return .{ .history = .{ .op = op, .branch = a.link, .path = a.path } };
        }
    }.f),
    // ---- R27 H4: compare, merge, cherry-pick, A/B (docs/tests/history-merge/report.md)
    hand("history_compare", "Compare two versions", "R27 H4: what differs between the states of two history nodes (any branches): tracks, clips, devices, automation, contents (notes, warp markers …) and project settings, each added / removed / changed with its changed fields (before → after), plus the mini-arrangement data (track rows, clip boxes in A and B). Opens in the History panel. Nothing moves.", struct {
        a: ?u32 = null,
        b: u32,
        limit: u32 = 200,
        pub const docs = .{ .a = "Node A; omitted = the current state.", .b = "Node B.", .limit = "Most items listed (counts are always complete)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .compare, .node = a.a, .node_b = a.b, .limit = a.limit } };
        }
    }.f),
    hand("history_merge", "Merge a branch", "R27 H4: bring a branch's changes into the current branch: a three-way merge from the common ancestor, field by field. Changes only the other branch made apply automatically; a field both changed to different values (or an entity one side removed and the other edited, or an order both reordered) is a conflict, kept as mine unless listed in `theirs` (or all_theirs). The merge is one undo step and a node with two parents. dry_run = only list the plan (it opens in the History panel).", struct {
        branch: ?[]const u8 = null,
        node: ?u32 = null,
        theirs: []const u32 = &.{},
        all_theirs: bool = false,
        dry_run: bool = false,
        pub const docs = .{ .branch = "Branch index or name to merge (its tip).", .node = "Or any node to merge.", .theirs = "Conflict indices (from a dry run) that take theirs.", .all_theirs = "Every conflict takes theirs.", .dry_run = "Plan only." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .merge, .branch = a.branch, .node_b = a.node, .theirs = a.theirs, .all_theirs = a.all_theirs, .dry_run = a.dry_run } };
        }
    }.f),
    hand("history_pick", "Cherry-pick", "R27 H4: apply one action (node `node`: its own change) or a stretch of actions (`from` → `node`, e.g. a milestone's segment) from any branch onto the current state, as one undo step. The same three-way rule as history_merge (base = `from`): conflicts keep mine unless taken in `theirs`.", struct {
        node: u32,
        from: ?u32 = null,
        theirs: []const u32 = &.{},
        all_theirs: bool = false,
        dry_run: bool = false,
        pub const docs = .{ .node = "The (last) action to pick.", .from = "The state the picked change starts from (an ancestor of `node`); omitted = `node`'s parent (one action).", .theirs = "Conflict indices that take theirs.", .all_theirs = "Every conflict takes theirs.", .dry_run = "Plan only." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .pick, .node = a.from, .node_b = a.node, .theirs = a.theirs, .all_theirs = a.all_theirs, .dry_run = a.dry_run } };
        }
    }.f),
    hand("history_ab", "A/B two versions by ear", "R27 H4: render the same range of two history nodes offline (render), then switch which one is heard instantly (select; at the same position while playing). play / stop go through the app's normal output, only when asked. state = what is rendered and selected, with RMS of each and the peak of their difference. out_dir writes A.wav / B.wav too.", struct {
        op: []const u8 = "state",
        a: ?u32 = null,
        b: ?u32 = null,
        which: u8 = 0,
        start: ?i64 = null,
        end: ?i64 = null,
        out_dir: []const u8 = "",
        pub const docs = .{ .op = "render | select | play | stop | state.", .a = "render: node A (omitted = the open compare's A, else the current state).", .b = "render: node B (omitted = the open compare's B).", .which = "select: 0 = A, 1 = B.", .start = "render: range start (ticks); omitted = 0.", .end = "render: range end (ticks); omitted = the end of the longer of the two songs.", .out_dir = "render: also write A.wav and B.wav here." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .ab, .ab_op = a.op, .node = a.a, .node_b = a.b, .which = a.which, .start = a.start, .end = a.end, .out_dir = a.out_dir } };
        }
    }.f),
    hand("history_panel", "Show / hide the History panel", "Show (true) or hide (false) the History panel (a dockable area; closed by default; ⇧⌘H, the workspace menu, ⇧Space \"History\"). Omitted = toggle. Returns {shown}.", struct {
        show: ?bool = null,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .history = .{ .op = .panel, .show = a.show } };
        }
    }.f),
    hand("recovery_answer", "Answer the crash-recovery offer", "D119: recover (or discard) the unsaved work of a crashed session that `status_get.project.offer` names, as the recovery dialog's buttons do. R27: the work comes back with its whole undo history, at its newest complete step. Error when nothing is offered.", struct {
        recover: bool = true,
        pub const docs = .{ .recover = "true = Recover, false = Discard." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .recovery_answer = .{ .recover = a.recover } };
        }
    }.f),
    hand("clip_reverse", "Reverse clips", "Live's R: each audio clip plays its window backwards. A reversed copy of the sample is rendered off the UI thread (`<name>-R.wav`, shared with peers), then swapped in as one undo step per clip; fades swap ends, warp markers and gain points mirror. Reversing again uses the original sample. wait=false returns at once (status shows progress).", struct {
        clips: []const core.Id,
        wait: bool = true,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .clip_reverse = .{ .clips = a.clips, .wait = a.wait } };
        }
    }.f),
    hand("arrange_edit", "Arrangement edit", "Live-style arrangement edit on the main playlist of `tracks`, one undo step (docs/live-workflow.md). Ops: split (at the range edges, or at `start` when end = start), crop, clear, delete_time, insert_silence, duplicate_time, duplicate (range → copy after it; or `clips` → copies after them), paste_range (copy the range of `tracks` — or `clips` — to `track` at `at`, replacing what is there), nudge (`clips` by `delta`), fades / delete_fades (range or `clips`), consolidate (MIDI clips in the range → one clip), deactivate (split at the range edges, then switch its MIDI clips off, or on when all are off; or `clips`), insert_midi_clip (an empty MIDI clip over the range on each MIDI track of `tracks` with none there), move (D118 arrows: the range's material — cut at its edges — or `clips` by `delta` and onto `to`, one destination per track of `tracks`; what it lands on is replaced), copy (⌥-drag: as move, but copies land there and the originals stay; one step named \"duplicate clips\"), stretch (D118 Shift-drag: `clips` spanning start..end are warped to span `at`..`at`+`span`). Returns {count, start, end} (the range to select next).", struct {
        op: core.arrange.Op,
        tracks: []const core.Id = &.{},
        start: core.Tick = 0,
        end: core.Tick = 0,
        clips: []const core.Id = &.{},
        delta: core.Tick = 0,
        track: core.Id = 0,
        at: core.Tick = 0,
        span: core.Tick = 0,
        to: []const core.Id = &.{},
        new_tracks: bool = false,
        pub const docs = .{ .new_tracks = "move / copy: onto new tracks (one per entry of `tracks`, same kind), as dropping below the last track.", .op = "Edit to run.", .tracks = "Track ids the time range applies to.", .start = "Range start (ticks).", .end = "Range end (ticks).", .clips = "Clip ids (duplicate / nudge / move / stretch / fades / paste_range without a range).", .delta = "Nudge / move distance (ticks, signed).", .track = "paste_range: first destination track.", .at = "paste_range: destination time; stretch: new start (ticks).", .span = "stretch: new length of the clips' joint span (ticks).", .to = "move / copy: destination track per entry of `tracks` (empty = same tracks)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .arrange = .{ .op = a.op, .tracks = a.tracks, .range = .{ .start = a.start, .end = a.end }, .clips = a.clips, .delta = a.delta, .track = a.track, .at = a.at, .span = a.span, .to = a.to, .new_tracks = a.new_tracks } };
        }
    }.f),
    hand("session_share", "Share project", "Start co-editing (D14): returns a ticket (`3daw1.…`) another 3DAW joins with session_join. While shared, every edit goes through the shared document; undo/redo are per user.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .session_share;
        }
    }.f),
    hand("session_join", "Join shared project", "Join a shared project from its ticket into a new project folder; media arrive in the background (see session_status). Replaces the current project.", struct {
        ticket: []const u8,
        folder: ?[]const u8 = null,
        pub const docs = .{ .ticket = "Ticket from session_share (3daw1.…).", .folder = "New `name.3daw` folder; omitted = next to the current project." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .session_join = .{ .ticket = a.ticket, .folder = a.folder } };
        }
    }.f),
    hand("session_leave", "Leave session", "Stop co-editing; the current project continues locally (fresh local undo history).", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .session_leave;
        }
    }.f),
    hand("session_status", "Session status", "Co-editing state: role (none/host/guest), ticket (host), connected peers with cursors/selection, media transfer progress.", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .session_status;
        }
    }.f),
    hand("session_chat", "Session chat", "Chat messages (oldest first) and the shared project notes of the co-editing session; `unread` = others' messages not yet seen in the Chat panel.", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .{ .session_collab = .chat };
        }
    }.f),
    hand("session_chat_send", "Send chat message", "Post a message to the session chat as this user (stored in the shared document, reaches peers that are offline later, never undone).", struct {
        text: []const u8,
        pub const docs = .{ .text = "Message, up to 4000 bytes (longer is clipped)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .session_collab = .{ .chat_send = a.text } };
        }
    }.f),
    hand("session_notes_set", "Set session notes", "Replace the shared project notes (key, tempo ideas, to-dos); last writer wins, not undoable.", struct {
        text: []const u8,
        pub const docs = .{ .text = "Notes text, up to 16000 bytes." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .session_collab = .{ .notes_set = a.text } };
        }
    }.f),
    hand("session_offline", "Work offline", "Close the session's links and stop reconnecting (on = true), or reconnect (on = false). Edits made offline queue in the document and sync on reconnect; session_status shows link.pending.", struct {
        on: bool,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .session_collab = .{ .offline = a.on } };
        }
    }.f),
    hand("project_save", "Save project", "Save the project to a `name.3daw` folder (project_json + media/). Runs on a worker: the window stays live, status_get shows progress, the call returns when saved.", PathArgs, .{}, struct {
        fn f(a: PathArgs) Request {
            return .{ .save = a.path };
        }
    }.f),
    hand("project_open", "Open project", "Open a `name.3daw` project folder, replacing the current project. Loads on a worker (window stays live, progress in status_get); returns when the project is in.", PathArgs, .{ .destructive = true }, struct {
        fn f(a: PathArgs) Request {
            return .{ .open = a.path };
        }
    }.f),
    hand("transport_play", "Play", "Start playback from the playhead.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .{ .transport = .play };
        }
    }.f),
    hand("transport_stop", "Stop", "Stop playback (and recording).", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .{ .transport = .stop };
        }
    }.f),
    hand("transport_locate", "Locate", "Move the playhead.", struct {
        tick: core.Tick,
        pub const docs = .{ .tick = "Playhead position in ticks (705600 per quarter note)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .locate = a.tick } };
        }
    }.f),
    hand("transport_record", "Record", "Turn global record on/off; record-armed tracks record while playing.", struct { on: bool }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .record = a.on } };
        }
    }.f),
    hand("transport_loop", "Loop", "Turn the loop on/off and optionally set its range (ticks).", struct { on: bool, start: ?core.Tick = null, end: ?core.Tick = null }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .loop = .{ .on = a.on, .start = a.start, .end = a.end } } };
        }
    }.f),
    hand("transport_metronome", "Metronome", "Metronome (Live's O) on/off and optionally its level in dB (-60..6). It clicks on every beat while playing, the bar's first beat higher; renders and exports never include it.", struct { on: bool, level_db: ?f32 = null }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .metronome = .{ .on = a.on, .level_db = a.level_db } } };
        }
    }.f),
    // ---- Live workflow gaps (docs/live-gaps.md)
    hand("transport_punch", "Punch-In / Punch-Out", "Live's punch switches. The loop brace is the punch range: with punch-in a recording starts only at the brace start, with punch-out it ends at the brace end (playback goes on). Sample-accurate and latency-compensated, so the take lands exactly on the brace. Omitted = unchanged. Returns both states.", struct {
        in: ?bool = null,
        out: ?bool = null,
        pub const docs = .{ .in = "Punch-In on/off.", .out = "Punch-Out on/off." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .punch = .{ .in = a.in, .out = a.out } } };
        }
    }.f),
    hand("transport_nudge", "Tempo Nudge", "Live's Nudge buttons: dir -1 / +1 bends the tempo 5 % slower / faster while held (the project tempo and the tempo field stay), 0 releases. Returns {nudge, tempo}.", struct {
        dir: i8,
        pub const docs = .{ .dir = "-1 = Nudge Down held, +1 = Nudge Up held, 0 = released." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .nudge = a.dir } };
        }
    }.f),
    hand("transport_link", "Ableton Link", "D139: Live's Link switch and Settings ▸ Link. `on` joins / leaves the Link session on this network (tempo both ways, Play waits for the session's next bar and the transport stays on its phase, quantum = one bar); `start_stop` = Start Stop Sync (Play / Stop shared with the session). Omitted = unchanged. Returns {available, on, start_stop, peers, tempo, session_tempo, quantum, session_playing, playing, waiting, session_beat, session_phase, beat, last_local_beat, last_session_beat, last_beat_at_us (the transport's and the session's beat at the last audio block, and its session time), phase_err_us, corrections (glides + jumps), glides (D145: drift glided out by a playback-rate trim of at most 0.25 %), jumps (playhead moves: errors over 20 ms), trim_ppm (the last block's rate trim), headless_clock}; `available` is false without the Link SDK (web build).", struct {
        on: ?bool = null,
        start_stop: ?bool = null,
        drift_ms: ?f64 = null,
        pub const docs = .{ .on = "Link on / off.", .start_stop = "Start Stop Sync on / off.", .drift_ms = "Test: move the playing transport by this many ms at the next audio block, as a stall would (the phase correction then takes it out)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .link = .{ .on = a.on, .start_stop = a.start_stop, .drift_ms = a.drift_ms } } };
        }
    }.f),
    hand("transport_overdub", "MIDI Arrangement Overdub", "Live's Overdub switch (+): on, recorded MIDI merges into the arrangement clip already under it instead of laying a new clip over it. Omitted = toggle. Returns {overdub}.", struct {
        on: ?bool = null,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .overdub = a.on } };
        }
    }.f),
    hand("session_record", "Session Record", "Live's Session Record button: every armed track records a new clip into `scene` (omitted: the first scene), or the next scene down whose slots are all free, or a new scene; called while recording it ends the recording on the next quantisation line and the clips play on. Returns {recording: [{track, scene}]}.", struct {
        scene: ?core.Id = null,
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .session_record = a.scene } };
        }
    }.f),
    hand("transport_tap_tempo", "Tap Tempo", "One Tap Tempo tap (the T key / TAP button). From the second tap in a row the song tempo is 60 s over the average of the last (up to four) intervals; a pause over 2 s starts over. Taps in a row are one undo step. Returns {bpm} (null until the second tap).", struct {
        at_ms: ?f64 = null,
        pub const docs = .{ .at_ms = "The tap's time in ms on any monotonic clock (scripted taps); omitted = now." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .tap_tempo = a.at_ms } };
        }
    }.f),
    hand("midi_capture", "Capture MIDI", "Live's Capture MIDI: the phrase just played on the MIDI input (recording or not, back to the first silence over 8 s) becomes a looping MIDI clip, one undo step. Played against the running transport, notes keep their song positions and the clip spans whole bars. Played stopped, the tempo is guessed and set, the first note lands on the clip start at the playhead's bar, and the loop is a power of two bars. Returns {clip, track, notes, tempo, start, length}.", struct {
        track: ?core.Id = null,
        pub const docs = .{ .track = "MIDI track; omitted = the first armed MIDI track, else the first MIDI track." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .capture_midi = a.track } };
        }
    }.f),
    hand("midi_input_send", "Send live MIDI input", "Play MIDI messages into the live input, as a keyboard would (armed MIDI tracks hear them; Capture MIDI and recording see them). Headless (--no-audio) the engine runs between messages so each plays at its `at_ms`, then `tail_ms` more; with an audio device they are sent at once. Returns {sent, playhead}.", struct {
        events: []const @import("host.zig").MidiEvent,
        tail_ms: f64 = 0,
        pub const docs = .{ .events = "Messages {at_ms, status, data1, data2}, e.g. {at_ms:0,status:144,data1:60,data2:100} note-on, status 128 note-off; at_ms from the first, ascending.", .tail_ms = "Run on this long after the last message (headless)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .live = .{ .midi_input = .{ .events = a.events, .tail_ms = a.tail_ms } } };
        }
    }.f),
    // ---- D75 Session view (launching is a transport action, not an undo step)
    hand("session_clip_launch", "Launch session clip", "Press a session clip's launch button (release: let go of it, for gate/repeat clips). Its launch mode and quantisation apply: it starts on the next grid line of song time, sample-accurate; a stopped transport starts at once.", struct {
        clip: core.Id,
        release: bool = false,
        pub const docs = .{ .clip = "Session clip id (a clip in a scene's slot).", .release = "true: release the button (gate stops, repeat ends)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .clip_launch = .{ .clip = a.clip, .release = a.release } } };
        }
    }.f),
    hand("session_track_stop", "Stop track clip", "A track's clip stop button: its session clip stops at the next global quantisation line. The track stays on the session until back-to-arrangement.", struct { track: core.Id }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .track_stop = a.track } };
        }
    }.f),
    hand("session_scene_launch", "Launch scene", "Launch every clip in a scene's row; tracks whose slot there is empty stop.", struct { scene: core.Id }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .scene_launch = a.scene } };
        }
    }.f),
    hand("session_stop_all", "Stop all clips", "Stop every session clip at the next global quantisation line.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .{ .transport = .session_stop_all };
        }
    }.f),
    hand("session_back_to_arrangement", "Back to arrangement", "Every track that follows the session plays the arrangement again, at once.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .{ .transport = .back_to_arrangement };
        }
    }.f),
    hand("session_capture", "Capture session to arrangement", "on: everything the session plays from now on is written into the arrangement (one clip per loop pass, at the song position it played) when each clip stops; off: stop capturing (open clips are written).", struct { on: bool }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .session_capture = a.on } };
        }
    }.f),
    hand("session_slot_record", "Record into slot", "Record into an empty session slot: arms the track, starts recording (and the transport). Call again with the same slot to finish at the next quantisation line; the new clip then launches.", struct { track: core.Id, scene: core.Id }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .transport = .{ .slot_record = .{ .track = a.track, .scene = a.scene } } };
        }
    }.f),
    hand("status_get", "Status", "Playhead (ticks), playing, recording, loop, per-track peak meters (dBFS) and `job` {kind, progress 0..1, queued} while a render/save/open runs. `project`: unsaved changes, crash-recovery backup state, and a pending `offer` to recover a crashed session's unsaved work (answered in the recovery dialog).", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .status;
        }
    }.f),
    hand("media_import", "Import audio", "Import an audio file (WAV in M1) into the project's media; returns {media} for clip.add.", PathArgs, .{}, struct {
        fn f(a: PathArgs) Request {
            return .{ .import_audio = a.path };
        }
    }.f),
    hand("midi_import", "Import MIDI file", "Import a Standard MIDI File (type 0/1): with `track` = a MIDI track and a one-track file, one clip on that track; otherwise a new MIDI track per file track (after `track` if given). Clips start at `at` (ticks). One undo step. Returns {tracks, clips, notes, clip}. The file's tempo is not applied.", struct {
        path: []const u8,
        track: ?core.Id = null,
        at: core.Tick = 0,
        pub const docs = .{ .path = "Absolute .mid path.", .track = "Target track id (optional).", .at = "Clip start in ticks (default 0)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .midi_import = .{ .path = a.path, .track = a.track, .at = a.at } };
        }
    }.f),
    hand("midi_export", "Export MIDI file", "Write a type-1 Standard MIDI File (960 PPQ, tempo, time signature, one named track per MIDI track): the whole song, or only `clip` (from its start). Returns {notes}.", struct {
        path: []const u8,
        clip: ?core.Id = null,
        pub const docs = .{ .path = "Absolute output .mid path.", .clip = "MIDI clip id; omitted = every MIDI track of the song." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .midi_export = .{ .path = a.path, .clip = a.clip } };
        }
    }.f),
    hand("project_export_als", "Export Ableton set", "Write the project as an Ableton Live 12 set (.als, gzipped XML; D71): audio/MIDI/group/return tracks and the main track, mixer (volume, pan, mute, solo, sends, groups), tempo and meter, arrangement audio clips (warp markers, mode, pitch, gain) and MIDI clips with notes, take lanes, VST3/AU plug-ins with their saved settings; native devices as Live's matching devices (EQ Eight, Compressor, Limiter, Saturator, Delay, Reverb, Multiband Dynamics) or a named Utility. Media is referenced in place (absolute + relative path), nothing is copied. Returns counts and `not_exported` (one line per thing the set cannot carry: automation, modulators, fades, …).", struct {
        path: []const u8,
        pub const docs = .{ .path = "Absolute output .als path (its folder is created)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .als_export = a.path };
        }
    }.f),
    hand("project_export_aaf", "Export AAF", "Write the project as an AAF for Pro Tools and other editors (A55): one sequence at the project sample rate, a track per audio track (main playlist), clips with source offsets, fades as dissolve transitions, clip gain and gain envelopes, track volume/pan, tempo/meter as tags; media embedded (24-bit PCM, one self-contained file) or linked (file:// URLs to the project's media). In Pro Tools: File > Import > Session Data (enable clip gain and volume automation). Returns counts and `not_exported` (one line per thing AAF cannot carry: plug-ins, sends, groups, MIDI, alternate playlists, automation, warping).", struct {
        path: []const u8,
        embed: bool = true,
        pub const docs = .{ .path = "Absolute output .aaf path (its folder is created).", .embed = "true: audio inside the .aaf (default); false: link to the project's media files." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .aaf_export = .{ .path = a.path, .embed = a.embed } };
        }
    }.f),
    hand("render_offline", "Render offline", "Render ticks [start, end) of the project (as it is when the call arrives) to a 32-bit float WAV. Runs on a worker: the window stays live, status_get shows progress; returns when the file is written. When the song uses library sounds, writes CREDITS.txt next to the WAV and returns `credits` with licence warnings (NC/SA/ND/unknown/preview quality).", struct {
        start: core.Tick,
        end: core.Tick,
        path: []const u8,
        pub const docs = .{ .start = "Range start in ticks.", .end = "Range end in ticks (exclusive).", .path = "Absolute output .wav path." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .render_offline = .{ .range = .{ .start = a.start, .end = a.end }, .path = a.path } };
        }
    }.f),
    // ---- docs/export.md: rendering workflows (Long jobs; status_get shows progress, job_cancel stops)
    hand("export_mixdown", "Export mixdown", "Render the song (or ticks [start, end)) to one stereo WAV: 16/24-bit (TPDF dither) or 32-bit float, any sample rate (high-quality SRC), optional loudness target (integrated LUFS, BS.1770) and/or peak normalisation (dBFS; with a loudness target it is a ceiling), optional tail (fixed seconds, or `tail_auto` until silence). Uses the parallel render workers. Returns the measured peak/LUFS before and after the gain.", struct {
        path: []const u8,
        start: core.Tick = 0,
        end: core.Tick = 0,
        format: hostmod.ExportFormat = .wav24,
        sample_rate: ?u32 = null,
        dither: bool = true,
        normalize_db: ?f32 = null,
        loudness_lufs: ?f32 = null,
        tail_s: ?f64 = null,
        tail_auto: bool = false,
        pub const docs = .{ .path = "Absolute output .wav path.", .start = "Range start (ticks).", .end = "Range end (ticks, exclusive); 0 = the end of the song.", .format = "wav16 | wav24 | wav32f.", .sample_rate = "Output rate (Hz); default the project rate.", .dither = "TPDF dither for 16/24-bit.", .normalize_db = "Peak target in dBFS (e.g. -1).", .loudness_lufs = "Integrated loudness target in LUFS (e.g. -14).", .tail_s = "Tail after the range in seconds (with tail_auto: the most).", .tail_auto = "Render on until silence (−90 dBFS)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .export_mixdown = .{ .range = .{ .start = a.start, .end = a.end }, .path = a.path, .opts = .{ .format = a.format, .sample_rate = a.sample_rate, .dither = a.dither, .normalize_db = a.normalize_db, .loudness_lufs = a.loudness_lufs, .tail_s = a.tail_s, .tail_auto = a.tail_auto } } };
        }
    }.f),
    hand("export_stems", "Export stems", "Render one WAV per track (tracks, groups, returns; default every track but the main) in one pass, named `NN Track.wav` in `dir`: post-fader (default), post-devices pre-fader, or the raw clips (`fx` false). Same format / rate / dither / loudness / tail options as export_mixdown, applied per stem; `include_mix` also writes `00 Mix.wav`.", struct {
        dir: []const u8,
        tracks: []const core.Id = &.{},
        fx: bool = true,
        post_fader: bool = true,
        include_mix: bool = false,
        start: core.Tick = 0,
        end: core.Tick = 0,
        format: hostmod.ExportFormat = .wav24,
        sample_rate: ?u32 = null,
        dither: bool = true,
        normalize_db: ?f32 = null,
        loudness_lufs: ?f32 = null,
        tail_s: ?f64 = null,
        tail_auto: bool = false,
        pub const docs = .{ .dir = "Absolute output folder (created).", .tracks = "Track ids (empty = all but the main track).", .fx = "With the track's devices (false: the clips / bus input only).", .post_fader = "After the fader and pan (false: after the devices, before the fader).", .include_mix = "Also write the mix as 00 Mix.wav.", .start = "Range start (ticks).", .end = "Range end (ticks); 0 = the end of the song.", .format = "wav16 | wav24 | wav32f.", .sample_rate = "Output rate (Hz).", .dither = "TPDF dither for 16/24-bit.", .normalize_db = "Peak target per stem (dBFS).", .loudness_lufs = "Loudness target per stem (LUFS).", .tail_s = "Tail (s).", .tail_auto = "Until silence." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .export_stems = .{ .range = .{ .start = a.start, .end = a.end }, .dir = a.dir, .tracks = a.tracks, .fx = a.fx, .post_fader = a.post_fader, .include_mix = a.include_mix, .opts = .{ .format = a.format, .sample_rate = a.sample_rate, .dither = a.dither, .normalize_db = a.normalize_db, .loudness_lufs = a.loudness_lufs, .tail_s = a.tail_s, .tail_auto = a.tail_auto } } };
        }
    }.f),
    hand("render_export", "Render (Export Audio)", "D111: the ⌘R render dialog's export, without the dialog. Live's Export Audio options: rendered track main | all (every track, every return and the main output, each its own file) | selected (`tracks`); include return and main effects (individual tracks rendered soloed through them); render as loop (the tail wraps onto the start); mono; normalize (peak 0 dBFS); analysis file (`<file>.analysis.json`); sample rate (0 = project); file type wav | aiff | flac; depth b16 | b24 | f32 (FLAC: 24 at most); dither none | rectangular | triangular | shaped; pcm (write the PCM file, default on); mp3 (Encode MP3: also an `.mp3` beside it, or only the MP3 with pcm off; our own MPEG-1 Layer III CBR encoder at mp3_kbps 128 | 160 | 192 | 224 | 256 | 320, 32/44.1/48 kHz, ID3v2 title). Main renders to `path`; individual files go beside it as `<name> <Track>.<ext>`. Empty `path` asks with the save window (under MCP the stub: queue the answer with dialog_answer first). Long job: returns the files, the wall time and the real-time factor.", struct {
        path: []const u8 = "",
        start: core.Tick = 0,
        end: core.Tick = 0,
        mode: core.render_opts.Mode = .main,
        tracks: []const core.Id = &.{},
        include_fx: bool = false,
        loop: bool = false,
        mono: bool = false,
        normalize: bool = false,
        analysis: bool = false,
        sample_rate: u32 = 0,
        file_type: core.render_opts.FileType = .wav,
        depth: core.render_opts.Depth = .f32,
        dither: core.render_opts.Dither = .triangular,
        pcm: bool = true,
        mp3: bool = false,
        mp3_kbps: u16 = 320,
        pub const docs = .{ .path = "Absolute output file (Main) or name pattern; empty = save window.", .start = "Range start (ticks).", .end = "Range end (ticks, exclusive); 0 = the end marker or the end of the song.", .mode = "main | all | selected.", .tracks = "Track ids for mode selected.", .include_fx = "Individual tracks through the returns and main effects.", .loop = "Render as loop (tail wraps to the start).", .mono = "Convert to mono.", .normalize = "Peak to 0 dBFS.", .analysis = "Also write <file>.analysis.json.", .sample_rate = "Output rate (Hz); 0 = the project rate.", .file_type = "wav | aiff | flac.", .depth = "b16 | b24 | f32 (default, D112).", .dither = "none | rectangular | triangular | shaped (integer depths).", .pcm = "Write the PCM file (wav/aiff/flac).", .mp3 = "Also (or with pcm off: only) an MP3, CBR.", .mp3_kbps = "MP3 bitrate: 128 | 160 | 192 | 224 | 256 | 320." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .render_export = .{ .start = a.start, .end = a.end, .tracks = a.tracks, .path = a.path, .settings = .{ .mode = a.mode, .include_fx = a.include_fx, .loop = a.loop, .mono = a.mono, .normalize = a.normalize, .analysis = a.analysis, .sample_rate = a.sample_rate, .file_type = a.file_type, .depth = a.depth, .dither = a.dither, .pcm = a.pcm, .mp3 = a.mp3, .mp3_kbps = a.mp3_kbps } } };
        }
    }.f),
    hand("track_freeze", "Freeze track", "Render a track (devices included, pre-fader, until its tail is silent) and play that instead of its clips and devices: CPU drops, the plug-ins stay loaded (bypassed, settings kept), fader/pan/sends stay live, the sound is bit-identical. D130: the frozen audio is project media, saved with the project and kept through undo (never rendered again: a third-party plug-in may not render the same twice). Refused with PluginNotLoaded when a switched-on plug-in on the track is not loaded (not installed, crashed, or it refused its saved settings). One undo step. track_unfreeze goes back; track_flatten makes it permanent audio.", struct {
        track: core.Id,
        pub const docs = .{ .track = "Track id (a normal audio or MIDI track, not frozen)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .render_track = .{ .track = a.track, .op = .freeze } };
        }
    }.f),
    hand("bounce_in_place", "Bounce in place", "Replace audio with its render, keeping the original hidden in the track's 'Bounced' playlist (undo, or comp it back). Whole track (`clips` empty): with its devices and track lanes (`with_fx`, then bypassed), from its first clip to the silent end of its tail. Given `clips`: those clips (and any clip touching their span) as they sound before the devices, as one clip. Audio tracks only (freeze a MIDI track). One undo step.", struct {
        track: core.Id,
        clips: []const core.Id = &.{},
        with_fx: bool = true,
        pub const docs = .{ .track = "Audio track id.", .clips = "Clip ids on that track (empty = the whole track).", .with_fx = "Whole track: include the devices and bypass them (ignored for clips: always before the devices)." };
    }, .{ .destructive = true }, struct {
        fn f(a: anytype) Request {
            return .{ .render_track = .{ .track = a.track, .op = .bounce, .with_fx = a.with_fx and a.clips.len == 0, .clips = a.clips } };
        }
    }.f),
    hand("job_cancel", "Cancel job", "Cancel the running long job (render, export, freeze, bounce, save, open). Its call returns `canceled`; nothing is applied.", NoArgs, .{}, struct {
        fn f(_: NoArgs) Request {
            return .job_cancel;
        }
    }.f),
    hand("ui_get_tree", "Get UI tree", "Live widget tree (schema 3daw.ui-tree/1): stable dotted ids, roles, names, bounds in logical px, states, actions.", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .ui_tree;
        }
    }.f),
    hand("ui_click", "Click", "Pointer down+up through the OS input queue (source mcp). Target a node id (centre of its visible bounds) or x/y.", struct {
        id: ?[]const u8 = null,
        x: ?f32 = null,
        y: ?f32 = null,
        pub const docs = .{ .id = "UI-tree node id.", .x = "Window x in logical px.", .y = "Window y in logical px." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            if (a.id) |id| return .{ .click = .{ .id = id } };
            return .{ .click = .{ .point = .{ .x = a.x orelse -1, .y = a.y orelse -1 } } };
        }
    }.f),
    hand("ui_double_click", "Double click", "Two clicks at the same spot through the OS input queue (source mcp): opens a MIDI clip in the piano roll, deletes a note, adds a MIDI clip on an empty MIDI-track lane. Target a node id or x/y.", struct {
        id: ?[]const u8 = null,
        x: ?f32 = null,
        y: ?f32 = null,
        pub const docs = .{ .id = "UI-tree node id.", .x = "Window x in logical px.", .y = "Window y in logical px." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            if (a.id) |id| return .{ .double_click = .{ .id = id } };
            return .{ .double_click = .{ .point = .{ .x = a.x orelse -1, .y = a.y orelse -1 } } };
        }
    }.f),
    hand("ui_scroll", "Scroll wheel / pinch", "D154: a scroll-wheel or trackpad scroll at x/y (dy > 0 = down, dx > 0 = right, in points) with modifiers held (Shift = sideways, ⌘/⌥ = zoom around the pointer in the arrangement), or with `magnify` ≠ 0 a trackpad pinch (> 0 zooms in). Same input path as the mouse.", struct {
        x: f32,
        y: f32,
        dx: f32 = 0,
        dy: f32 = 0,
        magnify: f32 = 0,
        shift: bool = false,
        ctrl: bool = false,
        alt: bool = false,
        cmd: bool = false,
        pub const docs = .{ .x = "Window x in logical px.", .y = "Window y in logical px.", .dx = "Horizontal scroll (points).", .dy = "Vertical scroll (points).", .magnify = "Pinch amount (0 = a scroll).", .shift = "Shift held.", .ctrl = "Control held.", .alt = "Option held.", .cmd = "Command held." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .wheel = .{ .x = a.x, .y = a.y, .dx = a.dx, .dy = a.dy, .magnify = a.magnify, .mods = .{ .shift = a.shift, .ctrl = a.ctrl, .alt = a.alt, .cmd = a.cmd } } };
        }
    }.f),
    hand("ui_right_click", "Right click", "Right-button press + release through the OS input queue (source mcp). On an empty part of a panel it opens that panel's context menu (D81: a few actions + Customize); the menu's items are ctx_menu.item.<k> in ui_get_tree (a nested item prefixes its ancestors, e.g. ctx_menu.item.3.5), clicked with ui_click. Target a node id or x/y.", struct {
        id: ?[]const u8 = null,
        x: ?f32 = null,
        y: ?f32 = null,
        pub const docs = .{ .id = "UI-tree node id.", .x = "Window x in logical px.", .y = "Window y in logical px." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            if (a.id) |id| return .{ .right_click = .{ .id = id } };
            return .{ .right_click = .{ .point = .{ .x = a.x orelse -1, .y = a.y orelse -1 } } };
        }
    }.f),
    hand("ui_hover", "Hover", "Move the pointer to a node (centre of its visible bounds) or x/y without pressing, through the OS input queue (source mcp): hover states, tooltips, the Inspector's pick.", struct {
        id: ?[]const u8 = null,
        x: ?f32 = null,
        y: ?f32 = null,
        pub const docs = .{ .id = "UI-tree node id.", .x = "Window x in logical px.", .y = "Window y in logical px." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            if (a.id) |id| return .{ .hover = .{ .id = id } };
            return .{ .hover = .{ .point = .{ .x = a.x orelse -1, .y = a.y orelse -1 } } };
        }
    }.f),
    hand("ui_menu_style", "Context menu style", "D81 setting: context menus as a cascading list or a radial (pie) menu. Saved with the workspace prefs.", struct {
        style: []const u8,
        pub const docs = .{ .style = "list | radial" };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "menu_style", .name = a.style } };
        }
    }.f),
    hand("ui_glass", "Glass", "D187 setting: floating panels (menus, palette, dialogs, floating areas, tooltips) as Clear glass or solid. Saved with the workspace prefs; macOS Reduce Transparency also makes them solid.", struct {
        mode: []const u8,
        pub const docs = .{ .mode = "on | off" };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "glass", .name = a.mode } };
        }
    }.f),
    hand("ui_palette", "Palette", "D196: the app's colours apart from its look. `palette` = a theme id or an own palette's id, or \"look\" = the look's own; `colors` makes and uses a new own palette (background, main, second; contrast is fixed automatically). Without arguments: what is set and the own palettes.", struct {
        palette: []const u8 = "",
        colors: []const u8 = "",
        label: []const u8 = "",
        pub const docs = .{ .palette = "Theme id, own palette id, or \"look\".", .colors = "\"#rrggbb,#rrggbb,#rrggbb\": background, main, second.", .label = "Name for the new palette." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "app_palette", .name = a.palette, .dir = a.colors, .other = a.label } };
        }
    }.f),
    hand("ui_panel_look", "Panel look", "D196: give one panel its own look and / or palette (theme ids, see ui_theme_list); saved with the layout. Also: right-click the panel ▸ Customize, or the Layout & Look sheet's Panels part.", struct {
        area: []const u8,
        look: []const u8 = "",
        palette: []const u8 = "",
        pub const docs = .{ .area = "Area name (area_list).", .look = "Theme id, or \"app\" = same as the app (empty: unchanged).", .palette = "Theme id whose colours to use, or \"look\" = the look's own (empty: unchanged)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "panel_look", .area = a.area, .name = a.look, .dir = a.palette } };
        }
    }.f),
    hand("ui_layout_look", "Layout & Look", "D191: the visual Layout & Look sheet (also ⌘⌥⇧W, ⇧Space \"Layout & Look\", the Layouts menu). Opens it on a part, or closes it; `variant` picks one of the Phase 1 sketches.", struct {
        part: []const u8 = "",
        variant: []const u8 = "",
        pub const docs = .{ .part = "layouts | looks | panels | close (empty: the last part)", .variant = "tabs (default) | sheet | map" };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .area = .{ .op = "layout_look", .name = a.part, .dir = a.variant } };
        }
    }.f),
    hand("ui_drag", "Drag", "Pointer down at `from`, moves in `steps`, up at `to`, through the OS input queue (source mcp), with optional modifiers held. Each end is a UI-tree node id (string, or {id}) or a point {x,y}; node targets are scrolled into view first.", DragArgs, .{}, struct {
        fn f(_: DragArgs) Request {
            unreachable; // parsed by hand in parseToolCall (string-or-object endpoints)
        }
    }.f),
    hand("ui_key", "Key", "Key press through the OS input queue, e.g. key \"space\" or \"z\" with cmd.", struct {
        key: []const u8,
        shift: bool = false,
        ctrl: bool = false,
        alt: bool = false,
        cmd: bool = false,
        pub const docs = .{ .key = "Key name: space, return/enter, escape, delete, backspace, home, arrows, digits 0-6, tab, + / = (zoom in), - (zoom out), and v z t l k f (with cmd/shift/alt/ctrl)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .key = .{ .key = a.key, .mods = .{ .shift = a.shift, .ctrl = a.ctrl, .alt = a.alt, .cmd = a.cmd } } };
        }
    }.f),
    hand("ui_type", "Type text", "Type UTF-8 text into the focused field (⌘K, Join dialog) through the OS input queue (source mcp). Use ui_key for Enter/Escape/arrows and shortcuts such as cmd+k.", struct {
        text: []const u8,
        pub const docs = .{ .text = "Text to type." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .type_text = a.text };
        }
    }.f),
    hand("media_missing", "Missing media", "D120: audio files of the project that were not found (their clips play silence and show offline) and plug-ins not installed. op: list (default) | search (in `folder`, or automatic: project folder and around it, samples library, recent folders, ~/Music, ~/Desktop, ~/Downloads; `wait` returns when done) | locate (`media` + `path`: that file is this media, copied into the project) | replace (`media` + `path`: another file in its place, any name or length) | pick (`media` + `index`: use that search candidate) | open / close (the dialog) | recheck (look again, e.g. after files came back). Unambiguous matches (same hash, or one best match by size / length) are relinked automatically; several candidates are listed for a pick. Returns {searching, files_seen, media:[{media, path, state: missing|choose|found, found, by, candidates:[{path, by: hash|size|length|name, score}]}], offline, plugins:[...]}.", struct {
        op: []const u8 = "list",
        media: ?u32 = null,
        path: ?[]const u8 = null,
        folder: ?[]const u8 = null,
        index: ?u32 = null,
        wait: bool = false,
        pub const docs = .{ .op = "list | search | locate | replace | pick | open | close | recheck", .media = "Media id (locate, replace, pick).", .path = "Audio file (locate, replace).", .folder = "search: folder to search recursively; omitted = automatic search.", .index = "pick: candidate index (0 = best).", .wait = "search / recheck: return when the search has finished." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .media_missing = .{ .op = a.op, .media = a.media, .path = a.path, .folder = a.folder, .index = if (a.index) |i| i else null, .wait = a.wait } };
        }
    }.f),
    hand("ui_theme_list", "List themes", "D59 themes in design/themes (plus the built-in Studio Dark/Light): [{id, name, current}]. Classic (Live-style) is the default look (D77, D122); every look is in the top bar's workspace menu (ui_click transport.layouts, then Look: …) and in ⇧Space (Look: <name>), or ui_theme_set.", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .{ .theme = .list };
        }
    }.f),
    hand("ui_theme_get", "Current theme", "The current theme: id, name, extends chain, file, guard-rail warnings (R14 §5.4), the last load error, and its look (shapes, control and data styles, tool neons).", NoArgs, .{ .ro = true }, struct {
        fn f(_: NoArgs) Request {
            return .{ .theme = .get };
        }
    }.f),
    hand("ui_theme_set", "Set theme", "Switch the whole UI to a theme by id (e.g. console, studio-dark, studio-light, or any <id>.json in design/themes). Themes change colours, shapes and styles, never layout, ids or hit sizes. Theme files hot-reload when edited.", struct {
        id: []const u8,
        pub const docs = .{ .id = "Theme id (file name without .json)." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .theme = .{ .set = a.id } };
        }
    }.f),
    hand("ui_theme_patch", "Patch theme live", "Lay a JSON object with theme-file keys (color, tool, shape, control, type, viz, density, glow, transform) over the current theme, live (D29). Replaces the previous patch; \"{}\" clears it; ui_theme_set also clears it. Not saved: write the theme file for that.", struct {
        json: []const u8,
        pub const docs = .{ .json = "JSON object text, e.g. {\"color\":{\"accent\":\"#ff00aa\"},\"transform\":{\"hue\":30}}." };
    }, .{}, struct {
        fn f(a: anytype) Request {
            return .{ .theme = .{ .patch = a.json } };
        }
    }.f),
    hand("ui_screenshot", "Screenshot", "PNG of the last presented frame, or of one node's visible bounds.", struct {
        id: ?[]const u8 = null,
        pub const docs = .{ .id = "UI-tree node id; omitted = whole window." };
    }, .{ .ro = true }, struct {
        fn f(a: anytype) Request {
            return .{ .screenshot = a.id };
        }
    }.f),
};

pub const tool_count = codec.command_tools.len + hand_tools.len;

const ParseError = codec.DecodeError || error{ UnknownTool, BadArgs };

/// Tool name + arguments -> typed request. Runs on the MCP thread.
pub fn parseToolCall(name: []const u8, args: std.json.Value, diag: *codec.Diag) ParseError!Request {
    if (try codec.decodeCommand(name, args, diag)) |c| {
        // decodeCommand validated everything; partial fields are merged on the UI thread.
        if (c == .set_eq_band) return .{ .eq_band_patch = .{ .device = c.set_eq_band.device, .band = c.set_eq_band.band, .value = args.object.get("value").? } };
        if (c == .set_eq_config) return .{ .eq = .{ .config_patch = .{ .device = c.set_eq_config.device, .value = args.object.get("value").? } } };
        return .{ .command = c };
    }
    if (std.mem.eql(u8, name, "ui_drag")) return parseDrag(args, diag);
    inline for (hand_tools) |h| {
        if (std.mem.eql(u8, name, h.name)) {
            const a = try codec.decodeValue(h.Args, args, diag);
            if (comptime std.mem.eql(u8, h.name, "ui_click")) {
                if (a.id == null and (a.x == null or a.y == null)) return error.BadArgs;
            }
            return h.make(&a);
        }
    }
    return error.UnknownTool;
}

/// The `tools/list` result object, generated from `core.Command` + the hand-written tools.
pub fn writeToolsList(s: *Stringify) Stringify.Error!void {
    try s.beginObject();
    try s.objectField("tools");
    try s.beginArray();
    inline for (@typeInfo(core.Command).@"union".fields) |f| {
        const name = comptime codec.commandToolName(f.name);
        try s.beginObject();
        try s.objectField("name");
        try s.write(name);
        try s.objectField("title");
        try s.write(name);
        try s.objectField("description");
        try s.write("Edit: core.Command." ++ f.name ++ " (one undo step). Returns {created} with the new id when it creates a track, clip or device.");
        try s.objectField("inputSchema");
        try codec.writeSchema(s, f.type, false, null);
        try s.objectField("annotations");
        try s.write(.{ .readOnlyHint = false, .destructiveHint = comptime std.mem.startsWith(u8, f.name, "remove"), .idempotentHint = comptime !std.mem.startsWith(u8, f.name, "add") });
        try s.endObject();
    }
    inline for (hand_tools) |h| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(h.name);
        try s.objectField("title");
        try s.write(h.title);
        try s.objectField("description");
        try s.write(h.desc);
        try s.objectField("inputSchema");
        try codec.writeSchema(s, h.Args, false, null);
        try s.objectField("annotations");
        try s.write(.{ .readOnlyHint = h.read_only, .destructiveHint = h.destructive });
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

const instructions =
    \\3DAW: every edit is a project command (track_*, clip_*, device_*, eq_*, project_set_*), applied on the UI thread with one undo step each.
    \\Positions/lengths are ticks (705600 per quarter note); clip offsets are media sample frames.
    \\Typical flow: track_add -> media_import -> clip_add (track, media, start, length) -> device_add {kind:"eq"} -> eq_set_band -> project_get to verify; project_undo/redo; transport_*; render_offline. eq_set_band and eq_set_config are partial: only the fields you send change. EQ v2: eq_add_band / eq_remove_band / eq_solo / eq_analyzer.
    \\UI: ui_get_tree (stable dotted ids), ui_click / ui_key, ui_screenshot to verify. Layout: area_list / area_split / area_join / area_set / area_float / area_close, workspace_list / workspace_switch / workspace_save. Themes: ui_theme_list / ui_theme_get / ui_theme_set / ui_theme_patch.
;

const resources_list_json =
    \\{"resources":[
    \\ {"uri":"project://current","name":"project","title":"Current project","mimeType":"application/json","description":"Read-only project snapshot (same as project_get)."},
    \\ {"uri":"ui://tree","name":"ui-tree","title":"Live UI tree","mimeType":"application/json","description":"Current widget tree (schema 3daw.ui-tree/1)."},
    \\ {"uri":"design://tokens","name":"design-tokens","title":"Design tokens","mimeType":"application/json","description":"design/tokens.json as loaded by this instance."}
    \\]}
;

/// Pure Host/Origin check: `value` must be exactly a loopback authority with our port
/// (`127.0.0.1:P`, `localhost:P`, `[::1]:P`), prefixed with `http://` for Origin.
pub fn loopbackAuthority(value: ?[]const u8, port: u16, is_origin: bool) bool {
    const v = value orelse return false;
    var buf: [64]u8 = undefined;
    const prefix = if (is_origin) "http://" else "";
    for ([_][]const u8{ "127.0.0.1", "localhost", "[::1]" }) |h| {
        const want = std.fmt.bufPrint(&buf, "{s}{s}:{d}", .{ prefix, h, port }) catch return false;
        if (std.ascii.eqlIgnoreCase(v, want)) return true;
    }
    return false;
}

// ------------------------------------------------------------------ server

pub const Server = struct {
    io: Io,
    gpa: std.mem.Allocator,
    mailbox: *Mailbox,
    cfg: Config,
    listener: Io.net.Server,
    port: u16,
    tools_json: []u8,
    stopping: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    conn_mutex: Io.Mutex = .init,
    conns: [max_conns]?Io.net.Stream = @splat(null),
    conn_count: std.atomic.Value(u32) = .init(0),

    const max_conns = 32;

    /// Binds 127.0.0.1, generates the tool list and starts the accept thread.
    pub fn start(gpa: std.mem.Allocator, io: Io, mailbox: *Mailbox, cfg: Config) !*Server {
        const srv = try gpa.create(Server);
        errdefer gpa.destroy(srv);

        var aw: Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        var s: Stringify = .{ .writer = &aw.writer };
        try writeToolsList(&s);
        const tools_json = try aw.toOwnedSlice();
        errdefer gpa.free(tools_json);

        const listener = listen(io, cfg.port) catch |e| switch (e) {
            error.AddressInUse => if (cfg.fallback_ephemeral and cfg.port != 0) try listen(io, 0) else return e,
            else => return e,
        };
        srv.* = .{
            .io = io,
            .gpa = gpa,
            .mailbox = mailbox,
            .cfg = cfg,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .tools_json = tools_json,
        };
        srv.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{srv});
        return srv;
    }

    fn listen(io: Io, port: u16) !Io.net.Server {
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
        // reuse_address would also set SO_REUSEPORT and let two instances share 7480.
        return addr.listen(io, .{ .reuse_address = false });
    }

    pub fn url(srv: *const Server, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/mcp", .{srv.port}) catch unreachable;
    }

    /// Stops accepting, closes open connections and frees the server. Call while the UI thread
    /// is still servicing the mailbox (a connection may be waiting on a job).
    pub fn stop(srv: *Server) void {
        const io = srv.io;
        srv.stopping.store(true, .release);
        // wake accept()
        if (Io.net.IpAddress.parseIp4("127.0.0.1", srv.port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |st| st.close(io) else |_| {}
        } else |_| {}
        if (srv.accept_thread) |t| t.join();
        srv.listener.deinit(io);
        {
            srv.conn_mutex.lockUncancelable(io);
            defer srv.conn_mutex.unlock(io);
            for (srv.conns) |c| if (c) |st| st.shutdown(io, .both) catch {};
        }
        while (srv.conn_count.load(.acquire) != 0) io.sleep(.fromMilliseconds(1), .awake) catch {};
        srv.gpa.free(srv.tools_json);
        srv.gpa.destroy(srv);
    }

    fn acceptLoop(srv: *Server) void {
        while (!srv.stopping.load(.acquire)) {
            const stream = srv.listener.accept(srv.io) catch |e| {
                if (srv.stopping.load(.acquire)) break;
                std.log.warn("mcp accept: {t}", .{e});
                continue;
            };
            if (srv.stopping.load(.acquire)) {
                stream.close(srv.io);
                break;
            }
            const slot = srv.register(stream) orelse {
                stream.close(srv.io);
                continue;
            };
            const t = std.Thread.spawn(.{}, connThread, .{ srv, stream, slot }) catch {
                srv.release(slot);
                stream.close(srv.io);
                _ = srv.conn_count.fetchSub(1, .acq_rel);
                continue;
            };
            t.detach();
        }
    }

    fn register(srv: *Server, stream: Io.net.Stream) ?usize {
        srv.conn_mutex.lockUncancelable(srv.io);
        defer srv.conn_mutex.unlock(srv.io);
        for (&srv.conns, 0..) |*c, i| if (c.* == null) {
            c.* = stream;
            _ = srv.conn_count.fetchAdd(1, .acq_rel);
            return i;
        };
        return null;
    }

    /// Take the stream out of `conns`, so `stop` no longer shuts it down. Must happen before
    /// the stream is closed: `stop` shuts every listed stream down under the mutex, and a
    /// stream closed while still listed got shut down after its close (EBADF, a panic in
    /// std.Io) or, worse, shut down whatever socket had reused its fd.
    fn release(srv: *Server, slot: usize) void {
        srv.conn_mutex.lockUncancelable(srv.io);
        defer srv.conn_mutex.unlock(srv.io);
        srv.conns[slot] = null;
    }

    fn connThread(srv: *Server, stream: Io.net.Stream, slot: usize) void {
        srv.handleConn(stream) catch |e| std.log.debug("mcp conn: {t}", .{e});
        srv.release(slot); // first out of the list, then closed, then counted out (`stop` waits)
        stream.close(srv.io);
        _ = srv.conn_count.fetchSub(1, .acq_rel);
    }

    fn handleConn(srv: *Server, stream: Io.net.Stream) !void {
        var rbuf: [64 * 1024]u8 = undefined;
        var wbuf: [64 * 1024]u8 = undefined;
        var sr = stream.reader(srv.io, &rbuf);
        var sw = stream.writer(srv.io, &wbuf);
        var hs = std.http.Server.init(&sr.interface, &sw.interface);
        var keep_alive = true;
        while (keep_alive and !srv.stopping.load(.acquire)) {
            var req = hs.receiveHead() catch |e| switch (e) {
                error.HttpConnectionClosing => return,
                else => return e,
            };
            var arena_state = std.heap.ArenaAllocator.init(srv.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            // Copy the headers we need before the body reader invalidates them.
            var host: ?[]const u8 = null;
            var origin: ?[]const u8 = null;
            var mcp_method: ?[]const u8 = null;
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                const v = try arena.dupe(u8, h.value);
                if (std.ascii.eqlIgnoreCase(h.name, "host")) host = v;
                if (std.ascii.eqlIgnoreCase(h.name, "origin")) origin = v;
                if (std.ascii.eqlIgnoreCase(h.name, "mcp-method")) mcp_method = v;
            }
            const method = req.head.method;
            keep_alive = req.head.keep_alive;
            const target = try arena.dupe(u8, req.head.target);

            if (!std.mem.eql(u8, target, "/mcp")) {
                try req.respond("not found\n", .{ .status = .not_found });
                continue;
            }
            // DNS-rebinding defence (D43 keeps it; there is no token on localhost).
            if (!loopbackAuthority(host, srv.port, false) or (origin != null and !loopbackAuthority(origin, srv.port, true))) {
                try req.respond("forbidden: Host/Origin must be loopback\n", .{ .status = .forbidden });
                continue;
            }
            switch (method) {
                .POST => {},
                .GET => { // no server-initiated SSE stream in M1
                    try req.respond("", .{ .status = .method_not_allowed, .extra_headers = &.{.{ .name = "allow", .value = "POST, DELETE" }} });
                    continue;
                },
                .DELETE => {
                    try req.respond("", .{ .status = .ok });
                    continue;
                },
                else => {
                    try req.respond("", .{ .status = .method_not_allowed });
                    continue;
                },
            }

            var body_buf: [4096]u8 = undefined;
            const body_reader = try req.readerExpectContinue(&body_buf);
            const body = try body_reader.allocRemaining(arena, .limited(1 << 20));

            const reply = srv.handleRpc(arena, body, mcp_method) catch |e| blk: {
                std.log.warn("mcp rpc error: {t}", .{e});
                break :blk Reply{ .status = .bad_request, .body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}" };
            };
            try req.respond(reply.body, .{
                .status = reply.status,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        }
    }

    const Reply = struct { status: std.http.Status = .ok, body: []const u8 };

    fn handleRpc(srv: *Server, arena: std.mem.Allocator, body: []const u8, mcp_method: ?[]const u8) !Reply {
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        if (msg != .object) return error.NotObject;
        const obj = msg.object;
        const mv = obj.get("method") orelse return error.NoMethod;
        if (mv != .string) return error.NoMethod;
        const method = mv.string;
        const id = obj.get("id"); // null => notification
        const params: std.json.ObjectMap = if (obj.get("params")) |p| (if (p == .object) p.object else .empty) else .empty;

        // 2026-07-28: Mcp-Method header must match the body (HeaderMismatch -32020).
        if (mcp_method) |hm| if (!std.mem.eql(u8, hm, method))
            return .{ .status = .bad_request, .body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32020,\"message\":\"Mcp-Method header does not match body\"}}" };
        if (id == null) return .{ .status = .accepted, .body = "" }; // notifications/initialized etc.

        var aw: Io.Writer.Allocating = .init(arena);
        var s: Stringify = .{ .writer = &aw.writer };
        try s.beginObject();
        try s.objectField("jsonrpc");
        try s.write("2.0");
        try s.objectField("id");
        try s.write(id.?);

        const server_info = .{ .name = "3daw", .title = "3DAW", .version = server_version };
        if (std.mem.eql(u8, method, "server/discover")) {
            try s.objectField("result");
            try s.write(.{
                .supportedVersions = protocol_versions,
                .capabilities = .{ .tools = .{ .listChanged = false }, .resources = .{ .listChanged = false } },
                .serverInfo = server_info,
                .instructions = instructions,
            });
        } else if (std.mem.eql(u8, method, "initialize")) {
            const asked = if (params.get("protocolVersion")) |v| (if (v == .string) v.string else "") else "";
            var chosen: []const u8 = protocol_versions[1]; // newest handshake version
            for (protocol_versions) |pv| if (std.mem.eql(u8, pv, asked)) {
                chosen = pv;
            };
            try s.objectField("result");
            try s.write(.{
                .protocolVersion = chosen,
                .capabilities = .{ .tools = .{ .listChanged = false }, .resources = .{ .subscribe = false, .listChanged = false } },
                .serverInfo = server_info,
                .instructions = instructions,
            });
        } else if (std.mem.eql(u8, method, "ping")) {
            try s.objectField("result");
            try s.write(.{});
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try s.objectField("result");
            try s.print("{s}", .{srv.tools_json});
        } else if (std.mem.eql(u8, method, "resources/list")) {
            try s.objectField("result");
            try s.print("{s}", .{resources_list_json});
        } else if (std.mem.eql(u8, method, "resources/templates/list")) {
            try s.objectField("result");
            try s.write(.{ .resourceTemplates = .{} });
        } else if (std.mem.eql(u8, method, "resources/read")) {
            const uv = params.get("uri") orelse return error.NoUri;
            if (uv != .string) return error.NoUri;
            const uri = uv.string;
            const text: ?[]const u8 = if (std.mem.eql(u8, uri, "design://tokens"))
                srv.cfg.tokens_json
            else if (std.mem.eql(u8, uri, "ui://tree"))
                try srv.jobText(arena, .ui_tree)
            else if (std.mem.eql(u8, uri, "project://current"))
                try srv.jobText(arena, .project_get)
            else
                null;
            if (text) |t| {
                try s.objectField("result");
                try s.write(.{ .contents = .{.{ .uri = uri, .mimeType = "application/json", .text = t }} });
            } else try writeError(&s, -32002, "resource not found");
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const nv = params.get("name") orelse return error.NoName;
            if (nv != .string) return error.NoName;
            const name = nv.string;
            const args: std.json.Value = params.get("arguments") orelse .{ .object = .empty };
            var diag: codec.Diag = .{ .arena = arena };
            const parsed = parseToolCall(name, args, &diag);
            if (parsed) |req| {
                const job = try srv.runJob(arena, req);
                try writeToolResult(&s, arena, job.result);
            } else |e| switch (e) {
                error.UnknownTool => try writeError(&s, -32602, "unknown tool"),
                else => {
                    const m = if (diag.field.len > 0)
                        try std.fmt.allocPrint(arena, "invalid arguments: {t} (field `{s}`)", .{ e, diag.field })
                    else
                        try std.fmt.allocPrint(arena, "invalid arguments: {t}", .{e});
                    try writeToolResult(&s, arena, .{ .err = m });
                },
            }
        } else {
            try writeError(&s, -32601, "method not found");
        }
        try s.endObject();
        return .{ .body = aw.written() };
    }

    fn jobText(srv: *Server, arena: std.mem.Allocator, req: Request) ![]const u8 {
        const job = try srv.runJob(arena, req);
        return switch (job.result) {
            .json => |j| j,
            .err => |e| try std.fmt.allocPrint(arena, "{{\"error\":\"{s}\"}}", .{e}),
            else => "{}",
        };
    }

    /// Posts a job and waits for the UI thread. If the UI thread does not pick it up within
    /// `pickup_timeout_ms`, the job is withdrawn and answered "Busy".
    fn runJob(srv: *Server, arena: std.mem.Allocator, req: Request) !*Job {
        const io = srv.io;
        const job = try arena.create(Job);
        job.* = .{ .req = req, .arena = arena };
        srv.mailbox.post(io, job) catch {
            job.result = .{ .err = "Busy: the UI mailbox is full" };
            return job;
        };
        const deadline = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, srv.cfg.pickup_timeout_ms) * std.time.ns_per_ms;
        while (!job.done.isSet()) {
            if (Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                if (srv.mailbox.cancel(io, job)) {
                    job.result = .{ .err = "Busy: the UI thread did not service the MCP mailbox in time" };
                    return job;
                }
                job.done.waitUncancelable(io); // already being executed: wait for it
                break;
            }
            job.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
        }
        return job;
    }

    fn writeError(s: *Stringify, code: i32, message: []const u8) !void {
        try s.objectField("error");
        try s.write(.{ .code = code, .message = message });
    }
};

fn writeToolResult(s: *Stringify, arena: std.mem.Allocator, result: hostmod.Result) !void {
    try s.objectField("result");
    try s.beginObject();
    switch (result) {
        .json => |j| {
            try s.objectField("content");
            try s.write(.{.{ .type = "text", .text = j }});
            if (j.len > 0 and j[0] == '{') {
                try s.objectField("structuredContent");
                try s.print("{s}", .{j});
            }
            try s.objectField("isError");
            try s.write(false);
        },
        .png => |p| {
            const enc = std.base64.standard.Encoder;
            const b64 = try arena.alloc(u8, enc.calcSize(p.len));
            _ = enc.encode(b64, p);
            try s.objectField("content");
            try s.write(.{.{ .type = "image", .data = b64, .mimeType = "image/png" }});
            try s.objectField("isError");
            try s.write(false);
        },
        .err => |e| { // tool-level errors are results, not protocol errors, so the model sees them
            try s.objectField("content");
            try s.write(.{.{ .type = "text", .text = e }});
            try s.objectField("isError");
            try s.write(true);
        },
        .pending => unreachable,
    }
    try s.endObject();
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "Host/Origin loopback checks" {
    try testing.expect(loopbackAuthority("127.0.0.1:7480", 7480, false));
    try testing.expect(loopbackAuthority("localhost:7480", 7480, false));
    try testing.expect(loopbackAuthority("[::1]:7480", 7480, false));
    try testing.expect(loopbackAuthority("http://localhost:7480", 7480, true));
    try testing.expect(!loopbackAuthority(null, 7480, false));
    try testing.expect(!loopbackAuthority("127.0.0.1:7481", 7480, false));
    try testing.expect(!loopbackAuthority("evil.example:7480", 7480, false));
    try testing.expect(!loopbackAuthority("127.0.0.1.evil.example:7480", 7480, false));
    try testing.expect(!loopbackAuthority("localhost:7480", 7480, true)); // Origin needs a scheme
    try testing.expect(!loopbackAuthority("https://evil.example", 7480, true));
    try testing.expect(!loopbackAuthority("null", 7480, true));
}

test "tools/list covers every command and hand tool with valid schemas" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var aw: Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer };
    try writeToolsList(&s);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{});
    const tools = v.object.get("tools").?.array.items;
    try testing.expectEqual(tool_count, tools.len);
    for (tools, 0..) |t, i| {
        // Claude API: ^[a-zA-Z0-9_-]{1,128}$
        const nm = t.object.get("name").?.string;
        try testing.expect(nm.len >= 1 and nm.len <= 128);
        for (nm) |ch| try testing.expect(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-');
        try testing.expectEqualStrings("object", t.object.get("inputSchema").?.object.get("type").?.string);
        for (tools[i + 1 ..]) |u| try testing.expect(!std.mem.eql(u8, t.object.get("name").?.string, u.object.get("name").?.string));
    }
    for (codec.command_tools) |ct| {
        const found = for (tools) |t| {
            if (std.mem.eql(u8, t.object.get("name").?.string, ct.tool)) break true;
        } else false;
        try testing.expect(found);
    }
}

test "hand tool argument parsing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: codec.Diag = .{};
    const P = struct {
        fn val(al: std.mem.Allocator, src: []const u8) std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, src, .{}) catch unreachable;
        }
    };
    const r = try parseToolCall("render_offline", P.val(a, "{\"start\":0,\"end\":100,\"path\":\"/tmp/x.wav\"}"), &diag);
    try testing.expectEqualStrings("/tmp/x.wav", r.render_offline.path);
    try testing.expectEqual(@as(core.Tick, 100), r.render_offline.range.end);
    try testing.expectEqualStrings("b", (try parseToolCall("ui_click", P.val(a, "{\"id\":\"b\"}"), &diag)).click.id);
    try testing.expectError(error.BadArgs, parseToolCall("ui_click", P.val(a, "{\"x\":1}"), &diag));
    try testing.expect((try parseToolCall("ui_key", P.val(a, "{\"key\":\"z\",\"cmd\":true}"), &diag)).key.mods.cmd);
    try testing.expectEqual(Request.ui_tree, try parseToolCall("ui_get_tree", P.val(a, "{}"), &diag));
    try testing.expectError(error.UnknownTool, parseToolCall("nope", P.val(a, "{}"), &diag));
    try testing.expectEqual(@as(core.Tick, 7), (try parseToolCall("transport_locate", P.val(a, "{\"tick\":7}"), &diag)).transport.locate);
    // ui_drag: string or object endpoints, modifiers, steps
    const d = (try parseToolCall("ui_drag", P.val(a, "{\"from\":\"track.1.header.gain\",\"to\":{\"x\":10,\"y\":20},\"modifiers\":{\"shift\":true},\"steps\":4}"), &diag)).drag;
    try testing.expectEqualStrings("track.1.header.gain", d.from.id);
    try testing.expectEqual(@as(f32, 20), d.to.point.y);
    try testing.expect(d.mods.shift and !d.mods.cmd);
    try testing.expectEqual(@as(u8, 4), d.steps);
    try testing.expectEqualStrings("a", (try parseToolCall("ui_drag", P.val(a, "{\"from\":{\"id\":\"a\"},\"to\":\"b\"}"), &diag)).drag.from.id);
    try testing.expectError(error.BadArgs, parseToolCall("ui_drag", P.val(a, "{\"from\":{\"x\":1},\"to\":\"b\"}"), &diag));
    try testing.expectError(error.MissingField, parseToolCall("ui_drag", P.val(a, "{\"from\":\"a\"}"), &diag));
    try testing.expectError(error.UnknownField, parseToolCall("ui_drag", P.val(a, "{\"from\":\"a\",\"to\":\"b\",\"button\":1}"), &diag));
    try testing.expectError(error.OutOfRange, parseToolCall("ui_drag", P.val(a, "{\"from\":\"a\",\"to\":\"b\",\"steps\":0}"), &diag));
    try testing.expectEqual(@as(?[]const u8, null), (try parseToolCall("project_new", P.val(a, "{}"), &diag)).new_project);
}

test "stop: connections closing while the server stops are never shut down after their close (EBADF race)" {
    // Clients connect and hang up as fast as they can while the server stops: each connection
    // thread ends (release, close) right as `stop` shuts the listed streams down. Before the fix
    // a stream was closed while still listed and `stop` shut its dead fd down: a panic in
    // std.Io (BADF) once every few hundred stops under load.
    const gpa = testing.allocator;
    const io = testing.io;
    const Hammer = struct {
        fn run(port: u16, done: *std.atomic.Value(bool)) void {
            const addr = Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return;
            while (!done.load(.acquire)) {
                const st = addr.connect(io, .{ .mode = .stream }) catch continue;
                st.close(io);
            }
        }
    };
    for (0..200) |round| {
        var mailbox: Mailbox = .{};
        const srv = try Server.start(gpa, io, &mailbox, .{ .port = 0 });
        var done: std.atomic.Value(bool) = .init(false);
        var ts: [6]std.Thread = undefined;
        for (&ts) |*t| t.* = try std.Thread.spawn(.{}, Hammer.run, .{ srv.port, &done });
        io.sleep(.fromMicroseconds(200 + 37 * @as(i64, @intCast(round % 20))), .awake) catch {};
        srv.stop();
        done.store(true, .release);
        for (ts) |t| t.join();
    }
}
