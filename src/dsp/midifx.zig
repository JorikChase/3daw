//! Native MIDI FX Engine (R37 §3 Priority 6): Arpeggiator, Chord, and Scale Lock.
//!
//! Self-contained, deterministic, zero-allocation RT-safe MIDI event processors operating on
//! sample-accurate `NoteEv` buffers (`sample`, `key`, `vel`, `on`). All three processors track
//! emitted note-ons carefully so changing parameters mid-note, overlapping voices, short notes
//! during strum delays, or releasing held keys never leave stuck notes.
//!
//! Block-size invariant (`offline == realtime`): all timers advance cleanly across block
//! boundaries and events are stably sorted by `(sample, off < on, key)`.
const std = @import("std");

/// Sample-accurate MIDI note event (matches `engine/midi.zig` semantics for a trivial adapter).
pub const NoteEv = struct {
    sample: u32,
    key: u8,
    vel: u8,
    on: bool,
};

/// Stable insertion sort by `(sample, note-off before note-on, key)` — zero allocation.
pub fn sortEvents(evs: []NoteEv) void {
    var i: usize = 1;
    while (i < evs.len) : (i += 1) {
        const x = evs[i];
        var j = i;
        while (j > 0 and lessEv(x, evs[j - 1])) : (j -= 1) {
            evs[j] = evs[j - 1];
        }
        evs[j] = x;
    }
}

inline fn lessEv(a: NoteEv, b: NoteEv) bool {
    if (a.sample != b.sample) return a.sample < b.sample;
    if (a.on != b.on) return !a.on; // note-off (false) before note-on (true)
    return a.key < b.key;
}

const OutWriter = struct {
    buf: []NoteEv,
    len: usize = 0,

    inline fn emit(o: *OutWriter, ev: NoteEv) void {
        if (o.len < o.buf.len) {
            o.buf[o.len] = ev;
            o.len += 1;
        }
    }
};

// ===========================================================================
// 1. Arpeggiator
// ===========================================================================

pub const Arpeggiator = struct {
    pub const max_held = 16;
    pub const max_sounding = 32;

    pub const param = struct {
        pub const style = 0; // 0..5 (up, down, up_down, random, order, chord), def 0
        pub const rate_div = 1; // 0..5 (1/4, 1/8, 1/8T, 1/16, 1/16T, 1/32), def 3 (1/16)
        pub const gate = 2; // 0.1..2.0, def 0.8
        pub const octaves = 3; // 1..4, def 1
        pub const swing = 4; // -0.5..0.5, def 0
        pub const hold = 5; // bool, def false
        pub const vel_mode = 6; // 0..2 (as_played, accent, ramp), def 0
    };

    pub const Style = enum(u8) {
        up = 0,
        down = 1,
        up_down = 2,
        random = 3,
        order = 4,
        chord = 5,
    };

    pub const RateDiv = enum(u8) {
        div_1_4 = 0,
        div_1_8 = 1,
        div_1_8t = 2,
        div_1_16 = 3,
        div_1_16t = 4,
        div_1_32 = 5,

        pub fn quarters(d: RateDiv) f64 {
            return switch (d) {
                .div_1_4 => 1.0,
                .div_1_8 => 0.5,
                .div_1_8t => 1.0 / 3.0,
                .div_1_16 => 0.25,
                .div_1_16t => 1.0 / 6.0,
                .div_1_32 => 0.125,
            };
        }
    };

    pub const VelMode = enum(u8) {
        as_played = 0,
        accent = 1,
        ramp = 2,
    };

    pub const Params = struct {
        style: Style = .up,
        rate_div: RateDiv = .div_1_16,
        gate: f32 = 0.8,
        octaves: u8 = 1,
        swing: f32 = 0.0,
        hold: bool = false,
        vel_mode: VelMode = .as_played,
        bpm: f64 = 120.0,
    };

    pub fn paramsOf(p: *const [32]f32, bpm: f64) Params {
        const s_idx: u8 = @intFromFloat(std.math.clamp(@round(p[param.style]), 0.0, 5.0));
        const r_idx: u8 = @intFromFloat(std.math.clamp(@round(p[param.rate_div]), 0.0, 5.0));
        const v_idx: u8 = @intFromFloat(std.math.clamp(@round(p[param.vel_mode]), 0.0, 2.0));
        const oct: u8 = @intFromFloat(std.math.clamp(@round(p[param.octaves]), 1.0, 4.0));
        return .{
            .style = @enumFromInt(s_idx),
            .rate_div = @enumFromInt(r_idx),
            .gate = std.math.clamp(p[param.gate], 0.1, 2.0),
            .octaves = oct,
            .swing = std.math.clamp(p[param.swing], -0.5, 0.5),
            .hold = p[param.hold] >= 0.5,
            .vel_mode = @enumFromInt(v_idx),
            .bpm = std.math.clamp(bpm, 20.0, 300.0),
        };
    }

    const Held = struct {
        key: u8,
        vel: u8,
        order: u32,
        phys_down: bool,
    };

    const Sounding = struct {
        key: u8,
        remaining: u32,
    };

    const Expanded = struct {
        key: u8,
        vel: u8,
    };

    fs: f64,
    held: [max_held]Held = undefined,
    n_held: usize = 0,
    order_seq: u32 = 0,

    sounding: [max_sounding]Sounding = undefined,
    n_sounding: usize = 0,

    step_idx: u32 = 0,
    step_pair: u1 = 0,
    step_rem: u32 = 0,
    step_frac: f64 = 0.0,
    prev_hold: bool = false,
    rng_state: u64 = 0x517CC1B727220A95,

    pub fn init(fs: f64) Arpeggiator {
        return .{ .fs = if (fs > 1000.0) fs else 48000.0 };
    }

    pub fn reset(a: *Arpeggiator) void {
        a.n_held = 0;
        a.order_seq = 0;
        a.n_sounding = 0;
        a.step_idx = 0;
        a.step_pair = 0;
        a.step_rem = 0;
        a.step_frac = 0.0;
        a.prev_hold = false;
        a.rng_state = 0x517CC1B727220A95;
    }

    fn nextRand(a: *Arpeggiator, bound: usize) usize {
        if (bound <= 1) return 0;
        var x = a.rng_state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        a.rng_state = x;
        const v = x *% 0x2545F4914F6CDD1D;
        return @intCast(v % @as(u64, @intCast(bound)));
    }

    fn physCount(a: *const Arpeggiator) usize {
        var c: usize = 0;
        for (a.held[0..a.n_held]) |h| {
            if (h.phys_down) c += 1;
        }
        return c;
    }

    fn releaseAllSounding(a: *Arpeggiator, sample: u32, out: *OutWriter) void {
        for (a.sounding[0..a.n_sounding]) |s| {
            out.emit(.{ .sample = sample, .key = s.key, .vel = 0, .on = false });
        }
        a.n_sounding = 0;
    }

    fn releaseDueSounding(a: *Arpeggiator, sample: u32, out: *OutWriter) void {
        var k: usize = 0;
        while (k < a.n_sounding) {
            if (a.sounding[k].remaining == 0) {
                out.emit(.{ .sample = sample, .key = a.sounding[k].key, .vel = 0, .on = false });
                a.sounding[k] = a.sounding[a.n_sounding - 1];
                a.n_sounding -= 1;
            } else {
                k += 1;
            }
        }
    }

    fn triggerNote(a: *Arpeggiator, sample: u32, key: u8, vel: u8, gate_len: u32, out: *OutWriter) void {
        if (key > 127) return;
        // If this pitch is already sounding (e.g. gate > 1.0 overlap), end it cleanly first.
        var k: usize = 0;
        while (k < a.n_sounding) {
            if (a.sounding[k].key == key) {
                out.emit(.{ .sample = sample, .key = key, .vel = 0, .on = false });
                a.sounding[k] = a.sounding[a.n_sounding - 1];
                a.n_sounding -= 1;
            } else {
                k += 1;
            }
        }
        // If sounding table is full, steal the soonest-ending voice cleanly.
        if (a.n_sounding == max_sounding) {
            var best: usize = 0;
            for (1..a.n_sounding) |i| {
                if (a.sounding[i].remaining < a.sounding[best].remaining) best = i;
            }
            out.emit(.{ .sample = sample, .key = a.sounding[best].key, .vel = 0, .on = false });
            a.sounding[best] = a.sounding[a.n_sounding - 1];
            a.n_sounding -= 1;
        }
        out.emit(.{ .sample = sample, .key = key, .vel = @max(@as(u8, 1), vel), .on = true });
        a.sounding[a.n_sounding] = .{ .key = key, .remaining = @max(@as(u32, 1), gate_len) };
        a.n_sounding += 1;
    }

    fn handleInput(a: *Arpeggiator, ev: NoteEv, hold: bool, sample: u32, out: *OutWriter) void {
        if (ev.on and ev.vel > 0) {
            const was_empty = (a.n_held == 0);
            if (hold and a.n_held > 0 and a.physCount() == 0) {
                // Fresh chord played while latched: replace latched notes and restart step immediately
                a.n_held = 0;
                a.releaseAllSounding(sample, out);
                a.step_idx = 0;
                a.step_pair = 0;
                a.step_rem = 0;
                a.step_frac = 0.0;
            }
            // Update existing or append new held key
            var found = false;
            for (a.held[0..a.n_held]) |*h| {
                if (h.key == ev.key) {
                    h.vel = ev.vel;
                    h.phys_down = true;
                    found = true;
                    break;
                }
            }
            if (!found and a.n_held < max_held) {
                a.held[a.n_held] = .{
                    .key = ev.key,
                    .vel = ev.vel,
                    .order = a.order_seq,
                    .phys_down = true,
                };
                a.order_seq +%= 1;
                a.n_held += 1;
            }
            if (was_empty and a.n_held > 0) {
                a.step_idx = 0;
                a.step_pair = 0;
                a.step_rem = 0;
                a.step_frac = 0.0;
            }
        } else {
            // Note-off
            var idx: ?usize = null;
            for (a.held[0..a.n_held], 0..) |h, i| {
                if (h.key == ev.key) {
                    idx = i;
                    break;
                }
            }
            if (idx) |i| {
                if (hold) {
                    a.held[i].phys_down = false;
                } else {
                    std.mem.copyForwards(Held, a.held[i .. a.n_held - 1], a.held[i + 1 .. a.n_held]);
                    a.n_held -= 1;
                    if (a.n_held == 0) {
                        a.releaseAllSounding(sample, out);
                        a.step_idx = 0;
                        a.step_pair = 0;
                        a.step_rem = 0;
                        a.step_frac = 0.0;
                    }
                }
            }
        }
    }

    fn buildExpanded(a: *const Arpeggiator, octaves: u8, by_order: bool, dst: *[max_held * 4]Expanded) usize {
        var sorted: [max_held]Held = undefined;
        const nh = a.n_held;
        @memcpy(sorted[0..nh], a.held[0..nh]);

        // Insertion sort by pitch or arrival order
        var i: usize = 1;
        while (i < nh) : (i += 1) {
            const x = sorted[i];
            var j = i;
            while (j > 0) : (j -= 1) {
                const prev = sorted[j - 1];
                const swap = if (by_order) (x.order < prev.order) else (x.key < prev.key);
                if (!swap) break;
                sorted[j] = prev;
            }
            sorted[j] = x;
        }

        const octs = std.math.clamp(octaves, 1, 4);
        var n_exp: usize = 0;
        for (0..octs) |oct| {
            const shift: u16 = @intCast(oct * 12);
            for (sorted[0..nh]) |h| {
                const k: u16 = @as(u16, h.key) + shift;
                if (k <= 127) {
                    dst[n_exp] = .{ .key = @intCast(k), .vel = h.vel };
                    n_exp += 1;
                }
            }
        }
        return n_exp;
    }

    fn shapeVel(base_vel: u8, mode: VelMode, step_in_pat: usize, pat_len: usize) u8 {
        const v: f64 = @floatFromInt(base_vel);
        const scaled: f64 = switch (mode) {
            .as_played => v,
            .accent => if (step_in_pat == 0) @min(127.0, v * 1.25 + 8.0) else @max(1.0, v * 0.72),
            .ramp => blk: {
                if (pat_len <= 1) break :blk v;
                const u = @as(f64, @floatFromInt(step_in_pat)) / @as(f64, @floatFromInt(pat_len - 1));
                break :blk @max(1.0, v * (0.45 + 0.55 * u));
            },
        };
        return @intFromFloat(std.math.clamp(@round(scaled), 1.0, 127.0));
    }

    fn fireStep(a: *Arpeggiator, p: *const Params, sample: u32, out: *OutWriter) void {
        var exp_buf: [max_held * 4]Expanded = undefined;
        const n_exp = a.buildExpanded(p.octaves, p.style == .order, &exp_buf);
        if (n_exp == 0) return;

        // Compute exact step duration with swing and fractional accumulator
        const bpm = std.math.clamp(p.bpm, 20.0, 300.0);
        const base_step = a.fs * (60.0 / bpm) * p.rate_div.quarters();
        const sw: f64 = std.math.clamp(@as(f64, p.swing), -0.5, 0.5);
        const swing_mult: f64 = if (a.step_pair == 0)
            (1.0 + sw * (2.0 / 3.0))
        else
            (1.0 - sw * (2.0 / 3.0));
        const exact_step = @max(1.0, base_step * swing_mult) + a.step_frac;
        const step_samples: u32 = @max(@as(u32, 1), @as(u32, @intFromFloat(@floor(exact_step))));
        a.step_frac = exact_step - @as(f64, @floatFromInt(step_samples));

        const gate_f = std.math.clamp(@as(f64, p.gate), 0.1, 2.0);
        const gate_len: u32 = @max(@as(u32, 1), @as(u32, @intFromFloat(@round(base_step * swing_mult * gate_f))));

        switch (p.style) {
            .chord => {
                const pos = a.step_idx % 4;
                for (exp_buf[0..n_exp]) |e| {
                    const v = shapeVel(e.vel, p.vel_mode, pos, 4);
                    a.triggerNote(sample, e.key, v, gate_len, out);
                }
            },
            .up, .order => {
                const idx = a.step_idx % n_exp;
                const e = exp_buf[idx];
                const v = shapeVel(e.vel, p.vel_mode, idx, n_exp);
                a.triggerNote(sample, e.key, v, gate_len, out);
            },
            .down => {
                const pos = a.step_idx % n_exp;
                const idx = n_exp - 1 - pos;
                const e = exp_buf[idx];
                const v = shapeVel(e.vel, p.vel_mode, pos, n_exp);
                a.triggerNote(sample, e.key, v, gate_len, out);
            },
            .up_down => {
                const pat_len: usize = if (n_exp <= 1) 1 else (2 * n_exp - 2);
                const pos = a.step_idx % pat_len;
                const idx = if (pos < n_exp) pos else (pat_len - pos);
                const e = exp_buf[idx];
                const v = shapeVel(e.vel, p.vel_mode, pos, pat_len);
                a.triggerNote(sample, e.key, v, gate_len, out);
            },
            .random => {
                const idx = a.nextRand(n_exp);
                const e = exp_buf[idx];
                const pos = a.step_idx % n_exp;
                const v = shapeVel(e.vel, p.vel_mode, pos, n_exp);
                a.triggerNote(sample, e.key, v, gate_len, out);
            },
        }

        a.step_idx +%= 1;
        a.step_pair ^= 1;
        a.step_rem = step_samples;
    }

    pub fn process(a: *Arpeggiator, p: *const Params, in_evs: []const NoteEv, n_frames: u32, out_buf: []NoteEv) usize {
        var out: OutWriter = .{ .buf = out_buf };

        // Detect hold release transition (true -> false)
        if (a.prev_hold and !p.hold) {
            var k: usize = 0;
            while (k < a.n_held) {
                if (!a.held[k].phys_down) {
                    std.mem.copyForwards(Held, a.held[k .. a.n_held - 1], a.held[k + 1 .. a.n_held]);
                    a.n_held -= 1;
                } else {
                    k += 1;
                }
            }
            if (a.n_held == 0) {
                a.releaseAllSounding(0, &out);
                a.step_idx = 0;
                a.step_pair = 0;
                a.step_rem = 0;
                a.step_frac = 0.0;
            }
        }
        a.prev_hold = p.hold;

        var in_idx: usize = 0;
        var cur: u32 = 0;

        while (cur < n_frames) {
            // 1. Release any sounding notes whose gate expired right at `cur`
            a.releaseDueSounding(cur, &out);

            // 2. Consume all input events timestamped at (or before) `cur`
            while (in_idx < in_evs.len) {
                const ev = in_evs[in_idx];
                const ev_t = if (ev.sample < n_frames) ev.sample else (n_frames - 1);
                if (ev_t > cur) break;
                a.handleInput(ev, p.hold, cur, &out);
                in_idx += 1;
            }

            // 3. Fire arpeggiator step if due at `cur`
            if (a.n_held > 0 and a.step_rem == 0) {
                a.fireStep(p, cur, &out);
            }

            // 4. Advance to next scheduled event or end of block
            var dt: u32 = n_frames - cur;
            if (in_idx < in_evs.len) {
                const ev_t = if (in_evs[in_idx].sample < n_frames) in_evs[in_idx].sample else (n_frames - 1);
                if (ev_t >= cur) dt = @min(dt, ev_t - cur);
            }
            for (a.sounding[0..a.n_sounding]) |s| {
                dt = @min(dt, s.remaining);
            }
            if (a.n_held > 0) {
                dt = @min(dt, a.step_rem);
            }

            if (dt == 0) break;
            cur += dt;
            for (a.sounding[0..a.n_sounding]) |*s| {
                s.remaining -= dt;
            }
            if (a.n_held > 0) {
                a.step_rem -= dt;
            }
        }

        sortEvents(out.buf[0..out.len]);
        return out.len;
    }
};

// ===========================================================================
// 2. Chord
// ===========================================================================

pub const Chord = struct {
    pub const max_shifts = 6;
    pub const max_voices_per_note = max_shifts + 1; // root + up to 6 shifts
    pub const max_pending = 256;
    pub const max_active_groups = 64;

    pub const param = struct {
        pub const shift1 = 0; // -24..24 st (0 = off)
        pub const shift2 = 1;
        pub const shift3 = 2;
        pub const shift4 = 3;
        pub const shift5 = 4;
        pub const shift6 = 5;
        pub const vel1 = 6; // 0..1.5, def 1.0
        pub const vel2 = 7;
        pub const vel3 = 8;
        pub const vel4 = 9;
        pub const vel5 = 10;
        pub const vel6 = 11;
        pub const strum_ms = 12; // 0..80 ms, def 0
    };

    pub const Params = struct {
        shifts: [max_shifts]i8 = .{ 0, 0, 0, 0, 0, 0 },
        vel_scales: [max_shifts]f32 = .{ 1.0, 1.0, 1.0, 1.0, 1.0, 1.0 },
        strum_ms: f32 = 0.0,
    };

    pub fn paramsOf(p: *const [32]f32, bpm: f64) Params {
        _ = bpm;
        var o: Params = .{};
        for (0..max_shifts) |i| {
            o.shifts[i] = @intFromFloat(std.math.clamp(@round(p[param.shift1 + i]), -24.0, 24.0));
            o.vel_scales[i] = std.math.clamp(p[param.vel1 + i], 0.0, 1.5);
        }
        o.strum_ms = std.math.clamp(p[param.strum_ms], 0.0, 80.0);
        return o;
    }

    const PendingOn = struct {
        delay_rem: u32,
        src_key: u8,
        out_key: u8,
        vel: u8,
    };

    const ActiveGroup = struct {
        src_key: u8,
        keys: [max_voices_per_note]u8 = undefined,
        n_keys: u8 = 0,
    };

    fs: f64,
    pending: [max_pending]PendingOn = undefined,
    n_pending: usize = 0,

    groups: [max_active_groups]ActiveGroup = undefined,
    n_groups: usize = 0,

    out_refcount: [128]u8 = @splat(0),

    pub fn init(fs: f64) Chord {
        return .{ .fs = if (fs > 1000.0) fs else 48000.0 };
    }

    pub fn reset(c: *Chord) void {
        c.n_pending = 0;
        c.n_groups = 0;
        c.out_refcount = @splat(0);
    }

    fn findOrCreateGroup(c: *Chord, src_key: u8) ?*ActiveGroup {
        for (c.groups[0..c.n_groups]) |*g| {
            if (g.src_key == src_key) return g;
        }
        if (c.n_groups >= max_active_groups) return null;
        c.groups[c.n_groups] = .{ .src_key = src_key };
        c.n_groups += 1;
        return &c.groups[c.n_groups - 1];
    }

    fn emitVoiceOn(c: *Chord, src_key: u8, out_key: u8, vel: u8, sample: u32, out: *OutWriter) void {
        if (out_key > 127) return;
        const grp = c.findOrCreateGroup(src_key) orelse return;
        if (grp.n_keys >= max_voices_per_note) return;

        // Clean retrigger if already sounding from another voice
        if (c.out_refcount[out_key] > 0) {
            out.emit(.{ .sample = sample, .key = out_key, .vel = 0, .on = false });
        }
        c.out_refcount[out_key] +|= 1;
        grp.keys[grp.n_keys] = out_key;
        grp.n_keys += 1;
        out.emit(.{ .sample = sample, .key = out_key, .vel = @max(@as(u8, 1), vel), .on = true });
    }

    fn releaseSrcKey(c: *Chord, src_key: u8, sample: u32, out: *OutWriter) void {
        // 1. Cancel any still-pending strum voices for this input key
        var pi: usize = 0;
        while (pi < c.n_pending) {
            if (c.pending[pi].src_key == src_key) {
                c.pending[pi] = c.pending[c.n_pending - 1];
                c.n_pending -= 1;
            } else {
                pi += 1;
            }
        }
        // 2. Release every already-sounding voice spawned by this input key
        var gi: usize = 0;
        while (gi < c.n_groups) {
            if (c.groups[gi].src_key == src_key) {
                const grp = c.groups[gi];
                for (grp.keys[0..grp.n_keys]) |ok| {
                    if (c.out_refcount[ok] > 0) {
                        c.out_refcount[ok] -= 1;
                        if (c.out_refcount[ok] == 0) {
                            out.emit(.{ .sample = sample, .key = ok, .vel = 0, .on = false });
                        }
                    }
                }
                c.groups[gi] = c.groups[c.n_groups - 1];
                c.n_groups -= 1;
            } else {
                gi += 1;
            }
        }
    }

    fn handleInput(c: *Chord, ev: NoteEv, p: *const Params, sample: u32, out: *OutWriter) void {
        if (ev.on and ev.vel > 0) {
            // Release any prior instance of the same input key cleanly
            c.releaseSrcKey(ev.key, sample, out);

            // Voice 0: original root note plays immediately
            c.emitVoiceOn(ev.key, ev.key, ev.vel, sample, out);

            const strum_smp: u32 = @intFromFloat(@round(std.math.clamp(@as(f64, p.strum_ms), 0.0, 80.0) * 0.001 * c.fs));
            var active_voice: u32 = 0;
            for (0..max_shifts) |i| {
                const sh = p.shifts[i];
                if (sh == 0) continue;
                const k_i32: i32 = @as(i32, ev.key) + @as(i32, sh);
                if (k_i32 < 0 or k_i32 > 127) continue;
                const scale = std.math.clamp(@as(f64, p.vel_scales[i]), 0.0, 1.5);
                if (scale <= 0.0) continue;
                const v_out: u8 = @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(ev.vel)) * scale), 1.0, 127.0));
                active_voice += 1;
                const delay = active_voice * strum_smp;
                const out_key: u8 = @intCast(k_i32);
                if (delay == 0) {
                    c.emitVoiceOn(ev.key, out_key, v_out, sample, out);
                } else if (c.n_pending < max_pending) {
                    c.pending[c.n_pending] = .{
                        .delay_rem = delay,
                        .src_key = ev.key,
                        .out_key = out_key,
                        .vel = v_out,
                    };
                    c.n_pending += 1;
                }
            }
        } else {
            c.releaseSrcKey(ev.key, sample, out);
        }
    }

    pub fn process(c: *Chord, p: *const Params, in_evs: []const NoteEv, n_frames: u32, out_buf: []NoteEv) usize {
        var out: OutWriter = .{ .buf = out_buf };
        var in_idx: usize = 0;
        var cur: u32 = 0;

        while (cur < n_frames) {
            // 1. Fire any pending strum voices due at `cur`
            var pi: usize = 0;
            while (pi < c.n_pending) {
                if (c.pending[pi].delay_rem == 0) {
                    const item = c.pending[pi];
                    c.pending[pi] = c.pending[c.n_pending - 1];
                    c.n_pending -= 1;
                    c.emitVoiceOn(item.src_key, item.out_key, item.vel, cur, &out);
                } else {
                    pi += 1;
                }
            }

            // 2. Consume input events at `cur`
            while (in_idx < in_evs.len) {
                const ev = in_evs[in_idx];
                const ev_t = if (ev.sample < n_frames) ev.sample else (n_frames - 1);
                if (ev_t > cur) break;
                c.handleInput(ev, p, cur, &out);
                in_idx += 1;
            }

            // 3. Advance to next event or block end
            var dt: u32 = n_frames - cur;
            if (in_idx < in_evs.len) {
                const ev_t = if (in_evs[in_idx].sample < n_frames) in_evs[in_idx].sample else (n_frames - 1);
                if (ev_t >= cur) dt = @min(dt, ev_t - cur);
            }
            for (c.pending[0..c.n_pending]) |item| {
                dt = @min(dt, item.delay_rem);
            }

            if (dt == 0) break;
            cur += dt;
            for (c.pending[0..c.n_pending]) |*item| {
                item.delay_rem -= dt;
            }
        }

        sortEvents(out.buf[0..out.len]);
        return out.len;
    }
};

// ===========================================================================
// 3. Scale Lock
// ===========================================================================

pub const ScaleLock = struct {
    pub const param = struct {
        pub const root = 0; // 0..11 (C..B), def 0
        pub const scale = 1; // 0..8 (matches core.fx.scale_names), def 1 (Major)
        pub const mode = 2; // 0..3 (snap_nearest, fold_up, fold_down, filter_drop), def 0
        pub const transpose = 3; // -24..24 st, def 0
    };

    /// 9 standard scales matching `core.fx.scale_names` and `dsp.tune.Scale` in exact order.
    pub const Scale = enum(u8) {
        chromatic = 0,
        major = 1,
        minor = 2,
        harmonic_minor = 3,
        dorian = 4,
        mixolydian = 5,
        major_pentatonic = 6,
        minor_pentatonic = 7,
        blues = 8,

        pub fn mask(s: Scale) u12 {
            return switch (s) {
                .chromatic => 0xfff,
                .major => bits(&.{ 0, 2, 4, 5, 7, 9, 11 }),
                .minor => bits(&.{ 0, 2, 3, 5, 7, 8, 10 }),
                .harmonic_minor => bits(&.{ 0, 2, 3, 5, 7, 8, 11 }),
                .dorian => bits(&.{ 0, 2, 3, 5, 7, 9, 10 }),
                .mixolydian => bits(&.{ 0, 2, 4, 5, 7, 9, 10 }),
                .major_pentatonic => bits(&.{ 0, 2, 4, 7, 9 }),
                .minor_pentatonic => bits(&.{ 0, 3, 5, 7, 10 }),
                .blues => bits(&.{ 0, 3, 5, 6, 7, 10 }),
            };
        }

        fn bits(comptime xs: []const u4) u12 {
            var m: u12 = 0;
            for (xs) |x| m |= @as(u12, 1) << x;
            return m;
        }
    };

    pub const Mode = enum(u8) {
        snap_nearest = 0,
        fold_up = 1,
        fold_down = 2,
        filter_drop = 3,
    };

    pub const Params = struct {
        root: u8 = 0,
        scale: Scale = .major,
        mode: Mode = .snap_nearest,
        transpose: i8 = 0,
    };

    pub fn paramsOf(p: *const [32]f32, bpm: f64) Params {
        _ = bpm;
        const r: u8 = @intFromFloat(std.math.clamp(@round(p[param.root]), 0.0, 11.0));
        const sc: u8 = @intFromFloat(std.math.clamp(@round(p[param.scale]), 0.0, 8.0));
        const md: u8 = @intFromFloat(std.math.clamp(@round(p[param.mode]), 0.0, 3.0));
        const tr: i8 = @intFromFloat(std.math.clamp(@round(p[param.transpose]), -24.0, 24.0));
        return .{
            .root = r,
            .scale = @enumFromInt(sc),
            .mode = @enumFromInt(md),
            .transpose = tr,
        };
    }

    fs: f64,
    /// Maps each currently held input key (0..127) to the exact emitted output key (or null).
    active_map: [128]?u8 = @splat(null),
    /// Reference count of how many held input keys currently map to each output key.
    out_refcount: [128]u8 = @splat(0),

    pub fn init(fs: f64) ScaleLock {
        return .{ .fs = if (fs > 1000.0) fs else 48000.0 };
    }

    pub fn reset(s: *ScaleLock) void {
        s.active_map = @splat(null);
        s.out_refcount = @splat(0);
    }

    inline fn inScale(key: i32, root: u8, m: u12) bool {
        const rel: u4 = @intCast(@mod(key - @as(i32, root), 12));
        return (m & (@as(u12, 1) << rel)) != 0;
    }

    /// Map an incoming MIDI note to its scale-locked + transposed pitch, or `null` if dropped.
    pub fn mapKey(in_key: u8, p: *const Params) ?u8 {
        const root: u8 = p.root % 12;
        const m = p.scale.mask();
        const k: i32 = @intCast(in_key);
        var mapped: i32 = k;

        if (!inScale(k, root, m)) {
            switch (p.mode) {
                .filter_drop => return null,
                .fold_up => {
                    var d: i32 = 1;
                    while (d <= 11) : (d += 1) {
                        if (inScale(k + d, root, m)) {
                            mapped = k + d;
                            break;
                        }
                    }
                },
                .fold_down => {
                    var d: i32 = 1;
                    while (d <= 11) : (d += 1) {
                        if (inScale(k - d, root, m)) {
                            mapped = k - d;
                            break;
                        }
                    }
                },
                .snap_nearest => {
                    // Find smallest distance; on exact tie prefer downward snap (e.g. C# -> C)
                    var d: i32 = 1;
                    while (d <= 6) : (d += 1) {
                        if (inScale(k - d, root, m)) {
                            mapped = k - d;
                            break;
                        }
                        if (inScale(k + d, root, m)) {
                            mapped = k + d;
                            break;
                        }
                    }
                },
            }
        }

        const transposed = mapped + @as(i32, std.math.clamp(p.transpose, -24, 24));
        return @intCast(std.math.clamp(transposed, 0, 127));
    }

    fn releaseInputKey(s: *ScaleLock, in_key: u8, sample: u32, out: *OutWriter) void {
        if (in_key >= 128) return;
        if (s.active_map[in_key]) |out_key| {
            s.active_map[in_key] = null;
            if (s.out_refcount[out_key] > 0) {
                s.out_refcount[out_key] -= 1;
                if (s.out_refcount[out_key] == 0) {
                    out.emit(.{ .sample = sample, .key = out_key, .vel = 0, .on = false });
                }
            }
        }
    }

    pub fn process(s: *ScaleLock, p: *const Params, in_evs: []const NoteEv, n_frames: u32, out_buf: []NoteEv) usize {
        var out: OutWriter = .{ .buf = out_buf };
        for (in_evs) |ev| {
            const sample = if (n_frames > 0 and ev.sample >= n_frames) (n_frames - 1) else ev.sample;
            if (ev.key >= 128) continue;

            if (ev.on and ev.vel > 0) {
                // Release prior mapping if input key was already held
                s.releaseInputKey(ev.key, sample, &out);

                if (mapKey(ev.key, p)) |out_key| {
                    if (s.out_refcount[out_key] > 0) {
                        out.emit(.{ .sample = sample, .key = out_key, .vel = 0, .on = false });
                    }
                    s.active_map[ev.key] = out_key;
                    s.out_refcount[out_key] +|= 1;
                    out.emit(.{ .sample = sample, .key = out_key, .vel = ev.vel, .on = true });
                }
            } else {
                // Always release the exact pitch emitted on note-on, even if root/scale changed!
                s.releaseInputKey(ev.key, sample, &out);
            }
        }
        sortEvents(out.buf[0..out.len]);
        return out.len;
    }
};

// --------------------------------------------------------------------------- tests

const testing = std.testing;

/// Helper that tracks active MIDI note-on/off balance to verify zero stuck notes.
const NoteTracker = struct {
    counts: [128]i32 = @splat(0),

    fn feed(t: *NoteTracker, evs: []const NoteEv) void {
        for (evs) |e| {
            if (e.on) {
                t.counts[e.key] += 1;
            } else {
                t.counts[e.key] -= 1;
            }
        }
    }

    fn stuckCount(t: *const NoteTracker) usize {
        var n: usize = 0;
        for (t.counts) |c| {
            if (c != 0) n += 1;
        }
        return n;
    }
};

test "midifx Arpeggiator: Up, Down, Up-Down, Octaves, Gate with zero stuck notes" {
    const fs: f64 = 48000.0;
    // At 120 BPM, 1/16 = 0.25 beat = 0.125 s = 6000 samples per step.
    const step: u32 = 6000;

    // 1. Up + 2 octaves on C4(60), E4(64), G4(67)
    {
        var arp = Arpeggiator.init(fs);
        const p: Arpeggiator.Params = .{
            .style = .up,
            .rate_div = .div_1_16,
            .gate = 0.5,
            .octaves = 2,
            .bpm = 120.0,
        };
        const in_on = [_]NoteEv{
            .{ .sample = 0, .key = 64, .vel = 100, .on = true },
            .{ .sample = 0, .key = 60, .vel = 100, .on = true },
            .{ .sample = 0, .key = 67, .vel = 100, .on = true },
        };
        var out: [128]NoteEv = undefined;
        var tracker: NoteTracker = .{};

        // Run 6 steps = 36000 samples
        const n1 = arp.process(&p, &in_on, step * 6, &out);
        tracker.feed(out[0..n1]);

        var played: [16]u8 = undefined;
        var n_played: usize = 0;
        for (out[0..n1]) |e| {
            if (e.on) {
                played[n_played] = e.key;
                n_played += 1;
            }
        }
        const expected = [_]u8{ 60, 64, 67, 72, 76, 79 };
        try testing.expectEqual(@as(usize, 6), n_played);
        try testing.expectEqualSlices(u8, &expected, played[0..6]);

        // Verify gate length == 0.5 * 6000 == 3000 samples on first note
        try testing.expectEqual(@as(u32, 0), out[0].sample);
        try testing.expect(out[0].on);
        try testing.expectEqual(@as(u32, 3000), out[1].sample);
        try testing.expect(!out[1].on);
        try testing.expectEqual(@as(u8, 60), out[1].key);

        // Release all held notes -> zero stuck notes
        const in_off = [_]NoteEv{
            .{ .sample = 0, .key = 60, .vel = 0, .on = false },
            .{ .sample = 0, .key = 64, .vel = 0, .on = false },
            .{ .sample = 0, .key = 67, .vel = 0, .on = false },
        };
        const n2 = arp.process(&p, &in_off, 1000, &out);
        tracker.feed(out[0..n2]);
        try testing.expectEqual(@as(usize, 0), tracker.stuckCount());
    }

    // 2. Down on C4, E4, G4
    {
        var arp = Arpeggiator.init(fs);
        const p: Arpeggiator.Params = .{ .style = .down, .rate_div = .div_1_16, .gate = 0.8, .octaves = 1, .bpm = 120.0 };
        const in_on = [_]NoteEv{
            .{ .sample = 0, .key = 60, .vel = 90, .on = true },
            .{ .sample = 0, .key = 64, .vel = 90, .on = true },
            .{ .sample = 0, .key = 67, .vel = 90, .on = true },
        };
        var out: [64]NoteEv = undefined;
        const n1 = arp.process(&p, &in_on, step * 3, &out);
        var played: [8]u8 = undefined;
        var k: usize = 0;
        for (out[0..n1]) |e| if (e.on) {
            played[k] = e.key;
            k += 1;
        };
        try testing.expectEqualSlices(u8, &[_]u8{ 67, 64, 60 }, played[0..k]);
    }

    // 3. Up-Down on C4, E4, G4 -> 60, 64, 67, 64, 60
    {
        var arp = Arpeggiator.init(fs);
        const p: Arpeggiator.Params = .{ .style = .up_down, .rate_div = .div_1_16, .gate = 1.5, .octaves = 1, .bpm = 120.0 };
        const in_on = [_]NoteEv{
            .{ .sample = 0, .key = 60, .vel = 90, .on = true },
            .{ .sample = 0, .key = 64, .vel = 90, .on = true },
            .{ .sample = 0, .key = 67, .vel = 90, .on = true },
        };
        var out: [64]NoteEv = undefined;
        var tracker: NoteTracker = .{};
        const n1 = arp.process(&p, &in_on, step * 5, &out);
        tracker.feed(out[0..n1]);
        var played: [8]u8 = undefined;
        var k: usize = 0;
        for (out[0..n1]) |e| if (e.on) {
            played[k] = e.key;
            k += 1;
        };
        try testing.expectEqualSlices(u8, &[_]u8{ 60, 64, 67, 64, 60 }, played[0..k]);

        // Even with gate = 1.5 (legato overlap), releasing all keys leaves zero stuck notes!
        const in_off = [_]NoteEv{
            .{ .sample = 100, .key = 60, .vel = 0, .on = false },
            .{ .sample = 100, .key = 64, .vel = 0, .on = false },
            .{ .sample = 100, .key = 67, .vel = 0, .on = false },
        };
        const n2 = arp.process(&p, &in_off, 500, &out);
        tracker.feed(out[0..n2]);
        try testing.expectEqual(@as(usize, 0), tracker.stuckCount());
    }
}

test "midifx Arpeggiator: Hold latches after key release and cleans up when turned off" {
    const fs: f64 = 48000.0;
    const step: u32 = 6000;
    var arp = Arpeggiator.init(fs);
    var p: Arpeggiator.Params = .{ .style = .up, .rate_div = .div_1_16, .gate = 0.8, .hold = true, .bpm = 120.0 };
    var out: [64]NoteEv = undefined;
    var tracker: NoteTracker = .{};

    // Press and release C4 + G4 within 200 samples
    const press_release = [_]NoteEv{
        .{ .sample = 0, .key = 60, .vel = 100, .on = true },
        .{ .sample = 0, .key = 67, .vel = 100, .on = true },
        .{ .sample = 200, .key = 60, .vel = 0, .on = false },
        .{ .sample = 200, .key = 67, .vel = 0, .on = false },
    };
    const n1 = arp.process(&p, &press_release, step * 2, &out);
    tracker.feed(out[0..n1]);

    // Still playing latched notes in next block with zero input events!
    const n2 = arp.process(&p, &.{}, step * 2, &out);
    tracker.feed(out[0..n2]);
    var ons: usize = 0;
    for (out[0..n2]) |e| if (e.on) {
        ons += 1;
    };
    try testing.expectEqual(@as(usize, 2), ons);

    // Turn hold OFF -> releases all sounding notes immediately with zero stuck notes
    p.hold = false;
    const n3 = arp.process(&p, &.{}, 512, &out);
    tracker.feed(out[0..n3]);
    try testing.expectEqual(@as(usize, 0), tracker.stuckCount());
}

test "midifx Chord: 3-note triad + strum delay + clean note-off (including short staccato)" {
    const fs: f64 = 48000.0;
    var ch = Chord.init(fs);
    const p: Chord.Params = .{
        .shifts = .{ 4, 7, 0, 0, 0, 0 }, // Major triad: root, +4, +7
        .vel_scales = .{ 0.9, 0.8, 1, 1, 1, 1 },
        .strum_ms = 20.0, // 960 samples between voices
    };
    var out: [64]NoteEv = undefined;
    var tracker: NoteTracker = .{};

    // Press C4(60) at sample 0, release at sample 4000 (after all 3 voices started at 0, 960, 1920)
    const evs1 = [_]NoteEv{
        .{ .sample = 0, .key = 60, .vel = 100, .on = true },
        .{ .sample = 4000, .key = 60, .vel = 0, .on = false },
    };
    const n1 = ch.process(&p, &evs1, 5000, &out);
    tracker.feed(out[0..n1]);

    // Expect 3 note-ons at 0, 960, 1920 and 3 note-offs at 4000
    try testing.expectEqual(@as(usize, 6), n1);
    try testing.expectEqual(@as(u32, 0), out[0].sample);
    try testing.expectEqual(@as(u8, 60), out[0].key);
    try testing.expect(out[0].on);
    try testing.expectEqual(@as(u8, 100), out[0].vel);

    try testing.expectEqual(@as(u32, 960), out[1].sample);
    try testing.expectEqual(@as(u8, 64), out[1].key);
    try testing.expect(out[1].on);
    try testing.expectEqual(@as(u8, 90), out[1].vel);

    try testing.expectEqual(@as(u32, 1920), out[2].sample);
    try testing.expectEqual(@as(u8, 67), out[2].key);
    try testing.expect(out[2].on);
    try testing.expectEqual(@as(u8, 80), out[2].vel);

    for (out[3..6]) |e| {
        try testing.expectEqual(@as(u32, 4000), e.sample);
        try testing.expect(!e.on);
    }
    try testing.expectEqual(@as(usize, 0), tracker.stuckCount());

    // Short staccato note (released at 500 samples, BEFORE +4 and +7 strum voices fire):
    // Pending voices must be cancelled cleanly so zero stuck notes occur!
    const evs2 = [_]NoteEv{
        .{ .sample = 0, .key = 62, .vel = 100, .on = true },
        .{ .sample = 500, .key = 62, .vel = 0, .on = false },
    };
    const n2 = ch.process(&p, &evs2, 4000, &out);
    tracker.feed(out[0..n2]);
    try testing.expectEqual(@as(usize, 2), n2); // Only root on & root off
    try testing.expectEqual(@as(usize, 0), tracker.stuckCount());
}

test "midifx ScaleLock: C-Major snap, filter-drop, and mid-note root change releases cleanly" {
    const fs: f64 = 48000.0;
    var sl = ScaleLock.init(fs);
    var out: [32]NoteEv = undefined;
    var tracker: NoteTracker = .{};

    // 1. C Major snap_nearest: C#4 (61) snaps cleanly to C4 (60), fold_up snaps to D4 (62)
    var p_snap: ScaleLock.Params = .{ .root = 0, .scale = .major, .mode = .snap_nearest };
    try testing.expectEqual(@as(?u8, 60), ScaleLock.mapKey(61, &p_snap));
    try testing.expectEqual(@as(?u8, 64), ScaleLock.mapKey(64, &p_snap)); // E4 untouched

    const p_up: ScaleLock.Params = .{ .root = 0, .scale = .major, .mode = .fold_up };
    try testing.expectEqual(@as(?u8, 62), ScaleLock.mapKey(61, &p_up)); // C#4 -> D4

    // 2. filter_drop drops out-of-scale C#4 (61), keeps E4 (64)
    const p_drop: ScaleLock.Params = .{ .root = 0, .scale = .major, .mode = .filter_drop };
    const in_drop = [_]NoteEv{
        .{ .sample = 0, .key = 61, .vel = 100, .on = true },
        .{ .sample = 10, .key = 64, .vel = 100, .on = true },
        .{ .sample = 100, .key = 61, .vel = 0, .on = false },
        .{ .sample = 110, .key = 64, .vel = 0, .on = false },
    };
    const nd = sl.process(&p_drop, &in_drop, 256, &out);
    tracker.feed(out[0..nd]);
    try testing.expectEqual(@as(usize, 2), nd);
    try testing.expectEqual(@as(u8, 64), out[0].key);
    try testing.expect(out[0].on);
    try testing.expectEqual(@as(u8, 64), out[1].key);
    try testing.expect(!out[1].on);
    try testing.expectEqual(@as(usize, 0), tracker.stuckCount());

    // 3. Change root AND mode mid-note: C#4 plays in C Major fold_up (emits D4 = 62),
    //    then root changes to F# and mode to filter_drop before note-off arrives.
    //    Note-off MUST still release D4 (62) with zero stuck notes!
    const on_ev = [_]NoteEv{.{ .sample = 0, .key = 61, .vel = 110, .on = true }};
    const n_on = sl.process(&p_up, &on_ev, 128, &out);
    tracker.feed(out[0..n_on]);
    try testing.expectEqual(@as(usize, 1), n_on);
    try testing.expectEqual(@as(u8, 62), out[0].key);
    try testing.expect(out[0].on);

    p_snap.root = 6; // F#
    p_snap.mode = .filter_drop;
    p_snap.transpose = 5;
    const off_ev = [_]NoteEv{.{ .sample = 20, .key = 61, .vel = 0, .on = false }};
    const n_off = sl.process(&p_snap, &off_ev, 128, &out);
    tracker.feed(out[0..n_off]);
    try testing.expectEqual(@as(usize, 1), n_off);
    try testing.expectEqual(@as(u8, 62), out[0].key);
    try testing.expect(!out[0].on);
    try testing.expectEqual(@as(usize, 0), tracker.stuckCount());
}

test "midifx: paramsOf decodes all 3 processors cleanly" {
    var raw: [32]f32 = @splat(0.0);
    raw[Arpeggiator.param.style] = 2.0; // up_down
    raw[Arpeggiator.param.rate_div] = 4.0; // 1/16T
    raw[Arpeggiator.param.gate] = 1.2;
    raw[Arpeggiator.param.octaves] = 3.0;
    raw[Arpeggiator.param.swing] = 0.25;
    raw[Arpeggiator.param.hold] = 1.0;
    raw[Arpeggiator.param.vel_mode] = 2.0; // ramp
    const ap = Arpeggiator.paramsOf(&raw, 128.0);
    try testing.expectEqual(Arpeggiator.Style.up_down, ap.style);
    try testing.expectEqual(Arpeggiator.RateDiv.div_1_16t, ap.rate_div);
    try testing.expectEqual(@as(u8, 3), ap.octaves);
    try testing.expect(ap.hold);
    try testing.expectEqual(Arpeggiator.VelMode.ramp, ap.vel_mode);

    raw = @splat(0.0);
    raw[Chord.param.shift1] = 3.0;
    raw[Chord.param.shift2] = 7.0;
    raw[Chord.param.vel1] = 0.85;
    raw[Chord.param.vel2] = 0.75;
    raw[Chord.param.strum_ms] = 15.0;
    const cp = Chord.paramsOf(&raw, 120.0);
    try testing.expectEqual(@as(i8, 3), cp.shifts[0]);
    try testing.expectEqual(@as(i8, 7), cp.shifts[1]);
    try testing.expectApproxEqAbs(@as(f32, 15.0), cp.strum_ms, 1e-6);

    raw = @splat(0.0);
    raw[ScaleLock.param.root] = 9.0; // A
    raw[ScaleLock.param.scale] = 2.0; // minor
    raw[ScaleLock.param.mode] = 3.0; // filter_drop
    raw[ScaleLock.param.transpose] = -12.0;
    const sp = ScaleLock.paramsOf(&raw, 120.0);
    try testing.expectEqual(@as(u8, 9), sp.root);
    try testing.expectEqual(ScaleLock.Scale.minor, sp.scale);
    try testing.expectEqual(ScaleLock.Mode.filter_drop, sp.mode);
    try testing.expectEqual(@as(i8, -12), sp.transpose);
}
