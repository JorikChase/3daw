//! EQ v2 in the engine (D61, docs/eq2.md). One `EqBox` per EQ device id, pooled like `FxBox`:
//! all DSP state lives on the heap, allocated on the control thread, processed on the audio
//! thread. A box survives graph swaps, so filter memory, glides and dynamics carry on.
//!
//! Per chunk (`run`):
//!  1. phase mode: zero latency = `dsp.eq.Eq` (matched IIR); natural = `dsp.eq.Oversampled`;
//!     linear = `dsp.eq.lin.Conv` (static bands, kernel designed at compile) followed by an IIR
//!     with only the dynamic bands. A mode change restarts the box (latency changes anyway).
//!  2. band edits never jump: continuous edits glide (log f/q, linear dB) over `ramp` samples,
//!     re-designing every `sub` samples; structural edits (on, bypass, kind, slope, placement,
//!     dynamic on/off) crossfade from the previous filter. All counted in samples since the
//!     edit, so offline == realtime for any block size.
//!  3. solo (listen) replaces the output with the band-filtered input; output gain, pan and auto
//!     gain ramp per sample.
//!  4. the analyzer rings get the pre and post signal while somebody watches.
//! The UI reads `dynDb`, `peakTake` and the rings; it writes `solo`.
const std = @import("std");
const fastm = @import("dsp").fastm;
const core = @import("core");
const dsp = @import("dsp");

const P = core.project;
const E = dsp.eq;
const nb = P.eq_bands;
const Ring = dsp.analyzer.Ring;

pub const Kernel = E.lin.Kernel;

pub fn unrefKernel(k: *Kernel, gpa: std.mem.Allocator) void {
    k.refs -= 1;
    if (k.refs == 0) k.deinit(gpa);
}

const Engine = union(enum) {
    zl: E.Eq,
    nat: E.Oversampled,

    fn init(phase: P.EqPhase, fs: f64) Engine {
        return switch (phase) {
            .natural => .{ .nat = .init(fs) },
            else => .{ .zl = .init(fs) },
        };
    }
    fn eq(e: *Engine) *E.Eq {
        return switch (e.*) {
            .zl => |*x| x,
            .nat => |*x| &x.inner,
        };
    }
    fn process(e: *Engine, l: []f32, r: []f32, key: ?[2][]const f32) void {
        switch (e.*) {
            .zl => |*x| x.process(l, r, key),
            .nat => |*x| x.process(l, r, key),
        }
    }
};

/// DSP band for a project band in this mode (linear: only dynamic bands run as IIR).
fn dspBand(b: P.EqBand, scale: f32, phase: P.EqPhase) E.Band {
    var o = E.fromCoreScaled(b, scale);
    if (phase == .linear and !o.dyn.on) o.enabled = false;
    return o;
}

/// True when going from `a` to `b` can glide (same filter structure).
pub fn continuous(a: P.EqBand, b: P.EqBand) bool {
    if (!a.on and !b.on) return true;
    if (a.on != b.on or a.bypass != b.bypass or a.kind != b.kind or a.place != b.place or a.dyn != b.dyn or a.dyn_ext != b.dyn_ext) return false;
    return !P.eqIsCut(a.kind) or a.slope_db == b.slope_db;
}

pub fn lerpBand(a: P.EqBand, b: P.EqBand, t: f32) P.EqBand {
    var o = b;
    o.freq_hz = a.freq_hz * fastm.pow(f32, b.freq_hz / a.freq_hz, t);
    o.q = a.q * fastm.pow(f32, b.q / a.q, t);
    o.gain_db = a.gain_db + (b.gain_db - a.gain_db) * t;
    return o;
}

/// What the graph hands the box each chunk.
pub const Settings = struct {
    bypass: bool,
    cfg: P.EqConfig,
    kernel: ?*const Kernel = null,
    auto_gain_db: f32 = 0,
};

pub const EqBox = struct {
    id: core.Id,
    fs: f64,
    // ---- audio-thread state
    phase: P.EqPhase = .zero_latency,
    started: bool = false,
    /// The renderer that last ran this box: another renderer (an offline render sharing the
    /// graph) starts it from rest, like a fresh device.
    rid: usize = 0,
    scale: f32 = 1,
    target: [nb]P.EqBand = @splat(.{}),
    cur: [nb]P.EqBand = @splat(.{}),
    from: [nb]P.EqBand = @splat(.{}),
    glide_pos: u32 = 0,
    glide_on: bool = false,
    eng: Engine,
    old: Engine,
    xf_pos: u32 = 0,
    xf_left: u32 = 0,
    conv: ?*E.lin.Conv = null,
    wet: f32 = 1,
    wet_tgt: f32 = 1,
    wet_step: f32 = 0,
    wet_left: u32 = 0,
    out_cur: [2]f32 = .{ 1, 1 },
    out_tgt: [2]f32 = .{ 1, 1 },
    out_step: [2]f32 = .{ 0, 0 },
    out_left: u32 = 0,
    solo_f: E.Solo = .{},
    solo_band: u32 = 0,
    solo_sig: u64 = 0,
    /// This chunk's bands when automated / modulated (written by `refreshOverrides`).
    ovr: [nb]P.EqBand = @splat(.{}),
    dry: [2][4096]f32 = undefined,
    alt: [2][4096]f32 = undefined,
    // ---- shared with the UI / MCP
    /// Band solo: band index + 1, 0 = off (UI writes, audio reads).
    solo: std.atomic.Value(u32) = .init(0),
    /// Current dynamic gain change per band (dB, f32 bits).
    dyn_db: [nb]std.atomic.Value(u32) = @splat(.init(0)),
    /// Current dynamic detector level per band (dBFS, f32 bits).
    dyn_env_db: [nb]std.atomic.Value(u32) = @splat(.init(@bitCast(@as(f32, -120)))),
    /// Output peak since the UI last took it (f32 bits), per channel.
    peak: [2]std.atomic.Value(u32) = @splat(.init(0)),
    pre: *Ring,
    post: *Ring,
    /// Another track's output for the collision view (written by the renderer).
    other: *Ring,
    // ---- control thread
    kern: ?*Kernel = null,
    kern_hash: u64 = 0,
    kern_gen: u64 = 0,
    conv_n: usize = 0,
    refs: u32 = 0,
    in_pool: bool = true,
    used: u64 = 0,

    pub fn create(gpa: std.mem.Allocator, id: core.Id, fs: f64) !*EqBox {
        const b = try gpa.create(EqBox);
        errdefer gpa.destroy(b);
        const rings = try gpa.alloc(Ring, 3);
        for (rings) |*r| r.* = .{};
        b.* = .{ .id = id, .fs = fs, .eng = .init(.zero_latency, fs), .old = .init(.zero_latency, fs), .pre = &rings[0], .post = &rings[1], .other = &rings[2] };
        return b;
    }

    fn free(b: *EqBox, gpa: std.mem.Allocator) void {
        if (b.conv) |c| c.deinit(gpa);
        if (b.kern) |k| unrefKernel(k, gpa);
        const rings: [*]Ring = @ptrCast(b.pre);
        const sl: []Ring = rings[0..3];
        gpa.free(sl);
        gpa.destroy(b);
    }

    pub fn unref(b: *EqBox, gpa: std.mem.Allocator) void {
        b.refs -= 1;
        if (b.refs == 0 and !b.in_pool) b.free(gpa);
    }

    // ---- control thread

    /// Linear phase: the kernel for these bands (designed once per distinct setting, then
    /// shared by graphs; the caller takes a ref). Allocates the convolver on first use.
    pub fn kernelFor(b: *EqBox, gpa: std.mem.Allocator, bands: *const [nb]P.EqBand, cfg: *const P.EqConfig) !*Kernel {
        const n = E.lin.taps(@enumFromInt(@intFromEnum(cfg.lin_quality)), b.fs);
        var h = std.hash.Wyhash.init(n);
        h.update(std.mem.asBytes(bands));
        h.update(std.mem.asBytes(&cfg.gain_scale));
        const key = h.final();
        if (b.kern) |k| if (b.kern_hash == key) return k;
        var ds: [nb]E.Band = undefined;
        for (bands, &ds) |x, *d| d.* = E.fromCoreScaled(x, cfg.gain_scale);
        b.kern_gen += 1;
        const k = try E.lin.Kernel.design(gpa, &ds, b.fs, n, (b.id << 20) ^ b.kern_gen);
        k.refs = 1; // the box's own ref
        if (b.kern) |old| unrefKernel(old, gpa);
        b.kern = k;
        b.kern_hash = key;
        if (b.conv_n != n) {
            // the audio thread only touches `conv` while a graph with a kernel of this size is
            // live; a new size gets a new box (see `EqPool.get`)
            std.debug.assert(b.conv == null);
            b.conv = try E.lin.Conv.init(gpa, n);
            b.conv_n = n;
        }
        return k;
    }

    // ---- any thread

    pub fn dynDb(b: *const EqBox, i: usize) f32 {
        return @bitCast(b.dyn_db[i].load(.monotonic));
    }

    pub fn dynEnvDb(b: *const EqBox, i: usize) f32 {
        return @bitCast(b.dyn_env_db[i].load(.monotonic));
    }

    /// Output peak (linear) since the last call, per channel.
    pub fn peakTake(b: *EqBox) [2]f32 {
        return .{ @bitCast(b.peak[0].swap(0, .monotonic)), @bitCast(b.peak[1].swap(0, .monotonic)) };
    }

    // ---- audio thread

    fn restart(b: *EqBox, phase: P.EqPhase, bands: *const [nb]P.EqBand, scale: f32) void {
        b.phase = phase;
        b.scale = scale;
        b.eng = .init(phase, b.fs);
        b.old = .init(phase, b.fs);
        b.target = bands.*;
        b.cur = bands.*;
        b.glide_on = false;
        b.xf_left = 0;
        const e = b.eng.eq();
        for (bands, 0..) |x, i| e.setBand(i, dspBand(x, scale, phase));
        if (b.conv) |c| c.reset();
        b.started = true;
    }

    /// One chunk (≤ 4096 samples) in place. `bands` = the graph's bands or this chunk's overrides;
    /// `key` = the external key, aligned. `ramp`/`sub` = glide length and step (samples).
    pub fn run(b: *EqBox, rid: usize, s: *const Settings, bands: *const [nb]P.EqBand, bl: []f32, br: []f32, key: ?[2][]const f32, ramp: u32, sub: u32, gain_ramp: u32) void {
        const n = bl.len;
        if (rid != b.rid) {
            b.rid = rid;
            b.started = false;
            b.out_cur = .{ 1, 1 };
            b.out_tgt = .{ 1, 1 };
            b.out_left = 0;
        }
        const wet_tgt: f32 = if (s.bypass) 0 else 1;
        const phase = if (s.cfg.phase == .linear and (s.kernel == null or b.conv == null)) P.EqPhase.zero_latency else s.cfg.phase;
        if (!b.started or phase != b.phase) {
            b.restart(phase, bands, s.cfg.gain_scale);
            b.wet = wet_tgt;
            b.wet_tgt = wet_tgt;
            b.wet_left = 0;
            // output gain starts at its target (no ramp from unity)
            const g0 = dsp.dbToLin(s.cfg.out_gain_db + s.auto_gain_db);
            const p0 = std.math.clamp(s.cfg.out_pan, -1, 1);
            b.out_cur = .{ g0 * @min(1, 1 - p0), g0 * @min(1, 1 + p0) };
            b.out_tgt = b.out_cur;
            b.out_left = 0;
        } else if (s.cfg.gain_scale != b.scale) {
            b.scale = s.cfg.gain_scale;
            b.target = bands.*;
            b.cur = bands.*;
            b.glide_on = false;
            const e = b.eng.eq();
            for (bands, 0..) |x, i| e.setBand(i, dspBand(x, b.scale, b.phase));
        } else if (!std.meta.eql(b.target, bands.*)) {
            var structural = false;
            for (b.cur, bands) |x, y| structural = structural or !continuous(x, y);
            b.target = bands.*;
            if (structural) {
                b.old = b.eng;
                const e = b.eng.eq();
                for (b.cur, bands, 0..) |x, y, i| if (!continuous(x, y)) e.resetBand(i);
                b.cur = bands.*;
                for (bands, 0..) |x, i| e.setBand(i, dspBand(x, b.scale, b.phase));
                b.glide_on = false;
                b.xf_pos = 0;
                b.xf_left = ramp;
            } else {
                b.from = b.cur;
                b.glide_pos = 0;
                b.glide_on = true;
            }
        }
        if (wet_tgt != b.wet_tgt) {
            b.wet_tgt = wet_tgt;
            if (b.phase == .zero_latency) {
                b.wet_left = gain_ramp;
                b.wet_step = (wet_tgt - b.wet) / @as(f32, @floatFromInt(gain_ramp));
            } else {
                // latency modes switch at once (the graph's latency changes with bypass); coming
                // back starts from rest so no pre-bypass history leaks out of the FIR/resampler
                b.wet = wet_tgt;
                b.wet_left = 0;
                if (wet_tgt == 1) b.restart(phase, bands, s.cfg.gain_scale);
            }
        }
        if (b.wet == 0 and b.wet_left == 0) return;

        // output gain / pan targets
        const g = dsp.dbToLin(s.cfg.out_gain_db + s.auto_gain_db);
        const pan = std.math.clamp(s.cfg.out_pan, -1, 1);
        const tgt: [2]f32 = .{ g * @min(1, 1 - pan), g * @min(1, 1 + pan) };
        if (tgt[0] != b.out_tgt[0] or tgt[1] != b.out_tgt[1]) {
            b.out_tgt = tgt;
            b.out_left = gain_ramp;
            const k: f32 = @floatFromInt(gain_ramp);
            b.out_step = .{ (tgt[0] - b.out_cur[0]) / k, (tgt[1] - b.out_cur[1]) / k };
        }

        b.pre.write(bl, br);
        const solo = b.solo.load(.monotonic);
        const blend = b.wet != 1 or b.wet_left > 0;
        if (blend or solo != 0) {
            @memcpy(b.dry[0][0..n], bl);
            @memcpy(b.dry[1][0..n], br);
        }
        // linear phase: static bands through the FIR first (the IIRs below hold dynamic bands)
        if (b.phase == .linear) b.conv.?.process(s.kernel.?, bl, br);
        const xf = b.xf_left > 0;
        if (xf) {
            @memcpy(b.alt[0][0..n], bl);
            @memcpy(b.alt[1][0..n], br);
            b.old.process(b.alt[0][0..n], b.alt[1][0..n], key);
        }

        // current engine in glide sub-blocks aligned to the glide's own sample count
        var off: usize = 0;
        while (off < n) {
            if (!b.glide_on) {
                b.eng.process(bl[off..], br[off..], if (key) |k| .{ k[0][off..], k[1][off..] } else null);
                break;
            }
            if (b.glide_pos % sub == 0) {
                const next = b.glide_pos + sub;
                const t: f32 = @as(f32, @floatFromInt(next)) / @as(f32, @floatFromInt(ramp));
                const e = b.eng.eq();
                for (b.from, b.target, 0..) |x, y, bi| {
                    if (std.meta.eql(x, y)) continue;
                    const v = if (next >= ramp) y else lerpBand(x, y, t);
                    b.cur[bi] = v;
                    e.setBand(bi, dspBand(v, b.scale, b.phase));
                }
            }
            const m = @min(n - off, sub - b.glide_pos % sub);
            b.eng.process(bl[off..][0..m], br[off..][0..m], if (key) |k| .{ k[0][off..][0..m], k[1][off..][0..m] } else null);
            b.glide_pos += @intCast(m);
            off += m;
            if (b.glide_pos >= ramp) {
                b.glide_on = false;
                b.cur = b.target;
            }
        }
        if (xf) {
            const len: f32 = @floatFromInt(ramp);
            for (bl, br, b.alt[0][0..n], b.alt[1][0..n]) |*x, *y, ox, oy| {
                if (b.xf_left == 0) break;
                b.xf_pos += 1;
                b.xf_left -= 1;
                const w: f32 = @as(f32, @floatFromInt(b.xf_pos)) / len;
                x.* = ox + (x.* - ox) * w;
                y.* = oy + (y.* - oy) * w;
            }
        }
        // solo: the band-filtered input instead of the EQ output
        if (solo != 0 and solo <= nb) {
            const bi = solo - 1;
            const sig = (@as(u64, solo) << 32) ^ @as(u64, @bitCast(@as(i64, @intFromFloat(b.cur[bi].freq_hz * 16)))) ^ (@as(u64, @intFromFloat(b.cur[bi].q * 1000)) << 40) ^ @intFromEnum(b.cur[bi].kind);
            if (sig != b.solo_sig) {
                b.solo_f.set(E.fromCore(b.cur[bi]), b.fs);
                b.solo_sig = sig;
            }
            @memcpy(bl, b.dry[0][0..n]);
            @memcpy(br, b.dry[1][0..n]);
            b.solo_f.process(bl, br);
        }
        if (blend) {
            for (bl, br, b.dry[0][0..n], b.dry[1][0..n]) |*x, *y, dx, dy| {
                if (b.wet_left > 0) {
                    b.wet_left -= 1;
                    b.wet = if (b.wet_left == 0) b.wet_tgt else b.wet + b.wet_step;
                }
                x.* = dx + (x.* - dx) * b.wet;
                y.* = dy + (y.* - dy) * b.wet;
            }
        }
        // output gain / pan, meters
        var pl: f32 = 0;
        var pr: f32 = 0;
        for (bl, br) |*x, *y| {
            if (b.out_left > 0) {
                b.out_left -= 1;
                if (b.out_left == 0) b.out_cur = b.out_tgt else {
                    b.out_cur[0] += b.out_step[0];
                    b.out_cur[1] += b.out_step[1];
                }
            }
            x.* *= b.out_cur[0];
            y.* *= b.out_cur[1];
            pl = @max(pl, @abs(x.*));
            pr = @max(pr, @abs(y.*));
        }
        for (&b.peak, [2]f32{ pl, pr }) |*a, v| {
            if (v > @as(f32, @bitCast(a.load(.monotonic)))) a.store(@bitCast(v), .monotonic);
        }
        b.post.write(bl, br);
        const e = b.eng.eq();
        const floor_bits: u32 = @bitCast(@as(f32, -120));
        if (e.any_dyn) {
            for (&b.dyn_db, &b.dyn_env_db, 0..) |*a, *ev, bi| {
                const x = &e.bands[bi];
                if (x.band.enabled and x.band.dyn.on) {
                    a.store(@bitCast(@as(f32, @floatCast(x.dyn.delta))), .monotonic);
                    ev.store(@bitCast(@as(f32, @floatCast(e.dynEnvDb(bi)))), .monotonic);
                } else {
                    if (a.load(.monotonic) != 0) a.store(0, .monotonic);
                    if (ev.load(.monotonic) != floor_bits) ev.store(floor_bits, .monotonic);
                }
            }
        } else {
            for (&b.dyn_db, &b.dyn_env_db) |*a, *ev| {
                if (a.load(.monotonic) != 0) a.store(0, .monotonic);
                if (ev.load(.monotonic) != floor_bits) ev.store(floor_bits, .monotonic);
            }
        }
    }

    /// Latency in samples for these settings (0 when bypassed).
    pub fn latencyOf(cfg: *const P.EqConfig, bypass: bool, kernel: ?*const Kernel) u32 {
        if (bypass) return 0;
        return switch (cfg.phase) {
            .zero_latency => 0,
            .natural => E.natural_latency,
            .linear => if (kernel) |k| @intCast(k.latency()) else 0,
        };
    }
};

pub const EqPool = struct {
    boxes: std.ArrayList(*EqBox) = .empty,

    /// The box for device `id`. A box whose linear-phase size no longer matches `lin_n` (0 = no
    /// linear phase) is replaced, so the audio thread never sees its convolver reallocated.
    pub fn get(pool: *EqPool, gpa: std.mem.Allocator, compiles: u64, id: core.Id, fs: f64, lin_n: usize) !*EqBox {
        for (pool.boxes.items, 0..) |b, i| if (b.id == id) {
            if (b.fs == fs and (lin_n == 0 or b.conv_n == 0 or b.conv_n == lin_n)) {
                b.used = compiles;
                return b;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
            break;
        };
        try pool.boxes.ensureUnusedCapacity(gpa, 1);
        const b = try EqBox.create(gpa, id, fs);
        b.used = compiles;
        pool.boxes.appendAssumeCapacity(b);
        return b;
    }

    pub fn find(pool: *const EqPool, id: core.Id) ?*EqBox {
        for (pool.boxes.items) |b| if (b.id == id) return b;
        return null;
    }

    pub fn sweep(pool: *EqPool, gpa: std.mem.Allocator, compiles: u64) void {
        var i: usize = 0;
        while (i < pool.boxes.items.len) {
            const b = pool.boxes.items[i];
            if (b.used == compiles) {
                i += 1;
                continue;
            }
            _ = pool.boxes.swapRemove(i);
            b.in_pool = false;
            if (b.refs == 0) b.free(gpa);
        }
    }

    pub fn deinit(pool: *EqPool, gpa: std.mem.Allocator) void {
        for (pool.boxes.items) |b| {
            std.debug.assert(b.refs == 0);
            b.free(gpa);
        }
        pool.boxes.deinit(gpa);
    }
};
