//! 3DAW engine (M1): CoreAudio I/O (R3), graph publishing, transport, meters, recording,
//! offline render. Linux / Windows devices come from src/platform (PipeWire, ALSA, WASAPI;
//! docs/ports/README.md) through `startPlatform`, into the same audio cycle. Threads (docs/M1_PLAN.md):
//!  - control/UI thread: `create`, `publish`, `transport`, `snapshot`, `drainRecorded`,
//!    `renderOffline`, `start`/`stop`. Compiles graphs and frees retired ones.
//!  - audio thread: CoreAudio IOProc → `processCycle`. Never allocates, locks or makes syscalls.
//!  - disk thread: `record.Recorder.threadMain`, writes takes as 24-bit WAV.
//! Tests without hardware call `processCycle` directly with injected input: it is exactly the
//! function the IOProc calls.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io_mod = @import("io");
const ca = @import("ca.zig");
const graph = @import("graph.zig");
const render = @import("render.zig");
const record = @import("record.zig");
const automation = @import("automation.zig");
const Io = std.Io;
/// Web build (src/web): no CoreAudio, no recorder thread; the AudioWorklet calls `processCycle`.
const is_wasm = @import("builtin").cpu.arch.isWasm();
/// macOS: CoreAudio (the reference device path). Elsewhere: `platform.audio`.
const is_mac = @import("builtin").os.tag == .macos;
const platform = @import("platform");
const par_mod = @import("par.zig");
pub const keep_mod = @import("keep.zig");
pub const io_setup = @import("io_setup.zig");
/// D139: Ableton Link on the audio thread (owned by the app, `Engine.setLink`).
pub const LinkSync = link_sync.LinkSync;
const link_sync = @import("linksync.zig");
const link_math = @import("link").math;

/// Worker threads `Config.workers = null` gives with a device: performance cores − 1.
pub fn parWorkersAuto() u32 {
    return if (par_mod.supported) par_mod.perfCores() -| 1 else 0;
}
extern "c" fn os_release(obj: *anyopaque) void;
extern "c" fn os_workgroup_max_parallel_threads(wg: *anyopaque, attr: ?*anyopaque) c_int;

pub const Graph = graph.Graph;
pub const Renderer = render.Renderer;
pub const Take = record.Take;
pub const max_tracks = graph.max_tracks;
pub const max_block = graph.max_block;
pub const max_inputs = 16;

pub const TransportCmd = union(enum) {
    play,
    /// Stops playback and recording (finishing the takes).
    stop,
    locate: core.Tick,
    /// Start recording armed tracks at the playhead (starts playback too).
    record,
    /// Count-in (Settings ▸ Record): play from here on, start recording when the playhead
    /// reaches this tick (block-accurate; the take is placed where it really starts).
    record_at: core.Tick,
    set_loop: render.Loop,
    /// Live's Punch-In / Punch-Out switches: the loop brace is the punch range. With punch-in,
    /// recording starts only at the brace's start (a take never begins before it); with
    /// punch-out it ends at the brace's end (playback goes on). Sample-accurate, and placed so
    /// the compensated take lands exactly on the brace.
    set_punch: struct { in: bool, out: bool },
    /// D75: launch / stop session clips, scenes, back to arrangement (sample-accurate, quantised).
    session: render.SessionCmd,
    /// D75: end recording (finish the takes) and keep playing (recording into a session slot).
    rec_off,
};

pub const SessionCmd = render.SessionCmd;
pub const SessEvent = render.SessEvent;
pub const Timed = render.Timed;

/// D75: a track's session state as the audio thread last saw it.
pub const SessMeter = struct {
    /// Playing session clip (0 = none).
    clip: core.Id = 0,
    /// Queued change: a clip, or a stop (`queued_stop`); 0 and false = nothing queued.
    queued: core.Id = 0,
    queued_stop: bool = false,
    /// Loop position of the playing clip, 0..1.
    phase: f32 = 0,
    /// The track plays the session, not the arrangement.
    override: bool = false,
};

pub const Config = struct {
    io: Io,
    /// null: the default output device's nominal rate (48 kHz when `device == .none`).
    sample_rate: ?f64 = null,
    buffer_frames: u32 = 128,
    /// `.coreaudio`: the system's default device — CoreAudio on macOS, PipeWire (else ALSA) on
    /// Linux, WASAPI on Windows. (Named after the first backend; kept for the many callers.)
    device: enum { coreaudio, none } = .coreaudio,
    /// Hard clamp on what reaches the device (tests use −30). Offline render is never clamped.
    output_ceiling_db: f32 = 0,
    /// Parallel render (par.zig): worker threads besides the audio thread. null = performance
    /// cores − 1 with a CoreAudio device, none without one (tests opt in); 0 = single thread.
    workers: ?u32 = null,
    /// Parallel render: the deadline-aware fallback to single thread (par.zig). Off only in tests
    /// that assert how much ran in parallel.
    par_deadline_fallback: bool = true,
    /// Keep the audio ahead of the playhead in physical memory (keep.zig). null = with a device.
    keep: ?bool = null,
};

pub const TrackMeter = struct { id: core.Id, peak: [2]f32, sess: SessMeter = .{} };
/// A modulator's value (0..1) as the audio thread last evaluated it (envelope followers have no
/// other source: their value depends on the rendered signal).
pub const ModMeter = struct { id: core.Id, value: f32 };
pub const max_mod_meters = automation.max_mods;

pub const Status = struct {
    playhead: core.Tick = 0,
    playhead_sample: i64 = 0,
    playing: bool = false,
    recording: bool = false,
    running: bool = false,
    sample_rate: f64 = 0,
    /// Revision of the core.Project the audio thread is playing.
    revision: u64 = 0,
    n_tracks: usize = 0,
    tracks: [max_tracks]TrackMeter = undefined,
    /// Peak since the previous snapshot (linear).
    master_peak: [2]f32 = .{ 0, 0 },
    /// D174: RMS since the previous snapshot (linear; 0 when no audio was processed).
    master_rms: [2]f32 = .{ 0, 0 },
    /// Dropouts since start. A device reports one twice (overload, then a jump in its clock).
    xruns: u64 = 0,
    /// Song audio locked in memory now (bytes), and locks the system refused.
    kept: keep_mod.Stats = .{},
    rec_dropped_frames: u64 = 0,
    rec_errors: u64 = 0,
    graph_swaps: u64 = 0,
    /// Parallel render: worker threads and their counters (par.zig).
    workers: u32 = 0,
    par: par_mod.Stats = .{},
    n_mods: usize = 0,
    mods: [max_mod_meters]ModMeter = undefined,
    /// Settings ▸ Audio: input channels the device delivers (0 = no input open) and their peak
    /// since the previous snapshot (linear, before the channel mask).
    n_inputs: u8 = 0,
    in_peaks: [max_inputs]f32 = @splat(0),
    /// Reported latencies (frames): input and output (buffer + device + safety offset + stream)
    /// and the shift applied to recorded takes (round trip + driver error compensation).
    in_latency: u32 = 0,
    out_latency: u32 = 0,
    rec_comp: i64 = 0,

    pub fn trackMeters(s: *const Status) []const TrackMeter {
        return s.tracks[0..s.n_tracks];
    }

    /// The audio thread's latest value of modulator `id` (null: not in the playing graph).
    pub fn modValue(s: *const Status, id: core.Id) ?f32 {
        for (s.mods[0..s.n_mods]) |m| if (m.id == id) return m.value;
        return null;
    }
};

/// `Engine.takeBlocks`.
pub const Blocks = struct { worst_ms: f64 = 0, gap_ms: f64 = 0, over: u64 = 0, budget_ms: f64 = 0 };

const MeterMsg = struct {
    n: u16 = 0,
    ids: [max_tracks]core.Id = undefined,
    peaks: [max_tracks][2]f32 = undefined,
    master: [2]f32 = .{ 0, 0 },
    /// D174: Main's sum of squares over `master_n` frames (its RMS).
    master_ss: [2]f32 = .{ 0, 0 },
    master_n: u32 = 0,
    n_mods: u16 = 0,
    mods: [max_mod_meters]ModMeter = undefined,
};

const meter_ring = 4;

const RecTrack = struct { track: core.Id, input: u8, ending: bool = false };

/// Live waveform while recording: one block of `record.chunk_frames` input frames of a track
/// being recorded (audio thread → `Engine.drainLivePeaks`, wait-free). `pos` is the timeline
/// sample the block lands on (latency-compensated, like the take).
pub const LivePeak = struct { track: core.Id, take: u32, pos: i64, n: u16, peak: f32, sum_sq: f32 };
pub const LiveRing = core.rt.Spsc(LivePeak, 8192); // ≈ 40 s of 8 tracks at 48 kHz between drains

/// Everything the audio thread touches. Allocated and pre-touched before the device starts.
/// A one-shot audition buffer (⌘K sound preview, D33): mixed into the device output after the
/// project, independent of the transport, never recorded or rendered offline.
pub const Preview = struct {
    ch: [2][]f32,
    gain: f32,
    /// Playback position (audio thread only).
    pos: usize = 0,

    fn destroy(p: *Preview, gpa: std.mem.Allocator) void {
        gpa.free(p.ch[0]);
        if (p.ch[1].ptr != p.ch[0].ptr) gpa.free(p.ch[1]);
        gpa.destroy(p);
    }
};

const Rt = struct {
    renderer: *Renderer,
    preview_slot: core.rt.Slot(Preview) = .{},
    preview: *Preview,
    preview_left: core.rt.Atomic(u64) = .init(0),
    slot: core.rt.Slot(Graph) = .{},
    graph: *Graph,
    cmds: core.rt.Spsc(TransportCmd, 256) = .{},
    /// D75: started / stopped session clips (audio thread → control thread, capture).
    sess_events: render.SessRing = .{},
    /// D75: each track's session state (track id, clip, queued, flags | phase << 32), by graph
    /// track index, written every cycle.
    sess_state: [max_tracks][4]core.rt.Atomic(u64) = @splat(@splat(.init(0))),
    meters: core.rt.Spsc(MeterMsg, meter_ring) = .{},
    rec_ring: *record.Ring,
    /// M5 MIDI: piano-roll audition notes (UI thread → audio thread).
    audition: graph.midi.Ring = .{},
    // recording (audio thread only)
    recording: bool = false,
    /// Count-in / record pressed: sample where recording may start (-1 = none pending; punch-in
    /// can move the start later).
    rec_at: i64 = -1,
    /// Live's punch switches (`TransportCmd.set_punch`).
    punch_in: bool = false,
    punch_out: bool = false,
    /// The compensation the current take started with (live peaks use the same).
    rec_take_comp: i64 = 0,
    take: u32 = 0,
    rec: [record.max_rec_tracks]RecTrack = undefined,
    n_rec: usize = 0,
    live: LiveRing = .{},
    live_dropped: core.rt.Atomic(u64) = .init(0),
    /// M4: MIDI takes (audio thread → `Engine.drainMidiTakes`) and the MIDI tracks recording.
    midi_rec: graph.midi.RecRing = .{},
    /// Capture MIDI: live input as it is played (audio thread → `Engine.drainCapture`).
    cap: graph.midi.CapRing = .{},
    midi_rec_tracks: [32]core.Id = undefined,
    /// D110: live note-ons on armed MIDI tracks (audio thread → `Engine.drainNoteTap`).
    note_tap: graph.midi.RecRing = .{},
    n_midi_rec: usize = 0,
    // published to other threads
    playhead_sample: core.rt.Atomic(i64) = .init(0),
    playhead_tick: core.rt.Atomic(i64) = .init(0),
    playing: std.atomic.Value(bool) = .init(false),
    recording_a: std.atomic.Value(bool) = .init(false),
    revision: core.rt.Atomic(u64) = .init(0),
    /// `Graph.seq` of the graph the audio thread is using (stored right after acquiring it).
    active_seq: core.rt.Atomic(u64) = .init(0),
    rec_dropped: core.rt.Atomic(u64) = .init(0),
    overloads: core.rt.Atomic(u64) = .init(0),
    discontinuities: core.rt.Atomic(u64) = .init(0),
    /// The slowest block and the longest wait for the next one since `takeBlocks` (host units),
    /// and blocks that took longer than they play.
    block_max: core.rt.Atomic(u64) = .init(0),
    gap_max: core.rt.Atomic(u64) = .init(0),
    blocks_over: core.rt.Atomic(u64) = .init(0),
    block_frames: core.rt.Atomic(u64) = .init(0),
    block_end: u64 = 0,
    /// The loop in samples (-1: none), for keep.zig.
    loop_a: core.rt.Atomic(i64) = .init(-1),
    loop_b: core.rt.Atomic(i64) = .init(-1),
    callbacks: core.rt.Atomic(u64) = .init(0),
    // Settings ▸ Audio (control thread writes, audio thread reads)
    in_mask: core.rt.Atomic(u32) = .init(0xffff_ffff),
    out_pair: core.rt.Atomic(u32) = .init(0),
    /// Samples recorded takes are moved earlier (round-trip latency + driver error compensation).
    rec_comp: core.rt.Atomic(i64) = .init(0),
    tone_on: std.atomic.Value(bool) = .init(false),
    tone_gain: core.rt.Atomic(u32) = .init(0),
    tone_hz: core.rt.Atomic(u32) = .init(@bitCast(@as(f32, 440))),
    tone_phase: f64 = 0,
    cpu_sim: core.rt.Atomic(u32) = .init(0),
    fake_in: std.atomic.Value(bool) = .init(false),
    fake_phase: f64 = 0,
    fake_bufs: [2][max_block]f32 = undefined,
    /// Input peaks (f32 bits), max since the last snapshot; number of input channels seen.
    in_peak: [max_inputs]core.rt.Atomic(u32) = @splat(.init(0)),
    /// Frames processed since creation (playing or not): the clock of the meters' peak hold.
    frames: core.rt.Atomic(u64) = .init(0),
    n_in: core.rt.Atomic(u32) = .init(0),
    // device side
    ceiling: f32 = 1,
    expected_out_time: f64 = -1,
    in_bufs: [max_inputs][max_block]f32 = undefined,
    out: [2][max_block]f32 = undefined,
    zeros: [max_block]f32 = undefined,
    msg: MeterMsg = .{},
    /// D139: the app's Link peer (null: none; it stays alive while the engine has it).
    link: std.atomic.Value(?*LinkSync) = .init(null),
    /// Session time of the current block, µs, when the caller gives one (tests and the
    /// headless clock; 0 = the device's timestamp or the Link clock).
    link_at_us: i64 = 0,
    link_chunk_us: i64 = 0,
};

const Device = struct {
    /// The IO thread's audio workgroup (os_workgroup_t, released on stop), for the workers.
    workgroup: ?*anyopaque = null,
    /// Linux / Windows: the platform stream (its own realtime thread).
    stream: ?platform.audio.Stream = null,
    dev: ca.AudioObjectID = 0,
    aggregate: ?ca.AudioObjectID = null,
    proc_id: ca.AudioDeviceIOProcID = null,
    has_input: bool = false,
    in_latency: u32 = 0,
    out_latency: u32 = 0,
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cfg: Config,
    sample_rate: f64,
    rt: *Rt,
    rec_ring: *record.Ring,
    recorder: *record.Recorder,
    rec_thread: ?std.Thread = null,
    /// Settings ▸ Audio (`applySetup`).
    setup: io_setup.Setup = .{},
    /// Why the last `start` opened no input although one was wanted ("" = fine).
    input_problem: []const u8 = "",
    slots: graph.SlotMap = .{},
    device: ?Device = null,
    publish_seq: u64 = 0,
    published_latency: u32 = 0,
    published_armed: bool = false,
    /// Live's tempo Nudge (control bar): while a nudge button is held the song plays this much
    /// faster (> 1) or slower (< 1). Only the published graph's tempo bends; the project's tempo
    /// (and the tempo field) stay as they are, so releasing the button goes back exactly.
    tempo_scale: f64 = 1,
    last_meter: MeterMsg = .{},
    /// Peak hold shared by every `snapshot` reader (UI frame, MCP status_get, settings): the
    /// audio thread's peaks are swapped to zero once, then held here for one to two windows
    /// of processed audio, so a second reader sees the same peak instead of silence.
    hold: PeakHold = .{},
    midi_recorder: graph.midi.Recorder = .{},
    /// Parallel render pool (par.zig), owned here; the renderer points at it while it renders.
    par: ?*par_mod.Par = null,
    keep: ?*keep_mod.Keep = null,

    pub fn create(gpa: std.mem.Allocator, cfg: Config) !*Engine {
        const sr: f64 = cfg.sample_rate orelse switch (cfg.device) {
            .none => 48_000,
            .coreaudio => if (comptime is_wasm or !is_mac) 48_000 else blk: {
                const out = ca.get(ca.AudioObjectID, ca.kAudioObjectSystemObject, ca.prop.default_output, ca.scope_global) catch break :blk 48_000;
                break :blk ca.get(f64, out, ca.prop.nominal_sample_rate, ca.scope_global) catch 48_000;
            },
        };
        _ = core.rt.tripwire.init();
        const e = try gpa.create(Engine);
        errdefer gpa.destroy(e);
        e.* = .{ .gpa = gpa, .io = cfg.io, .cfg = cfg, .sample_rate = sr, .rt = undefined, .rec_ring = undefined, .recorder = undefined };

        const renderer = try Renderer.create(gpa, sr);
        errdefer renderer.destroy(gpa);
        var empty: core.Project = .{};
        const g0 = try graph.compile(gpa, &empty, null, sr, &e.slots);
        errdefer g0.destroy(gpa);
        e.rec_ring = try gpa.create(record.Ring);
        errdefer gpa.destroy(e.rec_ring);
        e.rec_ring.* = .{};
        e.rt = try gpa.create(Rt);
        errdefer gpa.destroy(e.rt);
        const pv0 = try gpa.create(Preview);
        errdefer gpa.destroy(pv0);
        pv0.* = .{ .ch = .{ &.{}, &.{} }, .gain = 0 };
        e.rt.* = .{ .renderer = renderer, .graph = g0, .rec_ring = e.rec_ring, .preview = pv0 };
        renderer.audition_in = &e.rt.audition; // M5 MIDI
        renderer.host_per_sample = hostPerSample(sr);
        @memset(std.mem.sliceAsBytes(&e.rt.in_bufs), 0);
        @memset(std.mem.sliceAsBytes(&e.rt.out), 0);
        @memset(&e.rt.zeros, 0);
        e.rt.ceiling = @min(1, dsp.dbToLin(cfg.output_ceiling_db));
        renderer.graphChanged(g0);
        renderer.midi_rec = &e.rt.midi_rec;
        renderer.note_tap = &e.rt.note_tap;
        renderer.cap_out = &e.rt.cap;
        renderer.sess_out = &e.rt.sess_events;

        e.recorder = try gpa.create(record.Recorder);
        errdefer gpa.destroy(e.recorder);
        e.recorder.* = .{ .gpa = gpa, .io = cfg.io, .ring = e.rec_ring };
        if (!is_wasm) e.rec_thread = try std.Thread.spawn(.{}, record.Recorder.threadMain, .{e.recorder});
        if (keep_mod.supported and (cfg.keep orelse (cfg.device != .none))) {
            e.keepFixed(true);
            e.keep = keep_mod.Keep.create(gpa, sr, std.mem.sliceAsBytes(renderer.hq), e.rt, keepWhere) catch null;
            if (e.keep == null) e.keepFixed(false);
        }
        if (cfg.device == .none) if (cfg.workers) |w| if (w > 0) try e.setWorkers(w);
        return e;
    }

    pub fn destroy(e: *Engine) void {
        e.stop();
        e.setWorkers(0) catch {};
        if (e.keep) |k| {
            k.destroy();
            e.keepFixed(false);
        }
        e.recorder.running.store(false, .release);
        if (!is_wasm) if (e.rec_thread) |t| t.join();
        e.recorder.deinit();
        e.midi_recorder.deinit(e.gpa);
        e.gpa.destroy(e.recorder);
        while (e.rt.slot.drainRetired()) |g| g.destroy(e.gpa);
        if (e.rt.slot.pending.swap(null, .acq_rel)) |g| g.destroy(e.gpa);
        e.rt.graph.destroy(e.gpa);
        e.slots.deinit(e.gpa); // after every graph
        while (e.rt.preview_slot.drainRetired()) |p| p.destroy(e.gpa);
        if (e.rt.preview_slot.pending.swap(null, .acq_rel)) |p| p.destroy(e.gpa);
        e.rt.preview.destroy(e.gpa);
        e.rt.renderer.destroy(e.gpa);
        e.gpa.destroy(e.rt);
        e.gpa.destroy(e.rec_ring);
        e.gpa.destroy(e);
    }

    // ------------------------------------------------------------ control thread API

    /// Compile `project` against `media` and hand it to the audio thread (lock-free swap).
    /// Restarts the device when record-arming changes whether input is needed.
    pub fn publish(e: *Engine, project: *const core.Project, media: *const io_mod.MediaStore) !void {
        var bent: core.Project = undefined;
        const src_p = if (e.tempo_scale != 1) blk: { // a held Nudge: the same project, bent tempo
            bent = project.*;
            bent.tempo_bpm = project.tempo_bpm * e.tempo_scale;
            break :blk &bent;
        } else project;
        const g = try graph.compile(e.gpa, src_p, media, e.sample_rate, &e.slots);
        e.publish_seq += 1;
        g.seq = e.publish_seq;
        e.published_latency = g.latency;
        const armed = g.anyArmed();
        if (e.keep) |k| if (keep_mod.plan(e.gpa, g)) |p| k.set(p) else |_| {}; // no memory: as before
        if (e.rt.slot.publish(g)) |stale| stale.destroy(e.gpa);
        e.collect();
        if (armed != e.published_armed) {
            e.published_armed = armed;
            // The input stays open while one is selected (Live keeps it open: meters, no
            // restart glitch on arm). Only a device started without one retries when arming.
            if (e.device) |d| if (armed and !d.has_input and e.wantInput()) {
                e.stop();
                try e.start();
            };
        }
    }

    /// Plugin instances for published graphs come from `loader` (the app's plugin host).
    pub fn setPluginLoader(e: *Engine, loader: ?graph.PluginLoader) void {
        e.slots.plugins.loader = loader;
        e.slots.plugins.retryFailed();
    }

    /// M4: live MIDI input (CoreMIDI → audio thread), monitored on armed MIDI tracks. Set once
    /// before `start` (or while the device is stopped).
    pub fn setMidiInput(e: *Engine, ring: ?*graph.midi.Ring) void {
        e.rt.renderer.midi_in = ring;
    }

    /// The live instance of a plugin device (main thread: params, state, editor, idle).
    pub fn pluginInstance(e: *Engine, device: core.Id) ?*graph.plugins.Instance {
        return e.slots.plugins.instance(device);
    }

    /// D62: a shaper module's before/after scope (device id or module lane id; main thread).
    pub fn shaperScope(e: *Engine, id: core.Id, out: *[2][dsp.shaper.scope_bins]f32) bool {
        for (e.slots.shapers.boxes.items) |b| if (b.id == id) {
            b.shaper.readScope(out);
            return true;
        };
        return false;
    }

    /// D194: a Synth Station's live output and sources (false: not running).
    pub fn stationLive(e: *Engine, id: core.Id, out: *[graph.fx.station.scope_len]f32, src: *[2][graph.fx.station.n_src]f32) bool {
        const b = e.slots.fxs.find(id) orelse return false;
        if (b.kind != .station) return false;
        b.st.stn.readLive(out, src);
        return true;
    }

    /// All live plugin instances (main thread; for `idle`).
    pub fn pluginBoxes(e: *Engine) []const *graph.PluginBox {
        return e.slots.plugins.boxes.items;
    }

    /// Graph-wide plugin latency of the last published graph (samples).
    pub fn latency(e: *const Engine) u32 {
        return e.published_latency;
    }

    /// Sequence number of the last `publish` (see `released`).
    pub fn publishedSeq(e: *const Engine) u64 {
        return e.publish_seq;
    }

    /// True once no graph older than publish `seq` can still be read by the audio thread, so
    /// media those graphs pointed into (e.g. a MediaStore replaced by opening a project) may be
    /// freed. Without a running device nothing reads graphs (tests calling `processCycle` from
    /// another thread must not rely on this).
    pub fn released(e: *Engine, seq: u64) bool {
        e.collect();
        if (e.device == null) return true;
        return e.rt.active_seq.load(.acquire) >= seq;
    }

    /// Free graphs the audio thread retired. Called by publish/snapshot; cheap.
    pub fn collect(e: *Engine) void {
        while (e.rt.slot.drainRetired()) |old| old.destroy(e.gpa);
        while (e.rt.preview_slot.drainRetired()) |old| old.destroy(e.gpa);
    }

    /// Start auditioning `l`/`r` (engine sample rate; copied) at `gain_db`, replacing any
    /// running preview. Plays on the device whether or not the transport runs.
    pub fn preview(e: *Engine, l: []const f32, r: []const f32, gain_db: f32) !void {
        const p = try e.gpa.create(Preview);
        errdefer e.gpa.destroy(p);
        const cl = try e.gpa.dupe(f32, l);
        errdefer e.gpa.free(cl);
        const cr = if (r.ptr == l.ptr) cl else try e.gpa.dupe(f32, r);
        p.* = .{ .ch = .{ cl, cr }, .gain = dsp.dbToLin(gain_db) };
        if (e.rt.preview_slot.publish(p)) |stale| stale.destroy(e.gpa);
        e.collect();
    }

    pub fn previewStop(e: *Engine) !void {
        try e.preview(&.{}, &.{}, -150);
    }

    /// Frames of the current preview still to play (as of the last audio cycle).
    pub fn previewLeft(e: *const Engine) u64 {
        return e.rt.preview_left.load(.acquire);
    }

    pub fn transport(e: *Engine, cmd: TransportCmd) error{QueueFull}!void {
        if (!e.rt.cmds.push(cmd)) return error.QueueFull;
    }

    /// What the blocks since the last call looked like: tells a slow render apart from a block
    /// that the system started late. Control thread (one reader: the dropout log).
    pub fn takeBlocks(e: *Engine) Blocks {
        const ms = 1000 / (e.rt.renderer.host_per_sample * e.sample_rate);
        return .{
            .worst_ms = @as(f64, @floatFromInt(e.rt.block_max.swap(0, .monotonic))) * ms,
            .gap_ms = @as(f64, @floatFromInt(e.rt.gap_max.swap(0, .monotonic))) * ms,
            .over = e.rt.blocks_over.swap(0, .monotonic),
            .budget_ms = @as(f64, @floatFromInt(e.rt.block_frames.load(.monotonic))) / e.sample_rate * 1000,
        };
    }

    /// Lock (or let go of) the buffers every block uses.
    fn keepFixed(e: *Engine, on: bool) void {
        const r = e.rt.renderer;
        for ([_][]const u8{ std.mem.asBytes(r), std.mem.sliceAsBytes(r.pv), std.mem.asBytes(e.rt) }) |m| {
            if (on) _ = keep_mod.lock(m) else keep_mod.unlock(m);
        }
    }

    /// The playhead (ticks) without taking a snapshot: `snapshot` drains the input peaks and
    /// meter messages, so a caller that only wants the position must not take them from the UI.
    pub fn playheadTick(e: *const Engine) core.Tick {
        return e.rt.playhead_tick.load(.acquire);
    }

    pub fn snapshot(e: *Engine) Status {
        e.collect();
        var s: Status = .{
            .playhead = e.rt.playhead_tick.load(.acquire),
            .playhead_sample = e.rt.playhead_sample.load(.acquire),
            .playing = e.rt.playing.load(.acquire),
            .recording = e.rt.recording_a.load(.acquire),
            .running = e.device != null,
            .sample_rate = e.sample_rate,
            .revision = e.rt.revision.load(.acquire),
            .xruns = @max(e.rt.overloads.load(.monotonic), e.rt.discontinuities.load(.monotonic)),
            .kept = if (e.keep) |k| k.stats() else .{},
            .rec_dropped_frames = e.rt.rec_dropped.load(.monotonic),
            .rec_errors = e.recorder.errors.load(.monotonic),
            .graph_swaps = e.rt.slot.swaps.load(.monotonic),
            .workers = if (e.par) |p| @intCast(p.workers.len) else 0,
            .par = if (e.par) |p| p.stats() else .{},
            .rec_comp = e.rt.rec_comp.load(.monotonic),
        };
        if (e.device) |d| {
            s.in_latency = d.in_latency;
            s.out_latency = d.out_latency;
        }
        s.n_inputs = @intCast(@min(e.rt.n_in.load(.acquire), max_inputs));
        for (&s.in_peaks, &e.rt.in_peak) |*o, *a| o.* = @bitCast(a.swap(0, .acq_rel));
        // Merge every meter message since the last snapshot (max per track id).
        var got = false;
        var acc: MeterMsg = .{};
        while (e.rt.meters.pop()) |m| {
            if (!got) {
                acc = m;
                got = true;
                continue;
            }
            // newest track list wins; carry peaks over by position when ids match
            var merged = m;
            for (0..m.n) |i| if (i < acc.n and acc.ids[i] == m.ids[i]) m_max(&merged.peaks[i], acc.peaks[i]);
            m_max(&merged.master, acc.master);
            merged.master_ss = .{ merged.master_ss[0] + acc.master_ss[0], merged.master_ss[1] + acc.master_ss[1] };
            merged.master_n +|= acc.master_n;
            // modulator values: the newest message already holds the latest ones
            acc = merged;
        }
        if (!got) {
            // nothing new: report the last track list with zero peaks
            acc = e.last_meter;
            for (acc.peaks[0..acc.n]) |*p| p.* = .{ 0, 0 };
            acc.master = .{ 0, 0 };
            acc.master_ss = .{ 0, 0 };
            acc.master_n = 0;
        }
        e.last_meter = acc;
        s.n_tracks = acc.n;
        for (0..acc.n) |i| {
            s.tracks[i] = .{ .id = acc.ids[i], .peak = acc.peaks[i] };
            const ss = &e.rt.sess_state[i];
            const flags = ss[3].load(.acquire);
            if (ss[0].load(.monotonic) != acc.ids[i]) continue;
            s.tracks[i].sess = .{
                .clip = ss[1].load(.monotonic),
                .queued = ss[2].load(.monotonic),
                .queued_stop = flags & 1 != 0,
                .override = flags & 2 != 0,
                .phase = @bitCast(@as(u32, @truncate(flags >> 32))),
            };
        }
        s.master_peak = acc.master;
        if (acc.master_n > 0) {
            const nf: f32 = @floatFromInt(acc.master_n);
            s.master_rms = .{ @sqrt(acc.master_ss[0] / nf), @sqrt(acc.master_ss[1] / nf) };
        }
        e.hold.apply(e.rt.frames.load(.monotonic), @intFromFloat(e.sample_rate * peak_hold_s), &s);
        s.n_mods = acc.n_mods; // values persist across snapshots (latest message wins)
        @memcpy(s.mods[0..acc.n_mods], acc.mods[0..acc.n_mods]);
        return s;
    }

    /// Forget the held peaks (tests; a device change).
    pub fn dropPeakHold(e: *Engine) void {
        e.hold = .{ .t0 = e.rt.frames.load(.monotonic) };
    }

    /// D75: session clips started / stopped since the last call (capture to the arrangement).
    /// Capture MIDI: live input messages since the last call, oldest first (control thread).
    pub fn drainCapture(e: *Engine, out: []graph.midi.CapMsg) usize {
        var n: usize = 0;
        while (n < out.len) : (n += 1) out[n] = e.rt.cap.pop() orelse break;
        return n;
    }

    pub fn drainSession(e: *Engine, out: []SessEvent) usize {
        var n: usize = 0;
        while (n < out.len) : (n += 1) out[n] = e.rt.sess_events.pop() orelse break;
        return n;
    }

    /// D110: live note-ons played into armed MIDI tracks since the last call. Control thread.
    pub fn drainNoteTap(e: *Engine, out: []graph.midi.RecMsg) usize {
        var n: usize = 0;
        while (n < out.len) : (n += 1) out[n] = e.rt.note_tap.pop() orelse break;
        return n;
    }

    /// M4: finished MIDI takes (caller owns the slice and each take). Control thread.
    pub fn drainMidiTakes(e: *Engine, gpa: std.mem.Allocator) ![]graph.midi.Take {
        while (e.rt.midi_rec.pop()) |m| try e.midi_recorder.feed(e.gpa, m);
        return e.midi_recorder.drain(gpa);
    }

    /// Finished takes (caller owns the slice and each Take; see `Take.commit`).
    /// Live waveform blocks of the takes being recorded, oldest first, into `out` (main thread,
    /// every frame). Returns how many.
    pub fn drainLivePeaks(e: *Engine, out: []LivePeak) usize {
        var n: usize = 0;
        while (n < out.len) : (n += 1) out[n] = e.rt.live.pop() orelse break;
        return n;
    }

    pub fn drainRecorded(e: *Engine, gpa: std.mem.Allocator) ![]Take {
        return e.recorder.takeDone(gpa);
    }

    /// Recordings go to `<dir>/<project_folder>/media/` (created if missing).
    pub fn setProjectDir(e: *Engine, dir: Io.Dir, project_folder: []const u8) !void {
        var pd = try dir.createDirPathOpen(e.io, project_folder, .{});
        defer pd.close(e.io);
        const md = try pd.createDirPathOpen(e.io, io_mod.project_file.media_dir, .{});
        e.recorder.setDir(md);
    }

    /// Render `range` of `project` to a 32-bit float stereo WAV at the project's sample rate,
    /// with the same process function the audio thread uses. `out_path` is relative to cwd
    /// or absolute.
    pub fn renderOffline(e: *Engine, project: *const core.Project, media: *const io_mod.MediaStore, range: Range, out_path: []const u8) !RenderStats {
        return renderOfflineTo(e.gpa, e.io, project, media, range, Io.Dir.cwd(), out_path);
    }

    // ------------------------------------------------------------ device

    pub fn start(e: *Engine) !void {
        if (comptime is_wasm) return error.NoAudioDevice; // the AudioWorklet drives processCycle
        if (e.device != null) return;
        if (e.cfg.device == .none) return error.NoDevice;
        if (comptime !is_mac) return e.startPlatform();
        var d: Device = .{};
        e.input_problem = "";
        const out = e.pickDevice(false) orelse return error.NoAudioDevice;
        d.dev = out;
        d.out_latency = ca.scopeLatency(out, ca.scope_output);
        if (e.wantInput()) input: {
            const in = e.pickDevice(true) orelse {
                e.input_problem = "no input device";
                break :input;
            };
            if (ca.channelCount(in, ca.scope_input) == 0) {
                e.input_problem = "the input device has no input channels";
                break :input;
            }
            if (in != out) {
                var in_uid: [256:0]u8 = @splat(0);
                var out_uid: [256:0]u8 = @splat(0);
                _ = ca.getString(in, ca.prop.device_uid, &in_uid) catch break :input;
                _ = ca.getString(out, ca.prop.device_uid, &out_uid) catch break :input;
                const agg = ca.createAggregate(&in_uid, &out_uid) catch {
                    e.input_problem = "could not combine the input and output devices";
                    break :input;
                };
                d.aggregate = agg;
                d.dev = agg;
                try e.io.sleep(.fromMilliseconds(200), .awake); // aggregate publishes its streams
            }
            d.has_input = true;
            d.in_latency = ca.scopeLatency(in, ca.scope_input);
        }
        errdefer if (d.aggregate) |a| {
            _ = ca.AudioHardwareDestroyAggregateDevice(a);
        };
        const sr = try ca.get(f64, d.dev, ca.prop.nominal_sample_rate, ca.scope_global);
        if (sr != e.sample_rate) {
            ca.set(f64, d.dev, ca.prop.nominal_sample_rate, ca.scope_global, e.sample_rate) catch {};
            try e.io.sleep(.fromMilliseconds(100), .awake);
            if (try ca.get(f64, d.dev, ca.prop.nominal_sample_rate, ca.scope_global) != e.sample_rate) return error.SampleRateMismatch;
        }
        ca.set(u32, d.dev, ca.prop.buffer_frame_size, ca.scope_global, e.setup.buffer_frames) catch {};
        const buf = ca.quiet(u32, d.dev, ca.prop.buffer_frame_size, ca.scope_global) orelse e.setup.buffer_frames;
        d.out_latency += buf;
        if (d.has_input) d.in_latency += buf;
        e.rt.expected_out_time = -1;
        e.rt.block_end = 0;
        try ca.check(ca.AudioDeviceCreateIOProcID(d.dev, ioProc, e.rt, &d.proc_id), "CreateIOProcID");
        errdefer _ = ca.AudioDeviceDestroyIOProcID(d.dev, d.proc_id);
        const over = ca.AudioObjectPropertyAddress{ .mSelector = ca.prop.processor_overload, .mScope = ca.scope_global };
        _ = ca.AudioObjectAddPropertyListener(d.dev, &over, overloadListener, e.rt);
        // parallel render: workers join the IO thread's audio workgroup (realtime, same deadline)
        const want = e.cfg.workers orelse parWorkersAuto();
        if (want > 0 and par_mod.supported) {
            d.workgroup = ca.get(?*anyopaque, d.dev, ca.fourcc("oswg"), ca.scope_global) catch null;
            var nw = want;
            if (d.workgroup) |wg| {
                const m = os_workgroup_max_parallel_threads(wg, null);
                if (m > 1) nw = @min(nw, @as(u32, @intCast(m - 1)));
            }
            e.rt.renderer.par = null;
            if (e.par) |p| p.destroy();
            e.par = par_mod.Par.create(e.gpa, .{ .workers = nw, .sample_rate = e.sample_rate, .buffer_frames = e.cfg.buffer_frames, .workgroup = d.workgroup, .deadline_fallback = e.cfg.par_deadline_fallback }) catch null;
            e.rt.renderer.par = e.par;
        }
        errdefer {
            e.rt.renderer.par = null;
            if (e.par) |p| p.destroy();
            e.par = null;
            if (d.workgroup) |wg| os_release(wg);
        }
        try ca.check(ca.AudioDeviceStart(d.dev, d.proc_id), "AudioDeviceStart");
        e.device = d;
        e.pushSetup();
        if (e.rt.link.load(.acquire)) |l| e.linkLatency(l);
    }

    /// Whether `start` should open an input (Settings ▸ Audio ▸ Input "No input" turns it off).
    pub fn wantInput(e: *const Engine) bool {
        return e.setup.input;
    }

    /// The configured device for one direction (its UID), else the system default.
    fn pickDevice(e: *const Engine, input: bool) ?ca.AudioObjectID {
        const uid = if (input) e.setup.in_dev.slice() else e.setup.out_dev.slice();
        if (uid.len > 0) {
            const d = ca.deviceByUid(uid);
            if (d != ca.kAudioObjectUnknown) return d;
            std.log.warn("audio: {s} device {s} is not connected; using the system default", .{ if (input) "input" else "output", uid });
        }
        const d = ca.quiet(ca.AudioObjectID, ca.kAudioObjectSystemObject, if (input) ca.prop.default_input else ca.prop.default_output, ca.scope_global) orelse return null;
        return if (d == ca.kAudioObjectUnknown) null else d;
    }

    /// Settings ▸ Audio: devices, buffer, channels, compensation, test tone, CPU simulator.
    /// Restarts the device (cleanly: stop, then start) only when a device or the buffer
    /// changed; the rest applies on the fly. Control thread.
    pub fn applySetup(e: *Engine, s: io_setup.Setup) !void {
        const old = e.setup;
        e.setup = s;
        const restart = !old.in_dev.eql(s.in_dev.slice()) or !old.out_dev.eql(s.out_dev.slice()) or old.input != s.input or old.buffer_frames != s.buffer_frames;
        e.cfg.buffer_frames = s.buffer_frames;
        e.pushSetup();
        if (restart and e.device != null) {
            e.stop();
            try e.start();
        }
    }

    /// Hands the on-the-fly part of the setup to the audio thread.
    fn pushSetup(e: *Engine) void {
        const s = &e.setup;
        const rt = e.rt;
        rt.in_mask.store(s.in_mask, .release);
        rt.out_pair.store(s.out_pair, .release);
        rt.tone_gain.store(@bitCast(dsp.dbToLin(s.tone_db)), .release);
        rt.tone_hz.store(@bitCast(s.tone_hz), .release);
        rt.tone_on.store(s.test_tone, .release);
        rt.cpu_sim.store(@min(s.cpu_sim, 95), .release);
        rt.fake_in.store(s.fake_input, .release);
        const d: Device = e.device orelse .{};
        const comp_ms: f64 = s.driver_comp_ms;
        const round_trip: i64 = if (d.has_input) @as(i64, d.in_latency) + d.out_latency else 0;
        rt.rec_comp.store(round_trip + @as(i64, @intFromFloat(@round(comp_ms * e.sample_rate / 1000))), .release);
    }

    /// Input / output device names in use (Settings ▸ Audio). "" when not open.
    pub fn inputName(e: *Engine, buf: []u8) []const u8 {
        if (comptime !is_mac) return "";
        const d = e.device orelse return "";
        if (!d.has_input) return "";
        const in = e.pickDevice(true) orelse return "";
        return ca.getString(in, ca.prop.name, buf) catch "";
    }

    pub fn outputName(e: *Engine, buf: []u8) []const u8 {
        if (comptime !is_mac) return e.deviceName(buf);
        if (e.device == null) return "";
        const out = e.pickDevice(false) orelse return "";
        return ca.getString(out, ca.prop.name, buf) catch "";
    }

    /// Whether the running device has an input open.
    pub fn inputOpen(e: *const Engine) bool {
        return if (e.device) |d| d.has_input else false;
    }

    /// Linux / Windows: open the platform's default device (src/platform/audio.zig). Single
    /// threaded render for now: the parallel pool needs the IO workgroup only CoreAudio has.
    fn startPlatform(e: *Engine) !void {
        const sr: u32 = @intFromFloat(e.sample_rate);
        const cb: platform.audio.Callback = .{ .ctx = e.rt, .process = platformProcess, .xrun = platformXrun };
        const s = platform.audio.open(e.gpa, .{ .sample_rate = sr, .buffer_frames = e.cfg.buffer_frames, .input = e.wantInput() }, cb) catch |err| {
            std.log.warn("audio device: {t}", .{err});
            return error.NoAudioDevice;
        };
        e.rt.expected_out_time = -1;
        e.device = .{ .stream = s, .has_input = e.wantInput() };
        e.pushSetup();
    }

    pub fn stop(e: *Engine) void {
        if (comptime is_wasm) return;
        const d = e.device orelse return;
        if (comptime !is_mac) {
            if (d.stream) |st| st.close(); // joins its thread: no cycle in flight after this
            e.device = null;
            return;
        }
        _ = ca.AudioDeviceStop(d.dev, d.proc_id);
        const over = ca.AudioObjectPropertyAddress{ .mSelector = ca.prop.processor_overload, .mScope = ca.scope_global };
        _ = ca.AudioObjectRemovePropertyListener(d.dev, &over, overloadListener, e.rt);
        _ = ca.AudioDeviceDestroyIOProcID(d.dev, d.proc_id);
        // the IOProc is gone: no segment in flight, the pool can go
        e.rt.renderer.par = null;
        if (e.par) |p| p.destroy();
        e.par = null;
        if (d.workgroup) |wg| os_release(wg);
        if (d.aggregate) |a| _ = ca.AudioHardwareDestroyAggregateDevice(a);
        e.device = null;
    }

    /// Parallel render without a device (tests, benchmarks): `n` worker threads (0 = single
    /// thread). Control thread, never while `processCycle` runs. With a device, `start` makes the
    /// pool (Config.workers) and this is refused.
    pub fn setWorkers(e: *Engine, n: u32) !void {
        if (e.device != null) return error.DeviceRunning;
        e.rt.renderer.par = null;
        if (e.par) |p| p.destroy();
        e.par = null;
        if (n == 0 or !par_mod.supported) return;
        e.par = try par_mod.Par.create(e.gpa, .{ .workers = n, .sample_rate = e.sample_rate, .buffer_frames = e.cfg.buffer_frames, .deadline_fallback = e.cfg.par_deadline_fallback });
        e.rt.renderer.par = e.par;
    }

    /// Actual device buffer size (frames), when running.
    /// Name of the output device in use ("none" offline). For logs.
    pub fn deviceName(e: *Engine, buf: []u8) []const u8 {
        const d = e.device orelse return "none";
        if (comptime !is_mac) return if (d.stream) |st| st.name() else "none";
        return ca.getString(d.dev, ca.prop.name, buf) catch "?";
    }

    pub fn deviceBuffer(e: *Engine) ?u32 {
        const d = e.device orelse return null;
        if (comptime !is_mac) return if (d.stream) |st| st.bufferFrames() else null;
        return ca.get(u32, d.dev, ca.prop.buffer_frame_size, ca.scope_global) catch null;
    }

    // ------------------------------------------------------------ audio thread

    /// One audio cycle: pick up a new graph, apply transport commands, queue recorded input,
    /// render, publish meters/playhead. RT-safe. `inputs` are the device input channels
    /// (deinterleaved, each ≥ out_l.len frames). The IOProc calls this; so do the tests.
    pub fn processCycle(e: *Engine, inputs: []const []const f32, out_l: []f32, out_r: []f32) void {
        cycle(e.rt, inputs, out_l, out_r);
    }

    // ---- M5 MIDI
    /// Like `processCycle` for a block whose first sample plays at host time `host` (tests of
    /// timestamped live input; the device callback passes CoreAudio's output time).
    pub fn processCycleAt(e: *Engine, host: u64, inputs: []const []const f32, out_l: []f32, out_r: []f32) void {
        e.rt.renderer.block_host = host;
        cycle(e.rt, inputs, out_l, out_r);
        e.rt.renderer.block_host = 0;
    }

    /// Like `processCycle` for a block whose first sample is at Link session time `t_us`
    /// (tests; the headless clock that plays without a device while Link is on).
    pub fn processCycleLinkAt(e: *Engine, t_us: i64, inputs: []const []const f32, out_l: []f32, out_r: []f32) void {
        e.rt.link_at_us = t_us;
        cycle(e.rt, inputs, out_l, out_r);
        e.rt.link_at_us = 0;
    }

    /// D139: give the audio thread the app's Link peer (null: none). Control thread; `s` must
    /// outlive the engine's use of it (set null, then a cycle, before destroying it).
    pub fn setLink(e: *Engine, s: ?*LinkSync) void {
        if (s) |l| e.linkLatency(l);
        e.rt.link.store(s, .release);
    }

    fn linkLatency(e: *Engine, l: *LinkSync) void {
        const d = e.device orelse {
            l.lat_us.store(0, .release);
            l.host_lat_us.store(0, .release);
            return;
        };
        const buf = e.deviceBuffer() orelse 0;
        const us = 1e6 / e.sample_rate;
        l.lat_us.store(@intFromFloat(@as(f64, @floatFromInt(d.out_latency)) * us), .release);
        l.host_lat_us.store(@intFromFloat(@as(f64, @floatFromInt(d.out_latency -| buf)) * us), .release);
    }

    /// Metronome on/off and level (linear gain). Any thread; the audio thread reads atomics.
    pub fn setMetronome(e: *Engine, on: bool, gain: f32) void {
        e.rt.renderer.metro.setGain(gain);
        e.rt.renderer.metro.setOn(on);
    }

    /// Host units (mach_absolute_time) per sample at this engine's rate.
    pub fn hostUnitsPerSample(e: *const Engine) f64 {
        return e.rt.renderer.host_per_sample;
    }

    /// Plays (`on`) or releases a note on `track`'s instrument now, whether or not it is armed
    /// (piano-roll audition). Main thread. False if the queue is full.
    pub fn audition(e: *Engine, track: core.Id, key: u8, velocity: f32, on: bool) bool {
        const v: u8 = @intFromFloat(std.math.clamp(@round(velocity * 127), 1, 127));
        return e.rt.audition.push(.{ .bytes = .{ if (on) 0x90 else 0x80, key & 0x7f, if (on) v else 0 }, .len = 3, .track = track });
    }

    /// A message on the live MIDI input as if a keyboard sent it (armed MIDI tracks, recording,
    /// Capture MIDI). Any thread; plays at the next block's start. False if the queue is full.
    pub fn injectMidi(e: *Engine, bytes: [3]u8) bool {
        const st = bytes[0] & 0xF0;
        const len: u8 = if (st == 0xC0 or st == 0xD0) 2 else 3;
        return e.rt.audition.push(.{ .bytes = bytes, .len = len, .track = 0 });
    }
    // ---- end M5 MIDI
};

/// Peaks since the start of the current window and the whole previous one. Readers get
/// max(cur, prev): a peak stays visible for one to two windows whoever drained it. Windows are
/// counted in processed audio frames, so a peak only falls once newer audio has replaced it
/// (headless, with no audio running, the last peak stays put).
pub const peak_hold_s: f64 = 0.06;
const PeakWin = struct {
    in: [max_inputs]f32 = @splat(0),
    tr: [max_tracks][2]f32 = @splat(.{ 0, 0 }),
    master: [2]f32 = .{ 0, 0 },
};
const PeakHold = struct {
    t0: u64 = 0,
    n: u16 = 0,
    ids: [max_tracks]core.Id = @splat(0),
    cur: PeakWin = .{},
    prev: PeakWin = .{},

    fn apply(h: *PeakHold, now: u64, win: u64, s: *Status) void {
        if (now -| h.t0 >= win) {
            h.prev = if (now -| h.t0 >= 2 * win) .{} else h.cur;
            h.cur = .{};
            h.t0 = now;
        }
        // a track that moved or changed id starts its hold afresh
        for (0..s.n_tracks) |i| if (i >= h.n or h.ids[i] != s.tracks[i].id) {
            h.cur.tr[i] = .{ 0, 0 };
            h.prev.tr[i] = .{ 0, 0 };
            h.ids[i] = s.tracks[i].id;
        };
        h.n = @intCast(s.n_tracks);
        for (0..max_inputs) |i| {
            h.cur.in[i] = @max(h.cur.in[i], s.in_peaks[i]);
            s.in_peaks[i] = @max(h.cur.in[i], h.prev.in[i]);
        }
        for (0..s.n_tracks) |i| {
            m_max(&h.cur.tr[i], s.tracks[i].peak);
            s.tracks[i].peak = .{ @max(h.cur.tr[i][0], h.prev.tr[i][0]), @max(h.cur.tr[i][1], h.prev.tr[i][1]) };
        }
        m_max(&h.cur.master, s.master_peak);
        s.master_peak = .{ @max(h.cur.master[0], h.prev.master[0]), @max(h.cur.master[1], h.prev.master[1]) };
    }
};

test "peak hold: a second reader inside the window sees the same peak" {
    var h: PeakHold = .{};
    var a: Status = .{};
    a.in_peaks[0] = 0.5;
    a.n_tracks = 1;
    a.tracks[0] = .{ .id = 7, .peak = .{ 0.25, 0.3 } };
    a.master_peak = .{ 0.4, 0.4 };
    const w: u64 = 2880;
    h.apply(100_000, w, &a); // the UI frame drained the peaks
    var b: Status = .{}; // status_get right after: the audio thread has nothing new
    b.n_tracks = 1;
    b.tracks[0] = .{ .id = 7, .peak = .{ 0, 0 } };
    h.apply(100_000 + 256, w, &b);
    try std.testing.expectEqual(@as(f32, 0.5), b.in_peaks[0]);
    try std.testing.expectEqual([2]f32{ 0.25, 0.3 }, b.tracks[0].peak);
    try std.testing.expectEqual([2]f32{ 0.4, 0.4 }, b.master_peak);
    // one window later it is still held (previous window), two later it has fallen
    var c: Status = .{};
    h.apply(100_000 + w + 1, w, &c);
    try std.testing.expectEqual(@as(f32, 0.5), c.in_peaks[0]);
    var d: Status = .{};
    h.apply(100_000 + 3 * w, w, &d);
    try std.testing.expectEqual(@as(f32, 0), d.in_peaks[0]);
}

fn m_max(a: *[2]f32, b: [2]f32) void {
    a.* = .{ @max(a[0], b[0]), @max(a[1], b[1]) };
}

const MachTimebase = extern struct { numer: u32, denom: u32 };
extern "c" fn mach_timebase_info(info: *MachTimebase) c_int;

/// M5 MIDI: mach_absolute_time units per sample.
fn hostPerSample(sr: f64) f64 {
    if (comptime is_wasm or !is_mac) return 1e9 / sr; // host time in ns (CLOCK_MONOTONIC on Linux)
    var tb: MachTimebase = .{ .numer = 1, .denom = 1 };
    if (mach_timebase_info(&tb) != 0 or tb.numer == 0) return 1e9 / sr;
    return 1e9 / sr * @as(f64, @floatFromInt(tb.denom)) / @as(f64, @floatFromInt(tb.numer));
}

fn cycle(rt: *Rt, inputs: []const []const f32, out_l: []f32, out_r: []f32) void {
    // Realtime tripwire (docs/perf/2026-12.md): no-op unless the rtcheck interposer is loaded.
    core.rt.tripwire.enter();
    defer core.rt.tripwire.leave();
    defer _ = rt.frames.fetchAdd(out_l.len, .monotonic);
    var off: usize = 0;
    const host0 = rt.renderer.block_host; // M5 MIDI: each chunk's own start time
    defer rt.renderer.block_host = host0;
    while (off < out_l.len) {
        const n = @min(max_block, out_l.len - off);
        if (host0 != 0) rt.renderer.block_host = host0 + @as(u64, @intFromFloat(@as(f64, @floatFromInt(off)) * rt.renderer.host_per_sample));
        rt.link_chunk_us = if (rt.link_at_us != 0) rt.link_at_us + @as(i64, @intFromFloat(@as(f64, @floatFromInt(off)) * 1e6 / rt.renderer.sample_rate)) else 0;
        var ins: [max_inputs][]const f32 = undefined;
        var src_in = inputs;
        var fake: [2][]const f32 = undefined;
        const is_fake = rt.fake_in.load(.acquire);
        if (is_fake) {
            fakeInput(rt, n, off);
            fake = .{ rt.fake_bufs[0][0..n], rt.fake_bufs[1][0..n] };
            src_in = &fake;
        }
        const ni = @min(src_in.len, max_inputs);
        // Settings ▸ Audio: input meters (before the mask) and disabled channels read silent
        const mask = rt.in_mask.load(.acquire);
        for (0..ni) |k| {
            const x = if (is_fake) src_in[k] else src_in[k][off..][0..n];
            var pk: f32 = 0;
            for (x) |v| pk = @max(pk, @abs(v));
            if (pk == pk) _ = rt.in_peak[k].fetchMax(@bitCast(pk), .monotonic); // NaN skipped
            ins[k] = if ((mask >> @intCast(k)) & 1 != 0) x else rt.zeros[0..n];
        }
        rt.n_in.store(@intCast(ni), .release);
        cycleChunk(rt, ins[0..ni], out_l[off..][0..n], out_r[off..][0..n]);
        off += n;
    }
    if (rt.tone_on.load(.acquire)) testTone(rt, out_l, out_r);
}

/// TDAW_FAKE_INPUT: 220 Hz at about −12 dBFS with a 4 Hz tremolo (meters visibly move).
fn fakeInput(rt: *Rt, n: usize, _: usize) void {
    const sr = rt.renderer.sample_rate;
    var ph = rt.fake_phase;
    for (0..n) |i| {
        const tr = 0.6 + 0.4 * @sin(ph * 4.0 / 220.0);
        const v: f32 = @floatCast(0.25 * tr * @sin(ph));
        rt.fake_bufs[0][i] = v;
        rt.fake_bufs[1][i] = v * 0.5;
        ph += 2 * std.math.pi * 220.0 / sr;
        if (ph >= 2 * std.math.pi * 220.0) ph -= 2 * std.math.pi * 220.0;
    }
    rt.fake_phase = ph;
}

/// Settings ▸ Audio test tone: a sine on the main output (after the project, never recorded).
fn testTone(rt: *Rt, out_l: []f32, out_r: []f32) void {
    const g: f32 = @bitCast(rt.tone_gain.load(.acquire));
    const hz: f32 = @bitCast(rt.tone_hz.load(.acquire));
    const inc = 2 * std.math.pi * @as(f64, hz) / rt.renderer.sample_rate;
    var ph = rt.tone_phase;
    for (out_l, out_r) |*l, *r| {
        const v: f32 = @floatCast(@sin(ph) * g);
        l.* += v;
        r.* += v;
        ph += inc;
        if (ph >= 2 * std.math.pi) ph -= 2 * std.math.pi;
    }
    rt.tone_phase = ph;
}

fn cycleChunk(rt: *Rt, inputs: []const []const f32, out_l: []f32, out_r: []f32) void {
    const r = rt.renderer;
    const prev = rt.graph;
    rt.graph = rt.slot.acquire(rt.graph);
    const g = rt.graph;
    rt.active_seq.store(g.seq, .release);
    if (g != prev) r.graphChanged(g);

    // D139: Link on? Capture the session once for this block (realtime-safe path).
    const L: ?*LinkSync = if (rt.link.load(.acquire)) |l| (if (l.on.load(.acquire)) l else null) else null;
    var t0: i64 = 0;
    if (L) |l| {
        t0 = l.blockTime(r.block_host, rt.link_chunk_us);
        l.link.captureAudio(l.st);
    } else if (rt.link.load(.acquire)) |l| if (l.pending) { // Link turned off while waiting: go
        r.playing = true;
        if (l.pending_rec) rt.rec_at = r.pos;
        l.cancel();
    };

    while (rt.cmds.pop()) |cmd| switch (cmd) {
        .play => if (L) |l| {
            if (!r.playing and !l.pending) l.requestStart(transportBeat(r, g), t0, false, false);
        } else {
            r.playing = true;
        },
        .stop => {
            stopTransport(rt, g);
            if (L) |l| l.localStop(t0) else if (rt.link.load(.acquire)) |l| l.cancel();
        },
        .locate => |t| if (!rt.recording) {
            r.pos = g.tickToSample(t);
            if (rt.link.load(.acquire)) |l| { // D145: what it rendered ahead is gone; snap to phase
                l.glide.reset();
                l.resync = true;
            }
        },
        .record => if (!rt.recording) {
            if (L) |l| if (!r.playing) {
                if (!l.pending) l.requestStart(transportBeat(r, g), t0, true, false) else l.pending_rec = true;
                continue;
            };
            r.playing = true;
            rt.rec_at = r.pos; // starts below (now, or at the punch-in point)
        },
        .record_at => |t| if (!rt.recording) {
            rt.rec_at = g.tickToSample(t);
            if (L) |l| if (!r.playing) {
                if (!l.pending) l.requestStart(transportBeat(r, g), t0, false, false);
                continue;
            };
            r.playing = true;
        },
        .set_loop => |l| r.loop = l,
        .set_punch => |pp| {
            rt.punch_in = pp.in;
            rt.punch_out = pp.out;
        },
        .session => |c| r.session(g, c),
        .rec_off => if (rt.recording) stopRec(rt),
    };

    const n = out_l.len;
    // D139: a peer's start / stop (Start Stop Sync), the quantised start, the phase
    var start_k: ?usize = null;
    if (L) |l| {
        switch (l.remote()) {
            .start => if (!r.playing and !l.pending) l.requestStart(transportBeat(r, g), t0, false, true),
            .stop => if (r.playing or l.pending) {
                stopTransport(rt, g);
                l.cancel();
            },
            .none => {},
        }
        const drift = l.inject_us.swap(0, .acq_rel); // test hook: a stall of this much
        if (drift != 0 and r.playing) {
            l.glide.reset();
            r.pos += @intFromFloat(@round(@as(f64, @floatFromInt(drift)) * 1e-6 * r.sample_rate));
        }
        if (l.pending) {
            start_k = l.startAt(t0, n, r.sample_rate) orelse n;
        } else if (r.playing and !rt.recording and rt.rec_at < 0 and loopKeepsPhase(r, l.quantum())) {
            r.pos += l.phaseStep(r.pos, t0, g.bpm, r.sample_rate);
        } else { // D145: stopped, recording, an odd loop: no glide; the next lock snaps
            l.glide.reset();
            l.resync = true;
        }
    }
    // D145: a glide on its way (or the few samples it rendered ahead) plays through the resampler
    const G: ?*link_sync.Glide = if (rt.link.load(.acquire)) |l| (if (L == null) blk: {
        l.glide.reset(); // Link off
        l.resync = true;
        break :blk null;
    } else if (l.glide.len > 0) &l.glide else null) else null;
    if (start_k) |k| {
        // waiting for the session: silent (the transport stays put) until sample k, then play
        if (k > 0) renderSpan(rt, g, inputs, out_l, out_r, 0, k);
        if (k < n) {
            const l = L.?;
            r.playing = true;
            if (l.pending_rec) rt.rec_at = r.pos;
            l.pending_rec = false;
            const host = r.block_host;
            if (host != 0) r.block_host = host + @as(u64, @intFromFloat(@as(f64, @floatFromInt(k)) * r.host_per_sample));
            renderSpan(rt, g, inputs, out_l, out_r, k, n);
            r.block_host = host;
        }
    } else if (G) |gl| {
        renderGlide(rt, g, gl, inputs, out_l, out_r);
    } else renderSpan(rt, g, inputs, out_l, out_r, 0, n);
    if (L) |l| if (n > 0) {
        l.glide.last = .{ out_l[n - 1], out_r[n - 1] };
        l.trim_ppm.store(if (G) |gl| @intFromFloat(@round(gl.extra / @as(f64, @floatFromInt(n)) * 1e6)) else 0, .release);
    };

    // Preview voice (after the project, outside meters and recording).
    const pv = rt.preview_slot.acquire(rt.preview);
    rt.preview = pv;
    if (pv.pos < pv.ch[0].len) {
        const m = @min(out_l.len, pv.ch[0].len - pv.pos);
        for (out_l[0..m], out_r[0..m], pv.ch[0][pv.pos..][0..m], pv.ch[1][pv.pos..][0..m]) |*a, *b, x, y| {
            a.* += x * pv.gain;
            b.* += y * pv.gain;
        }
        pv.pos += m;
    }
    rt.preview_left.store(pv.ch[0].len - pv.pos, .release);

    // Meters accumulate in the renderer's state and are pushed only when the UI has taken the
    // previous message, so one message always covers everything since the last snapshot
    // (a snapshot shows peaks up to one snapshot interval old).
    if (rt.meters.freeSlots() == meter_ring) {
        const m = &rt.msg;
        m.n = @intCast(g.tracks.len);
        for (g.tracks, 0..) |t, i| {
            const st = &r.states[t.slot];
            m.ids[i] = t.id;
            m.peaks[i] = st.peak;
            st.peak = .{ 0, 0 };
        }
        m.master = r.master_peak;
        r.master_peak = .{ 0, 0 };
        m.master_ss = r.master_ss;
        m.master_n = r.master_n;
        r.master_ss = .{ 0, 0 };
        r.master_n = 0;
        const nm = @min(g.mods.len, max_mod_meters);
        m.n_mods = @intCast(nm);
        for (g.mods[0..nm], 0..) |c, k| m.mods[k] = .{ .id = c.id, .value = r.mod_now[k] };
        _ = rt.meters.push(m.*);
    }
    // D75: session state every cycle (the meter message above can wait for the UI; this must not)
    for (g.tracks[0..@min(g.tracks.len, max_tracks)], 0..) |*t, i| {
        const m = sessMeter(t, &r.states[t.slot]);
        const flags: u64 = @as(u64, @intFromBool(m.queued_stop)) | (@as(u64, @intFromBool(m.override)) << 1) | (@as(u64, @as(u32, @bitCast(m.phase))) << 32);
        rt.sess_state[i][0].store(t.id, .monotonic);
        rt.sess_state[i][1].store(m.clip, .monotonic);
        rt.sess_state[i][2].store(m.queued, .monotonic);
        rt.sess_state[i][3].store(flags, .release);
    }
    const lp = r.loop.on and r.loop.end > r.loop.start;
    rt.loop_b.store(if (lp) g.tickToSample(r.loop.end) else -1, .monotonic);
    rt.loop_a.store(if (lp) g.tickToSample(r.loop.start) else -1, .monotonic);
    rt.playhead_sample.store(r.pos, .release);
    rt.playhead_tick.store(g.sampleToTick(r.pos), .release);
    rt.playing.store(r.playing, .release);
    rt.recording_a.store(rt.recording or rt.rec_at >= 0, .release);
    rt.revision.store(g.revision, .release);
}

/// Record start / punch, then render samples `from..to` of the block (all of it, or the parts
/// before and after a Link start).
fn renderSpan(rt: *Rt, g: *const Graph, inputs: []const []const f32, out_l: []f32, out_r: []f32, from: usize, to: usize) void {
    const r = rt.renderer;
    var sub: [max_inputs][]const f32 = undefined;
    for (inputs, 0..) |x, i| sub[i] = x[from..to];
    const ins = sub[0..inputs.len];
    const n = to - from;
    if (recStart(rt, g, n)) |off| {
        rt.rec_at = -1;
        startRec(rt, g, off);
        pushRec(rt, ins, off, n);
    } else if (rt.recording) {
        // punch-out inside this block: record up to it, then stop recording and keep playing
        const stop: usize = if (punchRange(rt, g)) |pr| (if (rt.punch_out) @intCast(std.math.clamp(pr[1] + rt.rec_take_comp - r.pos, 0, @as(i64, @intCast(n)))) else n) else n;
        pushRec(rt, ins, 0, stop);
        if (stop < n) stopRecAt(rt, stop);
    }
    flushRecEnds(rt);
    r.process(g, out_l[from..to], out_r[from..to]);
}

/// D145: a block through the Link glide: the source samples it needs are rendered ahead into
/// the glide's buffer (whole `process` calls, no recording: a glide never runs while
/// recording), then resampled into the block; once the glide is done, what was rendered ahead
/// plays out as it is and the rest of the block renders directly.
fn renderGlide(rt: *Rt, g: *const Graph, gl: *link_sync.Glide, inputs: []const []const f32, out_l: []f32, out_r: []f32) void {
    const n = out_l.len;
    if (!gl.active) {
        const m = gl.drain(out_l, out_r);
        if (m < n) renderSpan(rt, g, inputs, out_l, out_r, m, n);
        return;
    }
    const pl = gl.plan(n);
    if (pl.need > link_sync.Glide.cap) { // cannot happen (cap = 2 blocks); never overrun
        gl.reset();
        return renderSpan(rt, g, inputs, out_l, out_r, 0, n);
    }
    flushRecEnds(rt);
    while (gl.len < pl.need) {
        const k = @min(pl.need - gl.len, max_block);
        rt.renderer.process(g, gl.buf[0][gl.len..][0..k], gl.buf[1][gl.len..][0..k]);
        gl.len += k;
    }
    gl.emit(out_l, out_r, pl.rate);
}

/// Stop: playback, recording (the takes finish), pending count-in and session clips.
fn stopTransport(rt: *Rt, g: *const Graph) void {
    const r = rt.renderer;
    rt.rec_at = -1;
    if (rt.recording) stopRec(rt);
    r.sessionStop(g);
    r.playing = false;
}

/// D139: the transport's position in quarter-note beats (the Link timeline's unit).
fn transportBeat(r: *const Renderer, g: *const Graph) f64 {
    return link_math.beatsAtSample(@floatFromInt(r.pos), g.bpm, r.sample_rate);
}

/// A loop whose length is not whole bars moves the phase at each pass: Link then leaves the
/// playhead alone (Live does the same: the loop wins).
fn loopKeepsPhase(r: *const Renderer, q: f64) bool {
    const l = r.loop;
    if (!l.on or l.end <= l.start) return true;
    const beats = @as(f64, @floatFromInt(l.end - l.start)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter));
    const ph = @mod(beats, q);
    return ph < 1e-6 or q - ph < 1e-6;
}

fn sessMeter(t: *const graph.Track, st: *const render.TrackState) SessMeter {
    if (st.owner != t.id) return .{};
    const s = &st.sess;
    var m: SessMeter = .{ .clip = s.clip, .override = s.override };
    if (s.q_at >= 0) {
        m.queued = s.q_clip;
        m.queued_stop = s.q_clip == 0;
    }
    for (t.session) |*c| if (c.id == s.clip and c.len > 0) {
        m.phase = @floatCast(@as(f64, @floatFromInt(@mod(s.lpos, c.len))) / @as(f64, @floatFromInt(c.len)));
    };
    return m;
}

/// The punch range (the loop brace) in timeline samples, or null if the brace is empty.
fn punchRange(rt: *const Rt, g: *const Graph) ?[2]i64 {
    const l = rt.renderer.loop;
    if (l.end <= l.start) return null;
    return .{ g.tickToSample(l.start), g.tickToSample(l.end) };
}

/// Where in this block of `n` samples a pending recording starts (null: not in this block).
/// Punch-in moves the start to the brace start (+ the input compensation, so the take lands on
/// the brace); punch-out refuses a start at or after the brace end (a later loop pass may
/// still bring the playhead back before it).
fn recStart(rt: *Rt, g: *const Graph, n: usize) ?usize {
    const r = rt.renderer;
    if (rt.rec_at < 0 or rt.recording or !r.playing) return null;
    const comp = rt.rec_comp.load(.acquire);
    var at = rt.rec_at;
    const pr = punchRange(rt, g);
    if (rt.punch_in) if (pr) |x| {
        at = @max(at, x[0] + comp);
    };
    if (at >= r.pos + @as(i64, @intCast(n))) return null;
    const off: usize = @intCast(@max(at - r.pos, 0));
    if (rt.punch_out) if (pr) |x| if (r.pos + @as(i64, @intCast(off)) >= x[1] + comp) return null;
    return off;
}

fn startRec(rt: *Rt, g: *const Graph, off: usize) void {
    const r = rt.renderer;
    rt.take +%= 1;
    rt.n_rec = 0;
    // Latency compensation: what arrives now was played against the song `comp` samples ago.
    const comp = rt.rec_comp.load(.acquire);
    rt.rec_take_comp = comp;
    const pos = r.pos + @as(i64, @intCast(off));
    const at = pos - comp;
    const skip: u32 = if (at < 0) @intCast(@min(-at, std.math.maxInt(u32))) else 0;
    for (g.tracks) |t| {
        if (!t.armed or rt.n_rec == record.max_rec_tracks) continue;
        const ok = rt.rec_ring.push(.{ .kind = .begin, .take = rt.take, .track = t.id, .pos = pos, .start_tick = g.sampleToTick(@max(at, 0)), .skip = skip, .sample_rate = r.sample_rate });
        if (!ok) continue;
        rt.rec[rt.n_rec] = .{ .track = t.id, .input = t.input };
        rt.n_rec += 1;
    }
    rt.n_midi_rec = 0;
    for (g.tracks) |t| {
        if (!t.midi_armed or rt.n_midi_rec == rt.midi_rec_tracks.len) continue;
        if (!rt.midi_rec.push(.{ .kind = .begin, .track = t.id, .tick = g.sampleToTick(pos) })) continue;
        rt.midi_rec_tracks[rt.n_midi_rec] = t.id;
        rt.n_midi_rec += 1;
    }
    rt.recording = true;
    r.record_lock = true;
}

/// Queue input frames [from, to) of this block for the takes being recorded.
fn pushRec(rt: *Rt, inputs: []const []const f32, from: usize, to: usize) void {
    const pos = rt.renderer.pos;
    const comp = rt.rec_take_comp;
    const n = to;
    for (rt.rec[0..rt.n_rec]) |rec| {
        if (rec.ending) continue;
        const src = if (rec.input < inputs.len) inputs[rec.input] else rt.zeros[0..n];
        var off: usize = from;
        while (off < n) {
            const k = @min(record.chunk_frames, n - off);
            var c: record.Chunk = .{ .kind = .data, .take = rt.take, .track = rec.track, .pos = pos + @as(i64, @intCast(off)), .n = @intCast(k) };
            @memcpy(c.data[0..k], src[off..][0..k]);
            if (!rt.rec_ring.push(c)) _ = rt.rec_dropped.fetchAdd(k, .monotonic);
            var pk: f32 = 0;
            var ss: f32 = 0;
            for (c.data[0..k]) |x| {
                pk = @max(pk, @abs(x));
                ss += x * x;
            }
            if (!rt.live.push(.{ .track = rec.track, .take = rt.take, .pos = c.pos - comp, .n = @intCast(k), .peak = pk, .sum_sq = ss }))
                _ = rt.live_dropped.fetchAdd(1, .monotonic);
            off += k;
        }
    }
}

fn stopRec(rt: *Rt) void {
    stopRecAt(rt, 0);
}

/// End recording `off` samples into the current block (punch-out).
fn stopRecAt(rt: *Rt, off: usize) void {
    for (rt.rec[0..rt.n_rec]) |*rec| rec.ending = true;
    rt.recording = false;
    rt.renderer.record_lock = false;
    for (rt.midi_rec_tracks[0..rt.n_midi_rec]) |id| _ = rt.midi_rec.push(.{ .kind = .end, .track = id, .tick = rt.graph.sampleToTick(rt.renderer.pos + @as(i64, @intCast(off))) });
    rt.n_midi_rec = 0;
    flushRecEnds(rt);
}

/// Push `end` markers; ones that do not fit are retried next cycle.
fn flushRecEnds(rt: *Rt) void {
    var i: usize = 0;
    while (i < rt.n_rec) {
        const rec = rt.rec[i];
        if (rec.ending and rt.rec_ring.push(.{ .kind = .end, .take = rt.take, .track = rec.track, .pos = rt.renderer.pos })) {
            rt.rec[i] = rt.rec[rt.n_rec - 1];
            rt.n_rec -= 1;
        } else i += 1;
    }
}

/// keep.zig: where the song is. A loop read half changed is right again one round later.
fn keepWhere(ctx: *anyopaque) keep_mod.Where {
    const rt: *Rt = @ptrCast(@alignCast(ctx));
    const a = rt.loop_a.load(.monotonic);
    const b = rt.loop_b.load(.monotonic);
    return .{ .pos = rt.playhead_sample.load(.acquire), .loop = if (a >= 0 and b > a) .{ a, b } else null };
}

/// One device block of `n` frames ran from host time `t0` to `t1`.
fn noteBlock(rt: *Rt, t0: u64, t1: u64, n: usize) void {
    const took = t1 -| t0;
    _ = rt.block_max.fetchMax(took, .monotonic);
    if (rt.block_end != 0) _ = rt.gap_max.fetchMax(t0 -| rt.block_end, .monotonic);
    rt.block_end = t1;
    rt.block_frames.store(n, .monotonic);
    if (@as(f64, @floatFromInt(took)) > @as(f64, @floatFromInt(n)) * rt.renderer.host_per_sample) _ = rt.blocks_over.fetchAdd(1, .monotonic);
}

/// Settings ▸ Audio CPU usage simulator: stay busy until `cpu_sim`% of the buffer has passed
/// since the IOProc was called (Live's way of testing headroom before a gig).
fn cpuSim(rt: *Rt, frames: usize, t0: u64) void {
    const pct = rt.cpu_sim.load(.acquire);
    if (pct == 0) return;
    const budget = @as(f64, @floatFromInt(frames)) * rt.renderer.host_per_sample * @as(f64, @floatFromInt(pct)) / 100;
    const until = t0 + @as(u64, @intFromFloat(budget));
    while (ca.mach_absolute_time() < until) std.atomic.spinLoopHint();
}

fn ioProc(
    _: ca.AudioObjectID,
    _: *const ca.AudioTimeStamp,
    in_data: *const ca.AudioBufferList,
    _: *const ca.AudioTimeStamp,
    out_data: *ca.AudioBufferList,
    out_time: *const ca.AudioTimeStamp,
    client: ?*anyopaque,
) callconv(.c) ca.OSStatus {
    const rt: *Rt = @ptrCast(@alignCast(client.?));
    const now = ca.mach_absolute_time();
    const obufs = out_data.buffers();
    if (obufs.len == 0 or obufs[0].mData == null) return 0;
    const och = @max(obufs[0].mNumberChannels, 1);
    const n: usize = obufs[0].mDataByteSize / (4 * och);
    if (n == 0 or n > max_block) {
        for (obufs) |b| if (b.mData) |p| @memset(@as([*]u8, @ptrCast(p))[0..b.mDataByteSize], 0);
        return 0;
    }
    if (rt.expected_out_time >= 0 and @abs(out_time.mSampleTime - rt.expected_out_time) > 0.5) _ = rt.discontinuities.fetchAdd(1, .monotonic);
    rt.expected_out_time = out_time.mSampleTime + @as(f64, @floatFromInt(n));

    // Deinterleave every input stream's channels, in order, into in_bufs.
    var ins: [max_inputs][]const f32 = undefined;
    var ni: usize = 0;
    for (in_data.buffers()) |b| {
        const p: [*]const f32 = @ptrCast(@alignCast(b.mData orelse continue));
        const ich = @max(b.mNumberChannels, 1);
        const avail = @min(n, b.mDataByteSize / (4 * ich));
        for (0..ich) |c| {
            if (ni == max_inputs) break;
            const dst = &rt.in_bufs[ni];
            for (0..avail) |i| dst[i] = p[i * ich + c];
            @memset(dst[avail..n], 0);
            ins[ni] = dst[0..n];
            ni += 1;
        }
    }

    const l = rt.out[0][0..n];
    const r = rt.out[1][0..n];
    // M5 MIDI: when this buffer plays, for timestamped live MIDI (kAudioTimeStampHostTimeValid)
    rt.renderer.block_host = if (out_time.mFlags & 2 != 0) out_time.mHostTime else 0;
    cycle(rt, ins[0..ni], l, r);

    const ceil = rt.ceiling;
    // Settings ▸ Audio: the main stereo pair (channels 2p+1 / 2p+2 across all output streams);
    // a stereo device (or a pair the device lacks) keeps the old L/R-on-every-pair behaviour.
    var total: u32 = 0;
    for (obufs) |b| total += @max(b.mNumberChannels, 1);
    const pair = rt.out_pair.load(.acquire);
    const routed = total > 2 and 2 * pair + 2 <= total;
    var base: u32 = 0;
    for (obufs) |b| {
        const ch = @max(b.mNumberChannels, 1);
        defer base += ch;
        const p: [*]f32 = @ptrCast(@alignCast(b.mData orelse continue));
        for (0..n) |i| {
            for (0..ch) |c| {
                const g = base + @as(u32, @intCast(c));
                const v = if (!routed) (if (c % 2 == 0) l[i] else r[i]) else if (g == 2 * pair) l[i] else if (g == 2 * pair + 1) r[i] else 0;
                p[i * ch + c] = if (std.math.isNan(v)) 0 else std.math.clamp(v, -ceil, ceil);
            }
        }
    }
    cpuSim(rt, n, now);
    noteBlock(rt, now, ca.mach_absolute_time(), n);
    _ = rt.callbacks.fetchAdd(1, .monotonic);
    return 0;
}

// ---------------------------------------------------------------- platform devices (Linux / Windows)

/// A platform stream's period (its realtime thread): the same cycle the IOProc runs, written
/// straight into the stream's stereo block, then clamped to the ceiling.
fn platformProcess(ctx: *anyopaque, b: *const platform.audio.Block) void {
    const rt: *Rt = @ptrCast(@alignCast(ctx));
    rt.renderer.block_host = b.host_ns;
    cycle(rt, b.inputs, b.out_l, b.out_r);
    const ceil = rt.ceiling;
    for (b.out_l, b.out_r) |*l, *r| {
        l.* = if (std.math.isNan(l.*)) 0 else std.math.clamp(l.*, -ceil, ceil);
        r.* = if (std.math.isNan(r.*)) 0 else std.math.clamp(r.*, -ceil, ceil);
    }
    _ = rt.callbacks.fetchAdd(1, .monotonic);
}

fn platformXrun(ctx: *anyopaque) void {
    const rt: *Rt = @ptrCast(@alignCast(ctx));
    _ = rt.overloads.fetchAdd(1, .monotonic);
}

fn overloadListener(_: ca.AudioObjectID, _: u32, _: [*]const ca.AudioObjectPropertyAddress, client: ?*anyopaque) callconv(.c) ca.OSStatus {
    const rt: *Rt = @ptrCast(@alignCast(client.?));
    _ = rt.overloads.fetchAdd(1, .monotonic);
    return 0;
}

// ---------------------------------------------------------------- offline render

pub const Range = struct {
    start: core.Tick = 0,
    /// null: end of the last clip.
    end: ?core.Tick = null,
    /// D75: session actions at song samples (ascending `at`), applied exactly there.
    session: []const Timed = &.{},
};

pub const RenderStats = struct { frames: u64, sample_rate: f64, seconds_audio: f64, seconds_wall: f64 };

pub const offline_block = 4096;

pub fn projectEnd(p: *const core.Project) core.Tick {
    var e: core.Tick = 0;
    for (p.tracks.items) |t| {
        for (t.clips.items) |c| if (c.lane == core.project.none) {
            e = @max(e, c.start + c.length);
        };
        for (t.midi_clips.items) |c| if (c.lane == core.project.none) {
            e = @max(e, c.start + c.length);
        };
    }
    return e;
}

/// Progress of an offline render, readable from any thread. `cancel` stops it (error.Canceled).
pub const Progress = struct {
    done: core.rt.Atomic(u64) = .init(0),
    total: core.rt.Atomic(u64) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),

    pub fn fraction(p: *const Progress) f32 {
        const t = p.total.load(.acquire);
        if (t == 0) return 0;
        return @floatCast(@as(f64, @floatFromInt(p.done.load(.acquire))) / @as(f64, @floatFromInt(t)));
    }
};

/// Render to two owned channel buffers (caller frees both) at the project's sample rate.
pub fn renderToBuffers(gpa: std.mem.Allocator, project: *const core.Project, media: *const io_mod.MediaStore, range: Range) ![2][]f32 {
    return renderToBuffersProgress(gpa, project, media, range, null);
}

/// `renderToBuffers` reporting into `progress` (frames done / total). Safe to run on a worker
/// thread: it reads only `project` and the (append-only, immutable-buffer) MediaStore.
pub fn renderToBuffersProgress(gpa: std.mem.Allocator, project: *const core.Project, media: *const io_mod.MediaStore, range: Range, progress: ?*Progress) ![2][]f32 {
    const o = try Offline.prepare(gpa, project, media, null);
    defer o.destroy();
    return o.render(range, progress);
}

/// An offline render split in two: `prepare` compiles the graph and loads plugin instances (main
/// thread: plugin loading has main-thread rules), `render` runs anywhere (a worker), `destroy`
/// on the main thread again. With plugins, the output is aligned to song time (the graph-wide
/// plugin latency is rendered ahead and dropped).
pub const Offline = struct {
    gpa: std.mem.Allocator,
    slots: graph.SlotMap = .{},
    g: *Graph = undefined,
    sample_rate: f64,
    end: core.Tick,

    pub fn prepare(gpa: std.mem.Allocator, project: *const core.Project, media: *const io_mod.MediaStore, loader: ?graph.PluginLoader) !*Offline {
        const o = try gpa.create(Offline);
        errdefer gpa.destroy(o);
        o.* = .{ .gpa = gpa, .sample_rate = project.sample_rate, .end = projectEnd(project) };
        o.slots.plugins.loader = loader;
        errdefer o.slots.deinit(gpa);
        o.g = try graph.compile(gpa, project, media, project.sample_rate, &o.slots);
        return o;
    }

    pub fn latency(o: *const Offline) u32 {
        return o.g.latency;
    }

    pub fn render(o: *Offline, range: Range, progress: ?*Progress) ![2][]f32 {
        const gpa = o.gpa;
        const g = o.g;
        const r = try Renderer.create(gpa, o.sample_rate);
        defer r.destroy(gpa);
        r.graphChanged(g);
        const end_tick = range.end orelse o.end;
        const s0 = g.tickToSample(range.start);
        const s1 = g.tickToSample(end_tick);
        const frames: usize = @intCast(@max(s1 - s0, 0));
        const lat: usize = g.latency;
        const l = try gpa.alloc(f32, frames + lat);
        errdefer gpa.free(l);
        const rr = try gpa.alloc(f32, frames + lat);
        errdefer gpa.free(rr);
        r.pos = s0;
        r.playing = true;
        if (progress) |pr| pr.total.store(frames + lat, .release);
        var i: usize = 0;
        var next: usize = 0;
        while (i < frames + lat) {
            while (next < range.session.len and range.session[next].at <= r.pos) : (next += 1) r.session(g, range.session[next].cmd);
            var n = @min(offline_block, frames + lat - i);
            if (next < range.session.len) n = @min(n, @as(usize, @intCast(range.session[next].at - r.pos)));
            r.process(g, l[i..][0..n], rr[i..][0..n]);
            i += n;
            if (progress) |pr| {
                pr.done.store(i, .release);
                if (pr.cancel.load(.acquire)) return error.Canceled;
            }
        }
        if (lat > 0) {
            std.mem.copyForwards(f32, l[0..frames], l[lat..]);
            std.mem.copyForwards(f32, rr[0..frames], rr[lat..]);
            return .{ gpa.realloc(l, frames) catch l[0..frames], gpa.realloc(rr, frames) catch rr[0..frames] };
        }
        return .{ l, rr };
    }

    pub fn renderTo(o: *Offline, io: Io, range: Range, dir: Io.Dir, out_path: []const u8, progress: ?*Progress) !RenderStats {
        const t0 = Io.Clock.awake.now(io);
        const ch = try o.render(range, progress);
        defer for (ch) |c| o.gpa.free(c);
        const wall: f64 = @floatFromInt(t0.durationTo(Io.Clock.awake.now(io)).nanoseconds);
        try io_mod.wav.writeFile(o.gpa, io, dir, out_path, &.{ ch[0], ch[1] }, @intFromFloat(o.sample_rate), .f32);
        return .{ .frames = ch[0].len, .sample_rate = o.sample_rate, .seconds_audio = @as(f64, @floatFromInt(ch[0].len)) / o.sample_rate, .seconds_wall = wall / 1e9 };
    }

    pub fn destroy(o: *Offline) void {
        o.g.destroy(o.gpa);
        o.slots.deinit(o.gpa);
        o.gpa.destroy(o);
    }
};

pub fn renderOfflineTo(gpa: std.mem.Allocator, io: Io, project: *const core.Project, media: *const io_mod.MediaStore, range: Range, dir: Io.Dir, out_path: []const u8) !RenderStats {
    return renderOfflineToProgress(gpa, io, project, media, range, dir, out_path, null);
}

pub fn renderOfflineToProgress(gpa: std.mem.Allocator, io: Io, project: *const core.Project, media: *const io_mod.MediaStore, range: Range, dir: Io.Dir, out_path: []const u8, progress: ?*Progress) !RenderStats {
    const t0 = Io.Clock.awake.now(io);
    const ch = try renderToBuffersProgress(gpa, project, media, range, progress);
    defer for (ch) |c| gpa.free(c);
    const wall: f64 = @floatFromInt(t0.durationTo(Io.Clock.awake.now(io)).nanoseconds);
    try io_mod.wav.writeFile(gpa, io, dir, out_path, &.{ ch[0], ch[1] }, @intFromFloat(project.sample_rate), .f32);
    return .{ .frames = ch[0].len, .sample_rate = project.sample_rate, .seconds_audio = @as(f64, @floatFromInt(ch[0].len)) / project.sample_rate, .seconds_wall = wall / 1e9 };
}
