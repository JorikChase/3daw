//! D71: 3DAW's native instruments (Sampler, Drum Rack, Specimen; docs/instruments.md) as CLAP
//! instrument plugins; clap-wrapper makes the VST3 and AU (`aumu`) from the same binary.
//!
//! * DSP: the engine's own `graph.fx.processInst` on an `FxBox` (dsp.inst Sampler / Drums /
//!   Specimen), so a plugin plays exactly what the 3DAW track plays.
//! * Notes: one CLAP note port (CLAP + MIDI dialects): note on/off/choke, note expressions
//!   (tuning, pressure, brightness, pan), raw MIDI incl. CC 64.
//! * Clock: the host's song position while it plays (whole samples, like the renderer), else a
//!   free-running sample counter, so the specimen LFO and round-robin seeds stay deterministic.
//! * D128 seeds: per-note randomness hashes (note tick, key, instance seed) like the engine
//!   (D125). The tick comes from the host transport; with none (or stopped), the sample counter
//!   stands in, so the sound is the same but not the engine's bits. The instance seed is random
//!   at creation and saved in the state (`Preset.seed`); a state carrying a 3DAW device's id
//!   renders bit-identically to that device.
//! * State = a `3daw-instrument` preset (io.inst_preset), the same JSON 3DAW saves as a user
//!   preset: params by name, zones, pads. Samples are referenced (absolute path or
//!   `factory:<name>`, generated), never embedded. A sample that cannot be read keeps its zone in
//!   the state; the plugin logs it through the host and shows it in the read-only
//!   "Missing Samples" param ("2 missing: kick.wav, snare.wav").
//! * Drum Rack multi-out: 16 extra stereo outputs ("Pad Out 1..16"); each of the first 16 pads
//!   has an Output param (Main or Pad Out n). 3DAW itself ignores the assignment (pads have sends).
//!
//! Threads: samples are decoded on the main thread into a `Data` (zones, pads, values) that is
//! handed to the audio thread through `next_data` and freed back on the main thread (`retired`,
//! `on_main_thread`). `process` never allocates or locks.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const engine = @import("engine");
const io = @import("io");
const audiofile = @import("audiofile");
const params = @import("params.zig");
const plugin = @import("plugin.zig");

const k = engine.plugins.clap_abi;
const T = engine.plugins.types;
const G = engine.graph;
const P = core.project;
const F = core.fx;
const ip = io.inst_preset;
const gpa = std.heap.c_allocator;

const Kind = params.Kind;
const chunk = plugin.chunk;
const slots = params.pad_slots;
const max_events = 512;

const EVENT_NOTE_CHOKE: u16 = 2;
const PORT_IS_MAIN: u32 = 1 << 0;
const RESCAN_VALUES: u32 = 1 << 0;
const RESCAN_TEXT: u32 = 1 << 1;
const LOG_WARNING: i32 = 2;

/// Parameter values of an instrument (the audio thread's working copy; the main thread rebuilds
/// one from the mirror).
pub const Vals = struct {
    dev: P.Device,
    pad_p: [slots][F.max_pad_params]f32 = @splat(F.padDefaults()),
    pad_out: [slots]u8 = @splat(0),
    missing: u32 = 0,

    pub fn get(v: *const Vals, d: params.Def) f64 {
        return switch (d.tag) {
            .pad => |pp| params.toClap(d, v.pad_p[pp.slot][pp.param]),
            .pad_out => |s| @floatFromInt(v.pad_out[s]),
            .missing => @floatFromInt(v.missing),
            else => params.get(d, &v.dev),
        };
    }
    pub fn set(v: *Vals, d: params.Def, x: f64) void {
        switch (d.tag) {
            .pad => |pp| v.pad_p[pp.slot][pp.param] = params.toReal(d, x),
            .pad_out => |s| v.pad_out[s] = @intFromFloat(std.math.clamp(@round(x), 0, params.pad_outs)),
            .missing => {},
            else => params.set(d, &v.dev, x),
        }
    }
};

/// What the audio thread plays from: decoded zones, pads, and the values that came with them.
const Data = struct {
    arena: std.heap.ArenaAllocator,
    zones: []dsp.inst.Zone,
    pads: []dsp.inst.Pad,
    vals: Vals,
    missing: []const []const u8,

    fn destroy(d: *Data) void {
        d.arena.deinit();
        gpa.destroy(d);
    }
};

pub fn Inst(comptime kind: Kind) type {
    const D = params.defs(kind);
    const Dr: [D.len]params.Def = D[0..D.len].*;
    const L = params.Lookup(kind);
    const M = plugin.meta(kind);
    const fxk = comptime kind.fx().?;
    const n_extra: u32 = if (kind == .drums) params.pad_outs else 0;

    return struct {
        const Self = @This();

        plugin: k.Plugin,
        host: *const k.Host,
        host_params: ?*const k.HostParams = null,
        host_log: ?*const k.HostLog = null,

        // ---- main thread
        mirror: [D.len]std.atomic.Value(u64),
        pre_arena: std.heap.ArenaAllocator,
        /// The preset's non-parameter data (zones, pad names/notes/choke, name); values live in
        /// `mirror`.
        pre: ip.Preset,
        /// The Data the audio thread has or gets at activate (main thread owns it while inactive).
        live: ?*Data = null,
        missing_text: [256]u8 = @splat(0),
        active: bool = false,
        fs: f64 = 48_000,

        // ---- audio thread
        vals: Vals,
        data: ?*Data = null,
        pool: G.fx.FxPool = .{},
        ref: ?G.fx.FxRef = null,
        steady: i64 = 0,
        byp_g: f32 = 1,
        /// D128: the seed of per-note randomness, kept in the state (`Preset.seed`), so a saved
        /// instance sounds the same when reloaded; a 3DAW device's id makes it match that device.
        seed: u64 = 0,
        evbuf: [max_events]T.NoteEvent = undefined,

        // ---- hand-over
        next_data: std.atomic.Value(?*Data) = .init(null),
        retired: std.atomic.Value(?*Data) = .init(null),

        pub const descriptor = k.PluginDescriptor{
            .clap_version = .{},
            .id = M.id,
            .name = M.name,
            .vendor = "3DAW",
            .url = "https://github.com/JorikChase/3daw",
            .manual_url = null,
            .support_url = null,
            .version = plugin.version,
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
            const s = gpa.create(Self) catch return null;
            s.* = .{
                .plugin = .{ .desc = &descriptor, .plugin_data = s, .init = pInit, .destroy = pDestroy, .activate = pActivate, .deactivate = pDeactivate, .start_processing = pStart, .stop_processing = pStop, .reset = pReset, .process = pProcess, .get_extension = pExt, .on_main_thread = pMain },
                .host = host,
                .mirror = undefined,
                .pre_arena = .init(gpa),
                .pre = .{ .kind = @tagName(kind.device()), .name = M.name },
                .vals = .{ .dev = params.defaultDevice(kind) },
            };
            s.seed = newSeed(@intFromPtr(s));
            // a new drum rack has 16 pads from C1 up, like 3DAW's
            if (kind == .drums) {
                const pads = s.pre_arena.allocator().alloc(ip.PadP, slots) catch return null;
                for (pads, 0..) |*pd, i| pd.* = .{ .index = @intCast(i), .note = @intCast(36 + i) };
                s.pre.pads = pads;
            }
            s.syncMirror(&s.vals);
            s.live = s.build(&s.vals) catch null;
            return &s.plugin;
        }

        fn syncMirror(s: *Self, v: *const Vals) void {
            for (&Dr, 0..) |*d, i| s.mirror[i].store(@bitCast(v.get(d.*)), .release);
        }

        /// Values as the main thread knows them.
        fn snapshot(s: *const Self) Vals {
            var v: Vals = .{ .dev = params.defaultDevice(kind) };
            for (&Dr, 0..) |*d, i| v.set(d.*, @bitCast(s.mirror[i].load(.acquire)));
            v.missing = @intFromFloat(@as(f64, @bitCast(s.mirror[L.find(params.id_missing) orelse 0].load(.acquire))));
            return v;
        }

        fn hostExt(s: *Self, comptime X: type, id: [*:0]const u8) ?*const X {
            const x = s.host.get_extension(s.host, id) orelse return null;
            return @ptrCast(@alignCast(x));
        }

        fn pInit(p: *const k.Plugin) callconv(.c) bool {
            const s = self(p);
            s.host_params = s.hostExt(k.HostParams, "clap.params");
            s.host_log = s.hostExt(k.HostLog, "clap.log");
            if (s.live) |d| s.report(d);
            return true;
        }

        fn pDestroy(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (s.active) pDeactivate(p);
            if (s.live) |d| d.destroy();
            s.pre_arena.deinit();
            gpa.destroy(s);
        }

        // ------------------------------------------------ building (main thread)

        /// Decode the preset's samples and resolve its pads into a `Data` with values `v`.
        fn build(s: *Self, v: *const Vals) !*Data {
            const d = try gpa.create(Data);
            errdefer gpa.destroy(d);
            d.* = .{ .arena = .init(gpa), .zones = &.{}, .pads = &.{}, .vals = v.*, .missing = &.{} };
            errdefer d.arena.deinit();
            const a = d.arena.allocator();
            var zones: std.ArrayList(dsp.inst.Zone) = .empty;
            var missing: std.ArrayList([]const u8) = .empty;
            // one decode per distinct sample
            var cache = std.StringHashMap(?[2][]const f32).init(a);
            var rates = std.StringHashMap(f64).init(a);
            for (s.pre.zones) |zp| {
                if (zones.items.len == dsp.inst.max_zones) break;
                const key = if (zp.sample.len > 0) zp.sample else zp.file;
                if (key.len == 0) continue;
                if (!cache.contains(key)) {
                    var rate: f64 = ip.fs_gen;
                    const ch: ?[2][]const f32 = blk: {
                        if (std.mem.startsWith(u8, zp.sample, "factory:")) {
                            const nm = zp.sample["factory:".len..];
                            const n = ip.genLength(nm);
                            if (n == 0) break :blk null;
                            const l = try a.alloc(f32, n);
                            const r = try a.alloc(f32, n);
                            if (!ip.genSample(nm, l, r)) break :blk null;
                            break :blk .{ l, r };
                        }
                        var dec = audiofile.decode(gpa, zp.file, null) catch break :blk null;
                        defer dec.deinit(gpa);
                        if (dec.frames() == 0) break :blk null;
                        rate = dec.sample_rate;
                        const l = try a.dupe(f32, dec.channels[0]);
                        const r = if (dec.channels.len > 1) try a.dupe(f32, dec.channels[1]) else l;
                        break :blk .{ l, r };
                    };
                    try cache.put(key, ch);
                    try rates.put(key, rate);
                    if (ch == null) try missing.append(a, try a.dupe(u8, if (zp.file.len > 0) zp.file else zp.sample));
                }
                const ch = cache.get(key).? orelse continue;
                const nf = @min(ch[0].len, ch[1].len);
                const end: usize = if (zp.end == 0) 0 else @intCast(@min(zp.end, nf));
                const loop = zp.loop and zp.loop_end > zp.loop_start and zp.loop_end <= nf;
                try zones.append(a, .{
                    .ch = ch,
                    .rate = rates.get(key).?,
                    .root = zp.root,
                    .lo_key = zp.lo_key,
                    .hi_key = zp.hi_key,
                    .lo_vel = zp.lo_vel,
                    .hi_vel = zp.hi_vel,
                    .rr = zp.rr,
                    .gain = dsp.dbToLin(zp.gain_db),
                    .tune = zp.tune,
                    .start = @intCast(@min(zp.start, nf - 1)),
                    .end = end,
                    .loop = loop,
                    .ls = if (loop) @intCast(zp.loop_start) else 0,
                    .le = if (loop) @intCast(zp.loop_end) else 0,
                    .xf = if (loop) @intCast(@min(zp.xfade, zp.loop_end - zp.loop_start, zp.loop_start)) else 0,
                    .pad = if (kind == .drums) (zp.pad orelse P.no_pad) else P.no_pad,
                });
            }
            var pads: std.ArrayList(dsp.inst.Pad) = .empty;
            if (kind == .drums) for (s.pre.pads) |pp| {
                if (pads.items.len == dsp.inst.max_pads) break;
                var pr: [F.max_pad_params]f32 = F.padDefaults();
                if (pp.index < slots) {
                    pr = v.pad_p[pp.index];
                } else for (F.pad_specs, 0..) |sp, i| {
                    pr[i] = F.clampReal(sp, ip.valueOf(pp.params, sp.name) orelse sp.def);
                }
                try pads.append(a, .{ .index = pp.index, .note = pp.note, .choke = pp.choke, .mute = pp.mute, .solo = pp.solo, .p = pr });
            };
            d.zones = zones.items;
            d.pads = pads.items;
            d.missing = missing.items;
            d.vals.missing = @intCast(missing.items.len);
            return d;
        }

        /// Missing samples → the read-only param's text and value, and the host's log.
        fn report(s: *Self, d: *const Data) void {
            var w: std.Io.Writer = .fixed(&s.missing_text);
            if (d.missing.len == 0) {
                w.writeAll("None") catch {};
            } else {
                w.print("{d} missing:", .{d.missing.len}) catch {};
                for (d.missing, 0..) |m, i| w.print("{s} {s}", .{ if (i > 0) "," else "", std.fs.path.basename(m) }) catch break;
            }
            s.missing_text[@min(w.end, s.missing_text.len - 1)] = 0;
            if (L.find(params.id_missing)) |mi| s.mirror[mi].store(@bitCast(@as(f64, @floatFromInt(d.missing.len))), .release);
            if (s.host_log) |hl| for (d.missing) |m| {
                var b: [1200]u8 = undefined;
                const msg = std.fmt.bufPrintZ(&b, "{s}: sample not found: {s}. The zone is kept in the plug-in state; restore the file at that path (or relink it in 3DAW) and reload the preset.", .{ M.name, m }) catch continue;
                hl.log(s.host, LOG_WARNING, msg.ptr);
            };
        }

        // ------------------------------------------------ activation

        fn pActivate(p: *const k.Plugin, sr: f64, _: u32, _: u32) callconv(.c) bool {
            const s = self(p);
            s.fs = sr;
            if (s.live == null) s.live = s.build(&s.vals) catch return false;
            const box = s.pool.get(gpa, 1, 1, kind.device(), sr) catch return false;
            box.seed = s.seed;
            s.ref = .{ .box = box, .kind = fxk, .bypass = false, .params = s.vals.dev.fx };
            s.data = s.live;
            s.vals = s.live.?.vals;
            s.byp_g = if (s.vals.dev.bypass) 0 else 1;
            s.steady = 0;
            s.active = true;
            return true;
        }

        fn pDeactivate(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (!s.active) return;
            // the audio side is stopped: settle every hand-over into `live`
            if (s.next_data.swap(null, .acq_rel)) |n| {
                if (s.data) |d| if (d != n) d.destroy();
                s.data = n;
            }
            if (s.retired.swap(null, .acq_rel)) |r| r.destroy();
            if (s.data) |d| d.vals = s.vals; // keep automation done while active
            s.live = s.data;
            s.data = null;
            s.ref = null;
            s.pool.deinit(gpa);
            s.pool = .{};
            s.active = false;
        }

        fn pStart(_: *const k.Plugin) callconv(.c) bool {
            return true;
        }
        fn pStop(_: *const k.Plugin) callconv(.c) void {}
        fn pReset(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (s.ref) |r| switch (r.box.st) {
                .smp => |z| z.reset(),
                .drm => |z| z.reset(),
                .spc => |z| z.reset(),
                else => {},
            };
        }

        fn pMain(p: *const k.Plugin) callconv(.c) void {
            const s = self(p);
            if (s.retired.swap(null, .acq_rel)) |r| r.destroy();
        }

        // ------------------------------------------------ audio thread

        fn setParam(s: *Self, id: u32, v: f64) void {
            const i = L.find(id) orelse return;
            const d = Dr[i];
            if (d.tag == .missing) return;
            s.vals.set(d, v);
            s.mirror[i].store(@bitCast(s.vals.get(d)), .release);
            // pad params also go straight into the playing pads
            if (d.tag == .pad) if (s.data) |dd| {
                for (dd.pads) |*pd| if (pd.index == d.tag.pad.slot) {
                    pd.p[d.tag.pad.param] = s.vals.pad_p[d.tag.pad.slot][d.tag.pad.param];
                };
            };
        }

        fn takeData(s: *Self) void {
            // one retired Data at a time: wait until the main thread has freed the previous one
            if (s.retired.load(.acquire) != null) return;
            const n = s.next_data.swap(null, .acq_rel) orelse return;
            const old = s.data;
            s.data = n;
            s.vals = n.vals;
            if (old) |o| {
                s.retired.store(o, .release);
                s.host.request_callback(s.host);
            }
        }

        fn noteOf(h: *const k.EventHeader, offset: u32) ?T.NoteEvent {
            if (h.space_id != 0) return null;
            switch (h.type) {
                k.EVENT_NOTE_ON, k.EVENT_NOTE_OFF, EVENT_NOTE_CHOKE => {
                    const e: *const k.EventNote = @ptrCast(@alignCast(h));
                    if (e.key < 0 or e.key > 127) return null;
                    return .{ .offset = offset, .kind = if (h.type == k.EVENT_NOTE_ON) .on else .off, .key = @intCast(e.key), .channel = @intCast(std.math.clamp(e.channel, 0, 15)), .note_id = e.note_id, .value = @floatCast(e.velocity) };
                },
                k.EVENT_NOTE_EXPRESSION => {
                    const e: *const k.EventNoteExpression = @ptrCast(@alignCast(h));
                    return .{ .offset = offset, .kind = .expr, .key = @intCast(std.math.clamp(e.key, 0, 127)), .channel = @intCast(std.math.clamp(e.channel, 0, 15)), .expr = @intCast(std.math.clamp(e.expression_id, 0, 255)), .note_id = e.note_id, .value = @floatCast(e.value) };
                },
                k.EVENT_MIDI => {
                    const e: *const k.EventMidi = @ptrCast(@alignCast(h));
                    return .{ .offset = offset, .kind = .midi, .channel = e.data[0], .key = e.data[1], .expr = e.data[2] };
                },
                else => return null,
            }
        }

        fn pProcess(p: *const k.Plugin, pr: *const k.Process) callconv(.c) k.ProcessStatus {
            const s = self(p);
            s.takeData();
            const n: usize = pr.frames_count;
            if (pr.audio_outputs_count == 0 or pr.audio_outputs == null) return plugin.PROCESS_CONTINUE;
            const obs: [*]k.AudioBuffer = @ptrCast(pr.audio_outputs.?);
            const outs = obs[0].data32 orelse return plugin.PROCESS_CONTINUE;
            const ol = outs[0][0..n];
            const or_ = (if (obs[0].channel_count > 1) outs[1] else outs[0])[0..n];
            // drum rack multi-out: extra stereo ports, cleared, filled by the pads routed there
            var extra: [params.pad_outs][2][]f32 = undefined;
            var n_ex: usize = 0;
            if (kind == .drums) {
                var pi: usize = 1;
                while (pi < pr.audio_outputs_count and n_ex < extra.len) : (pi += 1) {
                    const b = obs[pi].data32 orelse break;
                    extra[n_ex] = .{ b[0][0..n], (if (obs[pi].channel_count > 1) b[1] else b[0])[0..n] };
                    @memset(extra[n_ex][0], 0);
                    @memset(extra[n_ex][1], 0);
                    n_ex += 1;
                }
            }
            const ref = &(s.ref orelse return plugin.PROCESS_CONTINUE);
            const dd = s.data orelse return plugin.PROCESS_CONTINUE;
            ref.inst = .{ .zones = dd.zones, .pads = dd.pads, .sends = false };
            ref.box.seed = @atomicLoad(u64, &s.seed, .monotonic);
            if (kind == .drums) if (ref.box.st == .drm) {
                const z = ref.box.st.drm;
                @memset(&z.out_of, 0);
                for (s.vals.pad_out, 0..) |o, slot| z.out_of[slot] = @intCast(@min(o, n_ex));
            };
            const clock = plugin.Clock.of(pr.transport);
            const song: ?i64 = if (clock.playing and pr.transport != null) @intFromFloat(@round(clock.beats * 60.0 / clock.bpm * s.fs)) else null;

            const evs = pr.in_events;
            const n_ev = evs.size(evs);
            var ei: u32 = 0;
            var pos: usize = 0;
            while (pos < n) {
                // param events at this chunk's start
                var ne: usize = 0;
                var end = @min(n, pos + chunk);
                while (ei < n_ev) {
                    const h = evs.get(evs, ei) orelse {
                        ei += 1;
                        continue;
                    };
                    if (h.time >= end) break;
                    if (h.type == k.EVENT_PARAM_VALUE and h.space_id == 0) {
                        if (h.time > pos) {
                            end = h.time; // split here; applied when the next chunk starts
                            break;
                        }
                        const e: *const k.EventParamValue = @ptrCast(@alignCast(h));
                        s.setParam(e.param_id, e.value);
                    } else if (noteOf(h, h.time -| @as(u32, @intCast(pos)))) |ev| if (ne < s.evbuf.len) {
                        s.evbuf[ne] = ev;
                        ne += 1;
                    };
                    ei += 1;
                }
                const x0: i64 = (song orelse s.steady) + @as(i64, @intCast(pos));
                if (kind == .drums and n_ex > 0 and ref.box.st == .drm) {
                    var sl: [params.pad_outs][2][]f32 = undefined;
                    for (extra[0..n_ex], sl[0..n_ex]) |e, *o| o.* = .{ e[0][pos..end], e[1][pos..end] };
                    ref.box.st.drm.outs = sl[0..n_ex];
                    G.fx.processInst(ref, &s.vals.dev.fx, s.evbuf[0..ne], x0, if (song != null) clock.bpm else 0, ol[pos..end], or_[pos..end], null, false);
                    ref.box.st.drm.outs = null;
                } else G.fx.processInst(ref, &s.vals.dev.fx, s.evbuf[0..ne], x0, if (song != null) clock.bpm else 0, ol[pos..end], or_[pos..end], null, false);
                // bypass: an instrument goes quiet (ramped)
                const target: f32 = if (s.vals.dev.bypass) 0 else 1;
                if (s.byp_g != 1 or target != 1) {
                    const step: f32 = 1.0 / @as(f32, @floatFromInt(G.gain_ramp));
                    for (pos..end) |i| {
                        if (s.byp_g != target) s.byp_g = if (target > s.byp_g) @min(target, s.byp_g + step) else @max(target, s.byp_g - step);
                        ol[i] *= s.byp_g;
                        or_[i] *= s.byp_g;
                        for (extra[0..n_ex]) |e| {
                            e[0][i] *= s.byp_g;
                            e[1][i] *= s.byp_g;
                        }
                    }
                }
                pos = end;
            }
            while (ei < n_ev) : (ei += 1) if (evs.get(evs, ei)) |h| if (h.type == k.EVENT_PARAM_VALUE and h.space_id == 0) {
                const e: *const k.EventParamValue = @ptrCast(@alignCast(h));
                s.setParam(e.param_id, e.value);
            };
            s.steady += @intCast(n);
            return plugin.PROCESS_CONTINUE;
        }

        // ------------------------------------------------ extensions

        fn pExt(_: *const k.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
            const sid = std.mem.span(id);
            if (std.mem.eql(u8, sid, k.EXT_PARAMS)) return &ext_params;
            if (std.mem.eql(u8, sid, k.EXT_STATE)) return &ext_state;
            if (std.mem.eql(u8, sid, k.EXT_AUDIO_PORTS)) return &ext_ports;
            if (std.mem.eql(u8, sid, k.EXT_NOTE_PORTS)) return &ext_notes;
            return null;
        }

        const ext_notes = k.PluginNotePorts{ .count = npCount, .get = npGet };
        fn npCount(_: *const k.Plugin, is_input: bool) callconv(.c) u32 {
            return if (is_input) 1 else 0;
        }
        fn npGet(_: *const k.Plugin, index: u32, is_input: bool, info: *k.NotePortInfo) callconv(.c) bool {
            if (!is_input or index != 0) return false;
            info.* = .{ .id = 0, .supported_dialects = k.NOTE_DIALECT_CLAP | k.NOTE_DIALECT_MIDI, .preferred_dialect = k.NOTE_DIALECT_CLAP, .name = @splat(0) };
            @memcpy(info.name[0..5], "Notes");
            return true;
        }

        const ext_ports = k.PluginAudioPorts{ .count = portCount, .get = portGet };
        fn portCount(_: *const k.Plugin, is_input: bool) callconv(.c) u32 {
            return if (is_input) 0 else 1 + n_extra;
        }
        fn portGet(_: *const k.Plugin, index: u32, is_input: bool, info: *k.AudioPortInfo) callconv(.c) bool {
            if (is_input or index >= 1 + n_extra) return false;
            info.* = .{ .id = index, .name = @splat(0), .flags = if (index == 0) PORT_IS_MAIN else 0, .channel_count = 2, .port_type = "stereo", .in_place_pair = 0xffff_ffff };
            var b: [32]u8 = undefined;
            const nm = if (index == 0) "Main" else std.fmt.bufPrint(&b, "Pad Out {d}", .{index}) catch "Out";
            @memcpy(info.name[0..nm.len], nm);
            return true;
        }

        const ext_params = k.PluginParams{ .count = pCount, .get_info = pInfo, .get_value = pValue, .value_to_text = pToText, .text_to_value = pFromText, .flush = pFlush };
        fn pCount(_: *const k.Plugin) callconv(.c) u32 {
            return D.len;
        }
        fn pInfo(_: *const k.Plugin, index: u32, info: *k.ParamInfo) callconv(.c) bool {
            if (index >= D.len) return false;
            const d = Dr[index];
            const def: Vals = .{ .dev = params.defaultDevice(kind) };
            info.* = .{ .id = d.id, .flags = d.flags(), .cookie = null, .name = @splat(0), .module = @splat(0), .min_value = d.min(), .max_value = d.max(), .default_value = def.get(d) };
            @memcpy(info.name[0..@min(d.name.len, k.NAME_SIZE - 1)], d.name[0..@min(d.name.len, k.NAME_SIZE - 1)]);
            @memcpy(info.module[0..d.module.len], d.module);
            return true;
        }
        fn pValue(p: *const k.Plugin, id: u32, out: *f64) callconv(.c) bool {
            const i = L.find(id) orelse return false;
            out.* = @bitCast(self(p).mirror[i].load(.acquire));
            return true;
        }
        fn pToText(p: *const k.Plugin, id: u32, v: f64, out: [*]u8, cap: u32) callconv(.c) bool {
            const i = L.find(id) orelse return false;
            if (cap == 0) return false;
            const s = self(p);
            var buf: [128]u8 = undefined;
            const t = if (Dr[i].tag == .missing) std.mem.sliceTo(&s.missing_text, 0) else params.text(Dr[i], &s.vals.dev, v, &buf);
            const nn = @min(t.len, cap - 1);
            @memcpy(out[0..nn], t[0..nn]);
            out[nn] = 0;
            return true;
        }
        fn pFromText(_: *const k.Plugin, id: u32, text: [*:0]const u8, out: *f64) callconv(.c) bool {
            const i = L.find(id) orelse return false;
            if (Dr[i].tag == .missing) return false;
            out.* = params.parse(Dr[i], std.mem.span(text)) orelse return false;
            return true;
        }
        fn pFlush(p: *const k.Plugin, in: *const k.InputEvents, _: *const k.OutputEvents) callconv(.c) void {
            const s = self(p);
            const n = in.size(in);
            for (0..n) |i| if (in.get(in, @intCast(i))) |h| if (h.type == k.EVENT_PARAM_VALUE and h.space_id == 0) {
                const e: *const k.EventParamValue = @ptrCast(@alignCast(h));
                s.setParam(e.param_id, e.value);
            };
        }

        // ------------------------------------------------ state = a 3daw-instrument preset

        /// The current state as a preset (main thread).
        pub fn presetOf(s: *const Self, a: std.mem.Allocator) !ip.Preset {
            const v = s.snapshot();
            var pv: std.ArrayList(ip.Pv) = .empty;
            for (F.specs(fxk), 0..) |sp, i| try pv.append(a, .{ .name = sp.name, .value = v.dev.fx[i] });
            // the host's bypass (VST3 requires it to persist); 3DAW's preset loader ignores names
            // it has no param for
            if (v.dev.bypass) try pv.append(a, .{ .name = "Bypass", .value = 1 });
            var pads: std.ArrayList(ip.PadP) = .empty;
            var outs: std.ArrayList(ip.OutP) = .empty;
            for (s.pre.pads) |pp| {
                var q = pp;
                if (pp.index < slots) {
                    var l: std.ArrayList(ip.Pv) = .empty;
                    for (F.pad_specs, 0..) |sp, i| if (v.pad_p[pp.index][i] != sp.def) try l.append(a, .{ .name = sp.name, .value = v.pad_p[pp.index][i] });
                    q.params = l.items;
                    if (v.pad_out[pp.index] != 0) try outs.append(a, .{ .index = pp.index, .out = v.pad_out[pp.index] });
                }
                try pads.append(a, q);
            }
            var pre = s.pre;
            pre.seed = s.seed;
            pre.params = pv.items;
            pre.pads = pads.items;
            pre.outputs = outs.items;
            if (pre.category.len == 0) pre.category = "User";
            return pre;
        }

        const ext_state = k.PluginState{ .save = sSave, .load = sLoad };
        fn sSave(p: *const k.Plugin, os: *const k.OStream) callconv(.c) bool {
            const s = self(p);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const text = ip.stringify(arena.allocator(), s.presetOf(arena.allocator()) catch return false) catch return false;
            var off: usize = 0;
            while (off < text.len) {
                const w = os.write(os, text[off..].ptr, text.len - off);
                if (w <= 0) return false;
                off += @intCast(w);
            }
            return true;
        }
        fn sLoad(p: *const k.Plugin, is: *const k.IStream) callconv(.c) bool {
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
            return self(p).loadText(buf.items);
        }

        /// Load a `3daw-instrument` preset (main thread). False for another kind or bad JSON.
        pub fn loadText(s: *Self, text: []const u8) bool {
            var arena = std.heap.ArenaAllocator.init(gpa);
            const pr = ip.parse(arena.allocator(), text) catch {
                arena.deinit();
                return false;
            };
            if (!std.mem.eql(u8, pr.kind, @tagName(kind.device()))) {
                arena.deinit();
                return false;
            }
            // values: every param from the preset or its default (as 3DAW's presetLoad does)
            var v: Vals = .{ .dev = params.defaultDevice(kind) };
            for (F.specs(fxk), 0..) |sp, i| v.dev.fx[i] = F.clampReal(sp, ip.valueOf(pr.params, sp.name) orelse sp.def);
            v.dev.bypass = (ip.valueOf(pr.params, "Bypass") orelse 0) >= 0.5;
            for (pr.pads) |pp| if (pp.index < slots) {
                for (F.pad_specs, 0..) |sp, i| v.pad_p[pp.index][i] = F.clampReal(sp, ip.valueOf(pp.params, sp.name) orelse sp.def);
            };
            for (pr.outputs) |o| if (o.index < slots) {
                v.pad_out[o.index] = @min(o.out, params.pad_outs);
            };
            var pre = pr;
            // a state with a seed plays with it (a 3DAW preset has none: this instance keeps its own)
            if (pr.seed) |sd| @atomicStore(u64, &s.seed, sd, .monotonic);
            if (kind == .drums and pre.pads.len == 0) pre.pads = s.pre.pads; // keep the default kit layout
            const old_arena = s.pre_arena;
            const old_pre = s.pre;
            s.pre_arena = arena;
            s.pre = pre;
            const d = s.build(&v) catch {
                s.pre_arena = old_arena;
                s.pre = old_pre;
                arena.deinit();
                return false;
            };
            var oa = old_arena;
            if (kind == .drums and pr.pads.len == 0) {
                // the default pads still live in the old arena: copy them over
                s.pre.pads = s.pre_arena.allocator().dupe(ip.PadP, old_pre.pads) catch &.{};
            }
            oa.deinit();
            s.syncMirror(&d.vals);
            s.report(d);
            if (!s.active) {
                if (s.live) |l| l.destroy();
                s.live = d;
            } else {
                if (s.next_data.swap(d, .acq_rel)) |stale| stale.destroy(); // never taken
            }
            if (s.host_params) |hp| hp.rescan(s.host, RESCAN_VALUES | RESCAN_TEXT);
            return true;
        }
    };
}

/// A fresh instance's seed: random where the system has a source, else from the address.
fn newSeed(addr: usize) u64 {
    var v: u64 = addr;
    if (comptime @import("builtin").os.tag.isDarwin()) {
        const R = struct {
            extern "c" fn arc4random_buf(buf: *anyopaque, n: usize) void;
        };
        R.arc4random_buf(&v, @sizeOf(u64));
    }
    return v | 1;
}
