//! Rendering workflows (docs/export.md): mixdown, stems, freeze and bounce audio.
//!
//! `Render` is an offline render in steps, so the desktop runs it on a Long-job worker and the
//! web build runs a slice of it per frame. It renders the project once and delivers *streams*
//! block by block to a `Sink`: the mix (the master output) and/or captured tracks (renderer
//! `Capture`: pre-FX, post-FX or post-fader). Each stream is aligned to song time: post-FX and
//! post-fader taps and the mix carry the graph's plugin latency, which is rendered ahead and
//! dropped (as in `Offline.render`); a pre-FX tap has none.
//!
//! Blocks are always `par.max_block` frames, single-thread or parallel, so an export is the same
//! whether or not workers help (and the same as the realtime engine at that buffer size).
//!
//! `encode` is the post stage for one stream at the project rate: sample-rate conversion
//! (src.zig, Kaiser sinc), loudness target (BS.1770 integrated) and/or peak normalisation,
//! TPDF dither for integer formats, then WAV bytes.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const io_mod = @import("io");
const engine = @import("engine.zig");
const graph = @import("graph.zig");
const render = @import("render.zig");
const par_mod = @import("par.zig");
const src = @import("src.zig");

pub const CapPoint = render.CapPoint;
pub const block = par_mod.max_block;

pub const Tail = union(enum) {
    none,
    /// A fixed tail after the range (seconds).
    seconds: f64,
    /// Until every stream is below −90 dBFS for 0.25 s, at most this many seconds.
    auto: f64,
    /// Until every stream is exactly 0 for 0.25 s, at most this many seconds (freeze / bounce:
    /// nothing audible or not is cut, so the result plays back bit-exactly).
    exact: f64,
};

pub const Stem = struct {
    track: core.Id,
    point: CapPoint = .post_fader,
    /// Start the stream the track's own device latency early: a linear-phase device rings
    /// *before* the aligned onset, and freeze / bounce must keep that too (`Render.leadOf`).
    lead: bool = false,
};

pub const Spec = struct {
    start: core.Tick,
    end: core.Tick,
    /// Render from here (≤ start) without delivering, so devices, sidechain keys and returns
    /// carry their history into the range (freeze / bounce render from the song start).
    render_from: ?core.Tick = null,
    tail: Tail = .none,
    /// Stream 0 is the mix when set; the stems follow in order.
    mix: bool = true,
    stems: []const Stem = &.{},
    /// Worker threads (null: performance cores − 1; 0: one thread).
    workers: ?u32 = null,
};

/// Receives the streams' audio in order, block by block (song-time aligned, from frame 0).
pub const Sink = struct {
    ctx: *anyopaque,
    put: *const fn (ctx: *anyopaque, stream: usize, l: []const f32, r: []const f32) anyerror!void,
};

const silence: f32 = 3.1622776e-5; // −90 dBFS
const hold_s = 0.25;

pub const Render = struct {
    gpa: std.mem.Allocator,
    off: *engine.Offline,
    r: *render.Renderer,
    pool: ?*par_mod.Par = null,
    cap: render.Capture,
    points: []CapPoint,
    bufs: [][2][]f32,
    n_streams: usize,
    mix: bool,
    /// Frames delivered per stream (song time).
    sent: []usize,
    skip: []usize,
    /// Frames each stream starts before the range (its `Stem.lead`).
    lead: []usize,
    lat: usize,
    /// Frames rendered before the range starts (pre-roll; never delivered).
    pre: usize,
    /// Song frames of the range, the most a tail may add, and what was rendered so far
    /// (renderer frames, latency included).
    range_frames: usize,
    tail_max: usize,
    tail: Tail,
    rendered: usize = 0,
    /// Last song frame above −90 dBFS in any stream (auto tail).
    last_loud: usize = 0,
    /// Final length (song frames), known when `step` returns true.
    frames: usize = 0,
    done: bool = false,
    mix_l: []f32,
    mix_r: []f32,

    /// Main thread (plugin instances load here). `loader` = the app's offline plugin loader.
    pub fn prepare(gpa: std.mem.Allocator, project: *const core.Project, media: *const io_mod.MediaStore, loader: ?graph.PluginLoader, spec: Spec) !*Render {
        if (spec.end <= spec.start) return error.BadValue;
        const off = try engine.Offline.prepare(gpa, project, media, loader);
        errdefer off.destroy();
        const g = off.g;
        const re = try gpa.create(Render);
        errdefer gpa.destroy(re);
        const ns = spec.stems.len + @intFromBool(spec.mix);
        if (ns == 0) return error.BadValue;
        re.* = .{
            .gpa = gpa,
            .off = off,
            .r = undefined,
            .cap = .{ .point = &.{}, .bufs = &.{} },
            .points = try gpa.alloc(CapPoint, spec.stems.len),
            .bufs = &.{},
            .n_streams = ns,
            .mix = spec.mix,
            .sent = try gpa.alloc(usize, ns),
            .skip = try gpa.alloc(usize, ns),
            .lead = try gpa.alloc(usize, ns),
            .lat = g.latency,
            .pre = @intCast(@max(0, g.tickToSample(spec.start) - g.tickToSample(@min(spec.render_from orelse spec.start, spec.start)))),
            .range_frames = @intCast(@max(0, g.tickToSample(spec.end) - g.tickToSample(spec.start))),
            .tail_max = switch (spec.tail) {
                .none => 0,
                .seconds => |s| @intFromFloat(@max(0, s) * project.sample_rate),
                .auto, .exact => |s| @intFromFloat(@max(0, s) * project.sample_rate),
            },
            .tail = spec.tail,
            .mix_l = try gpa.alloc(f32, block),
            .mix_r = try gpa.alloc(f32, block),
        };
        @memset(re.sent, 0);
        @memset(re.lead, 0);
        re.bufs = try gpa.alloc([2][]f32, spec.stems.len);
        for (re.bufs) |*b| b.* = .{ try gpa.alloc(f32, block), try gpa.alloc(f32, block) };
        // map the stems' tracks to renderer slots
        for (spec.stems, 0..) |st, k| {
            const t = for (g.tracks) |*x| {
                if (x.id == st.track) break x;
            } else return error.NotFound;
            if (re.cap.of_slot[t.slot] != 0) return error.BadValue; // one tap per track
            re.cap.of_slot[t.slot] = @intCast(k + 1);
            re.points[k] = st.point;
        }
        re.cap.point = re.points;
        re.cap.bufs = re.bufs;
        // each stream's latency behind song time: the mix the graph's, a track tap its own
        // alignment at that point (graph.Track.in_align / out_align)
        for (0..ns) |i| {
            if (spec.mix and i == 0) {
                re.skip[i] = re.lat;
                continue;
            }
            const k = i - @intFromBool(spec.mix);
            const t = for (g.tracks) |*x| {
                if (x.id == spec.stems[k].track) break x;
            } else unreachable;
            re.skip[i] = switch (re.points[k]) {
                .pre_fx => t.in_align,
                .post_fx, .post_fader => t.out_align,
            };
            // the chain's own latency (+ its sidechain pre-delay): out − compensation − input
            if (spec.stems[k].lead and re.points[k] != .pre_fx) re.lead[i] = t.out_align - t.pdc - t.in_align;
        }
        // pre-roll at least as long as the longest lead (the render may start before song 0)
        var max_lead: usize = 0;
        for (re.lead) |x| max_lead = @max(max_lead, x);
        re.pre = @max(re.pre, max_lead);
        var max_skip: usize = 0;
        for (re.skip) |x| max_skip = @max(max_skip, x);
        re.lat = max_skip; // the render runs this far past the range end
        re.r = try render.Renderer.create(gpa, project.sample_rate);
        errdefer re.r.destroy(gpa);
        re.r.graphChanged(g);
        re.r.pos = g.tickToSample(spec.start) - @as(i64, @intCast(re.pre));
        re.r.playing = true;
        re.r.capture = &re.cap;
        const nw = spec.workers orelse engine.parWorkersAuto();
        if (nw > 0 and par_mod.supported) {
            re.pool = par_mod.Par.create(gpa, .{ .workers = nw, .sample_rate = project.sample_rate, .buffer_frames = block, .realtime = false }) catch null;
            re.r.par = re.pool;
        }
        return re;
    }

    /// Main thread.
    pub fn destroy(re: *Render) void {
        const gpa = re.gpa;
        re.r.par = null;
        if (re.pool) |p| p.destroy();
        re.r.destroy(gpa);
        for (re.bufs) |b| {
            gpa.free(b[0]);
            gpa.free(b[1]);
        }
        gpa.free(re.bufs);
        gpa.free(re.points);
        gpa.free(re.sent);
        gpa.free(re.skip);
        gpa.free(re.lead);
        gpa.free(re.mix_l);
        gpa.free(re.mix_r);
        re.off.destroy();
        gpa.destroy(re);
    }

    /// Frames the render will cover at most (for progress).
    pub fn totalFrames(re: *const Render) usize {
        return re.pre + re.range_frames + re.tail_max + re.lat;
    }

    /// Render up to `max_frames` (≥ 1 block) and deliver them. True when finished; `frames`
    /// is then the final length of every stream (the sink may have received a little more:
    /// trim to `frames`).
    pub fn step(re: *Render, sink: Sink, max_frames: usize) !bool {
        if (re.done) return true;
        const g = re.off.g;
        var left = @max(max_frames, block);
        while (left > 0) {
            const need = re.target();
            if (re.rendered >= need) {
                re.done = true;
                re.frames = re.finalFrames();
                return true;
            }
            const n = @min(block, need - re.rendered);
            re.r.process(g, re.mix_l[0..n], re.mix_r[0..n]);
            for (0..re.n_streams) |i| {
                const is_mix = re.mix and i == 0;
                const ch: [2][]const f32 = if (is_mix) .{ re.mix_l[0..n], re.mix_r[0..n] } else blk: {
                    const b = re.bufs[i - @intFromBool(re.mix)];
                    break :blk .{ b[0][0..n], b[1][0..n] };
                };
                // stream frame of ch[0] = rendered − pre-roll − skip + lead; deliver the part at ≥ 0
                const first: isize = @as(isize, @intCast(re.rendered + re.lead[i])) - @as(isize, @intCast(re.pre + re.skip[i]));
                const from: usize = if (first < 0) @intCast(@min(@as(isize, @intCast(n)), -first)) else 0;
                if (from >= n) continue;
                const pos0: usize = @intCast(first + @as(isize, @intCast(from))); // stream frame
                const song0 = pos0 -| re.lead[i]; // range frame
                const floor: ?f32 = switch (re.tail) {
                    .auto => silence,
                    .exact => 0,
                    else => null,
                };
                if (floor) |fl| if (song0 + (n - from) > re.range_frames) {
                    for (ch[0][from..n], ch[1][from..n], 0..) |a, b, k| if (@abs(a) > fl or @abs(b) > fl) {
                        re.last_loud = @max(re.last_loud, song0 + k);
                    };
                };
                try sink.put(sink.ctx, i, ch[0][from..n], ch[1][from..n]);
                re.sent[i] += n - from;
            }
            re.rendered += n;
            left -|= n;
        }
        return false;
    }

    /// Renderer frames needed: the range plus the tail so far plus the latency.
    fn target(re: *const Render) usize {
        const song: usize = switch (re.tail) {
            .none => re.range_frames,
            .seconds => re.range_frames + re.tail_max,
            .auto, .exact => blk: {
                const hold: usize = @intFromFloat(hold_s * re.off.sample_rate);
                const quiet_until = @max(re.range_frames, re.last_loud + 1) + hold;
                break :blk @min(re.range_frames + re.tail_max, quiet_until);
            },
        };
        return re.pre + song + re.lat;
    }

    fn finalFrames(re: *const Render) usize {
        return switch (re.tail) {
            .none => re.range_frames,
            .seconds => re.range_frames + re.tail_max,
            .auto, .exact => @min(re.range_frames + re.tail_max, @max(re.range_frames, re.last_loud + 1)),
        };
    }

    /// Whole render (a worker): steps until done, reporting into `progress`, which cancels it.
    pub fn run(re: *Render, sink: Sink, progress: ?*engine.Progress) !void {
        if (progress) |p| p.total.store(re.totalFrames(), .release);
        while (!try re.step(sink, 16 * block)) {
            if (progress) |p| {
                p.done.store(re.rendered, .release);
                if (p.cancel.load(.acquire)) return error.Canceled;
            }
        }
        if (progress) |p| p.done.store(p.total.load(.acquire), .release);
    }

    pub fn sampleRate(re: *const Render) f64 {
        return re.off.sample_rate;
    }

    /// Frames stream `i` starts before the range (its lead).
    pub fn leadOf(re: *const Render, i: usize) usize {
        return re.lead[i];
    }

    /// Final length of stream `i` (the range + tail, plus its lead).
    pub fn streamFrames(re: *const Render, i: usize) usize {
        return re.frames + re.lead[i];
    }
};

/// A sink that keeps every stream in memory (mixdown, freeze, bounce; the web build's stems).
pub const MemSink = struct {
    gpa: std.mem.Allocator,
    ch: [][2]std.ArrayList(f32),

    pub fn init(gpa: std.mem.Allocator, streams: usize) !MemSink {
        const ch = try gpa.alloc([2]std.ArrayList(f32), streams);
        for (ch) |*c| c.* = .{ .empty, .empty };
        return .{ .gpa = gpa, .ch = ch };
    }

    pub fn deinit(m: *MemSink) void {
        for (m.ch) |*c| {
            c[0].deinit(m.gpa);
            c[1].deinit(m.gpa);
        }
        m.gpa.free(m.ch);
    }

    pub fn sink(m: *MemSink) Sink {
        return .{ .ctx = m, .put = put };
    }

    fn put(ctx: *anyopaque, stream: usize, l: []const f32, r: []const f32) anyerror!void {
        const m: *MemSink = @ptrCast(@alignCast(ctx));
        try m.ch[stream][0].appendSlice(m.gpa, l);
        try m.ch[stream][1].appendSlice(m.gpa, r);
    }

    /// Stream `i` trimmed to `frames` (borrowed).
    pub fn get(m: *const MemSink, i: usize, frames: usize) [2][]const f32 {
        const n = @min(frames, m.ch[i][0].items.len);
        return .{ m.ch[i][0].items[0..n], m.ch[i][1].items[0..n] };
    }
};

// ---------------------------------------------------------------- encode

pub const Dither = enum { none, tpdf };

pub const Encode = struct {
    /// Output rate (null: the project rate).
    sample_rate: ?u32 = null,
    format: io_mod.wav.Format = .pcm24,
    /// Integer formats only (f32 is never dithered).
    dither: Dither = .tpdf,
    /// Integrated loudness target (LUFS, BS.1770), applied as one gain.
    loudness_lufs: ?f32 = null,
    /// Peak normalisation target (dBFS sample peak). With a loudness target it is a ceiling:
    /// the gain is lowered so the peak stays at or below it.
    normalize_db: ?f32 = null,
    /// Dither noise seed (exports are reproducible).
    seed: u64 = 0x3DA3,
};

pub const Report = struct {
    frames: usize,
    sample_rate: u32,
    /// Measured on the output before the gain (dBFS / LUFS).
    peak_db: f32,
    lufs: f32,
    gain_db: f32,
    /// After the gain.
    out_peak_db: f32,
    out_lufs: f32,
};

/// Resample `x` (rate `from`) to rate `to`. Owned result.
pub fn resample(gpa: std.mem.Allocator, x: []const f32, from: f64, to: f64) ![]f32 {
    src.ensureTable();
    const ratio = from / to;
    const n: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(x.len)) / ratio));
    const out = try gpa.alloc(f32, n);
    const c = src.cutoffFor(ratio);
    for (out, 0..) |*o, i| o.* = src.interp(x, @as(f64, @floatFromInt(i)) * ratio, c);
    return out;
}

fn peakOf(ch: [2][]const f32) f32 {
    return @max(dsp.meter.peak(ch[0]), dsp.meter.peak(ch[1]));
}

fn lufsOf(ch: [2][]const f32, fs: f64) f32 {
    var m = dsp.loudness.Meter.init(@floatCast(fs), 2);
    var i: usize = 0;
    while (i < ch[0].len) : (i += 4096) {
        const n = @min(4096, ch[0].len - i);
        m.process(&.{ ch[0][i..][0..n], ch[1][i..][0..n] });
    }
    return m.out.integrated;
}

/// WAV bytes of one stream (`ch` at `rate`), processed as `e` says. Owned bytes.
pub fn encode(gpa: std.mem.Allocator, ch_in: [2][]const f32, rate: f64, e: Encode, report: ?*Report) ![]u8 {
    const out_rate: u32 = e.sample_rate orelse @intFromFloat(rate);
    var owned: [2]?[]f32 = .{ null, null };
    defer for (owned) |o| if (o) |b| gpa.free(b);
    var ch: [2][]f32 = undefined;
    for (0..2) |c| {
        owned[c] = if (out_rate != @as(u32, @intFromFloat(rate))) try resample(gpa, ch_in[c], rate, @floatFromInt(out_rate)) else try gpa.dupe(f32, ch_in[c]);
        ch[c] = owned[c].?;
    }
    const peak0 = peakOf(.{ ch[0], ch[1] });
    const lufs0 = if (e.loudness_lufs != null) lufsOf(.{ ch[0], ch[1] }, @floatFromInt(out_rate)) else -std.math.inf(f32);
    var gain_db: f32 = 0;
    if (e.loudness_lufs) |t| if (std.math.isFinite(lufs0)) {
        gain_db = t - lufs0;
    };
    if (e.normalize_db) |t| if (peak0 > 0) {
        const to_peak = t - dsp.linToDb(peak0);
        gain_db = if (e.loudness_lufs != null) @min(gain_db, to_peak) else to_peak;
    };
    if (gain_db != 0) {
        const g = dsp.dbToLin(gain_db);
        for (ch) |c| for (c) |*v| {
            v.* *= g;
        };
    }
    if (report) |rp| rp.* = .{
        .frames = ch[0].len,
        .sample_rate = out_rate,
        .peak_db = dsp.linToDb(peak0),
        .lufs = lufs0,
        .gain_db = gain_db,
        .out_peak_db = dsp.linToDb(peakOf(.{ ch[0], ch[1] })),
        .out_lufs = if (e.loudness_lufs != null) lufsOf(.{ ch[0], ch[1] }, @floatFromInt(out_rate)) else -std.math.inf(f32),
    };
    // TPDF dither: ±1 LSB triangular noise before rounding (integer formats)
    if (e.dither == .tpdf and e.format != .f32) {
        const lsb: f32 = if (e.format == .pcm16) 1.0 / 32768.0 else 1.0 / 8388608.0;
        var prng = std.Random.DefaultPrng.init(e.seed);
        const rnd = prng.random();
        for (0..ch[0].len) |i| for (ch) |c| {
            c[i] += (rnd.float(f32) - rnd.float(f32)) * lsb;
        };
    }
    return io_mod.wav.write(gpa, &.{ ch[0], ch[1] }, out_rate, e.format);
}

// ---------------------------------------------------------------- one-track renders

/// Song extent of a track's main-lane content (audio and MIDI clips), or null when empty.
pub fn trackExtent(p: *const core.Project, track: core.Id) ?struct { start: core.Tick, end: core.Tick } {
    const t = &p.tracks.items[p.trackIndex(track) orelse return null];
    var a: core.Tick = std.math.maxInt(core.Tick);
    var b: core.Tick = 0;
    for (t.clips.items) |c| if (c.lane == core.project.none) {
        a = @min(a, c.start);
        b = @max(b, c.start + c.length);
    };
    for (t.midi_clips.items) |c| if (c.lane == core.project.none) {
        a = @min(a, c.start);
        b = @max(b, c.start + c.length);
    };
    if (b <= a) return null;
    return .{ .start = a, .end = b };
}

/// What `prepareTrack` renders for freeze / bounce.
pub const TrackJob = enum {
    /// Post-devices, pre-fader, from the first clip to the last + the tail until exact silence
    /// (≤ 10 s).
    freeze,
    /// Like freeze (devices and track lanes in the audio): `apply_bounce` with `with_fx`.
    bounce_fx,
    /// Clips only (pre-devices) over [start, end): `apply_bounce` without FX.
    bounce_clips,
};

pub const max_auto_tail_s = 10.0;

/// A one-stream render of track `track` for freeze / bounce (main thread). `range` null: the
/// track's extent. The result starts at `range.start` (song ticks).
pub fn prepareTrack(gpa: std.mem.Allocator, project: *const core.Project, media: *const io_mod.MediaStore, loader: ?graph.PluginLoader, track: core.Id, job: TrackJob, range: ?[2]core.Tick, workers: ?u32) !*Render {
    const t = &project.tracks.items[project.trackIndex(track) orelse return error.NotFound];
    if (t.role != .normal) return error.BadValue;
    if (t.freeze.media != 0) return error.BadValue; // unfreeze first
    if (job != .freeze and t.kind != .audio) return error.BadValue;
    const ext = trackExtent(project, track) orelse return error.BadValue;
    const r = range orelse .{ ext.start, ext.end };
    const re = try Render.prepare(gpa, project, media, loader, .{
        .start = r[0],
        .end = r[1],
        .tail = if (job == .bounce_clips) .none else .{ .exact = max_auto_tail_s },
        .mix = false,
        .stems = &.{.{ .track = track, .point = if (job == .bounce_clips) .pre_fx else .post_fx, .lead = true }},
        .render_from = 0,
        .workers = workers,
    });
    errdefer re.destroy();
    // D130: a plug-in that did not load (not installed, crashed, refused its saved state) would
    // be baked in as silence or pass-through and the result kept for good: refuse instead
    if (job != .bounce_clips) for (t.devices.items) |*d| {
        if (d.kind != .plugin or d.bypass) continue;
        if (re.off.slots.plugins.instance(d.id) == null) return error.PluginNotLoaded;
    };
    return re;
}

/// The rendered track as a 32-bit float WAV (exact samples), from a finished one-stream render.
pub fn trackWav(gpa: std.mem.Allocator, re: *const Render, m: *const MemSink) ![]u8 {
    const ch = m.get(0, re.streamFrames(0));
    return io_mod.wav.write(gpa, &.{ ch[0], ch[1] }, @intFromFloat(re.sampleRate()), .f32);
}

/// Where a one-track render's media goes (song ticks): the range start minus its lead.
pub fn trackStart(re: *const Render, range_start: core.Tick, bpm: f64) core.Tick {
    const lead = re.leadOf(0);
    if (lead == 0) return range_start;
    const s0 = core.time.tickToSample(range_start, bpm, re.sampleRate());
    return core.time.sampleToTick(s0 - @as(f64, @floatFromInt(lead)), bpm, re.sampleRate());
}

// ---------------------------------------------------------------- typed options (⌘K)

/// Options typed in a palette (both shells): `16` / `24` / `32f`; a rate (`44.1k`, `48000`);
/// `-14 lufs`; `norm -1` (peak dBFS); `tail` (until silence, ≤ 10 s) or `tail 4` (seconds);
/// `nodither`; stems also `dry` (no devices), `prefader`, `mix` (the mix too).
pub const TextOptions = struct {
    format: io_mod.wav.Format = .pcm24,
    sample_rate: ?u32 = null,
    dither: bool = true,
    loudness_lufs: ?f32 = null,
    normalize_db: ?f32 = null,
    tail_auto: bool = false,
    tail_s: ?f64 = null,
    dry: bool = false,
    prefader: bool = false,
    mix: bool = false,

    pub fn encode(o: TextOptions) Encode {
        return .{ .format = o.format, .sample_rate = o.sample_rate, .dither = if (o.dither) .tpdf else .none, .loudness_lufs = o.loudness_lufs, .normalize_db = o.normalize_db };
    }

    pub fn tail(o: TextOptions) Tail {
        if (o.tail_auto) return .{ .auto = o.tail_s orelse max_auto_tail_s };
        if (o.tail_s) |t| if (t > 0) return .{ .seconds = t };
        return .none;
    }
};

pub fn parseOptions(text: []const u8) TextOptions {
    var r: TextOptions = .{};
    var it = std.mem.tokenizeAny(u8, text, " \t,");
    var prev: []const u8 = "";
    while (it.next()) |w| : (prev = w) {
        const eq = std.ascii.eqlIgnoreCase;
        const num = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, w, "kK")) catch null;
        if (eq(w, "16") or eq(w, "16-bit")) r.format = .pcm16
        else if (eq(w, "24") or eq(w, "24-bit")) r.format = .pcm24
        else if (eq(w, "32f") or eq(w, "32") or eq(w, "float")) r.format = .f32
        else if (eq(w, "lufs")) {
            if (std.fmt.parseFloat(f32, prev) catch null) |v| r.loudness_lufs = v;
        } else if (eq(prev, "norm") or eq(prev, "peak")) {
            if (std.fmt.parseFloat(f32, w) catch null) |v| r.normalize_db = v;
        } else if (eq(w, "tail")) {
            r.tail_auto = true;
        } else if (eq(prev, "tail") and num != null) {
            r.tail_auto = false;
            r.tail_s = num;
        } else if (eq(w, "dry")) r.dry = true
        else if (eq(w, "prefader")) r.prefader = true
        else if (eq(w, "mix")) r.mix = true
        else if (eq(w, "nodither")) r.dither = false
        else if (num) |x| {
            if (std.mem.indexOfScalar(u8, w, '-') != null) continue; // a level, not a rate
            const hz = if (std.ascii.endsWithIgnoreCase(w, "k")) x * 1000 else x;
            if (hz >= 8000 and hz <= 384_000) r.sample_rate = @intFromFloat(@round(hz));
        }
    }
    return r;
}

test "typed export options" {
    const o = parseOptions("export mix 16 44.1k -14 lufs norm -1 tail");
    try std.testing.expectEqual(io_mod.wav.Format.pcm16, o.format);
    try std.testing.expectEqual(@as(?u32, 44_100), o.sample_rate);
    try std.testing.expectEqual(@as(?f32, -14), o.loudness_lufs);
    try std.testing.expectEqual(@as(?f32, -1), o.normalize_db);
    try std.testing.expect(o.tail_auto);
    const s = parseOptions("stems 32f 96000 dry mix tail 3");
    try std.testing.expectEqual(io_mod.wav.Format.f32, s.format);
    try std.testing.expectEqual(@as(?u32, 96_000), s.sample_rate);
    try std.testing.expect(s.dry and s.mix and !s.tail_auto);
    try std.testing.expectEqual(@as(?f64, 3), s.tail_s);
}

// ---------------------------------------------------------------- D111 render dialog (⌘R)

pub const RO = core.render_opts;

/// One file of a render-dialog export: stream `stream` of its pass, written as `name` (a file
/// name in the destination folder). `track` 0 = the main output.
pub const PlanOut = struct { stream: usize, name: []const u8, track: core.Id };

/// One offline render. `solo` ≠ 0: the project with only that track soloed (Live's "Include
/// Return and Main Effects" for an individual track: the track through the returns and the main
/// chain, as a solo-in-place would play it).
pub const Pass = struct {
    solo: core.Id = 0,
    spec: Spec,
    outs: []const PlanOut,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    passes: []const Pass,

    pub fn deinit(pl: *Plan) void {
        pl.arena.deinit();
    }

    pub fn files(pl: *const Plan) usize {
        var n: usize = 0;
        for (pl.passes) |p| n += p.outs.len;
        return n;
    }
};

/// The longest tail Render as Loop folds back to the start (seconds).
pub const loop_tail_s = 10.0;

/// What the dialog's settings render, as passes of streams with their file names. `main_name`
/// is the chosen file's name (Main renders to it); individual files are `<base> <Track>.<ext>`.
pub fn plan(gpa: std.mem.Allocator, p: *const core.Project, req: RO.Request, base: []const u8, main_name: []const u8) !Plan {
    if (req.end <= req.start) return error.BadValue;
    var pl: Plan = .{ .arena = .init(gpa), .passes = &.{} };
    errdefer pl.arena.deinit();
    const a = pl.arena.allocator();
    const s = req.settings;
    const ext = s.mainExt();
    const base_spec: Spec = .{
        .start = req.start,
        .end = req.end,
        // a loop starts from silence (its own tail wraps in); otherwise what playback would
        // carry into the range (delays, reverbs, compressors)
        .render_from = if (s.loop) req.start else 0,
        .tail = if (s.loop) .{ .auto = loop_tail_s } else .none,
    };
    var passes: std.ArrayList(Pass) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    const nameOf = struct {
        fn f(aa: std.mem.Allocator, u: *std.StringHashMapUnmanaged(void), b: []const u8, tn: []const u8, e: []const u8) ![]const u8 {
            var n = try RO.fileName(aa, b, tn, e);
            var k: usize = 2;
            while (u.contains(n)) : (k += 1) {
                const t2 = try std.fmt.allocPrint(aa, "{s} {d}", .{ tn, k });
                n = try RO.fileName(aa, b, t2, e);
            }
            try u.put(aa, n, {});
            return n;
        }
    }.f;
    if (s.mode == .main) {
        var sp = base_spec;
        sp.mix = true;
        try passes.append(a, .{ .spec = sp, .outs = try a.dupe(PlanOut, &.{.{ .stream = 0, .name = try a.dupe(u8, main_name), .track = 0 }}) });
        pl.passes = passes.items;
        return pl;
    }
    // the tracks this render covers, in project order (Live: top to bottom)
    var stems: std.ArrayList(Stem) = .empty;
    var outs: std.ArrayList(PlanOut) = .empty;
    var solos: std.ArrayList(core.Id) = .empty;
    const want_main = s.mode == .all;
    if (want_main) try outs.append(a, .{ .stream = 0, .name = try nameOf(a, &used, base, "Main", ext), .track = 0 });
    for (p.tracks.items) |t| {
        if (t.role == .main) continue;
        if (s.mode == .selected and std.mem.indexOfScalar(core.Id, req.tracks, t.id) == null) continue;
        // with the returns and main effects, a track (not a return) renders soloed through them
        if (s.include_fx and t.role != .ret) {
            try solos.append(a, t.id);
            continue;
        }
        try stems.append(a, .{ .track = t.id, .point = .post_fader });
        try outs.append(a, .{ .stream = stems.items.len - 1 + @intFromBool(want_main), .name = try nameOf(a, &used, base, t.name.slice(), ext), .track = t.id });
    }
    if (outs.items.len > 0) {
        var sp = base_spec;
        sp.mix = want_main;
        sp.stems = stems.items;
        try passes.append(a, .{ .spec = sp, .outs = outs.items });
    }
    for (solos.items) |id| {
        const t = &p.tracks.items[p.trackIndex(id) orelse continue];
        var sp = base_spec;
        sp.mix = true;
        const o = try a.alloc(PlanOut, 1);
        o[0] = .{ .stream = 0, .name = try nameOf(a, &used, base, t.name.slice(), ext), .track = id };
        try passes.append(a, .{ .solo = id, .spec = sp, .outs = o });
    }
    if (passes.items.len == 0) return error.NothingToRender;
    pl.passes = passes.items;
    return pl;
}

/// A copy of `p` with only `track` soloed (a pass's project). Owned by the caller.
pub fn soloed(gpa: std.mem.Allocator, p: *const core.Project, track: core.Id) !core.Project {
    const c = try p.clone(gpa);
    for (c.tracks.items) |*t| t.solo = t.id == track;
    return c;
}

/// Render as Loop: what rang past the range end (the tail) is added back onto the start, as if
/// the loop had played before. Returns the range part of `ch`.
pub fn foldLoop(ch: [2][]f32, range_frames: usize) [2][]f32 {
    if (range_frames == 0) return .{ ch[0][0..0], ch[1][0..0] };
    for (ch) |c| {
        var i = range_frames;
        while (i < c.len) : (i += 1) c[(i - range_frames) % range_frames] += c[i];
    }
    return .{ ch[0][0..@min(range_frames, ch[0].len)], ch[1][0..@min(range_frames, ch[1].len)] };
}

fn depthFormat(d: RO.Depth) io_mod.wav.Format {
    return switch (d) {
        .b16 => .pcm16,
        .b24 => .pcm24,
        .f32 => .f32,
    };
}

/// Dither for an integer target: rectangular (±½ LSB), triangular (±1 LSB TPDF) or noise
/// shaped (TPDF with first-order error feedback: the requantisation noise moves up in
/// frequency). Shaped quantises here; the writer's rounding then leaves the values as they are.
pub fn dither(chs: []const []f32, d: RO.Depth, kind: RO.Dither, seed: u64) void {
    if (d == .f32 or kind == .none) return;
    const bits: u5 = if (d == .b16) 16 else 24;
    const scale: f32 = @floatFromInt(@as(u32, 1) << (bits - 1));
    const lsb = 1.0 / scale;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    for (chs) |c| {
        var e: f32 = 0;
        for (c) |*v| switch (kind) {
            .none => {},
            .rectangular => v.* += (rnd.float(f32) - 0.5) * lsb,
            .triangular => v.* += (rnd.float(f32) - rnd.float(f32)) * lsb,
            .shaped => {
                const y = v.* - e;
                const qv = std.math.clamp(@round((y + (rnd.float(f32) - rnd.float(f32)) * lsb) * scale), -scale, scale - 1) / scale;
                e = qv - y;
                v.* = qv;
            },
        };
    }
}

pub const FileReport = struct {
    frames: usize,
    channels: usize,
    sample_rate: u32,
    peak_db: f32,
    gain_db: f32,
};

/// One rendered stream (`ch` at `rate`) as file bytes in the dialog's format: sample rate,
/// mono, normalise (peak to 0 dBFS), dither, then WAV / AIFF / FLAC. Owned bytes.
pub fn encodeFile(gpa: std.mem.Allocator, ch_in: [2][]const f32, rate: f64, s: RO.Settings, seed: u64, rep: ?*FileReport) ![]u8 {
    const out_rate: u32 = if (s.sample_rate != 0) s.sample_rate else @intFromFloat(rate);
    var bufs: [2][]f32 = undefined;
    var n_ch: usize = 2;
    for (0..2) |c| bufs[c] = if (out_rate != @as(u32, @intFromFloat(rate))) try resample(gpa, ch_in[c], rate, @floatFromInt(out_rate)) else try gpa.dupe(f32, ch_in[c]);
    defer for (bufs) |b| gpa.free(b);
    if (s.mono) {
        for (bufs[0], bufs[1]) |*l, r| l.* = 0.5 * (l.* + r);
        n_ch = 1;
    }
    var peak: f32 = 0;
    for (bufs[0..n_ch]) |b| peak = @max(peak, dsp.meter.peak(b));
    var gain_db: f32 = 0;
    if (s.normalize and peak > 0) {
        const g = 1.0 / peak;
        gain_db = dsp.linToDb(g);
        for (bufs[0..n_ch]) |b| for (b) |*v| {
            v.* *= g;
        };
    }
    const depth = s.effectiveDepth();
    if (s.ditherOn()) dither(bufs[0..n_ch], depth, s.dither, seed);
    if (rep) |r| r.* = .{ .frames = bufs[0].len, .channels = n_ch, .sample_rate = out_rate, .peak_db = dsp.linToDb(peak), .gain_db = gain_db };
    const chs: []const []const f32 = if (n_ch == 1) &.{bufs[0]} else &.{ bufs[0], bufs[1] };
    const fmt = depthFormat(depth);
    return switch (s.file_type) {
        .wav => io_mod.wav.write(gpa, chs, out_rate, fmt),
        .aiff => io_mod.pcm_out.writeAiff(gpa, chs, out_rate, fmt),
        .flac => io_mod.pcm_out.writeFlac(gpa, chs, out_rate, fmt),
    };
}

/// Encode MP3: the same stream as an MP3 (io/mp3.zig, CBR at `s.mp3Kbps()`): sample rate (an
/// MP3 rate: 32 / 44.1 / 48 kHz, other render rates go to 44.1 or 48 in their family), mono,
/// normalise as for PCM, no dither (the encoder takes float). `title` goes into the ID3v2 tag.
pub fn encodeMp3(gpa: std.mem.Allocator, ch_in: [2][]const f32, rate: f64, s: RO.Settings, title: []const u8, rep: ?*FileReport) ![]u8 {
    const want: u32 = if (s.sample_rate != 0) s.sample_rate else @intFromFloat(rate);
    const out_rate = io_mod.mp3.rateFor(want);
    var bufs: [2][]f32 = undefined;
    const in_rate: u32 = @intFromFloat(rate);
    for (0..2) |c| bufs[c] = if (out_rate != in_rate) try resample(gpa, ch_in[c], rate, @floatFromInt(out_rate)) else try gpa.dupe(f32, ch_in[c]);
    defer for (bufs) |b| gpa.free(b);
    var n_ch: usize = 2;
    if (s.mono) {
        for (bufs[0], bufs[1]) |*l, r| l.* = 0.5 * (l.* + r);
        n_ch = 1;
    }
    var peak: f32 = 0;
    for (bufs[0..n_ch]) |b| peak = @max(peak, dsp.meter.peak(b));
    var gain_db: f32 = 0;
    if (s.normalize and peak > 0) {
        const g = 1.0 / peak;
        gain_db = dsp.linToDb(g);
        for (bufs[0..n_ch]) |b| for (b) |*v| {
            v.* *= g;
        };
    }
    if (rep) |r| r.* = .{ .frames = bufs[0].len, .channels = n_ch, .sample_rate = out_rate, .peak_db = dsp.linToDb(peak), .gain_db = gain_db };
    const chs: []const []const f32 = if (n_ch == 1) &.{bufs[0]} else &.{ bufs[0], bufs[1] };
    return io_mod.mp3.encode(gpa, chs, out_rate, .{ .kbps = s.mp3Kbps(), .title = title });
}

/// `Song Bass.wav` → `Song Bass.mp3` (the MP3 beside a PCM file).
pub fn mp3Name(a: std.mem.Allocator, name: []const u8) ![]u8 {
    const stem = name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len];
    return std.fmt.allocPrint(a, "{s}.mp3", .{stem});
}

/// "Create Analysis File": a small JSON next to the file (our own format, not Live's): length,
/// rate, peak, integrated loudness and a 256-column min/max overview for a quick waveform.
pub fn analysisJson(gpa: std.mem.Allocator, ch: [2][]const f32, rate: f64, file: []const u8) ![]u8 {
    const cols = 256;
    var mins: [cols]f32 = @splat(0);
    var maxs: [cols]f32 = @splat(0);
    const n = ch[0].len;
    if (n > 0) for (0..cols) |c| {
        const a = c * n / cols;
        const b = @max(a + 1, (c + 1) * n / cols);
        var lo: f32 = 0;
        var hi: f32 = 0;
        for (ch) |x| for (x[a..@min(b, n)]) |v| {
            lo = @min(lo, v);
            hi = @max(hi, v);
        };
        mins[c] = @round(lo * 1000) / 1000;
        maxs[c] = @round(hi * 1000) / 1000;
    };
    const lufs = lufsOf(ch, rate);
    return std.json.Stringify.valueAlloc(gpa, .{
        .file = file,
        .frames = n,
        .sample_rate = rate,
        .seconds = @as(f64, @floatFromInt(n)) / rate,
        .peak_db = finiteOr(dsp.linToDb(peakOf(ch))),
        .lufs = finiteOr(lufs),
        .overview_min = mins[0..],
        .overview_max = maxs[0..],
    }, .{});
}

fn finiteOr(x: f32) ?f32 {
    return if (std.math.isFinite(x)) x else null;
}

/// After a pass: stream `ch` (song-aligned, owned and mutable: the loop fold works in place)
/// becomes file bytes. Shared by the app's Long job and the tests.
pub fn finishStream(gpa: std.mem.Allocator, ch: [2][]f32, re: *const Render, s: RO.Settings, seed: u64, rep: ?*FileReport) ![]u8 {
    const c = if (s.loop) foldLoop(ch, re.range_frames) else ch;
    return encodeFile(gpa, .{ c[0], c[1] }, re.sampleRate(), s, seed, rep);
}

/// `finishStream` for Encode MP3. Call after `finishStream` on the same `ch` (the loop fold
/// has then already happened: `folded`), or alone.
pub fn finishStreamMp3(gpa: std.mem.Allocator, ch: [2][]f32, re: *const Render, s: RO.Settings, folded: bool, title: []const u8, rep: ?*FileReport) ![]u8 {
    const c = if (s.loop and !folded) foldLoop(ch, re.range_frames) else if (s.loop) [2][]f32{ ch[0][0..@min(re.range_frames, ch[0].len)], ch[1][0..@min(re.range_frames, ch[1].len)] } else ch;
    return encodeMp3(gpa, .{ c[0], c[1] }, re.sampleRate(), s, title, rep);
}
