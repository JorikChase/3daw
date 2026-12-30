//! The one process function. Realtime (CoreAudio IOProc) and offline render both drive a
//! `Renderer` with a compiled `Graph`, so their output is bit-identical for the same graph
//! sequence (R3 rule). RT-safe: no allocation, locks or syscalls in `process`.
//!
//! Per-track state (EQ filter memory, gain ramps, meters) lives here, keyed by the graph's
//! stable slot + track id, so a graph swap never drops a filter tail or jumps a fader.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const graph = @import("graph.zig");
const src = @import("src.zig");
const auto = @import("automation.zig");
const par_mod = @import("par.zig");
const max_shaper_ovr = 32;
/// Per shaper override slot: depth, phase, then the D62 module params.
const sh_fields = 2 + core.project.module_params;
const NoteEvent = graph.plugins.types.NoteEvent;
const max_note_events = 512;
const no_grid = std.math.minInt(i64);

const Graph = graph.Graph;
const max_block = graph.max_block;

/// Band edits never jump (M2 gap "EQ parameter smoothing"): continuous edits glide, structural
/// edits crossfade, both counted in samples since the edit (see `graph.eq2.EqBox`). Coefficients
/// are re-derived every `eq_sub` samples during a glide.
pub const eq_sub = 32;

pub const TrackState = struct {
    owner: core.Id = 0,
    gain_cur: [2]f32 = .{ 0, 0 },
    gain_tgt: [2]f32 = .{ 0, 0 },
    gain_step: [2]f32 = .{ 0, 0 },
    ramp_left: u32 = 0,
    /// D155: the stereo width being played (glides to the track's width; < 0 = not set yet).
    width_cur: f32 = -1,
    peak: [2]f32 = .{ 0, 0 },
    /// M3: modulated/automated shaper depth/phase/module params, refreshed at each 32-sample grid
    /// start (EQ bands are overridden in their box, `EqBox.ovr`).
    sh_ovr: [max_shaper_ovr][sh_fields]f32 = undefined,
    ovr_g: i64 = no_grid,
    ovr_graph: ?*const Graph = null,
    /// D130: plug-ins (bit = index into Track.plugins) switched off by on/off automation at the
    /// current grid chunk.
    plug_off: u64 = 0,
    /// Post-fader RMS of the last processed segment (envelope-follower source).
    env: f32 = 0,
    /// M3 plugin targets: the last value / mod amount sent per (plugin, param), for thinning.
    psent: [max_psent]PSent = @splat(.{}),
    /// MIDI depth: last CC value sent per CC lane (slot order = target order).
    cc_last: [8]struct { cc: u8 = 255, v: i16 = -1 } = @splat(.{}),
    /// M4: notes sounding on this track's instrument.
    midi: graph.midi.State = .{},
    /// D75: the track's session clip player.
    sess: Sess = .{},
    /// Perf pass: automation cursor per target (index in Track.targets; `Target.autoHint`).
    hint: [max_hints]u32 = @splat(0),
};

/// Targets per track with an automation cursor; more use the binary search.
const max_hints = 32;

/// The cursor of target `tg` of track `t`, or `spare` (a caller's local) past `max_hints`.
fn hintOf(st: *TrackState, t: *const graph.Track, tg: *const auto.Target, spare: *u32) *u32 {
    const i = (@intFromPtr(tg) - @intFromPtr(t.targets.ptr)) / @sizeOf(auto.Target);
    return if (i < max_hints) &st.hint[i] else spare;
}

// ---------------------------------------------------------------- D75 Session view

/// One session action, applied at the renderer's current position: realtime at a block start,
/// offline at the sample its script gives. The same action at the same position gives the same
/// samples in both (quantised starts are computed from the song position, follow actions from
/// `session.followPick`).
pub const SessionCmd = union(enum) {
    /// A clip's launch button pressed (or released: `release`). `clip` = 0: the track's stop
    /// button (stops at the global quantisation).
    launch: struct { track: core.Id, clip: core.Id, release: bool = false },
    /// Launch every clip of a scene (by index); tracks with an empty slot there stop.
    scene: u16,
    /// Stop every session clip (global quantisation).
    stop_all,
    /// Every track follows the arrangement again, now.
    back_to_arrangement,
};

pub const Timed = struct { at: i64, cmd: SessionCmd };

/// What the session did, for capture to the arrangement: a clip started (`clip` ≠ 0) or the
/// track's session clip stopped (`clip` = 0) at song sample `pos`, at loop position `lpos`.
pub const SessEvent = struct { track: core.Id, clip: core.Id, pos: i64, lpos: i64 };
pub const SessRing = graph.midi.Spsc(SessEvent, 512);

pub const Sess = struct {
    /// Playing session clip (0 = none) and the loop position of the next sample rendered.
    clip: core.Id = 0,
    lpos: i64 = 0,
    /// Queued change on the session clock: `q_clip` (0 = stop) at `q_at` (-1 = none queued).
    q_clip: core.Id = 0,
    q_at: i64 = -1,
    /// The track plays its session clip, not the arrangement (until back-to-arrangement).
    override: bool = false,
    /// Launch counter (follow-action dice) and when the follow action / one-shot end fires.
    launches: u32 = 0,
    follow_at: i64 = -1,
    end_at: i64 = -1,
    /// Gate / repeat: the button of `held` is still down.
    held: core.Id = 0,
    midi: graph.midi.State = .{},
};

fn sessClip(t: *const graph.Track, id: core.Id) ?*const graph.SClip {
    if (id == 0) return null;
    for (t.session) |*c| if (c.id == id) return c;
    return null;
}

const max_psent = 32;
const PSent = struct {
    box: ?*const graph.PluginBox = null,
    param: u32 = 0,
    value: f32 = -1,
    amount: f32 = 0,
};

/// Smallest change worth an event (VST3/AU pay a process split per distinct offset).
const plugin_resolution: f32 = 1.0 / 4096.0;

/// Phase-vocoder voices per renderer (~300 KiB each): warped clips in tones/texture/complex
/// modes that can sound at the same time.
pub const max_pv_voices = 48;
/// R26 Complex Pro HQ voices per renderer (~4.6 MiB each: a window per band): HQ-warped clips sounding at once.
pub const max_hq_voices = 8;

/// One Complex Pro HQ voice of the pool, with the clip key it renders and when it last did.
pub const HqVoice = struct {
    h: dsp.stretch.Hq,
    key: u64 = 0,
    used: u64 = 0,
};

pub const Loop = struct { on: bool = false, start: core.Tick = 0, end: core.Tick = 0 };

/// Per-thread scratch for rendering one track (parallel render: one per worker; the single-thread
/// path uses `Renderer.sc`). Nothing here outlives one track of one segment.
pub const Scratch = struct {
    buf: [2][max_block]f32,
    /// EQ crossfade / plugin output / clip-lane scratch.
    alt: [2][max_block]f32,
    /// Send scratch.
    sbuf: [2][max_block]f32,
    /// Aligned sidechain key of one chunk.
    kbuf: [2][max_block]f32,
    /// One warped clip.
    wbuf: [2][max_block]f32,
    /// D201: Effect Layer dry bypass buffer (aligned with chain PDC) + per-sample wet envelope.
    dry: [2][max_block]f32,
    fx_env: [max_block]f32,
    fx_ring: [max_block]u8,
    /// This segment's note events for the track being rendered (offsets from the segment start)
    /// and the slice for the current chain chunk.
    nseg: [max_note_events]NoteEvent,
    nseg_n: usize,
    nchunk: [max_note_events]NoteEvent,
    pev: [64]graph.plugins.types.ParamEvent,
    mev: [64]graph.plugins.types.ModEvent,
    /// Native drum rack: pad sends A/B of this segment (stereo), mixed into the returns.
    padsend: [2][2][max_block]f32,

    /// Touch every page (control thread), so the audio thread never faults one in.
    pub fn init(w: *Scratch) void {
        @memset(std.mem.asBytes(w), 0);
        w.nseg_n = 0;
    }
};

/// Offline capture of tracks' signals (engine/export.zig: stems, freeze, bounce). Per renderer
/// slot, at one point: `pre_fx` the clip/bus sum before track lanes and devices, `post_fx` after
/// the devices and their delay compensation (pre-fader), `post_fader` the track's contribution to
/// its destination. Written at [seg_off, seg_off + n) of the current `process` call, by the
/// thread that renders the track (each capture has one writer).
pub const CapPoint = enum(u8) { pre_fx, post_fx, post_fader };
pub const Capture = struct {
    /// Renderer slot → capture index + 1 (0 = not captured).
    of_slot: [graph.max_tracks]u16 = @splat(0),
    point: []const CapPoint,
    /// One per capture, each at least as long as the `process` calls.
    bufs: []const [2][]f32,
};

/// Where a track's post-fader output and its sends go.
pub const Sink = struct {
    /// Post-fader destination slices. `assign`: store (a private per-track buffer, parallel
    /// render), else add (the bus / master directly, single thread).
    out: [2][]f32,
    assign: bool,
    /// Sends: null = add into the renderer's buses (single thread); else store each send's
    /// signal into its slices (parallel: mixed into the bus later, in track order).
    sends: ?[]const [2][]f32 = null,
};

pub const Renderer = struct {
    sample_rate: f64,
    states: [graph.max_tracks]TrackState,
    /// Scratch of the single-thread path (workers have their own, see par.zig).
    sc: Scratch,
    /// Transport. `pos` is the timeline position (engine samples) of the next sample rendered.
    pos: i64 = 0,
    playing: bool = false,
    loop: Loop = .{},
    /// Set by the engine while recording: the loop is ignored so takes stay linear (M1).
    record_lock: bool = false,
    /// Bpm of the last graph seen, to keep the musical position across tempo changes.
    last_bpm: f64 = 0,
    master_peak: [2]f32 = .{ 0, 0 },
    /// D174: Main's sum of squares and frame count since the last meter message (its RMS).
    master_ss: [2]f32 = .{ 0, 0 },
    master_n: u32 = 0,
    /// Live's O: the click (only the live engine turns it on; exports never click).
    metro: @import("metronome.zig").Metronome = .{},
    /// EQ glide / crossfade length in samples (~20 ms, a multiple of `eq_sub`).
    eq_ramp: u32 = 960,
    /// M3 modulators: persistent state and the current segment's grid values.
    mods: auto.Mods = .{},
    mod_vals: [auto.max_mods][max_block / auto.grid + 3]f32 = undefined,
    mod_g0: i64 = 0,
    /// Each modulator's value at the start of the last segment (published with the meters).
    mod_now: [auto.max_mods]f32 = @splat(0),
    mods_graph: ?*const Graph = null,
    env: [graph.max_tracks]f32 = @splat(0),
    /// M4 mixer: group/return input buses (index = `graph.Track.bus`) and a send scratch buffer.
    bus: [graph.max_buses][2][max_block]f32 = undefined,
    /// M4: live input drained once per `process`.
    live: [256]NoteEvent = undefined,
    live_raw: [256]graph.midi.Msg = undefined,
    live_n: usize = 0,
    /// Recording: live input on armed MIDI tracks goes here too (set by the engine).
    midi_rec: ?*graph.midi.RecRing = null,
    /// D110 3MAGIC: note-ons from live input on armed MIDI tracks, recording or not (the grid
    /// drops a ball for each one into the armed source).
    note_tap: ?*graph.midi.RecRing = null,
    /// Live MIDI input (CoreMIDI thread → here); monitored on armed MIDI tracks.
    midi_in: ?*graph.midi.Ring = null,
    /// Capture MIDI: every live message goes here too (set by the engine), stamped with `frames`.
    cap_out: ?*graph.midi.CapRing = null,
    /// Frames processed since creation (free-running, playing or not).
    frames: i64 = 0,
    /// M5 MIDI: audition notes (UI thread → here), each for one track.
    audition_in: ?*graph.midi.Ring = null,
    /// M5 MIDI: host time at which this block's first sample plays (0 = unknown) and host
    /// units per sample, for sample-accurate live input (`midi.liveOffset`).
    block_host: u64 = 0,
    host_per_sample: f64 = 0,
    /// Block-relative sample offset of each live message; start of the current segment.
    live_off: [256]u32 = undefined,
    seg_off: usize = 0,
    /// M4 stretch: phase-vocoder voices (preallocated; claimed by warped clips while they play),
    /// the segment counter that dates their use, scratch for one warped clip, and how many
    /// warped clips found no free voice (they stay silent; diagnostics).
    pv: []dsp.stretch.Pv = &.{},
    hq: []HqVoice = &.{},
    seg_no: u64 = 0,
    /// `primeVoices`: FFT frames it may still do (below 0: borrowed from later blocks).
    credit: f64 = 0,
    pv_overflow: u32 = 0,
    // ---- D75 Session view: the session clock (samples played; launches are scheduled on it)
    // and where started / stopped clips are reported (capture to the arrangement)
    clock: i64 = 0,
    sess_out: ?*SessRing = null,
    // ---- M5 FX: sidechain key taps (post-chain, pre-fader) and the aligned key of one chunk
    taps: [graph.fx.max_taps][2][max_block]f32 = undefined,
    /// Parallel render (par.zig): set by the engine for its realtime renderer; null = one thread.
    par: ?*par_mod.Par = null,
    /// Offline only: tracks whose signal is copied out (export.zig).
    capture: ?*const Capture = null,

    /// Heap-allocate (the state pool is ~6 MiB) and touch every page now, not on the audio thread.
    pub fn create(gpa: std.mem.Allocator, sample_rate: f64) !*Renderer {
        src.ensureTable();
        const r = try gpa.create(Renderer);
        r.sample_rate = sample_rate;
        for (&r.states) |*s| s.* = .{};
        r.sc.init();
        r.par = null;
        r.capture = null;
        r.pos = 0;
        r.playing = false;
        r.loop = .{};
        r.record_lock = false;
        r.last_bpm = 0;
        r.master_peak = .{ 0, 0 };
        r.master_ss = .{ 0, 0 };
        r.master_n = 0;
        r.eq_ramp = @max(eq_sub, @as(u32, @intFromFloat(@round(0.02 * sample_rate / eq_sub))) * eq_sub);
        r.mods = .{};
        r.mods_graph = null;
        r.mod_g0 = 0;
        r.env = @splat(0);
        r.mod_now = @splat(0);
        r.live_n = 0;
        r.midi_in = null;
        r.midi_rec = null;
        r.note_tap = null;
        r.cap_out = null;
        r.frames = 0;
        r.audition_in = null; // M5 MIDI
        r.block_host = 0;
        r.host_per_sample = 0;
        r.seg_off = 0;
        @memset(std.mem.sliceAsBytes(&r.bus), 0); // touch the pages now, not on the audio thread
        @memset(std.mem.sliceAsBytes(&r.taps), 0);
        dsp.stretch.ensure();
        r.seg_no = 0;
        r.credit = 0;
        r.pv_overflow = 0;
        r.clock = 0;
        r.sess_out = null;
        // the metronome must start off: `gpa.create` leaves fields undefined, and an offline
        // renderer (render_offline, freeze, bounce) never sets it, so reused memory could make a
        // render click on every beat (regression pass 2026-12-11)
        r.metro = .{};
        r.pv = &.{};
        r.hq = &.{};
        errdefer gpa.destroy(r);
        r.pv = try gpa.alloc(dsp.stretch.Pv, max_pv_voices);
        errdefer gpa.free(r.pv);
        for (r.pv) |*v| v.init(); // touches every page
        r.hq = try gpa.alloc(HqVoice, max_hq_voices);
        for (r.hq) |*v| {
            v.* = .{ .h = undefined };
            v.h.init(); // touches every page
        }
        return r;
    }

    pub fn destroy(r: *Renderer, gpa: std.mem.Allocator) void {
        gpa.free(r.hq);
        gpa.free(r.pv);
        gpa.destroy(r);
    }

    /// Call when the active graph changes (RT-safe). Keeps the musical position on tempo change.
    pub fn graphChanged(r: *Renderer, g: *const Graph) void {
        if (r.last_bpm != 0 and r.last_bpm != g.bpm) {
            const p: f64 = @floatFromInt(r.pos);
            r.pos = @intFromFloat(@round(p * r.last_bpm / g.bpm));
        }
        r.last_bpm = g.bpm;
    }

    /// Render `out_l.len` frames (≤ max_block). Advances the transport when playing; splits
    /// the block at the loop end so the wrap is sample-accurate.
    pub fn process(r: *Renderer, g: *const Graph, out_l: []f32, out_r: []f32) void {
        std.debug.assert(out_l.len == out_r.len and out_l.len <= max_block);
        if (r.last_bpm != g.bpm) r.graphChanged(g);
        const n = out_l.len;
        r.live_n = 0;
        for ([_]?*graph.midi.Ring{ r.audition_in, r.midi_in }) |ring| if (ring) |q| while (r.live_n < r.live.len) {
            const m = q.pop() orelse break;
            if (graph.midi.liveEvent(m)) |e| {
                r.live[r.live_n] = e;
                r.live_raw[r.live_n] = m;
                r.live_off[r.live_n] = @intCast(graph.midi.liveOffset(m.host_time, r.block_host, n, r.host_per_sample));
                // a key pressed and let go within one block: the release stays after the press
                // (`sortEvents` puts releases first at the same sample, and the note would hang)
                if (e.kind == .off) for (r.live[0..r.live_n], r.live_raw[0..r.live_n], r.live_off[0..r.live_n]) |on, om, oo| {
                    if (on.kind == .on and on.key == e.key and om.track == m.track and r.live_off[r.live_n] <= oo) r.live_off[r.live_n] = @min(oo + 1, @as(@TypeOf(oo), @intCast(n - 1)));
                };
                if (m.track == 0) if (r.cap_out) |cq| {
                    const o: i64 = r.live_off[r.live_n];
                    _ = cq.push(.{ .msg = m, .frame = r.frames + o, .tick = g.sampleToTick(r.pos + o), .playing = r.playing });
                };
                r.live_n += 1;
            }
        };
        r.frames += @intCast(n);
        var off: usize = 0;
        while (off < n) {
            var seg = n - off;
            var wrap_to: ?i64 = null;
            if (r.playing and !r.record_lock and r.loop.on and r.loop.end > r.loop.start) {
                const ls = g.tickToSample(r.loop.start);
                const le = g.tickToSample(r.loop.end);
                if (r.pos < le and r.pos + @as(i64, @intCast(seg)) >= le) {
                    seg = @intCast(le - r.pos);
                    wrap_to = ls;
                }
            }
            if (r.playing) {
                r.sessionDue(g);
                const due = r.sessionNext(g);
                if (due > r.clock and due - r.clock < seg) {
                    seg = @intCast(due - r.clock);
                    wrap_to = null;
                }
            }
            r.seg_off = off;
            r.segment(g, out_l[off..][0..seg], out_r[off..][0..seg]);
            if (r.playing) r.metro.mix(g.bpm, g.sample_rate, g.beats_per_bar, r.pos, out_l[off..][0..seg], out_r[off..][0..seg]);
            if (r.playing) {
                r.pos += @intCast(seg);
                r.clock += @intCast(seg);
            }
            if (wrap_to) |w| r.pos = w;
            off += seg;
        }
    }

    // ------------------------------------------------------------ D75 Session view

    /// Apply a session action now (at `pos` / `clock`). Starts the transport when stopped (a
    /// launch from a stopped transport plays at once).
    pub fn session(r: *Renderer, g: *const Graph, cmd: SessionCmd) void {
        switch (cmd) {
            .launch => |l| {
                const ti = trackOf(g, l.track) orelse return;
                const t = &g.tracks[ti];
                const st = &r.states[t.slot];
                if (st.owner != t.id) st.* = .{ .owner = t.id, .gain_cur = t.gain, .gain_tgt = t.gain };
                if (l.clip == 0) {
                    if (!l.release) r.queue(g, st, 0, g.launch_quant);
                    return;
                }
                const c = sessClip(t, l.clip) orelse return;
                const playing_it = st.sess.clip == c.id and st.sess.q_at < 0;
                const queued_it = st.sess.q_at >= 0 and st.sess.q_clip == c.id;
                if (l.release) {
                    if (st.sess.held != c.id) return;
                    st.sess.held = 0;
                    switch (c.launch.mode) {
                        .gate, .repeat => if (playing_it or queued_it) r.queue(g, st, 0, c.quant),
                        .trigger, .toggle => {},
                    }
                    return;
                }
                if (c.launch.mode == .toggle and (playing_it or queued_it)) {
                    r.queue(g, st, 0, c.quant);
                    return;
                }
                st.sess.held = if (c.launch.mode == .gate or c.launch.mode == .repeat) c.id else 0;
                r.queue(g, st, c.id, c.quant);
            },
            .scene => |si| for (g.tracks) |*t| {
                if (t.slots.len == 0) continue;
                const st = &r.states[t.slot];
                if (st.owner != t.id) st.* = .{ .owner = t.id, .gain_cur = t.gain, .gain_tgt = t.gain };
                const k = if (si < t.slots.len) t.slots[si] else -1;
                if (k < 0) {
                    if (st.sess.clip != 0 or st.sess.q_at >= 0) r.queue(g, st, 0, g.launch_quant);
                } else {
                    const c = &t.session[@intCast(k)];
                    st.sess.held = 0;
                    r.queue(g, st, c.id, c.quant);
                }
            },
            .stop_all => for (g.tracks) |*t| {
                const st = &r.states[t.slot];
                if (st.owner == t.id and (st.sess.clip != 0 or st.sess.q_at >= 0)) r.queue(g, st, 0, g.launch_quant);
            },
            .back_to_arrangement => for (g.tracks) |*t| {
                const st = &r.states[t.slot];
                if (st.owner != t.id) continue;
                if (st.sess.clip != 0) r.report(t.id, 0, st.sess.lpos);
                st.sess.override = false;
                st.sess.clip = 0;
                st.sess.q_at = -1;
                st.sess.follow_at = -1;
                st.sess.end_at = -1;
                st.sess.held = 0;
            },
        }
    }

    /// Transport stop: every session clip stops (the tracks stay on the session).
    pub fn sessionStop(r: *Renderer, g: *const Graph) void {
        for (g.tracks) |*t| {
            const st = &r.states[t.slot];
            if (st.owner != t.id) continue;
            if (st.sess.clip != 0) r.report(t.id, 0, st.sess.lpos);
            st.sess.clip = 0;
            st.sess.q_at = -1;
            st.sess.follow_at = -1;
            st.sess.end_at = -1;
            st.sess.held = 0;
        }
    }

    fn trackOf(g: *const Graph, id: core.Id) ?usize {
        for (g.tracks, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    /// Queue `clip` (0 = stop) on the track at the next step of `quant` (ticks of song time;
    /// null = now). A stopped transport starts and the change happens now.
    fn queue(r: *Renderer, g: *const Graph, st: *TrackState, clip: core.Id, quant: ?core.Tick) void {
        if (!r.playing) {
            r.playing = true;
            st.sess.q_clip = clip;
            st.sess.q_at = r.clock;
            return;
        }
        st.sess.q_clip = clip;
        st.sess.q_at = r.clock + r.untilGrid(g, quant);
    }

    /// Samples from `pos` to the first song-time grid line of step `quant` at or after it.
    fn untilGrid(r: *const Renderer, g: *const Graph, quant: ?core.Tick) i64 {
        const q = quant orelse return 0;
        if (q <= 0) return 0;
        var k = @divFloor(g.sampleToTick(r.pos), q);
        while (k > 0 and g.tickToSample((k - 1) * q) >= r.pos) k -= 1;
        while (g.tickToSample(k * q) < r.pos) k += 1;
        return g.tickToSample(k * q) - r.pos;
    }

    fn report(r: *Renderer, track: core.Id, clip: core.Id, lpos: i64) void {
        if (r.sess_out) |q| _ = q.push(.{ .track = track, .clip = clip, .pos = r.pos, .lpos = lpos });
    }

    /// Fire every session change due now (queued launches/stops, follow actions, one-shot ends).
    fn sessionDue(r: *Renderer, g: *const Graph) void {
        for (g.tracks) |*t| {
            const st = &r.states[t.slot];
            if (st.owner != t.id) continue;
            const s = &st.sess;
            if (s.q_at >= 0 and s.q_at <= r.clock) {
                const id = s.q_clip;
                s.q_at = -1;
                if (sessClip(t, id)) |c| r.start(g, t, st, c) else r.stopClip(t, st);
            } else if (s.follow_at >= 0 and s.follow_at <= r.clock) {
                s.follow_at = -1;
                const c = sessClip(t, s.clip) orelse continue;
                var filled: [256]bool = undefined;
                const n = @min(t.slots.len, filled.len);
                for (t.slots[0..n], filled[0..n]) |k, *f| f.* = k >= 0;
                switch (core.project.session.followPick(c.launch.follow, c.id, s.launches, c.scene, filled[0..n])) {
                    .keep => {},
                    .stop => r.stopClip(t, st),
                    .play => |si| r.start(g, t, st, &t.session[@intCast(t.slots[si])]),
                }
            } else if (s.end_at >= 0 and s.end_at <= r.clock) {
                s.end_at = -1;
                r.stopClip(t, st);
            }
        }
    }

    /// Session clock time of the next due session change (maxInt: none).
    fn sessionNext(r: *const Renderer, g: *const Graph) i64 {
        var m: i64 = std.math.maxInt(i64);
        for (g.tracks) |*t| {
            const st = &r.states[t.slot];
            if (st.owner != t.id) continue;
            const s = &st.sess;
            for ([_]i64{ s.q_at, s.follow_at, s.end_at }) |x| if (x > r.clock) {
                m = @min(m, x);
            };
        }
        return m;
    }

    fn start(r: *Renderer, g: *const Graph, t: *const graph.Track, st: *TrackState, c: *const graph.SClip) void {
        const s = &st.sess;
        const prev = sessClip(t, s.clip);
        s.lpos = if (c.launch.legato and prev != null) @mod(s.lpos, c.len) else 0;
        s.clip = c.id;
        s.override = true;
        s.launches +%= 1;
        s.midi.expect = -2; // a jump: the scheduler ends what the old clip had sounding
        const f = c.launch.follow;
        s.follow_at = if (f.on) r.clock + (if (f.linked) c.len * @as(i64, f.count) else @max(1, g.tickToSample(f.time))) else -1;
        s.end_at = if (c.launch.loop) -1 else r.clock + (c.len - s.lpos);
        if (c.launch.mode == .repeat and s.held == c.id) {
            if (c.quant) |q| {
                s.q_clip = c.id;
                s.q_at = r.clock + @max(1, g.tickToSample(q));
            }
        }
        r.report(t.id, c.id, s.lpos);
    }

    fn stopClip(r: *Renderer, t: *const graph.Track, st: *TrackState) void {
        const s = &st.sess;
        if (s.clip != 0) r.report(t.id, 0, s.lpos);
        s.clip = 0;
        s.override = true;
        s.follow_at = -1;
        s.end_at = -1;
        s.midi.expect = -2;
    }

    /// The playing session clip's audio (looped), into bl/br; advances the loop position.
    fn sessionAudio(r: *Renderer, w: *Scratch, t: *const graph.Track, st: *TrackState, bl: []f32, br: []f32) void {
        const c = sessClip(t, st.sess.clip) orelse return;
        if (!r.playing) return;
        const n = bl.len;
        var o: usize = 0;
        var lp = st.sess.lpos;
        while (o < n) {
            if (lp >= c.len) {
                if (!c.launch.loop) break;
                lp = @mod(lp, c.len);
            }
            const m: usize = @intCast(@min(@as(i64, @intCast(n - o)), c.len - lp));
            if (c.audio) |*au| r.clipInto(w, au, lp, bl[o..][0..m], br[o..][0..m]);
            o += m;
            lp += @intCast(m);
        }
        if (c.audio != null) st.sess.lpos = lp;
    }

    /// The playing session clip's notes (looped), appended to this segment's events; advances the
    /// loop position for MIDI tracks. Ends the session's notes when it stops or the transport does.
    fn sessionNotes(r: *Renderer, w: *Scratch, t: *const graph.Track, st: *TrackState, n: usize) void {
        const tr: graph.midi.Track = .{ .notes = &.{}, .mpe = t.mpe, .expr = t.expr };
        const before = w.nseg_n;
        const c = if (st.sess.override and r.playing) sessClip(t, st.sess.clip) else null;
        if (c == null) {
            if (st.sess.midi.n > 0 or st.sess.midi.expect != -1)
                w.nseg_n += graph.midi.schedule(&st.sess.midi, tr, false, 0, n, w.nseg[w.nseg_n..]);
        } else {
            const sc = c.?;
            var o: usize = 0;
            var lp = st.sess.lpos;
            while (o < n) {
                if (lp >= sc.len) {
                    if (!sc.launch.loop) break;
                    lp = @mod(lp, sc.len);
                }
                const m: usize = @intCast(@min(@as(i64, @intCast(n - o)), sc.len - lp));
                const k0 = w.nseg_n;
                w.nseg_n += graph.midi.schedule(&st.sess.midi, .{ .notes = sc.notes, .mpe = t.mpe, .expr = t.expr }, true, lp, m, w.nseg[w.nseg_n..]);
                for (w.nseg[k0..w.nseg_n]) |*e| e.offset += @intCast(o);
                o += m;
                lp += @intCast(m);
            }
            if (sc.audio == null) st.sess.lpos = lp;
        }
        if (w.nseg_n != before) graph.midi.sortEvents(w.nseg[0..w.nseg_n]);
    }

    fn segment(r: *Renderer, g: *const Graph, out_l: []f32, out_r: []f32) void {
        r.seg_no += 1;
        const n = out_l.len;
        @memset(out_l, 0);
        @memset(out_r, 0);
        if (n == 0) return;
        r.evalMods(g, n);
        for (r.bus[0..g.n_buses]) |*b| {
            @memset(b[0][0..n], 0);
            @memset(b[1][0..n], 0);
        }
        r.claimVoices(g, n);
        defer r.primeVoices(g, n);
        if (r.par) |pp| if (pp.segment(r, g, out_l, out_r)) {
            r.meterMain(out_l, out_r);
            return;
        };
        const nt: usize = if (g.order.len > 0) g.order.len else g.tracks.len;
        for (0..nt) |oi| r.renderTrack(&r.sc, g, &g.tracks[if (g.order.len > 0) g.order[oi] else oi], n, out_l, out_r, null);
        r.meterMain(out_l, out_r);
    }

    /// Main's meter: peak, and (D174) the sum of squares for its RMS. Audio thread, no allocation.
    fn meterMain(r: *Renderer, out_l: []const f32, out_r: []const f32) void {
        r.master_peak = .{ @max(r.master_peak[0], dsp.meter.peak(out_l)), @max(r.master_peak[1], dsp.meter.peak(out_r)) };
        var sl: f32 = 0;
        var sr: f32 = 0;
        for (out_l, out_r) |a, b| {
            sl += a * a;
            sr += b * b;
        }
        r.master_ss[0] += sl;
        r.master_ss[1] += sr;
        r.master_n +|= @intCast(out_l.len);
    }

    /// This track's capture slices at `point` for the current segment, if captured there.
    fn capSlices(r: *const Renderer, t: *const graph.Track, point: CapPoint, n: usize) ?[2][]f32 {
        const c = r.capture orelse return null;
        const k = c.of_slot[t.slot];
        if (k == 0 or c.point[k - 1] != point) return null;
        const b = c.bufs[k - 1];
        return .{ b[0][r.seg_off..][0..n], b[1][r.seg_off..][0..n] };
    }

    inline fn capture_(r: *const Renderer, t: *const graph.Track, point: CapPoint, bl: []const f32, br: []const f32) void {
        if (r.capture == null) return;
        const c = r.capSlices(t, point, bl.len) orelse return;
        @memcpy(c[0], bl);
        @memcpy(c[1], br);
    }

    /// One track of the current segment with scratch `w`. `sink` null: add the output into its
    /// bus / `out_l`/`out_r` and the sends into their buses (single thread); else as `sink` says
    /// (parallel: private buffers, mixed in track order by par.zig, so the sums are bit-identical).
    pub fn renderTrack(r: *Renderer, w: *Scratch, g: *const Graph, t: *const graph.Track, n: usize, out_l: []f32, out_r: []f32, sink: ?Sink) void {
        const bl = w.buf[0][0..n];
        const br = w.buf[1][0..n];
        const st = &r.states[t.slot];
        if (st.owner != t.id) {
            // New track in this slot: fresh state, gain starts at its target (no ramp).
            st.owner = t.id;
            st.gain_cur = t.gain;
            st.gain_tgt = t.gain;
            st.ramp_left = 0;
            st.width_cur = t.width;
            st.psent = @splat(.{});
            st.midi = .{};
            st.cc_last = @splat(.{});
            st.sess = .{};
            st.hint = @splat(0);
        }
        if (t.frozen == null) {
            // M5 MIDI: live input at its sample (this segment's share), filtered per track;
            // auditions go to their track only and are never recorded
            if (t.midi_armed and r.live_n > 0 and r.record_lock) if (r.midi_rec) |q| {
                for (r.live_raw[0..r.live_n], r.live_off[0..r.live_n]) |m, o| {
                    if (m.track != 0 or o < r.seg_off or o >= r.seg_off + n or !graph.midi.accepts(m, t.midi_src, t.midi_ch)) continue;
                    _ = q.push(.{ .kind = .msg, .track = t.id, .tick = g.sampleToTick(r.pos + @as(i64, @intCast(o - r.seg_off))), .msg = m });
                }
            };
            // D110: note-ons on an armed MIDI track (hardware input only, never auditions)
            if (t.midi_armed and r.live_n > 0) if (r.note_tap) |q| {
                for (r.live_raw[0..r.live_n], r.live_off[0..r.live_n]) |m, o| {
                    if (m.track != 0 or o < r.seg_off or o >= r.seg_off + n or !graph.midi.accepts(m, t.midi_src, t.midi_ch)) continue;
                    if (m.bytes[0] & 0xF0 != 0x90 or m.bytes[2] == 0) continue;
                    _ = q.push(.{ .kind = .msg, .track = t.id, .tick = g.sampleToTick(r.pos + @as(i64, @intCast(o - r.seg_off))), .msg = m });
                }
            };
            w.nseg_n = 0;
            if (t.instrument != null or t.inst_fx != null) {
                w.nseg_n = graph.midi.schedule(&st.midi, .{ .notes = t.notes, .mpe = t.mpe, .expr = t.expr }, r.playing and !st.sess.override, r.pos, n, &w.nseg);
                r.sessionNotes(w, t, st, n);
                if (r.live_n > 0) {
                    const before = w.nseg_n;
                    for (r.live[0..r.live_n], r.live_raw[0..r.live_n], r.live_off[0..r.live_n]) |e, m, o| {
                        if (o < r.seg_off or o >= r.seg_off + n or w.nseg_n >= w.nseg.len) continue;
                        const mine = if (m.track != 0) m.track == t.id else t.midi_monitor and graph.midi.accepts(m, t.midi_src, t.midi_ch);
                        if (!mine) continue;
                        var ev = e;
                        ev.offset = @intCast(o - r.seg_off);
                        w.nseg[w.nseg_n] = ev;
                        w.nseg_n += 1;
                    }
                    if (w.nseg_n != before) graph.midi.sortEvents(w.nseg[0..w.nseg_n]);
                }
                r.ccEvents(w, t, st, n);
            }
            @memset(bl, 0);
            @memset(br, 0);
            if (r.playing and !st.sess.override) for (t.clips) |*c| {
                if (c.lanes.len == 0) r.clipInto(w, c, r.pos, bl, br) else r.renderClipLanes(w, g, c, bl, br);
            };
            if (st.sess.override) r.sessionAudio(w, t, st, bl, br);
            // M4: a bus track's input (its children / the sends to it), with its own clips
            if (t.bus) |b| {
                for (bl, r.bus[b][0][0..n]) |*x, y| x.* += y;
                for (br, r.bus[b][1][0..n]) |*x, y| x.* += y;
            }
            r.capture_(t, .pre_fx, bl, br);
            // Shapers run only while playing (their clocks follow the transport).
            if (r.playing) for (t.lanes) |*l| runShaper(g, l, @floatFromInt(r.pos), bl, br);
            // M5 FX: a late sidechain key delays this chain's input (PDC)
            if (t.pre_delay) |d| d.process(t.pre, bl, br);

            // D201 Effect Layer: capture phase-aligned dry signal and compute region envelopes
            if (t.is_fx_layer) {
                @memcpy(w.dry[0][0..n], bl);
                @memcpy(w.dry[1][0..n], br);
                if (t.fx_dry_delay) |dd| dd.process(t.fx_chain_lat, w.dry[0][0..n], w.dry[1][0..n]);
                evalFxRegions(t, r.pos - @as(i64, t.in_align), r.playing, w.fx_env[0..n], w.fx_ring[0..n]);
                if (t.fx_has_ring_out) {
                    // Input-gated regions: gate signal feeding the chain so reverb/delay tails ring out
                    for (0..n) |k| {
                        if (w.fx_ring[k] != 0) {
                            const g_in = w.fx_env[k];
                            bl[k] *= g_in;
                            br[k] *= g_in;
                        } else if (w.fx_env[k] == 0) {
                            bl[k] = 0;
                            br[k] = 0;
                        }
                    }
                }
            }

            if (t.inst_fx) |fi| if (t.fxs[fi].inst.sends) {
                for (&w.padsend) |*sd| for (sd) |*c| @memset(c[0..n], 0);
            };
            var chain_targets = false;
            var gain_targets = false;
            for (t.targets) |*tg| switch (tg.kind) {
                .track_gain, .track_pan, .track_width => gain_targets = true,
                .eq, .shaper, .plugin, .plugin_on, .fx, .pad => chain_targets = true,
                .midi_cc => {},
            };
            if (!chain_targets) {
                r.runChain(w, g, t, st, bl, br, r.pos, null);
            } else {
                // grid-aligned chunks: overrides change only at absolute 32-sample grid starts
                var o: usize = 0;
                while (o < n) {
                    const x = r.pos + @as(i64, @intCast(o));
                    const to_grid: usize = @intCast(auto.grid - @mod(x, auto.grid));
                    const m = @min(n - o, to_grid);
                    if (@mod(x, auto.grid) == 0 or st.ovr_g == no_grid or st.ovr_graph != g) r.refreshOverrides(g, t, st, x);
                    r.runChain(w, g, t, st, bl[o..][0..m], br[o..][0..m], x, st);
                    o += m;
                }
            }
            // D201 Effect Layer: blend wet chain output with PDC-aligned dry signal
            if (t.is_fx_layer) {
                const dl_dry = w.dry[0][0..n];
                const dr_dry = w.dry[1][0..n];
                if (t.fx_wet_only) {
                    if (!t.fx_has_ring_out) {
                        for (0..n) |k| {
                            const m = w.fx_env[k];
                            bl[k] *= m;
                            br[k] *= m;
                        }
                    }
                } else {
                    for (0..n) |k| {
                        if (t.fx_has_ring_out and (w.fx_ring[k] != 0 or w.fx_env[k] == 0)) {
                            // Ring-out mode: keep dry intact and add the input-gated wet tail on top
                            const duck = 1.0 - w.fx_env[k] * 0.5;
                            bl[k] = dl_dry[k] * duck + bl[k];
                            br[k] = dr_dry[k] * duck + br[k];
                        } else {
                            const m = w.fx_env[k];
                            bl[k] = dl_dry[k] * (1.0 - m) + bl[k] * m;
                            br[k] = dr_dry[k] * (1.0 - m) + br[k] * m;
                        }
                    }
                }
            }
        } else {
            // freeze: the rendered audio (post-chain) instead of everything before the fader
            w.nseg_n = 0;
            @memset(bl, 0);
            @memset(br, 0);
            if (r.playing) renderClip(&t.frozen.?, r.pos - @as(i64, t.frozen_delay), bl, br);
            r.capture_(t, .pre_fx, bl, br);
        }
        // EQ v2: collision view rings (post-chain, pre-fader)
        for (t.ana_taps) |ring| ring.write(bl, br);
        // M5 FX: this track keys a compressor (post-chain, pre-fader)
        if (t.sc_tap) |k| {
            @memcpy(r.taps[k][0][0..n], bl);
            @memcpy(r.taps[k][1][0..n], br);
        }
        // M4: sends, tapped after the chain (gain resolved at compile), each delayed to its
        // return's other inputs. Parallel: stored per send, mixed into the bus in track order.
        for (t.sends, 0..) |*sd, si| {
            const priv = if (sink) |k| k.sends else null;
            const sl = if (priv) |ps| ps[si][0] else w.sbuf[0][0..n];
            const sr = if (priv) |ps| ps[si][1] else w.sbuf[1][0..n];
            const src_l: []const f32 = if (sd.pad) |pw| w.padsend[pw][0][0..n] else bl;
            const src_r: []const f32 = if (sd.pad) |pw| w.padsend[pw][1][0..n] else br;
            for (sl, sr, src_l, src_r) |*o, *q, x, y| {
                o.* = x * sd.gain;
                q.* = y * sd.gain;
            }
            if (sd.delay) |d| d.process(sd.pdc, sl, sr);
            if (priv == null) {
                for (r.bus[sd.bus][0][0..n], sl) |*o, x| o.* += x;
                for (r.bus[sd.bus][1][0..n], sr) |*o, x| o.* += x;
            }
        }
        if (t.delay) |d| d.process(t.pdc, bl, br);
        r.capture_(t, .post_fx, bl, br);
        const capf = r.capSlices(t, .post_fader, n);
        // M4: output to the parent group's bus, else the master (parallel: a private buffer)
        const assign = if (sink) |k| k.assign else false;
        const dl = if (sink) |k| k.out[0] else if (t.dest) |b| r.bus[b][0][0..n] else out_l;
        const dr = if (sink) |k| k.out[1] else if (t.dest) |b| r.bus[b][1][0..n] else out_r;

        // D155: stereo width (mid/side) at the fader, before gain and pan; 100 % = untouched
        r.applyWidth(t, st, bl, br);
        var fader_auto = false; // track gain/pan automated or modulated (also on a frozen track)
        for (t.targets) |*tg| switch (tg.kind) {
            .track_gain, .track_pan => fader_auto = true,
            else => {},
        };
        if (fader_auto) {
            if (assign) r.automatedGain(t, st, bl, br, dl, dr, capf, true) else r.automatedGain(t, st, bl, br, dl, dr, capf, false);
            return;
        }

        if (t.gain[0] != st.gain_tgt[0] or t.gain[1] != st.gain_tgt[1]) {
            st.gain_tgt = t.gain;
            st.ramp_left = graph.gain_ramp;
            const k: f32 = @floatFromInt(graph.gain_ramp);
            st.gain_step = .{ (t.gain[0] - st.gain_cur[0]) / k, (t.gain[1] - st.gain_cur[1]) / k };
        }
        if (assign) faderLoop(st, bl, br, dl, dr, capf, true) else faderLoop(st, bl, br, dl, dr, capf, false);
        r.env[t.slot] = rmsOf(bl, br, st.gain_cur);
        }

    /// The device chain over bl/br (one chunk); `x0` = song sample of bl[0]. `ovr` = use the
    /// track state's modulated EQ bands / shaper fields.
    fn runChain(r: *Renderer, w: *Scratch, g: *const Graph, t: *const graph.Track, st: *TrackState, bl: []f32, br: []f32, x0: i64, ovr: ?*TrackState) void {
        const n = bl.len;
        var sh_i: usize = 0;
        for (t.chain) |link| switch (link) {
            .eq => |i| r.runEq(w, t, i, bl, br, x0, ovr != null),
            .shaper => |i| {
                const sh = &t.shapers[i];
                if (r.playing and !sh.bypass) {
                    if (ovr != null and i < max_shaper_ovr) {
                        var m = sh.*;
                        m.shape.depth = st.sh_ovr[i][0];
                        m.shape.phase = st.sh_ovr[i][1];
                        for (&m.shape.p, st.sh_ovr[i][2..]) |*d, v| d.* = v;
                        runShaper(g, &m, @floatFromInt(x0), bl, br);
                    } else runShaper(g, sh, @floatFromInt(x0), bl, br);
                }
                sh_i += 1;
            },
            .plugin => |i| {
                const pr = &t.plugins[i];
                // D130: an automated on/off switch (Live's device activator) bypasses per grid chunk
                const off = ovr != null and i < 64 and (st.plug_off >> @intCast(i)) & 1 != 0;
                if (!pr.bypass and !off) {
                    const ol = w.alt[0][0..n];
                    const or_ = w.alt[1][0..n];
                    const ins = [2][]const f32{ bl, br };
                    const outs = [2][]f32{ ol, or_ };
                    var ev = if (ovr != null) r.pluginEvents(w, t, st, i, pr.box, x0) else graph.plugins.types.Events{};
                    if (t.instrument == i and w.nseg_n > 0) ev.notes = r.chunkNotes(w, x0 - r.pos, n);
                    // D128: plug-ins see the song position (the 3DAW instruments seed per-note
                    // randomness from its ticks, like the built-in ones)
                    ev.transport = .{ .playing = r.playing, .bpm = g.bpm, .beats = @as(f64, @floatFromInt(x0)) / g.sample_rate * g.bpm / 60.0, .beats_per_bar = g.beats_per_bar };
                    pr.box.inst.processEvents(&ins, &outs, @intCast(n), ev);
                    @memcpy(bl, ol);
                    @memcpy(br, or_);
                }
            },
            .fx => |i| r.runFx(w, g, t, i, bl, br, x0, ovr != null),
        };
    }

    /// The aligned key of one chunk from tap `k` (`x0` = song sample of the chunk start).
    fn keyChunk(r: *Renderer, w: *Scratch, k: u16, delay: ?*graph.DelayBox, pdc: u32, x0: i64, n: usize) [2][]const f32 {
        const off: usize = @intCast(x0 - r.pos);
        const kl = w.kbuf[0][0..n];
        const kr = w.kbuf[1][0..n];
        @memcpy(kl, r.taps[k][0][off..][0..n]);
        @memcpy(kr, r.taps[k][1][off..][0..n]);
        if (delay) |d| d.process(pdc, kl, kr);
        return .{ kl, kr };
    }

    /// EQ v2 device `i` over one chunk (`graph.eq2.EqBox.run`).
    fn runEq(r: *Renderer, w: *Scratch, t: *const graph.Track, i: u8, bl: []f32, br: []f32, x0: i64, automated: bool) void {
        const e = &t.eqs[i];
        const key: ?[2][]const f32 = if (e.key) |k| r.keyChunk(w, k, e.key_delay, e.key_pdc, x0, bl.len) else null;
        e.box.run(@intFromPtr(r), &e.set, if (automated) &e.box.ovr else &e.bands, bl, br, key, r.eq_ramp, eq_sub, graph.gain_ramp);
    }

    /// M5 FX device `i` over one chunk; `x0` = song sample of bl[0] (the key tap is indexed by
    /// its offset in the segment). `automated` = use the box's per-chunk overrides.
    fn runFx(r: *Renderer, w: *Scratch, g: *const Graph, t: *const graph.Track, i: u16, bl: []f32, br: []f32, x0: i64, automated: bool) void {
        const f = &t.fxs[i];
        if (f.bypass) return;
        const n = bl.len;
        // native instruments: this chunk's notes in, the instrument's sound out (pad sends to
        // the per-segment pad-send buffers, mixed into the returns by the sends below)
        if (core.fx.isInstrument(f.kind)) {
            const notes = if (t.inst_fx == i and w.nseg_n > 0) r.chunkNotes(w, x0 - r.pos, n) else &.{};
            const off: usize = @intCast(x0 - r.pos);
            if (f.kind == .station) return graph.fx.processStation(f, if (automated) &f.box.ovr else &f.params, notes, x0, g.bpm, r.playing, bl, br);
            const send = [2][2][]f32{ .{ w.padsend[0][0][off..][0..n], w.padsend[0][1][off..][0..n] }, .{ w.padsend[1][0][off..][0..n], w.padsend[1][1][off..][0..n] } };
            graph.fx.processInst(f, if (automated) &f.box.ovr else &f.params, notes, x0, g.bpm, bl, br, &send, automated);
            return;
        }
        const key: ?[2][]const f32 = if (f.key) |k| r.keyChunk(w, k, f.key_delay, f.key_pdc, x0, n) else null;
        graph.fx.processAt(f, if (automated) &f.box.ovr else &f.params, g.bpm, g.beats_per_bar, bl, br, key, x0);
    }

    /// Automation (param events) and modulation (mod events) for plugin `idx` at the start of a
    /// grid chunk (offset 0): at most one event per param per grid point, and only when the value
    /// moved by more than `plugin_resolution`. Values are normalised (D51); mods are
    /// non-destructive offsets (CLAP PARAM_MOD, shim base + amount).
    fn pluginEvents(r: *Renderer, w: *Scratch, t: *const graph.Track, st: *TrackState, idx: u16, box: *const graph.PluginBox, x0: i64) graph.plugins.types.Events {
        var np: usize = 0;
        var nm: usize = 0;
        if (@mod(x0, auto.grid) != 0) return .{}; // only on grid points: same events for any block size
        for (t.targets) |*tg| {
            const pk = switch (tg.kind) {
                .plugin => |pk| pk,
                else => continue,
            };
            if (pk.idx != idx) continue;
            const ps = psentFor(st, box, pk.id) orelse continue;
            if (tg.says(x0) and np < w.pev.len) {
                const v = tg.auto(x0);
                if (@abs(v - ps.value) > plugin_resolution) {
                    w.pev[np] = .{ .offset = 0, .param = pk.id, .value = v };
                    np += 1;
                    ps.value = v;
                }
            }
            if (tg.routes.len > 0 and nm < w.mev.len) {
                const m = std.math.clamp(r.modAt(tg, x0), -1, 1);
                if (@abs(m - ps.amount) > plugin_resolution) {
                    w.mev[nm] = .{ .offset = 0, .param = pk.id, .amount = m };
                    nm += 1;
                    ps.amount = m;
                }
            }
        }
        return .{ .params = w.pev[0..np], .mods = w.mev[0..nm] };
    }

    /// MIDI depth: CC lanes (automation of `params.midiCc(n)`) as MIDI CC to the instrument, on the
    /// automation grid, only when the 7-bit value changes (same events for any block size).
    fn ccEvents(r: *Renderer, w: *Scratch, t: *const graph.Track, st: *TrackState, n: usize) void {
        const before = w.nseg_n;
        var slot: usize = 0;
        for (t.targets) |*tg| {
            const cc = switch (tg.kind) {
                .midi_cc => |c| c,
                else => continue,
            };
            if (slot >= st.cc_last.len) break;
            defer slot += 1;
            const x1 = r.pos + @as(i64, @intCast(n));
            var g = @divFloor(r.pos + auto.grid - 1, auto.grid) * auto.grid;
            while (g < x1) : (g += auto.grid) {
                const v7: i16 = @intFromFloat(@round(std.math.clamp(r.valueAt(tg, g), 0, 1) * 127));
                if (st.cc_last[slot].cc == cc and st.cc_last[slot].v == v7) continue;
                st.cc_last[slot] = .{ .cc = cc, .v = v7 };
                if (w.nseg_n >= w.nseg.len) break;
                w.nseg[w.nseg_n] = .{ .offset = @intCast(g - r.pos), .kind = .midi, .channel = 0xB0, .key = cc, .expr = @intCast(v7) };
                w.nseg_n += 1;
            }
        }
        if (w.nseg_n != before) graph.midi.sortEvents(w.nseg[0..w.nseg_n]);
    }

    /// The segment's note events inside [seg_off, seg_off + n), re-based to the chunk.
    fn chunkNotes(_: *Renderer, w: *Scratch, seg_off: i64, n: usize) []const NoteEvent {
        var k: usize = 0;
        const lo: i64 = @max(0, seg_off);
        const hi = lo + @as(i64, @intCast(n));
        for (w.nseg[0..w.nseg_n]) |e| if (e.offset >= lo and e.offset < hi) {
            w.nchunk[k] = e;
            w.nchunk[k].offset = @intCast(e.offset - lo);
            k += 1;
        };
        return w.nchunk[0..k];
    }

    fn psentFor(st: *TrackState, box: *const graph.PluginBox, param: u32) ?*PSent {
        for (&st.psent) |*e| if (e.box == box and e.param == param) return e;
        for (&st.psent) |*e| if (e.box == null) {
            e.* = .{ .box = box, .param = param };
            return e;
        };
        return null;
    }

    /// Modulator values on the 32-sample grid covering this segment (each grid point once, in
    /// order, so stateful modulators are the same for any block size).
    fn evalMods(r: *Renderer, g: *const Graph, n: usize) void {
        if (r.mods_graph != g) {
            r.mods.retain(g.mods);
            r.mods_graph = g;
        }
        if (g.mods.len == 0) return;
        const g0 = @divFloor(r.pos, auto.grid);
        const g1 = @divFloor(r.pos + @as(i64, @intCast(n)) - 1, auto.grid) + 1;
        r.mod_g0 = g0;
        for (g.mods[0..@min(g.mods.len, auto.max_mods)], 0..) |*c, k| {
            var gi = g0;
            while (gi <= g1) : (gi += 1) r.mod_vals[k][@intCast(gi - g0)] = r.mods.at(c, gi, g.bpm, r.sample_rate, g.beats_per_bar, &r.env);
            r.mod_now[k] = r.mod_vals[k][0];
        }
    }

    /// Σ route·modulator at song sample x (linear between grid points).
    fn modAt(r: *const Renderer, tg: *const auto.Target, x: i64) f32 {
        if (tg.routes.len == 0) return 0;
        const gi = @divFloor(x, auto.grid);
        const k: usize = @intCast(gi - r.mod_g0);
        const frac: f32 = @as(f32, @floatFromInt(x - gi * auto.grid)) / auto.grid;
        var sum: f32 = 0;
        for (tg.routes) |rt| {
            if (rt.mod >= auto.max_mods) continue;
            const a = r.mod_vals[rt.mod][k];
            const b = r.mod_vals[rt.mod][k + 1];
            const v = a + (b - a) * frac;
            sum += if (rt.bipolar) (2 * v - 1) * rt.depth else v * rt.depth;
        }
        return sum;
    }

    pub fn valueAt(r: *const Renderer, tg: *const auto.Target, x: i64) f32 {
        return std.math.clamp(tg.auto(x) + r.modAt(tg, x), 0, 1);
    }

    /// `valueAt` with the target's automation cursor (same value).
    inline fn valueAtHint(r: *const Renderer, tg: *const auto.Target, x: i64, hint: *u32) f32 {
        return std.math.clamp(tg.autoHint(x, hint) + r.modAt(tg, x), 0, 1);
    }

    /// Like `valueAtHint` for audio `alignment` samples behind song time: the automation is read
    /// at song time (x − alignment), so it stays on its audio whatever the plugin latency; the
    /// modulators (free-running) at x.
    inline fn valueAtHintAligned(r: *const Renderer, tg: *const auto.Target, x: i64, alignment: u32, hint: *u32) f32 {
        return std.math.clamp(tg.autoHint(x - alignment, hint) + r.modAt(tg, x), 0, 1);
    }

    fn refreshOverrides(r: *Renderer, g: *const Graph, t: *const graph.Track, st: *TrackState, x: i64) void {
        for (t.eqs) |*e| e.box.ovr = e.bands;
        for (t.shapers[0..@min(t.shapers.len, max_shaper_ovr)], 0..) |sh, i| st.sh_ovr[i] = .{ sh.shape.depth, sh.shape.phase } ++ sh.shape.p;
        for (t.fxs) |*f| {
            const n = core.fx.specs(f.kind).len;
            @memcpy(f.box.ovr[0..n], f.params[0..n]);
            if (f.pad_targets) @memcpy(f.box.pads_ovr[0..f.inst.pads.len], f.inst.pads);
        }
        for (t.targets) |*tg| {
            var spare: u32 = 0;
            const v = r.valueAtHintAligned(tg, x, t.in_align, hintOf(st, t, tg, &spare));
            switch (tg.kind) {
                .eq => |e| {
                    const b = &t.eqs[e.eq].box.ovr[e.band];
                    const real = auto.toReal(e.field, v);
                    switch (e.field) {
                        .eq_on => b.on = real >= 0.5,
                        .eq_freq => b.freq_hz = real,
                        .eq_gain => b.gain_db = real,
                        else => b.q = real,
                    }
                },
                .shaper => |sh| if (sh.idx < max_shaper_ovr) {
                    switch (sh.field) {
                        .shaper_param => st.sh_ovr[sh.idx][2 + @as(usize, sh.p)] = core.fx.fromNorm(sh.spec, v),
                        else => st.sh_ovr[sh.idx][if (sh.field == .shaper_phase) 1 else 0] = auto.toReal(sh.field, v),
                    }
                },
                .fx => |fk| t.fxs[fk.idx].box.ovr[fk.param] = core.fx.fromNorm(fk.spec, v),
                .plugin_on => |pi| if (pi < 64) {
                    const bit = @as(u64, 1) << @intCast(pi);
                    if (v < 0.5) st.plug_off |= bit else st.plug_off &= ~bit;
                },
                .pad => |pk| t.fxs[pk.idx].box.pads_ovr[pk.pad].p[pk.param] = core.fx.fromNorm(pk.spec, v),
                else => {},
            }
        }
        st.ovr_g = @divFloor(x, auto.grid);
        st.ovr_graph = g;
    }

    /// D155: stereo width over bl/br in place: side = (L − R) / 2 scaled by the width (0 mono,
    /// 1 unchanged, 2 = 200 %). Automated / modulated: per sample, exact at automation points.
    /// Static: glides to a new value (`gain_ramp` per 1.0 of width, no zipper); at 100 % the
    /// buffers are not touched, so tracks without width are bit-identical to before.
    fn applyWidth(r: *Renderer, t: *const graph.Track, st: *TrackState, bl: []f32, br: []f32) void {
        var wt: ?*const auto.Target = null;
        for (t.targets) |*tg| if (tg.kind == .track_width) {
            wt = tg;
            break;
        };
        if (wt) |tg| {
            var spare: u32 = 0;
            const h = hintOf(st, t, tg, &spare);
            var w: f32 = st.width_cur;
            for (bl, br, 0..) |*x, *y, i| {
                const s = r.pos + @as(i64, @intCast(i));
                w = auto.toReal(.width, r.valueAtHintAligned(tg, s, t.out_align, h));
                widthOne(x, y, w);
            }
            st.width_cur = w;
            return;
        }
        if (st.width_cur < 0) st.width_cur = t.width;
        if (st.width_cur == t.width) {
            if (t.width != 1) for (bl, br) |*x, *y| widthOne(x, y, t.width);
            return;
        }
        const step: f32 = 1.0 / @as(f32, @floatFromInt(graph.gain_ramp));
        var w = st.width_cur;
        for (bl, br) |*x, *y| {
            if (w < t.width) w = @min(t.width, w + step) else if (w > t.width) w = @max(t.width, w - step);
            widthOne(x, y, w);
        }
        st.width_cur = w;
    }

    /// Track gain/pan automated or modulated: per-sample gain from the normalised values (exact at
    /// automation points), then summed into the master.
    fn automatedGain(r: *Renderer, t: *const graph.Track, st: *TrackState, bl: []f32, br: []f32, out_l: []f32, out_r: []f32, cap: ?[2][]f32, comptime assign: bool) void {
        var gt: ?*const auto.Target = null;
        var pt: ?*const auto.Target = null;
        for (t.targets) |*tg| switch (tg.kind) {
            .track_gain => gt = tg,
            .track_pan => pt = tg,
            else => {},
        };
        var pl = st.peak[0];
        var pr = st.peak[1];
        var gl: f32 = 0;
        var gr: f32 = 0;
        var spare: [2]u32 = .{ 0, 0 };
        const gh = if (gt) |tg| hintOf(st, t, tg, &spare[0]) else &spare[0];
        const ph = if (pt) |tg| hintOf(st, t, tg, &spare[1]) else &spare[1];
        // perf pass: dB → gain and the pan law only when their input changes (same maths)
        var last_db = std.math.nan(f32);
        var last_pan = std.math.nan(f32);
        var f: f32 = 0;
        var pg: [2]f32 = .{ 0, 0 };
        for (bl, br, out_l, out_r, 0..) |x, y, *ol, *or_, i| {
            const s = r.pos + @as(i64, @intCast(i));
            const db = if (gt) |tg| auto.toReal(.gain_db, r.valueAtHintAligned(tg, s, t.out_align, gh)) else t.gain_db;
            const pan = if (pt) |tg| auto.toReal(.pan, r.valueAtHintAligned(tg, s, t.out_align, ph)) else t.pan;
            if (pan != last_pan) {
                pg = graph.panLaw(t.balance, pan);
                last_pan = pan;
            }
            if (db != last_db) {
                f = dsp.dbToLin(db) * t.audible;
                last_db = db;
            }
            gl = f * pg[0];
            gr = f * pg[1];
            const vl = x * gl;
            const vr = y * gr;
            pl = @max(pl, @abs(vl));
            pr = @max(pr, @abs(vr));
            if (assign) {
                ol.* = vl;
                or_.* = vr;
            } else {
                ol.* += vl;
                or_.* += vr;
            }
            if (cap) |c| {
                c[0][i] = vl;
                c[1][i] = vr;
            }
        }
        st.peak = .{ pl, pr };
        // when the automation goes away, the M1 ramp starts from where it ended
        st.gain_cur = .{ gl, gr };
        st.gain_tgt = .{ gl, gr };
        st.ramp_left = 0;
        r.env[t.slot] = rmsOf(bl, br, .{ gl, gr });
    }

    // ---- M4 stretch

    /// Add clip `c` for timeline samples [pos, pos + bl.len) into bl/br (warped or not).
    fn clipInto(r: *Renderer, w: *Scratch, c: *const graph.Clip, pos: i64, bl: []f32, br: []f32) void {
        const wp = c.warp orelse return renderClip(c, pos, bl, br);
        const n: i64 = @intCast(bl.len);
        const a = @max(c.start, pos);
        const b = @min(c.end, pos + n);
        if (a >= b) return;
        const o0: usize = @intCast(a - pos);
        const o1: usize = @intCast(b - pos);
        const wl = w.wbuf[0][0 .. o1 - o0];
        const wr = w.wbuf[1][0 .. o1 - o0];
        if (wp.algo == .pv) {
            const v = r.voiceFor(c.warp_key, a) orelse {
                _ = @atomicRmw(u32, &r.pv_overflow, .Add, 1, .monotonic); // tracks run in parallel
                return;
            };
            v.render(wp, c.warp_key, a, wl, wr);
        } else if (wp.algo == .hq) {
            const v = r.hqFor(c.warp_key, a) orelse {
                _ = @atomicRmw(u32, &r.pv_overflow, .Add, 1, .monotonic); // tracks run in parallel
                return;
            };
            v.h.render(wp, c.warp_key, a, wl, wr);
        } else dsp.stretch.renderStateless(wp, a, wl, wr);
        const faded = c.varies(); // fades, A54 envelope, D100 declick
        var t = a;
        for (bl[o0..o1], br[o0..o1], wl, wr) |*x, *y, u, q| {
            const gn = if (faded) c.gainAt(t) else c.gain;
            t += 1;
            x.* += u * gn;
            y.* += q * gn;
        }
    }

    /// A voice for `key` from timeline sample `t`: the one claimed for it in this segment, the one
    /// that can go on from `t` (it played up to there, or `primeVoices` got it ready), another one
    /// with this key, else the least recently used one not used in this segment (it starts over on
    /// its first render). Deterministic: depends only on the render sequence.
    fn claim(r: *Renderer, pool: anytype, key: u64, t: i64) ?*std.meta.Child(@TypeOf(pool)) {
        const V = std.meta.Child(@TypeOf(pool));
        var same: ?*V = null;
        var lru: ?*V = null;
        for (pool) |*v| {
            if (v.key == key) {
                if (v.used == r.seg_no) return v;
                if (expects(v) == t) {
                    v.used = r.seg_no;
                    return v;
                }
                same = v;
            }
            if (v.used < r.seg_no and (lru == null or v.used < lru.?.used)) lru = v;
        }
        const v = same orelse lru orelse return null;
        if (v.key != key) startOver(v, key);
        v.used = r.seg_no;
        return v;
    }
    fn expects(v: anytype) i64 {
        return if (@TypeOf(v.*) == HqVoice) v.h.expects() else v.expect;
    }
    fn startOver(v: anytype, key: u64) void {
        v.key = key;
        if (@TypeOf(v.*) == HqVoice) v.h.forget() else v.expect = std.math.minInt(i64);
    }
    fn voiceFor(r: *Renderer, key: u64, t: i64) ?*dsp.stretch.Pv {
        return r.claim(r.pv, key, t);
    }
    fn hqFor(r: *Renderer, key: u64, t: i64) ?*HqVoice {
        return r.claim(r.hq, key, t);
    }

    /// Before the tracks of a segment run (perhaps in parallel): every stretched arrangement clip in
    /// it gets its voice, in track order. The tracks then only look theirs up, so they need not
    /// wait for each other. Session clips claim while they render (sched.zig keeps those in order).
    fn claimVoices(r: *Renderer, g: *const Graph, n: usize) void {
        if (!r.playing) return;
        const end = r.pos + @as(i64, @intCast(n));
        for (0..g.tracks.len) |i| {
            const t = &g.tracks[if (g.order.len > 0) g.order[i] else i];
            if (t.frozen != null or r.onSession(t)) continue;
            for (t.clips) |*c| if (c.start < end and c.end > r.pos) if (c.warp) |w| {
                const from = @max(c.start, r.pos);
                if (w.algo == .pv) _ = r.voiceFor(c.warp_key, from);
                if (w.algo == .hq) _ = r.hqFor(c.warp_key, from);
            };
        }
    }
    fn onSession(r: *const Renderer, t: *const graph.Track) bool {
        const st = &r.states[t.slot];
        return st.owner == t.id and st.sess.override;
    }

    /// Song seconds ahead that stretched clips are got ready.
    const prime_ahead: f64 = 2;

    /// A stretched clip needs up to nine FFT frames before its first sample (Complex Pro HQ far
    /// more). Many clips often start on the same bar: all of it in one block took 6 ms at a budget
    /// of 2.7. So the coming clips are got ready a few frames per block: clips that start soon,
    /// those at the start of the loop, a session clip's next pass and launch, and, while stopped,
    /// the ones under the playhead. The output is the same to the bit (docs/perf/2026-12-dropouts.md).
    fn primeVoices(r: *Renderer, g: *const Graph, n: usize) void {
        if (!g.stretched) return;
        r.credit = @min(r.credit, 0) + @as(f64, @floatFromInt(n)) / 128;
        const next = r.pos + if (r.playing) @as(i64, @intCast(n)) else 0;
        var loop: ?[2]i64 = null;
        if (!r.record_lock and r.loop.on and r.loop.end > r.loop.start) {
            const l = [2]i64{ g.tickToSample(r.loop.start), g.tickToSample(r.loop.end) };
            if (r.pos < l[1]) loop = l;
        }
        for ([_]f64{ prime_ahead / 4, prime_ahead }) |s| { // the nearest first
            const reach: i64 = @intFromFloat(s * r.sample_rate);
            for (g.tracks) |*t| {
                if (t.frozen != null) continue;
                if (r.onSession(t)) {
                    r.primeSession(t, reach);
                    continue;
                }
                for (t.clips) |*c| {
                    if (c.warp == null) continue;
                    if (r.credit <= 0) return;
                    const before = if (loop) |l| c.start < l[1] else true;
                    if (c.start >= next and c.start < next + reach and before) r.primeClip(c, c.start);
                    if (!r.playing and c.start < r.pos and c.end > r.pos) r.primeClip(c, r.pos);
                    if (loop) |l| if (l[1] - next < reach) {
                        const at = @max(c.start, l[0]);
                        if (at < c.end and at < l[1] and at - l[0] < reach - (l[1] - next)) r.primeClip(c, at);
                    };
                }
            }
        }
    }
    fn primeSession(r: *Renderer, t: *const graph.Track, reach: i64) void {
        const ss = &r.states[t.slot].sess;
        if (sessClip(t, ss.clip)) |c| if (c.launch.loop and c.len - ss.lpos < reach) if (c.audio) |*a| r.primeClip(a, @max(a.start, 0));
        if (ss.q_at >= 0 and ss.q_at - r.clock < reach) if (sessClip(t, ss.q_clip)) |c| if (c.audio) |*a| r.primeClip(a, @max(a.start, 0));
    }
    fn primeClip(r: *Renderer, c: *const graph.Clip, at: i64) void {
        const w = c.warp orelse return;
        if (w.algo == .pv) if (r.idleVoice(r.pv, c.warp_key, at)) |v| {
            _ = v.prime(w, c.warp_key, at, &r.credit);
        };
        if (w.algo == .hq) if (r.idleVoice(r.hq, c.warp_key, at)) |v| {
            _ = v.h.prime(w, c.warp_key, at, &r.credit);
        };
    }
    /// The voice being got ready for `key` at `at`, else one that has been idle for a while; null:
    /// all busy, the clip then starts as it would without. It stays the first a clip that plays
    /// now may take, and a clip can have two: one playing, one for the next loop pass.
    fn idleVoice(r: *Renderer, pool: anytype, key: u64, at: i64) ?*std.meta.Child(@TypeOf(pool)) {
        var idle: ?*std.meta.Child(@TypeOf(pool)) = null;
        for (pool) |*v| {
            if (v.key == key and expects(v) == at) {
                v.used = @max(v.used, r.seg_no -| 1);
                return v;
            }
            if (v.used + 16 < r.seg_no and (idle == null or v.used < idle.?.used)) idle = v;
        }
        const v = idle orelse return null;
        startOver(v, key);
        v.used = r.seg_no -| 1;
        return v;
    }

    /// A clip with clip-pinned lanes: render it alone (into `alt`), run its lanes on a clock
    /// starting at the clip's first sample, then add it to the track.
    fn renderClipLanes(r: *Renderer, w: *Scratch, g: *const Graph, c: *const graph.Clip, bl: []f32, br: []f32) void {
        const n: i64 = @intCast(bl.len);
        const a = @max(c.start, r.pos);
        const b = @min(c.end, r.pos + n);
        if (a >= b) return;
        const o0: usize = @intCast(a - r.pos);
        const o1: usize = @intCast(b - r.pos);
        const cl = w.alt[0][0..bl.len];
        const cr = w.alt[1][0..bl.len];
        @memset(cl[o0..o1], 0);
        @memset(cr[o0..o1], 0);
        r.clipInto(w, c, r.pos, cl, cr);
        // D192: blocks count from the whole clip's start (`c` may be one pass of a looped clip)
        for (c.lanes) |*l| runShaper(g, l, @floatFromInt(a - if (l.placed != null) l.placed_origin else c.start), cl[o0..o1], cr[o0..o1]);
        for (bl[o0..o1], br[o0..o1], cl[o0..o1], cr[o0..o1]) |*x, *y, u, v| {
            x.* += u;
            y.* += v;
        }
    }
};

/// D155: one stereo sample through the width (mid/side).
inline fn widthOne(x: *f32, y: *f32, w: f32) void {
    const m = (x.* + y.*) * 0.5;
    const sd = (x.* - y.*) * 0.5 * w;
    x.* = m + sd;
    y.* = m - sd;
}

/// The static fader (M1 ramp on change) into dl/dr: add, or store when `assign`.
fn faderLoop(st: *TrackState, bl: []const f32, br: []const f32, dl: []f32, dr: []f32, cap: ?[2][]f32, comptime assign: bool) void {
    var pl = st.peak[0];
    var pr = st.peak[1];
    for (bl, br, dl, dr, 0..) |x, y, *ol, *or_, i| {
        if (st.ramp_left > 0) {
            st.ramp_left -= 1;
            if (st.ramp_left == 0) {
                st.gain_cur = st.gain_tgt;
            } else {
                st.gain_cur[0] += st.gain_step[0];
                st.gain_cur[1] += st.gain_step[1];
            }
        }
        const vl = x * st.gain_cur[0];
        const vr = y * st.gain_cur[1];
        pl = @max(pl, @abs(vl));
        pr = @max(pr, @abs(vr));
        if (assign) {
            ol.* = vl;
            or_.* = vr;
        } else {
            ol.* += vl;
            or_.* += vr;
        }
        if (cap) |c| {
            c[0][i] = vl;
            c[1][i] = vr;
        }
    }
    st.peak = .{ pl, pr };
}

/// Post-fader RMS (mono sum) of a segment for envelope followers.
fn rmsOf(bl: []const f32, br: []const f32, g: [2]f32) f32 {
    if (bl.len == 0) return 0;
    var acc: f64 = 0;
    for (bl, br) |x, y| {
        const m = 0.5 * (x * g[0] + y * g[1]);
        acc += m * m;
    }
    return @floatCast(@sqrt(acc / @as(f64, @floatFromInt(bl.len))));
}

/// One shaper (lane or device) on bl/br; `x0` = samples since its clock origin.
fn runShaper(g: *const Graph, ref: *const graph.ShaperRef, x0: f64, bl: []f32, br: []f32) void {
    const sh = &ref.box.shaper;
    sh.beats_per_bar = g.beats_per_bar;
    const placed = dsp.shaper.placed;
    if (ref.placed) |pl| return placed.process(sh, pl, &placed.Mod.of(&ref.shape), x0, g.bpm, bl, br);
    if (sh.pl.on and placed.leave(sh, &ref.shape, x0, g.bpm, bl, br)) return; // the last block just went
    sh.setShape(&ref.shape);
    if (ref.input == .none) return sh.processAtSample(x0, g.bpm, bl, br);
    // D63: the curve comes from its input, evaluated per sample in stack-sized chunks (the kernel
    // is block-split invariant, so chunking changes nothing)
    var buf: [256]f32 = undefined;
    var off: usize = 0;
    while (off < bl.len) {
        const n = @min(buf.len, bl.len - off);
        const xs = x0 + @as(f64, @floatFromInt(off));
        for (buf[0..n], 0..) |*y, i| y.* = ref.input.at(xs + ref.origin + @as(f64, @floatFromInt(i)), g.bpm, g.sample_rate, g.beats_per_bar);
        sh.ext = buf[0..n];
        sh.processAtSample(xs, g.bpm, bl[off..][0..n], br[off..][0..n]);
        sh.ext = null;
        off += n;
    }
}

/// Add clip `c` for timeline samples [pos, pos + n) into bl/br.
fn renderClip(c: *const graph.Clip, pos: i64, bl: []f32, br: []f32) void {
    const n: i64 = @intCast(bl.len);
    const a = @max(c.start, pos);
    const b = @min(c.end, pos + n);
    if (a >= b) return;
    const o0: usize = @intCast(a - pos);
    const o1: usize = @intCast(b - pos);
    const faded = c.varies(); // fades, A54 envelope, D100 declick
    if (c.ratio == 1) {
        const len = c.ch[0].len;
        var t = a;
        for (o0..o1) |i| {
            const idx: u64 = c.offset + @as(u64, @intCast(t - c.start));
            const g = if (faded) c.gainAt(t) else c.gain;
            t += 1;
            if (idx >= len) break;
            bl[i] += c.ch[0][@intCast(idx)] * g;
            br[i] += c.ch[1][@intCast(idx)] * g;
        }
    } else {
        const off: f64 = @floatFromInt(c.offset);
        var t = a;
        for (o0..o1) |i| {
            const x = off + (@as(f64, @floatFromInt(t - c.start)) + c.phase) * c.ratio;
            const g = if (faded) c.gainAt(t) else c.gain;
            t += 1;
            const l = src.interp(c.ch[0], x, c.cutoff);
            bl[i] += l * g;
            br[i] += (if (c.mono) l else src.interp(c.ch[1], x, c.cutoff)) * g;
        }
    }
}

/// D201: evaluates per-sample Effect Layer region wet envelope (`env[k]` in 0..1) and whether
/// the active region uses `ring_out` input-gating (`ring[k] = 1`) at song sample `x0 + k`.
/// Applies a 5 ms minimum micro-fade at sharp edges so region boundaries never click.
fn evalFxRegions(t: *const graph.Track, x0: i64, playing: bool, env: []f32, ring: []u8) void {
    @memset(env, 0);
    @memset(ring, 0);
    if (!playing or t.fx_regions.len == 0) return;
    const x1 = x0 + @as(i64, @intCast(env.len));
    const min_fade = t.fx_declick_s;
    for (t.fx_regions) |*rg| {
        if (rg.end_s <= x0 or rg.start_s >= x1) continue;
        const a = @max(x0, rg.start_s);
        const b = @min(x1, rg.end_s);
        const o0: usize = @intCast(a - x0);
        const o1: usize = @intCast(b - x0);
        const half = @max(1, @divTrunc(rg.end_s - rg.start_s, 2));
        const fi = @min(half, if (rg.fade_in_s > 0) rg.fade_in_s else min_fade);
        const fo = @min(half, if (rg.fade_out_s > 0) rg.fade_out_s else min_fade);
        const is_ring: u8 = if (rg.tail == .ring_out) 1 else 0;
        var s = a;
        for (o0..o1) |k| {
            var g: f32 = rg.mix;
            if (fi > 0 and s - rg.start_s < fi) {
                const u = @as(f32, @floatFromInt(s - rg.start_s)) / @as(f32, @floatFromInt(fi));
                g *= fadeCurve(u, rg.fade_shape);
            }
            if (fo > 0 and rg.end_s - s < fo) {
                const u = @as(f32, @floatFromInt(rg.end_s - s)) / @as(f32, @floatFromInt(fo));
                g *= fadeCurve(u, rg.fade_shape);
            }
            if (g >= env[k]) {
                env[k] = g;
                ring[k] = is_ring;
            }
            s += 1;
        }
    }
}

fn fadeCurve(u_: f32, shape: core.project.FadeShape) f32 {
    const u = std.math.clamp(u_, 0, 1);
    return switch (shape) {
        .linear => u,
        .equal_power => @sin(u * (std.math.pi * 0.5)),
        .s_curve => u * u * (3.0 - 2.0 * u),
    };
}
