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

const Graph = graph.Graph;
const max_block = graph.max_block;
const n_bands = core.project.eq_bands;

/// Band edits never jump (M2 gap "EQ parameter smoothing"). Two mechanisms, both counted in
/// samples since the edit, so any block size gives the same output (realtime == offline):
///  - continuous edits (freq / gain / q of a band whose on, kind and cut slope stay the same):
///    the parameters glide from where they are to the new value over `eq_ramp` samples
///    (log frequency and q, linear dB), coefficients recomputed every `eq_sub` samples;
///  - structural edits (band on/off, kind, slope): the previous EQ keeps running beside the new
///    one and the output crossfades linearly from old to new over `eq_ramp` samples.
/// Bypass toggles crossfade wet/dry over `graph.gain_ramp` samples.
pub const eq_sub = 32;

const EqSlot = struct {
    id: core.Id = 0,
    /// Latest bands from the graph, and the bands the coefficients currently hold.
    target: [n_bands]core.EqBand = @splat(.{}),
    cur: [n_bands]core.EqBand = @splat(.{}),
    /// Start of the running glide.
    from: [n_bands]core.EqBand = @splat(.{}),
    glide_pos: u32 = 0,
    glide_on: bool = false,
    eq: dsp.TrackEq = .init(48000),
    /// Previous EQ during a structural crossfade (`xf_left` > 0).
    old: dsp.TrackEq = .init(48000),
    xf_pos: u32 = 0,
    xf_left: u32 = 0,
    /// Wet amount for bypass (1 = on, 0 = bypassed), ramping toward `wet_tgt`.
    wet: f32 = 1,
    wet_tgt: f32 = 1,
    wet_step: f32 = 0,
    wet_left: u32 = 0,
};

fn isCut(k: core.project.EqBandKind) bool {
    return k == .low_cut or k == .high_cut;
}

/// True when going from `a` to `b` can glide (same filter structure).
fn continuous(a: core.EqBand, b: core.EqBand) bool {
    if (!a.on and !b.on) return true;
    if (a.on != b.on or a.kind != b.kind) return false;
    return !isCut(a.kind) or a.slope_db == b.slope_db;
}

fn lerpBand(a: core.EqBand, b: core.EqBand, t: f32) core.EqBand {
    var o = b;
    o.freq_hz = a.freq_hz * std.math.pow(f32, b.freq_hz / a.freq_hz, t);
    o.q = a.q * std.math.pow(f32, b.q / a.q, t);
    o.gain_db = a.gain_db + (b.gain_db - a.gain_db) * t;
    return o;
}

pub const TrackState = struct {
    owner: core.Id = 0,
    gain_cur: [2]f32 = .{ 0, 0 },
    gain_tgt: [2]f32 = .{ 0, 0 },
    gain_step: [2]f32 = .{ 0, 0 },
    ramp_left: u32 = 0,
    eqs: [graph.max_devices]EqSlot = @splat(.{}),
    peak: [2]f32 = .{ 0, 0 },
};

pub const Loop = struct { on: bool = false, start: core.Tick = 0, end: core.Tick = 0 };

pub const Renderer = struct {
    sample_rate: f64,
    states: [graph.max_tracks]TrackState,
    buf: [2][max_block]f32,
    /// Transport. `pos` is the timeline position (engine samples) of the next sample rendered.
    pos: i64 = 0,
    playing: bool = false,
    loop: Loop = .{},
    /// Set by the engine while recording: the loop is ignored so takes stay linear (M1).
    record_lock: bool = false,
    /// Bpm of the last graph seen, to keep the musical position across tempo changes.
    last_bpm: f64 = 0,
    master_peak: [2]f32 = .{ 0, 0 },
    /// EQ glide / crossfade length in samples (~20 ms, a multiple of `eq_sub`).
    eq_ramp: u32 = 960,
    /// Scratch for the EQ crossfade (old branch) and bypass (dry copy).
    alt: [2][max_block]f32,
    dry: [2][max_block]f32,

    /// Heap-allocate (the state pool is ~6 MiB) and touch every page now, not on the audio thread.
    pub fn create(gpa: std.mem.Allocator, sample_rate: f64) !*Renderer {
        src.ensureTable();
        const r = try gpa.create(Renderer);
        r.sample_rate = sample_rate;
        for (&r.states) |*s| {
            s.* = .{};
            for (&s.eqs) |*e| {
                e.eq = .init(sample_rate);
                e.old = .init(sample_rate);
            }
        }
        @memset(std.mem.sliceAsBytes(&r.buf), 0);
        r.pos = 0;
        r.playing = false;
        r.loop = .{};
        r.record_lock = false;
        r.last_bpm = 0;
        r.master_peak = .{ 0, 0 };
        r.eq_ramp = @max(eq_sub, @as(u32, @intFromFloat(@round(0.02 * sample_rate / eq_sub))) * eq_sub);
        @memset(std.mem.sliceAsBytes(&r.alt), 0);
        @memset(std.mem.sliceAsBytes(&r.dry), 0);
        return r;
    }

    pub fn destroy(r: *Renderer, gpa: std.mem.Allocator) void {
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
            r.segment(g, out_l[off..][0..seg], out_r[off..][0..seg]);
            if (r.playing) r.pos += @intCast(seg);
            if (wrap_to) |w| r.pos = w;
            off += seg;
        }
    }

    fn segment(r: *Renderer, g: *const Graph, out_l: []f32, out_r: []f32) void {
        const n = out_l.len;
        @memset(out_l, 0);
        @memset(out_r, 0);
        if (n == 0) return;
        const bl = r.buf[0][0..n];
        const br = r.buf[1][0..n];
        for (g.tracks) |*t| {
            const st = &r.states[t.slot];
            if (st.owner != t.id) {
                // New track in this slot: fresh state, gain starts at its target (no ramp).
                st.owner = t.id;
                st.gain_cur = t.gain;
                st.gain_tgt = t.gain;
                st.ramp_left = 0;
                for (&st.eqs) |*e| e.id = 0;
            }
            @memset(bl, 0);
            @memset(br, 0);
            if (r.playing) for (t.clips) |*c| {
                if (c.lanes.len == 0) renderClip(c, r.pos, bl, br) else r.renderClipLanes(g, c, bl, br);
            };
            // Shapers run only while playing (their clocks follow the transport).
            if (r.playing) for (t.lanes) |*l| runShaper(g, l, @floatFromInt(r.pos), bl, br);

            for (t.chain) |link| switch (link) {
                .eq => |i| {
                    const e = &t.eqs[i];
                    if (st.eqs[i].id != e.id) {
                        // The device moved in the chain: bring its state along instead of resetting.
                        for (st.eqs[i + 1 ..]) |*o| if (o.id == e.id) {
                            std.mem.swap(EqSlot, &st.eqs[i], o);
                            break;
                        };
                    }
                    r.runEq(&st.eqs[i], e, bl, br);
                },
                .shaper => |i| {
                    const sh = &t.shapers[i];
                    if (r.playing and !sh.bypass) runShaper(g, sh, @floatFromInt(r.pos), bl, br);
                },
                .plugin => |i| {
                    const pr = &t.plugins[i];
                    if (!pr.bypass) {
                        const ol = r.alt[0][0..n];
                        const or_ = r.alt[1][0..n];
                        const ins = [2][]const f32{ bl, br };
                        const outs = [2][]f32{ ol, or_ };
                        pr.box.inst.process(&ins, &outs, @intCast(n));
                        @memcpy(bl, ol);
                        @memcpy(br, or_);
                    }
                },
            };
            if (t.delay) |d| d.process(t.pdc, bl, br);

            if (t.gain[0] != st.gain_tgt[0] or t.gain[1] != st.gain_tgt[1]) {
                st.gain_tgt = t.gain;
                st.ramp_left = graph.gain_ramp;
                const k: f32 = @floatFromInt(graph.gain_ramp);
                st.gain_step = .{ (t.gain[0] - st.gain_cur[0]) / k, (t.gain[1] - st.gain_cur[1]) / k };
            }
            var pl = st.peak[0];
            var pr = st.peak[1];
            for (bl, br, out_l, out_r) |x, y, *ol, *or_| {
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
                ol.* += vl;
                or_.* += vr;
            }
            st.peak = .{ pl, pr };
        }
        r.master_peak = .{ @max(r.master_peak[0], dsp.meter.peak(out_l)), @max(r.master_peak[1], dsp.meter.peak(out_r)) };
    }

    /// A clip with clip-pinned lanes: render it alone (into `alt`), run its lanes on a clock
    /// starting at the clip's first sample, then add it to the track.
    fn renderClipLanes(r: *Renderer, g: *const Graph, c: *const graph.Clip, bl: []f32, br: []f32) void {
        const n: i64 = @intCast(bl.len);
        const a = @max(c.start, r.pos);
        const b = @min(c.end, r.pos + n);
        if (a >= b) return;
        const o0: usize = @intCast(a - r.pos);
        const o1: usize = @intCast(b - r.pos);
        const cl = r.alt[0][0..bl.len];
        const cr = r.alt[1][0..bl.len];
        @memset(cl[o0..o1], 0);
        @memset(cr[o0..o1], 0);
        renderClip(c, r.pos, cl, cr);
        for (c.lanes) |*l| runShaper(g, l, @floatFromInt(a - c.start), cl[o0..o1], cr[o0..o1]);
        for (bl[o0..o1], br[o0..o1], cl[o0..o1], cr[o0..o1]) |*x, *y, u, v| {
            x.* += u;
            y.* += v;
        }
    }

    /// One EQ device on bl/br, with glide, crossfade and bypass ramps (see `EqSlot`). RT-safe.
    fn runEq(r: *Renderer, es: *EqSlot, e: *const graph.Eq, bl: []f32, br: []f32) void {
        const n = bl.len;
        const wet_tgt: f32 = if (e.bypass) 0 else 1;
        if (es.id != e.id) {
            // New device in this slot: start exactly at its settings (no ramps).
            es.* = .{ .id = e.id, .target = e.bands, .cur = e.bands, .eq = .init(r.sample_rate), .old = es.old, .wet = wet_tgt, .wet_tgt = wet_tgt };
            es.eq.configure(&es.cur);
        } else if (!std.meta.eql(es.target, e.bands)) {
            var structural = false;
            for (es.cur, e.bands) |a, b| structural = structural or !continuous(a, b);
            es.target = e.bands;
            if (structural) {
                es.old = es.eq;
                for (es.cur, e.bands, 0..) |a, b, bi| if (!continuous(a, b)) {
                    // A band changing structure starts from rest, not from another filter's memory.
                    for (&es.eq.bands[bi].secs) |*sec| {
                        sec.z1 = .{ 0, 0 };
                        sec.z2 = .{ 0, 0 };
                    }
                };
                es.cur = e.bands;
                es.eq.configure(&es.cur);
                es.glide_on = false;
                es.xf_pos = 0;
                es.xf_left = r.eq_ramp;
            } else {
                es.from = es.cur;
                es.glide_pos = 0;
                es.glide_on = true;
            }
        }
        if (wet_tgt != es.wet_tgt) {
            es.wet_tgt = wet_tgt;
            es.wet_left = graph.gain_ramp;
            es.wet_step = (wet_tgt - es.wet) / @as(f32, @floatFromInt(graph.gain_ramp));
        }
        // Bypassed and settled: the filter is not run (its memory waits, as in M1).
        if (es.wet == 0 and es.wet_left == 0) return;

        const blend = es.wet != 1 or es.wet_left > 0;
        if (blend) {
            @memcpy(r.dry[0][0..n], bl);
            @memcpy(r.dry[1][0..n], br);
        }
        const xf = es.xf_left > 0;
        if (xf) {
            @memcpy(r.alt[0][0..n], bl);
            @memcpy(r.alt[1][0..n], br);
            es.old.process(r.alt[0][0..n], r.alt[1][0..n]);
        }

        // New/current EQ, in glide sub-blocks aligned to the glide's own sample count.
        var off: usize = 0;
        while (off < n) {
            if (!es.glide_on) {
                es.eq.process(bl[off..], br[off..]);
                break;
            }
            if (es.glide_pos % eq_sub == 0) {
                const next = es.glide_pos + eq_sub;
                const t: f32 = @as(f32, @floatFromInt(next)) / @as(f32, @floatFromInt(r.eq_ramp));
                for (es.from, es.target, 0..) |a, b, bi| {
                    if (std.meta.eql(a, b)) continue;
                    const v = if (next >= r.eq_ramp) b else lerpBand(a, b, t);
                    es.cur[bi] = v;
                    es.eq.setBand(bi, dsp.eq.fromCore(v));
                }
            }
            const m = @min(n - off, eq_sub - es.glide_pos % eq_sub);
            es.eq.process(bl[off..][0..m], br[off..][0..m]);
            es.glide_pos += @intCast(m);
            off += m;
            if (es.glide_pos >= r.eq_ramp) {
                es.glide_on = false;
                es.cur = es.target;
            }
        }

        if (xf) {
            const len: f32 = @floatFromInt(r.eq_ramp);
            for (bl, br, r.alt[0][0..n], r.alt[1][0..n]) |*x, *y, ox, oy| {
                if (es.xf_left == 0) break;
                es.xf_pos += 1;
                es.xf_left -= 1;
                const w: f32 = @as(f32, @floatFromInt(es.xf_pos)) / len;
                x.* = ox + (x.* - ox) * w;
                y.* = oy + (y.* - oy) * w;
            }
        }
        if (blend) {
            for (bl, br, r.dry[0][0..n], r.dry[1][0..n]) |*x, *y, dx, dy| {
                if (es.wet_left > 0) {
                    es.wet_left -= 1;
                    es.wet = if (es.wet_left == 0) es.wet_tgt else es.wet + es.wet_step;
                }
                x.* = dx + (x.* - dx) * es.wet;
                y.* = dy + (y.* - dy) * es.wet;
            }
        }
    }
};

/// One shaper (lane or device) on bl/br; `x0` = samples since its clock origin.
fn runShaper(g: *const Graph, ref: *const graph.ShaperRef, x0: f64, bl: []f32, br: []f32) void {
    const sh = &ref.box.shaper;
    sh.beats_per_bar = g.beats_per_bar;
    sh.setShape(&ref.shape);
    sh.processAtSample(x0, g.bpm, bl, br);
}

/// Add clip `c` for timeline samples [pos, pos + n) into bl/br.
fn renderClip(c: *const graph.Clip, pos: i64, bl: []f32, br: []f32) void {
    const n: i64 = @intCast(bl.len);
    const a = @max(c.start, pos);
    const b = @min(c.end, pos + n);
    if (a >= b) return;
    const o0: usize = @intCast(a - pos);
    const o1: usize = @intCast(b - pos);
    const faded = c.fade_in > 0 or c.fade_out > 0;
    if (c.ratio == 1) {
        const len = c.ch[0].len;
        var t = a;
        for (o0..o1) |i| {
            const idx: u64 = c.offset + @as(u64, @intCast(t - c.start));
            const g = if (faded) c.gain * c.fadeGain(t) else c.gain;
            t += 1;
            if (idx >= len) break;
            bl[i] += c.ch[0][idx] * g;
            br[i] += c.ch[1][idx] * g;
        }
    } else {
        const off: f64 = @floatFromInt(c.offset);
        var t = a;
        for (o0..o1) |i| {
            const x = off + @as(f64, @floatFromInt(t - c.start)) * c.ratio;
            const g = if (faded) c.gain * c.fadeGain(t) else c.gain;
            t += 1;
            const l = src.interp(c.ch[0], x, c.cutoff);
            bl[i] += l * g;
            br[i] += (if (c.mono) l else src.interp(c.ch[1], x, c.cutoff)) * g;
        }
    }
}
