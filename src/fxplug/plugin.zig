//! D71: a 3DAW device as a CLAP plugin. clap-wrapper turns the same binary into VST3 + AUv2
//! (src/fxplug/CMakeLists.txt), so Live / Logic / FL load our devices with our DSP.
//!
//! `Fx(kind)` is one plugin instance. The DSP is the engine's own code, so the plugin sounds
//! like the device in 3DAW:
//!   * compressor, delay, saturator, limiter, multiband, tune, reverb and the D79 analysis
//!     devices: `engine.graph.fx` (an `FxBox` + `fx.process`, as `Renderer.runFx` calls it);
//!   * EQ: `engine.graph.eq2.EqBox.run` with the renderer's glide/crossfade lengths;
//!   * shaper: `dsp.shaper.Shaper.processAtSample` for the device's first module and each
//!     hosted module, clocked by the host's transport (song position, tempo, meter).
//! Like the renderer, work happens in chunks of at most 32 samples (`automation.grid`), and
//! parameter events apply at chunk starts.
//!
//! Threads (CLAP rules): `dev` is the audio thread's working copy of the device. The main thread
//! sees parameter values through `mirror` (atomics, CLAP values), keeps the non-parameter fields
//! (shape curves, hosted modules, EQ analyzer settings) in `extra`, and hands a loaded state to
//! the audio thread through `load_buf` + `load_ready` (no locks, no allocation in `process`).
//! EQ linear phase: kernels are designed on the main thread (`on_main_thread`) and swapped in
//! through `next_kern`; the old one comes back through `retired` and is freed on the main thread.
//!
//! State = the device as a `3daw-device` JSON preset (io.project_file.deviceToJson), byte for
//! byte what a 3DAW project stores for that device, so presets move both ways.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const engine = @import("engine");
const io = @import("io");
const k = engine.plugins.clap_abi;
const params = @import("params.zig");

const P = core.project;
const G = engine.graph;
const gpa = std.heap.c_allocator;

pub const Kind = params.Kind;
pub const chunk = 32;
pub const max_modules = io.project_file.max_preset_modules;

// ---------------------------------------------------------------- descriptors

pub const Meta = struct { id: [:0]const u8, name: [:0]const u8, au_subtype: *const [4]u8, features: []const ?[*:0]const u8, description: [:0]const u8 };

pub fn meta(comptime kind: Kind) Meta {
    const fx_ = "audio-effect";
    return switch (kind) {
        .eq => .{ .id = "org.3daw.eq", .name = "3DAW EQ", .au_subtype = "tEQ2", .features = &.{ fx_, "equalizer", "filter", "stereo" }, .description = "24-band dynamic EQ, zero / natural / linear phase" },
        .shaper => .{ .id = "org.3daw.shaper", .name = "3DAW Shaper", .au_subtype = "tShp", .features = &.{ fx_, "filter", "stereo" }, .description = "Tempo-synced shape modules (volume, pan, filter, time, width, drive, crush, liquid, pitch, noise)" },
        .compressor => .{ .id = "org.3daw.compressor", .name = "3DAW Compressor", .au_subtype = "tCmp", .features = &.{ fx_, "compressor", "stereo" }, .description = "Compressor with lookahead and sidechain" },
        .delay => .{ .id = "org.3daw.delay", .name = "3DAW Delay", .au_subtype = "tDly", .features = &.{ fx_, "delay", "stereo" }, .description = "Tempo-synced stereo / ping-pong delay" },
        .saturator => .{ .id = "org.3daw.saturator", .name = "3DAW Saturator", .au_subtype = "tSat", .features = &.{ fx_, "distortion", "stereo" }, .description = "Oversampled saturation" },
        .limiter => .{ .id = "org.3daw.limiter", .name = "3DAW Limiter", .au_subtype = "tLim", .features = &.{ fx_, "limiter", "stereo" }, .description = "Lookahead limiter" },
        .multiband => .{ .id = "org.3daw.multiband", .name = "3DAW Multiband", .au_subtype = "tMbc", .features = &.{ fx_, "compressor", "multi-effects", "stereo" }, .description = "3-band compressor" },
        .tune => .{ .id = "org.3daw.tune", .name = "3DAW Tune", .au_subtype = "tTun", .features = &.{ fx_, "pitch-correction", "mono" }, .description = "Hard-tune pitch correction" },
        .reverb => .{ .id = "org.3daw.reverb", .name = "3DAW Reverb", .au_subtype = "tRvb", .features = &.{ fx_, "reverb", "stereo" }, .description = "Algorithmic reverb with decay-rate EQ" },
        .scope => .{ .id = "org.3daw.scope", .name = "3DAW Scope", .au_subtype = "tScp", .features = &.{ fx_, "analyzer", "stereo" }, .description = "Vectorscope (audio passes through)" },
        .correlation => .{ .id = "org.3daw.correlation", .name = "3DAW Correlation", .au_subtype = "tCor", .features = &.{ fx_, "analyzer", "stereo" }, .description = "Phase correlation meter (audio passes through)" },
        .spectrum => .{ .id = "org.3daw.spectrum", .name = "3DAW Spectrum", .au_subtype = "tSpc", .features = &.{ fx_, "analyzer", "stereo" }, .description = "Spectrum + spectrogram (audio passes through)" },
        .loudness => .{ .id = "org.3daw.loudness", .name = "3DAW Loudness", .au_subtype = "tLuf", .features = &.{ fx_, "analyzer", "stereo" }, .description = "EBU R128 loudness meter (audio passes through)" },
        .sampler => .{ .id = "org.3daw.sampler", .name = "3DAW Sampler", .au_subtype = "tSmp", .features = &.{ "instrument", "sampler", "stereo" }, .description = "Multisample sampler: key/velocity zones, round robin, loops, filter, three envelopes" },
        .drums => .{ .id = "org.3daw.drums", .name = "3DAW Drum Rack", .au_subtype = "tDrm", .features = &.{ "instrument", "drum-machine", "sampler", "stereo" }, .description = "Drum rack: pads with choke groups, per-pad filter/drive/crush, 16 extra outputs" },
        .specimen => .{ .id = "org.3daw.specimen", .name = "3DAW Specimen", .au_subtype = "tSpm", .features = &.{ "instrument", "synthesizer", "stereo" }, .description = "Specimen synth: a seeded genome grown, morphed and mutated" },
        .width => .{ .id = "org.3daw.width", .name = "3DAW Width", .au_subtype = "tWid", .features = &.{ fx_, "analyzer", "stereo" }, .description = "Stereo width meter (audio passes through)" },
    };
}

pub const version = "0.1.0";

fn hasKey(comptime kind: Kind) bool {
    return kind == .compressor or kind == .eq;
}

// ---------------------------------------------------------------- CLAP bits not in clap_abi

pub const PROCESS_CONTINUE: k.ProcessStatus = 1;
pub const PROCESS_TAIL: k.ProcessStatus = 3;
const EVENT_TRANSPORT: u16 = 9;
const PORT_IS_MAIN: u32 = 1 << 0;
const RESCAN_VALUES: u32 = 1 << 0;
const RESCAN_TEXT: u32 = 1 << 1;

pub const Transport = extern struct {
    header: k.EventHeader,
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
pub const T_HAS_TEMPO: u32 = 1 << 0;
pub const T_HAS_BEATS: u32 = 1 << 1;
pub const T_HAS_TSIG: u32 = 1 << 3;
pub const T_PLAYING: u32 = 1 << 4;
pub const beattime: f64 = 2147483648.0;

/// The host-facing time info for one block.
pub const Clock = struct {
    bpm: f64 = 120,
    bpb: u8 = 4,
    playing: bool = false,
    /// Song position of the block start in beats (quarter notes).
    beats: f64 = 0,

    pub fn of(t: ?*const anyopaque) Clock {
        const tr: *const Transport = @ptrCast(@alignCast(t orelse return .{}));
        var c: Clock = .{};
        if (tr.flags & T_HAS_TEMPO != 0 and tr.tempo > 1) c.bpm = tr.tempo;
        if (tr.flags & T_HAS_TSIG != 0 and tr.tsig_num > 0) c.bpb = @intCast(@min(tr.tsig_num, 255));
        if (tr.flags & T_HAS_BEATS != 0) c.beats = @as(f64, @floatFromInt(tr.song_pos_beats)) / beattime;
        c.playing = tr.flags & T_PLAYING != 0;
        return c;
    }
};

// ---------------------------------------------------------------- the plugin

pub fn Fx(comptime kind: Kind) type {
    const D = params.defs(kind);
    // runtime-indexable copy (the EQ has 340+ params: no inline loops over the table)
    const Dr: [D.len]params.Def = D[0..D.len].*;
    const L = params.Lookup(kind);
    const M = meta(kind);
    const fxk = kind.fx();

    return struct {
        const Self = @This();

        plugin: k.Plugin,
        host: *const k.Host,
        host_params: ?*const k.HostParams = null,
        host_latency: ?*const k.HostLatency = null,

        // ---- main thread
        mirror: [D.len]std.atomic.Value(u64),
        extra: P.Device,
        modules: [max_modules]P.Lane = undefined,
        n_modules: usize = 0,
        active: bool = false,
        fs: f64 = 48_000,
        max_frames: u32 = 4096,
        latency: u32 = 0,

        // ---- audio thread
        dev: P.Device,
        amods: [max_modules]P.Lane = undefined,
        n_amods: usize = 0,
        processing: bool = false,
        st: State = .none,
        /// Bypass: dry signal delayed by `latency`, crossfaded with the wet path (the wet path keeps
        /// running so its state stays continuous).
        dry: [2][]f32 = .{ &.{}, &.{} },
        dry_pos: usize = 0,
        byp_g: f32 = 1,
        wet_buf: [2][chunk]f32 = undefined,
        eq_dirty: bool = true,
        auto_gain_db: f32 = 0,

        // ---- hand-over
        load_buf: P.Device = undefined,
        load_mods: [max_modules]P.Lane = undefined,
        load_n: usize = 0,
        load_ready: std.atomic.Value(bool) = .init(false),
        restart_asked: std.atomic.Value(bool) = .init(false),
        kern_dirty: std.atomic.Value(bool) = .init(false),
        next_kern: std.atomic.Value(?*G.eq2.Kernel) = .init(null),
        retired: std.atomic.Value(?*G.eq2.Kernel) = .init(null),

        const State = union(enum) {
            none,
            fx: struct { pool: G.fx.FxPool, ref: G.fx.FxRef },
            eq: struct { box: *G.eq2.EqBox, set: G.eq2.Settings, ramp: u32 },
            shaper: struct { sh: [1 + max_modules]dsp.shaper.Shaper, n: usize },
        };

        pub const descriptor = k.PluginDescriptor{
            .clap_version = .{},
            .id = M.id,
            .name = M.name,
            .vendor = "3DAW",
            .url = "https://github.com/JorikChase/3daw",
            .manual_url = null,
            .support_url = null,
            .version = version,
            .description = M.description,
            .features = @ptrCast(&features),
        };
        const features: [M.features.len + 1:null]?[*:0]const u8 = blk: {
            var f: [M.features.len + 1:null]?[*:0]const u8 = undefined;
            for (M.features, 0..) |x, i| f[i] = x;
            f[M.features.len] = null;
            break :blk f;
        };

        fn self(p: *const k.Plugin) *Self {
            return @ptrCast(@alignCast(p.plugin_data.?));
        }

        pub fn create(host: *const k.Host) ?*const k.Plugin {
            if (kind == .tune) dsp.fft.ensure();
            const s = gpa.create(Self) catch return null;
            const d0 = params.defaultDevice(kind);
            s.* = .{
                .plugin = .{
                    .desc = &descriptor,
                    .plugin_data = s,
                    .init = pInit,
                    .destroy = pDestroy,
                    .activate = pActivate,
                    .deactivate = pDeactivate,
                    .start_processing = pStart,
                    .stop_processing = pStop,
                    .reset = pReset,
                    .process = pProcess,
                    .get_extension = pExt,
                    .on_main_thread = pMain,
                },
                .host = host,
                .mirror = undefined,
                .extra = d0,
                .dev = d0,
            };
            s.syncMirror();
            return &s.plugin;
        }

        fn syncMirror(s: *Self) void {
            for (&Dr, 0..) |*d, i| s.mirror[i].store(@bitCast(params.get(d.*, &s.extra)), .release);
        }

        /// The device as the main thread knows it: `extra` with every param from the mirror.
        pub fn snapshot(s: *const Self) P.Device {
            var d = s.extra;
            for (&Dr, 0..) |*def, i| params.set(def.*, &d, @bitCast(s.mirror[i].load(.acquire)));
            return d;
        }

        fn hostExt(s: *Self, comptime T: type, id: [*:0]const u8) ?*const T {
            const x = s.host.get_extension(s.host, id) orelse return null;
            return @ptrCast(@alignCast(x));
        }

        fn pInit(p: *const k.Plugin) callconv(.c) bool {
            const s = self(p);
            s.host_params = s.hostExt(k.HostParams, "clap.params");
            s.host_latency = s.hostExt(k.HostLatency, "clap.latency");
            return true;
        }

        fn pDestroy(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (s.active) pDeactivate(p);
            gpa.destroy(s);
        }

        // ------------------------------------------------ activation (main thread)

        pub fn latencyFor(d: *const P.Device, fs: f64, kern: ?*const G.eq2.Kernel) u32 {
            if (fxk) |fk| return G.fx.latencyOf(fk, &d.fx, fs);
            if (kind == .eq) return G.eq2.EqBox.latencyOf(&d.eq_cfg, false, kern);
            return 0;
        }

        fn pActivate(p: *const k.Plugin, sr: f64, _: u32, max_frames: u32) callconv(.c) bool {
            const s = self(p);
            s.fs = sr;
            s.max_frames = max_frames;
            // the audio side starts from what the main thread knows
            s.dev = s.snapshot();
            s.n_amods = s.n_modules;
            @memcpy(s.amods[0..s.n_modules], s.modules[0..s.n_modules]);
            s.load_ready.store(false, .release);
            var kern: ?*G.eq2.Kernel = null;
            s.st = switch (kind) {
                .eq => blk: {
                    const box = G.eq2.EqBox.create(gpa, 1, sr) catch return false;
                    if (s.dev.eq_cfg.phase == .linear) {
                        const kk = box.kernelFor(gpa, &s.dev.eq, &s.dev.eq_cfg) catch {
                            box.in_pool = false;
                            box.refs = 1;
                            box.unref(gpa);
                            return false;
                        };
                        kk.refs += 1; // the audio side's ref
                        kern = kk;
                    }
                    const ramp: u32 = @max(chunk, @as(u32, @intFromFloat(@round(0.02 * sr / chunk))) * chunk);
                    break :blk .{ .eq = .{ .box = box, .set = .{ .bypass = false, .cfg = s.dev.eq_cfg, .kernel = kern }, .ramp = ramp } };
                },
                .shaper => blk: {
                    var o: State = .{ .shaper = .{ .sh = undefined, .n = 0 } };
                    const sh = &o.shaper;
                    const shapes = [_]*const P.Shape{&s.dev.shape} ++ [_]*const P.Shape{undefined} ** max_modules;
                    var all = shapes;
                    for (s.amods[0..s.n_amods], 1..) |*l, i| all[i] = &l.shape;
                    for (all[0 .. 1 + s.n_amods]) |shp| {
                        sh.sh[sh.n] = dsp.shaper.Shaper.prepare(gpa, sr, ringSeconds(shp)) catch {
                            for (sh.sh[0..sh.n]) |*x| x.deinit(gpa);
                            return false;
                        };
                        sh.n += 1;
                    }
                    break :blk o;
                },
                else => blk: {
                    var pool: G.fx.FxPool = .{};
                    const box = pool.get(gpa, 1, 1, kind.device(), sr) catch return false;
                    break :blk .{ .fx = .{ .pool = pool, .ref = .{ .box = box, .kind = fxk.?, .bypass = false, .params = s.dev.fx } } };
                },
            };
            s.latency = latencyFor(&s.dev, sr, kern);
            // dry ring for bypass: latency + one chunk
            const n = s.latency + chunk + 1;
            for (&s.dry) |*c| {
                c.* = gpa.alloc(f32, n) catch return false;
                @memset(c.*, 0);
            }
            s.dry_pos = 0;
            s.byp_g = if (s.dev.bypass) 0 else 1;
            s.eq_dirty = true;
            s.active = true;
            return true;
        }

        fn pDeactivate(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (!s.active) return;
            switch (s.st) {
                .eq => |*e| {
                    if (s.next_kern.swap(null, .acq_rel)) |x| G.eq2.unrefKernel(x, gpa);
                    if (s.retired.swap(null, .acq_rel)) |x| G.eq2.unrefKernel(x, gpa);
                    if (e.set.kernel) |x| G.eq2.unrefKernel(@constCast(x), gpa);
                    e.box.in_pool = false;
                    e.box.refs = 1;
                    e.box.unref(gpa);
                },
                .shaper => |*sh| for (sh.sh[0..sh.n]) |*x| x.deinit(gpa),
                .fx => |*f| f.pool.deinit(gpa),
                .none => {},
            }
            s.st = .none;
            for (&s.dry) |*c| {
                gpa.free(c.*);
                c.* = &.{};
            }
            s.active = false;
        }

        /// Time-remap modules need one cycle of history (as graph.ringSeconds), sized for 40 BPM so
        /// host tempo changes never outgrow it.
        fn ringSeconds(shape: *const P.Shape) f64 {
            if (shape.target != .time) return 0;
            const q = dsp.shaper.rateQuarters(shape.rate, 4) orelse return @min(64, 1.0 / shape.free_hz + 0.1);
            return @min(64, std.math.ceilPowerOfTwoAssert(u64, @intFromFloat(@ceil(q * 60.0 / 40.0 + 0.1))));
        }

        fn pStart(p: *const k.Plugin) callconv(.c) bool {
            self(p).processing = true;
            return true;
        }
        fn pStop(p: *const k.Plugin) callconv(.c) void {
            self(p).processing = false;
        }
        fn pReset(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            for (&s.dry) |c| @memset(c, 0);
            switch (s.st) {
                .shaper => |*sh| for (sh.sh[0..sh.n]) |*x| x.reset(),
                else => {},
            }
        }

        // ------------------------------------------------ audio thread

        fn applyEvent(s: *Self, h: *const k.EventHeader) void {
            if (h.space_id != 0) return;
            switch (h.type) {
                k.EVENT_PARAM_VALUE => {
                    const ev: *const k.EventParamValue = @ptrCast(@alignCast(h));
                    s.setParam(ev.param_id, ev.value);
                },
                else => {},
            }
        }

        fn setParam(s: *Self, id: u32, v: f64) void {
            const i = L.find(id) orelse return;
            const d = Dr[i];
            params.set(d, &s.dev, v);
            s.mirror[i].store(@bitCast(params.get(d, &s.dev)), .release);
            if (kind == .eq and (d.tag == .eq or d.tag == .cfg)) s.eq_dirty = true;
            if (d.restart and s.active) s.askRestart();
        }

        fn askRestart(s: *Self) void {
            if (!s.restart_asked.swap(true, .acq_rel)) s.host.request_restart(s.host);
        }

        fn takeLoad(s: *Self) void {
            if (!s.load_ready.load(.acquire)) return;
            const old_lat = latencyFor(&s.dev, s.fs, null);
            s.dev = s.load_buf;
            s.n_amods = @min(s.load_n, s.n_amods); // shapers were allocated at activate
            @memcpy(s.amods[0..s.n_amods], s.load_mods[0..s.n_amods]);
            s.eq_dirty = true;
            s.load_ready.store(false, .release);
            if (latencyFor(&s.dev, s.fs, null) != old_lat or s.load_n != s.n_amods) s.askRestart();
            if (kind == .eq and s.dev.eq_cfg.phase == .linear) s.wantKernel();
        }

        fn wantKernel(s: *Self) void {
            if (!s.kern_dirty.swap(true, .acq_rel)) s.host.request_callback(s.host);
        }

        fn pProcess(p: *const k.Plugin, pr: *const k.Process) callconv(.c) k.ProcessStatus {
            const s = self(p);
            s.takeLoad();
            const n: usize = pr.frames_count;
            if (pr.audio_outputs_count == 0 or pr.audio_outputs == null) return PROCESS_CONTINUE;
            const ob = pr.audio_outputs.?.*;
            const inb: [*]const k.AudioBuffer = @ptrCast(pr.audio_inputs orelse pr.audio_outputs.?);
            const outs = ob.data32 orelse return PROCESS_CONTINUE;
            const ol = outs[0][0..n];
            const or_ = (if (ob.channel_count > 1) outs[1] else outs[0])[0..n];
            // input → output (in place when the host shares buffers)
            if (pr.audio_inputs_count > 0 and pr.audio_inputs != null) {
                const ib = inb[0];
                if (ib.data32) |ins| {
                    const il = ins[0][0..n];
                    const ir = (if (ib.channel_count > 1) ins[1] else ins[0])[0..n];
                    if (il.ptr != ol.ptr) @memcpy(ol, il);
                    if (ir.ptr != or_.ptr) @memcpy(or_, ir);
                }
            } else {
                @memset(ol, 0);
                @memset(or_, 0);
            }
            // sidechain key (second input port), when the plugin's key is on
            var key: ?[2][]const f32 = null;
            if (hasKey(kind) and s.dev.sidechain != P.none and pr.audio_inputs_count > 1) {
                const kb = inb[1];
                if (kb.data32) |ks| if (kb.channel_count > 0) {
                    key = .{ ks[0][0..n], (if (kb.channel_count > 1) ks[1] else ks[0])[0..n] };
                };
            }
            const clock = Clock.of(pr.transport);

            // kernel hand-over (EQ linear phase)
            if (kind == .eq) if (s.next_kern.swap(null, .acq_rel)) |nk| {
                const old = s.st.eq.set.kernel;
                s.st.eq.set.kernel = nk;
                if (old) |o| {
                    s.retired.store(@constCast(o), .release);
                    s.host.request_callback(s.host);
                }
            };

            const evs = pr.in_events;
            const n_ev = evs.size(evs);
            var ei: u32 = 0;
            var pos: usize = 0;
            while (pos < n) {
                while (ei < n_ev) : (ei += 1) {
                    const h = evs.get(evs, ei) orelse continue;
                    if (h.time > pos) break;
                    s.applyEvent(h);
                }
                var end = @min(n, pos + chunk);
                if (ei < n_ev) if (evs.get(evs, ei)) |h| {
                    if (h.time > pos and h.time < end) end = h.time;
                };
                const kc: ?[2][]const f32 = if (key) |kk| .{ kk[0][pos..end], kk[1][pos..end] } else null;
                s.runChunk(ol[pos..end], or_[pos..end], kc, clock, pos);
                pos = end;
            }
            // events stamped at or after the last frame
            while (ei < n_ev) : (ei += 1) if (evs.get(evs, ei)) |h| s.applyEvent(h);
            return PROCESS_CONTINUE;
        }

        /// One chunk: wet = device DSP (always runs), out = mix of wet and the latency-aligned dry.
        fn runChunk(s: *Self, l: []f32, r: []f32, key: ?[2][]const f32, clock: Clock, pos: usize) void {
            const n = l.len;
            const wl = s.wet_buf[0][0..n];
            const wr = s.wet_buf[1][0..n];
            @memcpy(wl, l);
            @memcpy(wr, r);
            switch (s.st) {
                .fx => |*f| {
                    f.ref.params = s.dev.fx;
                    G.fx.process(&f.ref, &s.dev.fx, clock.bpm, clock.bpb, wl, wr, key);
                },
                .eq => |*e| {
                    if (s.eq_dirty) {
                        s.eq_dirty = false;
                        e.set.cfg = s.dev.eq_cfg;
                        s.auto_gain_db = 0;
                        if (s.dev.eq_cfg.auto_gain) {
                            var ds: [P.eq_bands]dsp.eq.Band = undefined;
                            for (s.dev.eq, &ds) |x, *y| y.* = dsp.eq.fromCoreScaled(x, s.dev.eq_cfg.gain_scale);
                            s.auto_gain_db = @floatCast(dsp.eq.autoGainDb(&ds));
                        }
                        e.set.auto_gain_db = s.auto_gain_db;
                        if (s.dev.eq_cfg.phase == .linear) s.wantKernel();
                    }
                    var dyn_key = false;
                    for (s.dev.eq) |b| dyn_key = dyn_key or (b.on and !b.bypass and b.dyn and b.dyn_ext);
                    e.box.run(1, &e.set, &s.dev.eq, wl, wr, if (dyn_key) key else null, e.ramp, chunk, G.gain_ramp);
                },
                .shaper => |*sh| if (clock.playing) {
                    // whole song samples, like the engine's renderer (the beat time is fixed point)
                    const x0 = @round(clock.beats * 60.0 / clock.bpm * s.fs) + @as(f64, @floatFromInt(pos));
                    if (s.dev.shape_on) runShape(&sh.sh[0], &s.dev.shape, clock, x0, wl, wr);
                    for (s.amods[0..@min(s.n_amods, sh.n - 1)], sh.sh[1..sh.n][0..@min(s.n_amods, sh.n - 1)]) |*m, *x|
                        if (m.on) runShape(x, &m.shape, clock, x0, wl, wr);
                },
                .none => {},
            }
            // bypass crossfade against the dry path delayed by the reported latency
            const ring = s.dry[0].len;
            const target: f32 = if (s.dev.bypass) 0 else 1;
            const step: f32 = 1.0 / @as(f32, @floatFromInt(G.gain_ramp));
            for (0..n) |i| {
                const wp = s.dry_pos;
                const rp = (wp + ring - s.latency) % ring;
                s.dry[0][wp] = l[i];
                s.dry[1][wp] = r[i];
                const dl = s.dry[0][rp];
                const dr = s.dry[1][rp];
                s.dry_pos = (wp + 1) % ring;
                if (s.byp_g != target) s.byp_g = if (target > s.byp_g) @min(target, s.byp_g + step) else @max(target, s.byp_g - step);
                const g = s.byp_g;
                l[i] = wl[i] * g + dl * (1 - g);
                r[i] = wr[i] * g + dr * (1 - g);
            }
        }

        fn runShape(sh: *dsp.shaper.Shaper, shape: *const P.Shape, clock: Clock, x0: f64, l: []f32, r: []f32) void {
            sh.beats_per_bar = clock.bpb;
            sh.setShape(shape);
            sh.processAtSample(x0, clock.bpm, l, r);
        }

        // ------------------------------------------------ main thread: callbacks

        fn pMain(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (kind != .eq) return;
            if (s.retired.swap(null, .acq_rel)) |x| G.eq2.unrefKernel(x, gpa);
            if (!s.active or !s.kern_dirty.swap(false, .acq_rel)) return;
            const d = s.snapshot();
            if (d.eq_cfg.phase != .linear) return;
            const e = &s.st.eq;
            // same tap count as at activate (quality changes restart the plugin)
            if (d.eq_cfg.lin_quality != e.set.cfg.lin_quality) return;
            const kk = e.box.kernelFor(gpa, &d.eq, &d.eq_cfg) catch return;
            kk.refs += 1;
            if (s.next_kern.swap(kk, .acq_rel)) |stale| G.eq2.unrefKernel(stale, gpa);
        }

        // ------------------------------------------------ extensions

        fn pExt(_: *const k.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
            const sid = std.mem.span(id);
            if (std.mem.eql(u8, sid, k.EXT_PARAMS)) return &ext_params;
            if (std.mem.eql(u8, sid, k.EXT_STATE)) return &ext_state;
            if (std.mem.eql(u8, sid, k.EXT_LATENCY)) return &ext_latency;
            if (std.mem.eql(u8, sid, k.EXT_TAIL)) return &ext_tail;
            if (std.mem.eql(u8, sid, k.EXT_AUDIO_PORTS)) return &ext_ports;
            return null;
        }

        const ext_latency = k.PluginLatency{ .get = latGet };
        fn latGet(p: *const k.Plugin) callconv(.c) u32 {
            return self(p).latency;
        }

        const ext_tail = k.PluginTail{ .get = tailGet };
        fn tailGet(p: *const k.Plugin) callconv(.c) u32 {
            const s = self(p);
            const secs: f64 = switch (kind) {
                .reverb => 3 * @as(f64, s.dev.fx[core.fx.reverb.space]) * @max(1, s.dev.fx[core.fx.reverb.decay_rate]),
                .delay => if (s.dev.fx[core.fx.delay.feedback] >= 1) return std.math.maxInt(u32) else 10,
                else => 0,
            };
            return @intFromFloat(@min(60, secs) * s.fs + @as(f64, @floatFromInt(s.latency)));
        }

        const ext_ports = k.PluginAudioPorts{ .count = portCount, .get = portGet };
        fn portCount(_: *const k.Plugin, is_input: bool) callconv(.c) u32 {
            return if (is_input and hasKey(kind)) 2 else 1;
        }
        fn portGet(_: *const k.Plugin, index: u32, is_input: bool, info: *k.AudioPortInfo) callconv(.c) bool {
            if (index >= portCount(undefined, is_input)) return false;
            info.* = .{
                .id = index,
                .name = @splat(0),
                .flags = if (index == 0) PORT_IS_MAIN else 0,
                .channel_count = 2,
                .port_type = "stereo",
                .in_place_pair = if (index == 0) 0 else 0xffff_ffff,
            };
            const nm: []const u8 = if (index == 0) (if (is_input) "Input" else "Output") else "Sidechain";
            @memcpy(info.name[0..nm.len], nm);
            return true;
        }

        const ext_params = k.PluginParams{ .count = pCount, .get_info = pInfo, .get_value = pValue, .value_to_text = pToText, .text_to_value = pFromText, .flush = pFlush };
        fn pCount(_: *const k.Plugin) callconv(.c) u32 {
            return D.len;
        }
        fn pInfo(p: *const k.Plugin, index: u32, info: *k.ParamInfo) callconv(.c) bool {
            if (index >= D.len) return false;
            const s = self(p);
            const d = Dr[index];
            {
                info.* = .{ .id = d.id, .flags = d.flags(), .cookie = null, .name = @splat(0), .module = @splat(0), .min_value = d.min(), .max_value = d.max(), .default_value = params.get(d, &params.defaultDevice(kind)) };
                var name: []const u8 = d.name;
                // shaper module slots carry the first module's param names
                if (d.tag == .shape and d.tag.shape >= 2) {
                    const ss = P.moduleSpecs(s.extra.shape.target);
                    if (d.tag.shape - 2 < ss.len) name = ss[d.tag.shape - 2].name;
                }
                @memcpy(info.name[0..@min(name.len, k.NAME_SIZE - 1)], name[0..@min(name.len, k.NAME_SIZE - 1)]);
                @memcpy(info.module[0..d.module.len], d.module);
                return true;
            }
        }
        fn pValue(p: *const k.Plugin, id: u32, out: *f64) callconv(.c) bool {
            const i = L.find(id) orelse return false;
            out.* = @bitCast(self(p).mirror[i].load(.acquire));
            return true;
        }
        fn pToText(p: *const k.Plugin, id: u32, v: f64, out: [*]u8, cap: u32) callconv(.c) bool {
            const i = L.find(id) orelse return false;
            if (cap == 0) return false;
            var buf: [128]u8 = undefined;
            const t = params.text(Dr[i], &self(p).extra, v, &buf);
            const nn = @min(t.len, cap - 1);
            @memcpy(out[0..nn], t[0..nn]);
            out[nn] = 0;
            return true;
        }
        fn pFromText(_: *const k.Plugin, id: u32, text: [*:0]const u8, out: *f64) callconv(.c) bool {
            const i = L.find(id) orelse return false;
            out.* = params.parse(Dr[i], std.mem.span(text)) orelse return false;
            return true;
        }
        fn pFlush(p: *const k.Plugin, in: *const k.InputEvents, _: *const k.OutputEvents) callconv(.c) void {
            const s = self(p);
            const n = in.size(in);
            for (0..n) |i| if (in.get(in, @intCast(i))) |h| s.applyEvent(h);
        }

        const ext_state = k.PluginState{ .save = sSave, .load = sLoad };
        fn sSave(p: *const k.Plugin, os: *const k.OStream) callconv(.c) bool {
            const s = self(p);
            const d = s.snapshot();
            const text = io.project_file.deviceToJson(gpa, &d, s.modules[0..s.n_modules]) catch return false;
            defer gpa.free(text);
            var off: usize = 0;
            while (off < text.len) {
                const w = os.write(os, text[off..].ptr, text.len - off);
                if (w <= 0) return false;
                off += @intCast(w);
            }
            return true;
        }
        fn sLoad(p: *const k.Plugin, is: *const k.IStream) callconv(.c) bool {
            const s = self(p);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(gpa);
            var tmp: [4096]u8 = undefined;
            while (true) {
                const r = is.read(is, &tmp, tmp.len);
                if (r < 0) return false;
                if (r == 0) break;
                buf.appendSlice(gpa, tmp[0..@intCast(r)]) catch return false;
                if (buf.items.len > 1 << 22) return false;
            }
            return s.loadText(buf.items);
        }

        /// Load a `3daw-device` preset (main thread). False for another kind or bad JSON.
        pub fn loadText(s: *Self, text: []const u8) bool {
            const pre = io.project_file.deviceFromJson(gpa, text) catch return false;
            if (pre.device.kind != kind.device()) return false;
            var d = pre.device;
            d.id = 1;
            s.extra = d;
            s.n_modules = 0;
            for (pre.modules[0..pre.n_modules]) |m| {
                s.modules[s.n_modules] = m;
                s.n_modules += 1;
            }
            s.syncMirror();
            if (!s.active) {
                s.dev = d;
                s.n_amods = s.n_modules;
                @memcpy(s.amods[0..s.n_modules], s.modules[0..s.n_modules]);
            } else {
                // wait for the audio thread to take the previous load (bounded)
                var tries: usize = 0;
                while (s.load_ready.load(.acquire) and tries < 200) : (tries += 1) std.Thread.yield() catch {};
                s.load_buf = d;
                s.load_n = s.n_modules;
                @memcpy(s.load_mods[0..s.n_modules], s.modules[0..s.n_modules]);
                s.load_ready.store(true, .release);
                if (!s.processing) {
                    // a deactivated-but-not-processing plugin takes it at its next process call;
                    // latency or module count changes need a restart either way
                    if (latencyFor(&d, s.fs, null) != s.latency) s.askRestart();
                }
            }
            if (s.host_params) |hp| hp.rescan(s.host, RESCAN_VALUES | RESCAN_TEXT);
            return true;
        }
    };
}

// ---------------------------------------------------------------- entry (one plugin per binary)

pub fn Entry(comptime kind: Kind) type {
    const X = if (kind.isInstrument()) @import("instplug.zig").Inst(kind) else Fx(kind);
    return struct {
        pub const entry = k.PluginEntry{
            .clap_version = .{},
            .init = eInit,
            .deinit = eDeinit,
            .get_factory = eFactory,
        };
        fn eInit(_: [*:0]const u8) callconv(.c) bool {
            return true;
        }
        fn eDeinit() callconv(.c) void {}
        fn eFactory(id: [*:0]const u8) callconv(.c) ?*const anyopaque {
            if (std.mem.eql(u8, std.mem.span(id), k.PLUGIN_FACTORY_ID)) return &factory;
            return null;
        }
        const factory = k.PluginFactory{ .get_plugin_count = fCount, .get_plugin_descriptor = fDesc, .create_plugin = fCreate };
        fn fCount(_: *const k.PluginFactory) callconv(.c) u32 {
            return 1;
        }
        fn fDesc(_: *const k.PluginFactory, i: u32) callconv(.c) ?*const k.PluginDescriptor {
            return if (i == 0) &X.descriptor else null;
        }
        fn fCreate(_: *const k.PluginFactory, host: *const k.Host, id: [*:0]const u8) callconv(.c) ?*const k.Plugin {
            if (!std.mem.eql(u8, std.mem.span(id), meta(kind).id)) return null;
            return X.create(host);
        }
    };
}
