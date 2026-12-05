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

const EqSlot = struct {
    id: core.Id = 0,
    bands: [n_bands]core.EqBand = @splat(.{}),
    eq: dsp.TrackEq = .init(48000),
};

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

    /// Heap-allocate (the state pool is ~6 MiB) and touch every page now, not on the audio thread.
    pub fn create(gpa: std.mem.Allocator, sample_rate: f64) !*Renderer {
        src.ensureTable();
        const r = try gpa.create(Renderer);
        r.sample_rate = sample_rate;
        for (&r.states) |*s| {
            s.* = .{};
            for (&s.eqs) |*e| e.eq = .init(sample_rate);
        }
        @memset(std.mem.sliceAsBytes(&r.buf), 0);
        r.pos = 0;
        r.playing = false;
        r.loop = .{};
        r.record_lock = false;
        r.last_bpm = 0;
        r.master_peak = .{ 0, 0 };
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
            if (r.playing) for (t.clips) |*c| renderClip(c, r.pos, bl, br);

            for (t.eqs, 0..) |*e, i| {
                const es = &st.eqs[i];
                if (es.id != e.id) {
                    es.eq = .init(r.sample_rate);
                    es.id = e.id;
                    es.bands = e.bands;
                    es.eq.configure(&es.bands);
                } else if (!std.meta.eql(es.bands, e.bands)) {
                    es.bands = e.bands;
                    es.eq.configure(&es.bands); // keeps filter memory
                }
                if (!e.bypass) es.eq.process(bl, br);
            }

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
};

/// Add clip `c` for timeline samples [pos, pos + n) into bl/br.
fn renderClip(c: *const graph.Clip, pos: i64, bl: []f32, br: []f32) void {
    const n: i64 = @intCast(bl.len);
    const a = @max(c.start, pos);
    const b = @min(c.end, pos + n);
    if (a >= b) return;
    const o0: usize = @intCast(a - pos);
    const o1: usize = @intCast(b - pos);
    if (c.ratio == 1) {
        const len = c.ch[0].len;
        var t = a;
        for (o0..o1) |i| {
            const idx: u64 = c.offset + @as(u64, @intCast(t - c.start));
            t += 1;
            if (idx >= len) break;
            bl[i] += c.ch[0][idx] * c.gain;
            br[i] += c.ch[1][idx] * c.gain;
        }
    } else {
        const off: f64 = @floatFromInt(c.offset);
        var t = a;
        for (o0..o1) |i| {
            const x = off + @as(f64, @floatFromInt(t - c.start)) * c.ratio;
            t += 1;
            const l = src.interp(c.ch[0], x, c.cutoff);
            bl[i] += l * c.gain;
            br[i] += (if (c.mono) l else src.interp(c.ch[1], x, c.cutoff)) * c.gain;
        }
    }
}
