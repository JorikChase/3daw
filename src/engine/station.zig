//! D194 Synth Station in the engine: one `Station` per device around `synth.Engine`.
//!
//! - Clock: the engine renders blocks of 32 frames. The station runs them on the song's 32-sample
//!   automation grid: events of a grid cell are applied at the cell's start, the block is rendered
//!   when the cell is complete, and its sound comes out one cell later. So the device has a fixed
//!   latency of 32 samples (compensated like any other, `latency`), notes are placed to the block,
//!   and the output does not depend on the host's buffer size.
//! - Structure (oscillator and effect types, wavetables, cables) allocates, so a change builds a
//!   new engine on the control thread (`Station.engineFor`, called by the graph compile). The new
//!   graph carries it; the audio thread takes it over at the next block, plays the held notes on
//!   it and fades the old one out. An engine is freed on the control thread once no graph refers
//!   to it and the audio thread has let go of it.
//! - Everything else is applied per block on the audio thread, changed values only.
//! - Determinism (D125): the random generators are seeded at every note from (note tick, key,
//!   device), and a start or jump of the song while the station is silent resets it, so the same
//!   notes give the same sound live and offline.
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const synth = @import("synth");

const F = core.fx;
const S = core.station;
const C = core.project.station_curves;
const Shape = core.project.Shape;
const Ev = dsp.inst.Ev;
const Params = [F.max_params]f32;

pub const available = synth.available;
pub const block = synth.block;
/// Song samples from a note to its sound.
pub const latency: u32 = block;

const fade_held = 32; // blocks: cross-fade when notes carry over to the new engine
const fade_free = 1500; // blocks (1 s at 48 kHz): the old engine's tail rings out
const max_held = 64;
pub const scope_len = 2048;
pub const n_src = 41;
const max_queue = 512;

/// The drawn LFO curves of one station, made with the graph (control thread).
pub const Curves = struct {
    list: []const One = &.{},
    /// Hash of the content: the audio thread copies the curves when it changes.
    key: u64 = 0,
    pub const One = struct { slot: u8, shape: Shape };

    pub fn of(a: std.mem.Allocator, t: *const core.Track, d: *const core.Device) !Curves {
        var l: std.ArrayList(One) = .empty;
        var h = std.hash.Wyhash.init(1);
        for (0..C.n_slots) |k| {
            const slot: u8 = @intCast(k + 1);
            const ty: usize = @intFromFloat(d.fx[S.lfoAt(k / S.n_lfos, k % S.n_lfos, 0)]);
            if (ty != C.type_steps and ty != C.type_drawn) continue;
            const lane = C.laneOf(t, d.id, slot);
            const s = C.playing(ty, if (lane) |x| &x.shape else null);
            h.update(&.{ slot, s.n });
            h.update(std.mem.sliceAsBytes(s.points[0..s.n]));
            try l.append(a, .{ .slot = slot, .shape = s });
        }
        return .{ .list = l.items, .key = h.final() };
    }
};

fn evalCurve(ctx: *const anyopaque, phase: f64) callconv(.c) f32 {
    const s: *const Shape = @ptrCast(@alignCast(ctx));
    return @floatCast(2 * core.project.curves.eval(s, std.math.clamp(phase, 0, 0.9999999)) - 1);
}
const quiet_blocks = 64;

/// One built engine. Control thread: create, refs, free. Audio thread: `e`, `applied`.
pub const Eng = struct {
    e: synth.Engine,
    key: u64,
    refs: u32 = 0,
    /// The audio thread holds it (current or fading out).
    held: std.atomic.Value(bool) = .init(false),
    applied: Params,
    /// Cable `i` exists in the engine.
    cable: [S.n_routes]bool = @splat(false),
    /// The curves its drawn LFOs read (audio thread).
    shapes: [C.n_slots]Shape = @splat(.{}),
    curves_key: u64 = 0,

    fn create(gpa: std.mem.Allocator, p: *const Params, key: u64, fs: f64) ?*Eng {
        const e = synth.Engine.create(fs) orelse return null;
        const z = gpa.create(Eng) catch {
            e.destroy();
            return null;
        };
        z.* = .{ .e = e, .key = key, .applied = p.* };
        for (0..2) |sc| for (0..3) |o| {
            const t: usize = @intFromFloat(p[S.oscType(sc, o)]);
            e.oscType(sc, o, if (S.oscAvailable(t)) t else 0);
            if (S.usesWavetable(t)) {
                const wt = S.waves.build(gpa, @intFromFloat(p[S.wt0 + sc * 3 + o])) catch null;
                if (wt) |w| {
                    _ = e.wavetable(sc, o, w, S.waves.frames);
                    gpa.free(w);
                }
            }
        };
        for (0..S.n_fx) |k| {
            const t: usize = @intFromFloat(p[S.fxType(k)]);
            if (t != 0 and S.fxAvailable(t)) e.fxType(k, t);
        }
        for (0..S.n_engine) |i| if (S.live(i)) z.put(p, i);
        for (0..S.n_macros) |i| e.macro(i, p[S.macro0 + i]);
        for (S.sync0..S.n) |i| if (p[i] >= 0.5) z.put(p, i);
        for (0..S.n_routes) |i| {
            const r = S.routeOf(p, i) orelse continue;
            z.cable[i] = e.route(i, r.src.id, r.src.index, r.src.scene, r.dst);
            if (z.cable[i]) e.routeDepth(i, p[S.routeDepth(i)]);
        }
        for (&z.shapes, 0..) |*x, k| e.curve(k / S.n_lfos, k % S.n_lfos, evalCurve, x);
        e.seal();
        return z;
    }

    fn destroy(z: *Eng, gpa: std.mem.Allocator) void {
        z.e.destroy();
        gpa.destroy(z);
    }

    /// Hand one parameter to the engine (realtime safe).
    fn put(z: *Eng, p: *const Params, i: usize) void {
        const v = p[i];
        if (i < S.n_engine) {
            if (S.dynOf(p, i)) |d| if (d.kind == .off) return;
            z.e.set(i, S.engineValue(p, i, v));
        } else if (i < S.route0) {
            z.e.macro(i - S.macro0, v);
        } else if (i < S.wt0) {
            const k = (i - S.route0) / 3;
            if ((i - S.route0) % 3 == 2 and z.cable[k]) z.e.routeDepth(k, v);
        } else if (i >= S.sync0 and i < S.mpe) {
            const l = S.syncedBy(p, i);
            for (l.ids[0..l.len]) |id| {
                z.e.sync(id, v >= 0.5);
                z.e.set(id, S.engineValue(p, id, p[id]));
            }
        } else if (i == S.mpe) {
            z.e.mpe(v >= 0.5);
        }
    }

    fn apply(z: *Eng, p: *const Params, cv: *const Curves) void {
        if (z.curves_key != cv.key) {
            z.curves_key = cv.key;
            for (cv.list) |*x| z.shapes[x.slot - 1] = x.shape;
        }
        const n = S.n;
        if (std.mem.eql(u8, std.mem.sliceAsBytes(z.applied[0..n]), std.mem.sliceAsBytes(p[0..n]))) return;
        for (z.applied[0..n], p[0..n], 0..) |*a, v, i| if (a.* != v) {
            a.* = v;
            if (i >= S.n_engine or S.live(i)) z.put(p, i);
        };
    }
};

const Held = struct { key: u8, ch: u4, id: i32, vel: f32 };

pub const Station = struct {
    fs: f64,
    /// Every engine alive (control thread).
    all: std.ArrayList(*Eng) = .empty,

    // ---- audio thread
    cur: ?*Eng = null,
    old: ?*Eng = null,
    old_left: u32 = 0,
    old_len: u32 = 1,
    /// Samples of the running cell that are done (0..31).
    ph: u32 = 0,
    out: [2][block]f32 = @splat(@splat(0)),
    /// The song sample expected next (a jump breaks it).
    next_x: ?i64 = null,
    quiet: u32 = quiet_blocks,
    pristine: bool = true,
    q: [max_queue]Ev = undefined,
    nq: usize = 0,
    held: [max_held]Held = undefined,
    nheld: usize = 0,
    dev: u64 = 0,
    /// Readouts (level, voices, last key).
    level: f32 = 0,
    voices: f32 = 0,
    last_key: f32 = -1,
    /// The last `scope_len` output samples (mono) and the live sources, for the panel. Written by the
    /// audio thread, read by any other: a torn read shows a glitch in a picture, nothing more.
    scope: [scope_len]std.atomic.Value(f32) = @splat(.init(0)),
    scope_at: std.atomic.Value(u32) = .init(0),
    src: [2][n_src]std.atomic.Value(f32) = @splat(@splat(.init(0))),
    src_tick: u8 = 0,

    pub fn init(fs: f64) Station {
        return .{ .fs = fs };
    }

    pub fn deinit(s: *Station, gpa: std.mem.Allocator) void {
        for (s.all.items) |e| e.destroy(gpa);
        s.all.deinit(gpa);
    }

    /// The engine built for `p`'s structure, one reference taken (the graph drops it). Control thread.
    /// null: the engine is not in this build; the station is silent.
    pub fn engineFor(s: *Station, gpa: std.mem.Allocator, p: *const Params) ?*Eng {
        s.sweep(gpa);
        const key = S.structureKey(p);
        for (s.all.items) |e| if (e.key == key and e == s.all.getLast()) {
            e.refs += 1;
            return e;
        };
        s.all.ensureUnusedCapacity(gpa, 1) catch return null;
        const e = Eng.create(gpa, p, key, s.fs) orelse return null;
        e.refs = 1;
        s.all.appendAssumeCapacity(e);
        return e;
    }

    /// Free engines no graph can hand to the audio thread and the audio thread has let go of.
    fn sweep(s: *Station, gpa: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < s.all.items.len) {
            const e = s.all.items[i];
            if (e.refs == 0 and i + 1 < s.all.items.len and !e.held.load(.acquire)) {
                _ = s.all.orderedRemove(i);
                e.destroy(gpa);
            } else i += 1;
        }
    }

    // ---------------------------------------------------------------- audio thread

    /// One chunk: `evs` sorted by offset, `x0` = song sample of l[0].
    pub fn process(s: *Station, eng: ?*Eng, p: *const Params, cv: *const Curves, evs: []const Ev, x0: i64, bpm: f64, playing: bool, l: []f32, r: []f32) void {
        const next = eng orelse return;
        if (s.cur != next) s.take(next, p, cv);
        // a start, stop or jump: when nothing sounds, begin again like a fresh render at x0
        if (s.next_x == null or s.next_x.? != x0) {
            if (s.quiet >= quiet_blocks and s.nheld == 0 and s.nq == 0) {
                if (!s.pristine) next.e.reset();
                s.pristine = true;
                s.ph = @intCast(@mod(x0, block));
                s.out = @splat(@splat(0));
            }
        }
        s.next_x = x0 + @as(i64, @intCast(l.len));
        var o: usize = 0;
        var ei: usize = 0;
        while (o < l.len) {
            const m: usize = @min(l.len - o, block - s.ph);
            while (ei < evs.len and evs[ei].offset < o + m) : (ei += 1) {
                if (s.nq < s.q.len) {
                    s.q[s.nq] = evs[ei];
                    s.nq += 1;
                }
            }
            @memcpy(l[o..][0..m], s.out[0][s.ph..][0..m]);
            @memcpy(r[o..][0..m], s.out[1][s.ph..][0..m]);
            s.ph += @intCast(m);
            o += m;
            if (s.ph == block) {
                s.ph = 0;
                s.cell(p, cv, x0 + @as(i64, @intCast(o)) - block, bpm, playing);
            }
        }
        var sum: f64 = 0;
        for (l, r) |a, b| sum += 0.5 * (a * a + b * b);
        s.level = @floatCast(@sqrt(sum / @as(f64, @floatFromInt(@max(1, l.len)))));
    }

    /// The panel's picture (any thread): output oldest first, and each source's value per scene.
    pub fn readLive(s: *const Station, out: *[scope_len]f32, src: *[2][n_src]f32) void {
        const at = s.scope_at.load(.acquire);
        for (out, 0..) |*o, i| o.* = s.scope[(at + i) % scope_len].load(.monotonic);
        for (src, &s.src) |*a, *b| for (a, b) |*x, *y| {
            x.* = y.load(.monotonic);
        };
    }

    /// Take over a new engine: the old one fades, held notes start again on the new one.
    fn take(s: *Station, next: *Eng, p: *const Params, cv: *const Curves) void {
        if (s.old) |o| o.held.store(false, .release);
        s.old = null;
        if (s.cur) |c| {
            if (s.quiet >= quiet_blocks) {
                c.held.store(false, .release);
            } else {
                for (s.held[0..s.nheld]) |h| c.e.noteOff(h.ch, h.key, 0, h.id);
                s.old = c;
                s.old_len = if (s.nheld > 0) fade_held else fade_free;
                s.old_left = s.old_len;
            }
        }
        next.held.store(true, .release);
        s.cur = next;
        next.apply(p, cv);
        for (s.held[0..s.nheld]) |h| next.e.noteOn(h.ch, h.key, h.vel, h.id);
        if (s.nheld > 0) s.pristine = false;
    }

    /// One complete grid cell starting at song sample `x`.
    fn cell(s: *Station, p: *const Params, cv: *const Curves, x: i64, bpm: f64, playing: bool) void {
        const z = s.cur.?;
        z.apply(p, cv);
        for (s.q[0..s.nq]) |e| s.event(z, e, x);
        s.nq = 0;
        const ppq = if (bpm > 0) @as(f64, @floatFromInt(x)) / s.fs * bpm / 60 else 0;
        z.e.render(ppq, bpm, playing, &s.out[0], &s.out[1]);
        if (s.old) |c| {
            var t: [2][block]f32 = undefined;
            c.e.render(ppq, bpm, playing, &t[0], &t[1]);
            const len: f32 = @floatFromInt(s.old_len * block);
            const from: f32 = @floatFromInt(s.old_left * block);
            for (&s.out, &t) |*a, *b| for (a, b, 0..) |*d, v, i| {
                d.* += v * (from - @as(f32, @floatFromInt(i))) / len;
            };
            s.old_left -= 1;
            if (s.old_left == 0) {
                s.old = null;
                c.held.store(false, .release);
            }
        }
        var pk: f32 = 0;
        for (&s.out) |*c| for (c) |*v| {
            if (!std.math.isFinite(v.*)) v.* = 0;
            pk = @max(pk, @abs(v.*));
        };
        const at = s.scope_at.load(.monotonic);
        for (s.out[0], s.out[1], 0..) |a, b, i| s.scope[(at + i) % scope_len].store(0.5 * (a + b), .monotonic);
        s.scope_at.store((at + block) % scope_len, .release);
        s.src_tick +%= 1;
        if (s.src_tick % 8 == 0) for (&s.src, 0..) |*row, sc| for (row, 0..) |*o, k| o.store(z.e.source(sc, k), .monotonic);
        const n = z.e.voices();
        s.voices = @floatFromInt(n);
        if (n > 0 or pk > 1e-5) {
            s.quiet = 0;
            s.pristine = false;
        } else s.quiet +|= 1;
    }

    fn event(s: *Station, z: *Eng, e: Ev, x: i64) void {
        switch (e.kind) {
            .on => {
                z.e.seed(@truncate(dsp.inst.noteSeed(s.dev, e, x)));
                z.e.noteOn(e.ch, e.key, e.value, e.note_id);
                s.pristine = false;
                s.last_key = @floatFromInt(e.key);
                if (s.nheld < max_held) {
                    s.held[s.nheld] = .{ .key = e.key, .ch = e.ch, .id = e.note_id, .vel = e.value };
                    s.nheld += 1;
                }
            },
            .off => {
                z.e.noteOff(e.ch, e.key, e.value, e.note_id);
                var i: usize = 0;
                while (i < s.nheld) {
                    const h = s.held[i];
                    const same = if (h.id >= 0 and e.note_id >= 0) h.id == e.note_id else h.key == e.key and h.ch == e.ch;
                    if (same) {
                        s.nheld -= 1;
                        s.held[i] = s.held[s.nheld];
                    } else i += 1;
                }
            },
            .expr => z.e.expr(switch (e.expr) {
                .tuning => .tuning,
                .pressure => .pressure,
                .brightness => .brightness,
                .pan => .pan,
                .other => return,
            }, e.ch, e.key, e.note_id, e.value),
            .cc => {
                if (e.cc >= 120) {
                    for (s.held[0..s.nheld]) |h| z.e.noteOff(h.ch, h.key, 0, h.id);
                    s.nheld = 0;
                    z.e.midi(0xB0 | @as(u8, e.ch), 64, 0);
                } else z.e.midi(0xB0 | @as(u8, e.ch), e.cc, @intFromFloat(@round(std.math.clamp(e.value, 0, 1) * 127)));
            },
            .bend => {
                const v: u14 = @intFromFloat(@round(std.math.clamp(e.value * 8192 + 8192, 0, 16383)));
                z.e.midi(0xE0 | @as(u8, e.ch), @truncate(v & 127), @truncate(v >> 7));
            },
            .pressure => z.e.midi(0xD0 | @as(u8, e.ch), @intFromFloat(@round(std.math.clamp(e.value, 0, 1) * 127)), 0),
        }
    }
};
