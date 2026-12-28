//! D193: every value can be reset, copied, pasted and typed, in one place for every panel.
//!
//!   double-click                     back to its initial value (one undo step)
//!   ⌘C / Ctrl+C over a value         copies it, number and unit; nothing has to be selected
//!   ⌘V / Ctrl+V over a value         pastes a number: units are converted, the range is kept
//!   ⏎ over a value, or a digit 1–9   type a value (⏎ / Tab sets, Esc cancels, ⌫ on the empty
//!                                    field resets); a click on a volume or pan field too (D154)
//!   Tab, then ⌘C ⌘V ⏎ ↑ ↓            the same on the focused control; ↑ ↓ nudge (⇧ fine)
//!
//! `read` maps a hit target to its value (range, initial value, unit) and `write` turns a new
//! value into the edit the control itself would make. A panel gets all of the above by having a
//! row in both; a number drawn beside its bar joins in with the kit's `value_of`.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const pui = @import("params_ui.zig");
const states = @import("states_ui.zig");

const sh = @import("shaper_ui.zig");

const View = vw.View;
const Target = vw.Target;
const Rect = draw.Rect;
const Tick = core.Tick;
const F = core.fx;
const tpq = core.time.ticks_per_quarter;

pub const Unit = enum {
    none,
    db,
    /// Stored as a fraction (1 = 100 %).
    percent,
    /// Stored as 0..100.
    percent100,
    hz,
    ms,
    s,
    st,
    ct,
    bpm,
    pan,
    ratio,
    /// Stored as a fraction of a turn.
    turn,
    /// Stored 0..1, shown 0..127.
    midi7,
    q,
    /// A position in the song / a length, ticks (shown bar.beat.sixteenth).
    bbs,
    bars,
    /// A position in an audio clip, beats from 1.
    beat_pos,
    /// One of `choices` (x = its index).
    choice,
    /// A plug-in's own text; x is normalised.
    host,
    /// The Synth Station's own text (units depend on types and sync); x is normalised.
    station,
};

pub const Val = struct {
    x: f64,
    /// null: the value has no initial value (or cannot be changed here).
    def: ?f64 = null,
    min: f64 = 0,
    max: f64 = 1,
    unit: Unit = .none,
    name: []const u8 = "Value",
    choices: []const []const u8 = &.{},
    /// Rounded to this step when written (0 = as is).
    step: f64 = 0,
    log: bool = false,
    /// Beats per bar (bbs / bars).
    bpb: u32 = 4,
    /// `host`: the parameter whose text this is.
    addr: ?core.project.ParamAddr = null,
    writable: bool = true,
};

pub const State = struct {
    edit: ?struct { target: Target, buf: [24]u8 = undefined, len: u8 = 0 } = null,
    /// The last value copied: pasting its text again keeps full precision.
    copied: struct { text: [48]u8 = undefined, len: u8 = 0, x: f64 = 0, unit: Unit = .none } = .{},
    /// ⌘V was pressed over this value; its text comes as the next text event.
    paste: ?struct { target: Target, frames: u8 = 0 } = null,
    /// The brief confirmation beside the control.
    flash: struct { text: [96]u8 = undefined, len: u8 = 0, frames: u16 = 0, rect: Rect = .{}, at: Rect = .{} } = .{},
    /// Numbers drawn beside their control this frame (kit `value_of`).
    labels: std.ArrayList(vw.Node) = .empty,
    /// The coalesce key of the last edit since a single press: a control that already moved on
    /// the first click of a double-click folds the reset into the same undo step.
    press_key: u64 = 0,
};

/// Frames the confirmation stays (about 1.5 s at 60 Hz).
pub const flash_frames: u16 = 90;

// ------------------------------------------------------------------ read / write

fn dev(p: *const core.Project, id: core.Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    return &p.tracks.items[loc.track].devices.items[loc.device];
}

fn ofSpec(s: F.Spec, x: f32) Val {
    const eq = std.mem.eql;
    var out = Val{ .x = x, .def = s.def, .min = s.min, .max = s.max, .name = s.name, .log = s.scale == .log };
    out.unit = if (eq(u8, s.unit, "dB")) .db else if (eq(u8, s.unit, "%")) .percent else if (eq(u8, s.unit, "Hz")) .hz else if (eq(u8, s.unit, "ms")) .ms else if (eq(u8, s.unit, "s")) .s else if (eq(u8, s.unit, "st")) .st else if (eq(u8, s.unit, "ct")) .ct else if (eq(u8, s.unit, ":1")) .ratio else .none;
    switch (s.scale) {
        .choice => {
            out.unit = .choice;
            out.choices = s.choices;
        },
        .toggle => {
            out.unit = .choice;
            out.choices = &.{ "Off", "On" };
        },
        else => {},
    }
    return out;
}

/// The value a target shows, or null when it is not a value.
pub fn read(v: *const View, p: *const core.Project, t: Target) ?Val {
    switch (t) {
        .gain, .mix_fader => |id| {
            const tr = &p.tracks.items[p.trackIndex(id) orelse return null];
            return .{ .x = @max(vw.gain_min, tr.gain_db), .def = 0, .min = vw.gain_min, .max = vw.gain_max, .unit = .db, .name = "Volume", .step = 0.1 };
        },
        .pan => |id| {
            const tr = &p.tracks.items[p.trackIndex(id) orelse return null];
            return .{ .x = tr.pan, .def = 0, .min = -1, .max = 1, .unit = .pan, .name = "Pan", .step = 0.01 };
        },
        .width => |id| {
            const tr = &p.tracks.items[p.trackIndex(id) orelse return null];
            return .{ .x = tr.width, .def = 1, .min = 0, .max = 2, .unit = .percent, .name = "Width", .step = 0.01 };
        },
        .send => |s| {
            const tr = &p.tracks.items[p.trackIndex(s.track) orelse return null];
            const m = @import("mixer_ui.zig");
            var x: f64 = m.send_min;
            for (tr.sends) |sd| if (sd.target == s.ret) {
                x = @max(m.send_min, sd.gain_db);
            };
            return .{ .x = x, .def = m.send_min, .min = m.send_min, .max = m.send_max, .unit = .db, .name = "Send", .step = 0.1 };
        },
        .mix_crossfader => return .{ .x = p.crossfader, .def = 0, .min = -1, .max = 1, .unit = .pan, .name = "Crossfader", .step = 0.01 },
        .tempo => return .{ .x = p.tempo_bpm, .def = 120, .min = 20, .max = 999, .unit = .bpm, .name = "Tempo", .step = 0.01 },
        .position => return .{ .x = @floatFromInt(v.status.playhead), .def = 0, .min = 0, .max = 1e12, .unit = .bbs, .name = "Position", .bpb = p.beats_per_bar, .step = 1 },
        .live => |h| switch (h.kind) {
            .loop_start => return .{ .x = @floatFromInt(v.status.loop_start), .def = 0, .min = 0, .max = 1e12, .unit = .bbs, .name = "Loop start", .bpb = p.beats_per_bar, .step = 1 },
            .loop_len => return .{ .x = @floatFromInt(v.status.loop_end - v.status.loop_start), .def = @floatFromInt(tpq * @as(Tick, p.beats_per_bar) * 4), .min = @floatFromInt(@divTrunc(tpq, 4)), .max = 1e12, .unit = .bars, .name = "Loop length", .bpb = p.beats_per_bar, .step = 1 },
            else => return null,
        },
        .fx_param => |r| return if (vw.station.valueOf(p, r.dev, r.param)) |x| x else fxVal(p, r.dev, r.param),
        .station => |h| return vw.station.valueOfHit(p, h.dev, h.code),
        .rv_knob => |r| return fxVal(p, r.dev, r.param),
        .lab => |c| {
            const r = @import("lab_ui.zig").paramOf(v, c) orelse return null;
            return fxVal(p, v.lab.dev, r);
        },
        .pad_param => |r| {
            const l = core.project.findPad(p, r.pad) orelse return null;
            if (r.param >= F.pad_specs.len) return null;
            return ofSpec(F.pad_specs[r.param], p.tracks.items[l.track].pads.items[l.index].p[r.param]);
        },
        .rack_choke => |id| {
            const l = core.project.findPad(p, id) orelse return null;
            return .{ .x = @floatFromInt(p.tracks.items[l.track].pads.items[l.index].choke), .def = 0, .min = 0, .max = 16, .name = "Choke group", .step = 1 };
        },
        .shaper_param => |r| {
            const m = shape(v, p, r.target) orelse return null;
            const ss = core.project.moduleSpecs(m.target);
            return if (r.param < ss.len) ofSpec(ss[r.param], m.p[r.param]) else null;
        },
        .shape_depth, .shape_phase => |id| {
            const m = shape(v, p, id) orelse return null;
            return if (t == .shape_depth) .{ .x = m.depth, .def = 1, .unit = .percent, .name = "Depth" } else .{ .x = m.phase, .def = 0, .unit = .turn, .name = "Phase" };
        },
        .mod_macro => |id| {
            const l = p.findModulator(id) orelse return null;
            return .{ .x = p.tracks.items[l.track].modulators.items[l.index].value, .def = 0, .unit = .percent, .name = "Macro" };
        },
        .eq_ctl => |c| {
            const d = dev(p, c.dev) orelse return null;
            if (c.band >= d.eq.len) return null;
            const b = d.eq[c.band];
            const none: core.EqBand = .{};
            return switch (@as(vw.eq.Ctl, @enumFromInt(c.ctl))) {
                .freq => .{ .x = b.freq_hz, .def = vw.default_band_hz[c.band], .min = 10, .max = 30_000, .unit = .hz, .name = "Frequency", .log = true },
                .gain => .{ .x = b.gain_db, .def = 0, .min = -30, .max = 30, .unit = .db, .name = "Gain", .step = 0.01 },
                .q => .{ .x = b.q, .def = if (core.project.eqIsCut(b.kind)) 0.707 else 1, .min = 0.025, .max = 40, .unit = .q, .name = "Q", .log = true },
                .thresh => .{ .x = b.dyn_thresh_db, .def = none.dyn_thresh_db, .min = -80, .max = 0, .unit = .db, .name = "Threshold" },
                .range => .{ .x = b.dyn_range_db, .def = none.dyn_range_db, .min = -30, .max = 30, .unit = .db, .name = "Range" },
                .attack => .{ .x = b.dyn_attack_ms, .def = none.dyn_attack_ms, .min = 0.1, .max = 500, .unit = .ms, .name = "Attack", .log = true },
                .release => .{ .x = b.dyn_release_ms, .def = none.dyn_release_ms, .min = 1, .max = 5000, .unit = .ms, .name = "Release", .log = true },
                else => null,
            };
        },
        .eq_cfg => |c| {
            const d = dev(p, c.dev) orelse return null;
            return switch (@as(vw.eq.Cfg, @enumFromInt(c.ctl))) {
                .scale => .{ .x = d.eq_cfg.gain_scale, .def = 1, .min = 0, .max = 2, .unit = .percent, .name = "Gain scale", .step = 0.01 },
                .out_gain => .{ .x = d.eq_cfg.out_gain_db, .def = 0, .min = -36, .max = 36, .unit = .db, .name = "Output", .step = 0.1 },
                .out_pan => .{ .x = d.eq_cfg.out_pan, .def = 0, .min = -1, .max = 1, .unit = .pan, .name = "Output pan" },
                else => null,
            };
        },
        .clip_gain_bar, .clip_gain => |id| return clipGain(p, id),
        .clip_gain_step => |s| return if (s.delta == 0) clipGain(p, s.clip) else null,
        .clip_transpose => |s| return if (s.delta == 0) clipPitch(p, s.clip, true) else null,
        .clip_beats => |s| return if (s.delta == 0 and s.what == 2) clipEnv(p, s.clip) else null,
        .clip_loop_step => |s| return if (s.delta == 0) vw.devices.loopVal(p, s.clip, s.what) else null,
        .cv => |h| return switch (h.part) {
            .transpose => clipPitch(p, h.id, true),
            .detune => clipPitch(p, h.id, false),
            .tenv => clipEnv(p, h.id),
            .seg_bpm => .{ .x = vw.clip_view.segmentBpm(v, p) orelse return null, .min = 20, .max = 999, .unit = .bpm, .name = "Segment BPM", .step = 0.01 },
            else => null,
        },
        .cvm => |h| {
            const s = vw.clip_view_midi.selValues(p, &v.pr);
            if (s.n == 0) return null;
            return switch (h.part) {
                .vel => .{ .x = s.vel, .def = 100.0 / 127.0, .min = 1.0 / 127.0, .unit = .midi7, .step = 1.0 / 127.0, .name = "Velocity" },
                .vel_range => .{ .x = s.range, .def = 0, .min = -1, .unit = .midi7, .step = 1.0 / 127.0, .name = "Velocity deviation" },
                .chance => .{ .x = s.chance, .def = 1, .unit = .percent, .name = "Chance", .step = 0.01 },
                .release => .{ .x = s.release, .def = 64.0 / 127.0, .unit = .midi7, .step = 1.0 / 127.0, .name = "Release velocity" },
                else => null,
            };
        },
        .piano_vel => |id| {
            if (v.pr.lane != .velocity) return null;
            const l = core.project.findNote(p, id) orelse return null;
            return .{ .x = p.tracks.items[l.track].notes.items[l.index].velocity, .def = 100.0 / 127.0, .min = 1.0 / 127.0, .unit = .midi7, .step = 1.0 / 127.0, .name = "Velocity" };
        },
        .plugin_param => |r| {
            const prov = v.plugin_params orelse return null;
            const prm = prov.get(prov.ctx, r.dev, r.index) orelse return null;
            return pluginVal(v, r.dev, prm.id, prm.value);
        },
        .panel_param => |r| {
            if (r.kind != .knob and r.kind != .slider) return null;
            return pluginVal(v, r.dev, r.param, vw.panels.paramValue(v.plugin_params, r.dev, r.param) orelse return null);
        },
        else => return null,
    }
}

fn fxVal(p: *const core.Project, id: core.Id, param: u32) ?Val {
    const d = dev(p, id) orelse return null;
    const ss = F.specs(core.project.fxKind(d.kind) orelse return null);
    return if (param < ss.len) ofSpec(ss[param], d.fx[param]) else null;
}

fn shape(v: *const View, p: *const core.Project, id: core.Id) ?core.project.Shape {
    return sh.pendingShape(v, id, sh.shapeOf(p, id) orelse return null);
}

fn clipOf(p: *const core.Project, id: core.Id) ?*const core.Clip {
    const l = p.findClip(id) orelse return null;
    return &p.tracks.items[l.track].clips.items[l.clip];
}

fn clipGain(p: *const core.Project, id: core.Id) ?Val {
    const c = clipOf(p, id) orelse return null;
    return .{ .x = c.gain_db, .def = 0, .min = -70, .max = 24, .unit = .db, .name = "Clip gain", .step = 0.1 };
}

fn clipPitch(p: *const core.Project, id: core.Id, semis: bool) ?Val {
    const c = clipOf(p, id) orelse return null;
    return if (semis) .{ .x = @floatFromInt(c.warp.transpose), .def = 0, .min = -48, .max = 48, .unit = .st, .name = "Transpose", .step = 1 } else .{ .x = c.warp.detune, .def = 0, .min = -50, .max = 50, .unit = .ct, .name = "Detune", .step = 1 };
}

fn clipEnv(p: *const core.Project, id: core.Id) ?Val {
    const c = clipOf(p, id) orelse return null;
    return .{ .x = c.warp.transient_env, .def = 100, .min = 0, .max = 100, .unit = .percent100, .name = "Transient envelope", .step = 1 };
}

fn pluginVal(v: *const View, id: core.Id, param: u32, x: f32) Val {
    const addr: core.project.ParamAddr = .{ .owner = id, .param = param };
    const d: ?T.ParamDesc = if (v.param_info) |pi| pi.describe(pi.ctx, addr) else null;
    return .{ .x = x, .def = if (d) |q| q.default else null, .unit = .host, .name = if (d) |q| q.name else "Parameter", .addr = addr };
}

/// Sets a value the way its own control would (clamped, rounded to its step).
pub fn write(v: *View, p: *const core.Project, t: Target, x_in: f64, key: u64) void {
    const val = read(v, p, t) orelse return;
    if (!val.writable) return;
    var x = x_in;
    if (val.step > 0) x = @round(x / val.step) * val.step;
    x = std.math.clamp(x, val.min, val.max);
    const f: f32 = if (val.unit == .station) vw.station.realOf(val.addr.?.param, @floatCast(x)) else @floatCast(x);
    if (pui.ofTarget(v, p, t)) |addr| if (val.unit != .host) if (pui.field(p, addr)) |fd| { // touch / latch automation
        const u: f32 = if (fd == .fx) F.toNorm(F.specs(core.project.fxKind(dev(p, addr.owner).?.kind).?)[addr.param], f) else pui.fromReal(fd, f);
        v.req(.{ .param_gesture = .{ .addr = addr, .value = pui.current(v, p, addr) orelse u, .gesture = .begin } });
        v.req(.{ .param_gesture = .{ .addr = addr, .value = u, .gesture = .end } });
    };
    switch (t) {
        .gain, .mix_fader => |id| v.edit(.{ .set_track_gain = .{ .track = id, .db = f } }, key),
        .pan => |id| v.edit(.{ .set_track_pan = .{ .track = id, .pan = f } }, key),
        .width => |id| v.edit(.{ .set_track_width = .{ .track = id, .width = f } }, key),
        .send => |s| {
            const m = @import("mixer_ui.zig");
            const cur = for (p.tracks.items[p.trackIndex(s.track).?].sends) |sd| {
                if (sd.target == s.ret) break sd;
            } else null;
            if (x <= m.send_min) {
                if (cur != null) v.edit(.{ .remove_send = .{ .track = s.track, .target = s.ret } }, key);
            } else v.edit(.{ .set_send = .{ .track = s.track, .target = s.ret, .db = f, .pre = if (cur) |c| c.pre else false } }, key);
        },
        .mix_crossfader => v.edit(.{ .set_crossfader = .{ .value = f } }, key),
        .tempo => v.edit(.{ .set_tempo = .{ .bpm = x } }, key),
        .position => v.req(.{ .transport = .{ .locate = @intFromFloat(x) } }),
        .live => |h| {
            const s = v.status;
            const tick: Tick = @intFromFloat(x);
            v.req(.{ .transport = .{ .set_loop = if (h.kind == .loop_start) .{ .start = tick, .end = tick + (s.loop_end - s.loop_start), .coalesce = key } else .{ .start = s.loop_start, .end = s.loop_start + tick, .coalesce = key } } });
        },
        .fx_param => |r| v.edit(.{ .set_fx_param = .{ .device = r.dev, .param = r.param, .value = f } }, key),
        .station => |h| vw.station.setHit(v, p, h.dev, h.code, f, key),
        .rv_knob => |r| v.edit(.{ .set_fx_param = .{ .device = r.dev, .param = r.param, .value = f } }, key),
        .lab => |c| v.edit(.{ .set_fx_param = .{ .device = v.lab.dev, .param = @import("lab_ui.zig").paramOf(v, c).?, .value = f } }, key),
        .pad_param => |r| v.edit(.{ .set_pad_param = .{ .pad = r.pad, .param = r.param, .value = f } }, key),
        .rack_choke => |id| v.edit(.{ .set_pad = .{ .pad = id, .choke = @intFromFloat(x) } }, key),
        .shaper_param => |r| v.edit(.{ .set_shaper_param = .{ .target = r.target, .param = r.param, .value = f } }, key),
        .shape_depth, .shape_phase => |id| {
            var s = shape(v, p, id).?;
            if (t == .shape_depth) s.depth = f else s.phase = @min(f, 0.9999);
            sh.setShape(v, id, s, key);
        },
        .mod_macro => |id| v.edit(.{ .set_macro_value = .{ .modulator = id, .value = f } }, key),
        .eq_ctl => |c| {
            var b = v.pendingBand(c.dev, c.band, dev(p, c.dev).?.eq[c.band]);
            switch (@as(vw.eq.Ctl, @enumFromInt(c.ctl))) {
                .freq => b.freq_hz = f,
                .gain => b.gain_db = f,
                .q => b.q = f,
                .thresh => b.dyn_thresh_db = f,
                .range => b.dyn_range_db = f,
                .attack => b.dyn_attack_ms = f,
                .release => b.dyn_release_ms = f,
                else => return,
            }
            v.edit(.{ .set_eq_band = .{ .device = c.dev, .band = c.band, .value = b } }, key);
        },
        .eq_cfg => |c| {
            var cfg = dev(p, c.dev).?.eq_cfg;
            switch (@as(vw.eq.Cfg, @enumFromInt(c.ctl))) {
                .scale => cfg.gain_scale = f,
                .out_gain => cfg.out_gain_db = f,
                .out_pan => cfg.out_pan = f,
                else => return,
            }
            v.edit(.{ .set_eq_config = .{ .device = c.dev, .value = cfg } }, key);
        },
        .clip_gain_bar, .clip_gain => |id| v.edit(.{ .set_clip_gain = .{ .clip = id, .db = f } }, key),
        .clip_gain_step => |s| v.edit(.{ .set_clip_gain = .{ .clip = s.clip, .db = f } }, key),
        .clip_transpose => |s| setPitch(v, p, s.clip, f, null, key),
        .clip_beats => |s| setEnv(v, p, s.clip, f, key),
        .clip_loop_step => |s| vw.devices.setLoopVal(v, p, s.clip, s.what, x, key),
        .cv => |h| switch (h.part) {
            .transpose => setPitch(v, p, h.id, f, null, key),
            .detune => setPitch(v, p, h.id, null, f, key),
            .tenv => setEnv(v, p, h.id, f, key),
            .seg_bpm => vw.clip_view.setSegmentBpm(v, p, x, if (key != 0) key else v.dragKey(0xC5, h.id)),
            else => {},
        },
        .cvm => |h| vw.clip_view_midi.setSel(v, p, h.part, f, key),
        .piano_vel => |id| v.edit(.{ .set_note_velocity = .{ .note = id, .velocity = f } }, key),
        .plugin_param, .panel_param => {
            const a = val.addr.?;
            v.req(.{ .plugin_param = .{ .device = a.owner, .param = a.param, .value = @floatCast(val.x), .gesture = .begin } });
            v.req(.{ .plugin_param = .{ .device = a.owner, .param = a.param, .value = f, .gesture = .end } });
        },
        else => {},
    }
}

fn setPitch(v: *View, p: *const core.Project, id: core.Id, st: ?f32, ct: ?f32, key: u64) void {
    const c = clipOf(p, id) orelse return;
    v.edit(.{ .set_clip_pitch = .{ .clip = id, .transpose = if (st) |x| @intFromFloat(x) else c.warp.transpose, .detune = ct orelse c.warp.detune } }, key);
}

fn setEnv(v: *View, p: *const core.Project, id: core.Id, env: f32, key: u64) void {
    const c = clipOf(p, id) orelse return;
    v.edit(.{ .set_clip_beats = .{ .clip = id, .preserve = c.warp.preserve, .loop = c.warp.transient_loop, .envelope = env } }, key);
}

// ------------------------------------------------------------------ text

/// `x` with at most `dec` decimals, trailing zeros dropped down to `keep` decimals.
fn num(buf: []u8, x: f64, dec: usize, keep: usize) []const u8 {
    const p10 = std.math.pow(f64, 10, @floatFromInt(dec));
    var r = @round(x * p10) / p10;
    if (r == 0) r = 0; // no "-0"
    const s = std.fmt.bufPrint(buf, "{d:.[1]}", .{ r, dec }) catch return "";
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return s;
    var n = s.len;
    while (n > dot + 1 + keep and s[n - 1] == '0') n -= 1;
    return s[0..if (n == dot + 1) dot else n];
}

/// Number and unit, as copied and as shown in the confirmation ("-6.0 dB", "1.25 kHz", "25L").
pub fn format(v: *const View, val: Val, x: f64, buf: []u8) []const u8 {
    var b: [48]u8 = undefined;
    const p = std.fmt.bufPrint;
    return switch (val.unit) {
        .none => p(buf, "{s}", .{num(&b, x, 3, 0)}),
        .db => p(buf, "{s} dB", .{num(&b, x, 2, 1)}),
        .percent => p(buf, "{s} %", .{num(&b, x * 100, 1, 0)}),
        .percent100 => p(buf, "{s} %", .{num(&b, x, 1, 0)}),
        .hz => if (x >= 1000) p(buf, "{s} kHz", .{num(&b, x / 1000, 3, 0)}) else p(buf, "{s} Hz", .{num(&b, x, 1, 0)}),
        .ms => p(buf, "{s} ms", .{num(&b, x, 2, 0)}),
        .s => if (x < 1) p(buf, "{s} ms", .{num(&b, x * 1000, 1, 0)}) else p(buf, "{s} s", .{num(&b, x, 3, 0)}),
        .st => p(buf, "{s} st", .{num(&b, x, 2, 0)}),
        .ct => p(buf, "{s} ct", .{num(&b, x, 1, 0)}),
        .bpm => p(buf, "{s} BPM", .{num(&b, x, 2, 0)}),
        .pan => if (@abs(x) < 0.005) p(buf, "C", .{}) else p(buf, "{s}{s}", .{ num(&b, @abs(x) * 50, 1, 0), if (x < 0) "L" else "R" }),
        .ratio => if (x >= 100) p(buf, "\u{221e}:1", .{}) else p(buf, "{s}:1", .{num(&b, x, 2, 1)}),
        .turn => p(buf, "{s}\u{b0}", .{num(&b, x * 360, 1, 0)}),
        .midi7 => p(buf, "{s}", .{num(&b, x * 127, 0, 0)}),
        .q => p(buf, "{s}", .{num(&b, x, 3, 0)}),
        .beat_pos => p(buf, "{s}", .{num(&b, x, 3, 2)}),
        .bbs, .bars => blk: {
            const base: i64 = if (val.unit == .bbs) 1 else 0;
            const t: i64 = @intFromFloat(x);
            const bar: i64 = tpq * @as(i64, val.bpb);
            break :blk p(buf, "{d}.{d}.{d}", .{ @divFloor(t, bar) + base, @divFloor(@mod(t, bar), tpq) + base, @divFloor(@mod(t, tpq), @divTrunc(tpq, 4)) + base });
        },
        .choice => p(buf, "{s}", .{if (val.choices.len == 0) "" else val.choices[@intFromFloat(std.math.clamp(@round(x), 0, @as(f64, @floatFromInt(val.choices.len - 1))))]}),
        .station => vw.station.valueText(v.project orelse return "", val.addr.?, @floatCast(x), buf),
        .host => {
            if (v.param_info) |pi| if (val.addr) |a| {
                const s = std.mem.trim(u8, pi.format(pi.ctx, a, @floatCast(x), buf), " ");
                if (s.len > 0) return s;
            };
            return p(buf, "{s} %", .{num(&b, x * 100, 1, 0)}) catch "";
        },
    } catch "";
}

pub const Parsed = union(enum) { ok: f64, not_a_number, wrong_unit };

/// A typed or pasted value, in `val`'s own terms: units are converted (kHz, ms ↔ s, st ↔ ct), a
/// bare number means the unit the value shows, "," works as the decimal point. Not clamped.
pub fn parse(v: *const View, val: Val, text_in: []const u8) Parsed {
    const eqi = std.ascii.eqlIgnoreCase;
    const str = std.mem.trim(u8, text_in, " \t\r\n\"'");
    if (str.len == 0) return .not_a_number;
    if (val.unit == .choice) {
        for (val.choices, 0..) |c, i| if (eqi(c, str)) return .{ .ok = @floatFromInt(i) };
        return .not_a_number;
    }
    if (val.unit == .bbs or val.unit == .bars) return parseBbs(val, str);
    if (val.unit == .station) return vw.station.parseValue(v.project orelse return .not_a_number, val.addr.?, str);
    if (val.unit == .pan and eqi(str, "C")) return .{ .ok = 0 };
    if (std.mem.startsWith(u8, str, "\u{221e}")) return if (val.unit == .ratio) .{ .ok = val.max } else .not_a_number;
    var nb: [32]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    var dot = false;
    var digits = false;
    while (i < str.len and n < nb.len) {
        if (std.mem.startsWith(u8, str[i..], "\u{2212}")) { // a real minus sign
            if (n > 0) break;
            nb[n] = '-';
            n += 1;
            i += 3;
            continue;
        }
        const ch = str[i];
        switch (ch) {
            '0'...'9' => digits = true,
            '-', '+' => if (n > 0) break,
            '.', ',' => {
                if (dot) return .not_a_number;
                dot = true;
            },
            else => break,
        }
        if (ch != '+') {
            nb[n] = if (ch == ',') '.' else ch;
            n += 1;
        }
        i += 1;
    }
    const u = std.mem.trim(u8, str[i..], " \t");
    if (!digits) {
        const inf = eqi(str, "-inf") or eqi(str, "-inf dB") or eqi(str, "-\u{221e}") or eqi(str, "-\u{221e} dB");
        return if (inf and val.unit == .db) .{ .ok = val.min } else .not_a_number;
    }
    const x = std.fmt.parseFloat(f64, nb[0..n]) catch return .not_a_number;
    const bare = u.len == 0;
    return switch (val.unit) {
        .none, .q, .beat_pos => if (bare) .{ .ok = x } else .wrong_unit,
        .midi7 => if (bare) .{ .ok = x / 127 } else if (eqi(u, "%")) .{ .ok = x / 100 } else .wrong_unit,
        .db => if (bare or eqi(u, "dB")) .{ .ok = x } else .wrong_unit,
        .percent => if (bare or eqi(u, "%")) .{ .ok = x / 100 } else .wrong_unit,
        .percent100 => if (bare or eqi(u, "%")) .{ .ok = x } else .wrong_unit,
        .hz => if (eqi(u, "kHz") or eqi(u, "k")) .{ .ok = x * 1000 } else if (eqi(u, "Hz")) .{ .ok = x } else if (bare) .{ .ok = if (val.x >= 1000 and x < val.min) x * 1000 else x } else .wrong_unit,
        .ms => if (bare or eqi(u, "ms")) .{ .ok = x } else if (eqi(u, "s")) .{ .ok = x * 1000 } else .wrong_unit,
        .s => if (eqi(u, "ms") or (bare and val.x < 1)) .{ .ok = x / 1000 } else if (bare or eqi(u, "s")) .{ .ok = x } else .wrong_unit,
        .st => if (bare or eqi(u, "st")) .{ .ok = x } else if (eqi(u, "ct")) .{ .ok = x / 100 } else .wrong_unit,
        .ct => if (bare or eqi(u, "ct")) .{ .ok = x } else if (eqi(u, "st")) .{ .ok = x * 100 } else .wrong_unit,
        .bpm => if (bare or eqi(u, "BPM")) .{ .ok = x } else .wrong_unit,
        .pan => if (bare or eqi(u, "R")) .{ .ok = x / 50 } else if (eqi(u, "L")) .{ .ok = -x / 50 } else .wrong_unit,
        .ratio => if (bare or eqi(u, ":1")) .{ .ok = x } else .wrong_unit,
        .turn => if (bare or eqi(u, "\u{b0}") or eqi(u, "deg")) .{ .ok = x / 360 } else .wrong_unit,
        .host => hostValue(v, val, x, u),
        .station, .bbs, .bars, .choice => unreachable,
    };
}

fn parseBbs(val: Val, str: []const u8) Parsed {
    var it = std.mem.tokenizeAny(u8, str, ". ");
    const base: i64 = if (val.unit == .bbs) 1 else 0;
    const unit = [3]i64{ tpq * @as(i64, val.bpb), tpq, @divTrunc(tpq, 4) };
    var t: i64 = 0;
    var k: usize = 0;
    while (it.next()) |s| : (k += 1) {
        if (k >= 3) return .not_a_number;
        const n = std.fmt.parseInt(i32, s, 10) catch return .not_a_number;
        t += (@as(i64, n) - base) * unit[k];
    }
    return if (k == 0) .not_a_number else .{ .ok = @floatFromInt(t) };
}

/// A plug-in parameter only knows how to print itself: find the position whose text reads `x`
/// (the text rises or falls over the range, as nearly every parameter's does).
fn hostValue(v: *const View, val: Val, x: f64, unit: []const u8) Parsed {
    const S = struct {
        fn at(vv: *const View, vl: Val, u: f64, want: []const u8) ?f64 {
            var b: [96]u8 = undefined;
            const s = format(vv, vl, u, &b);
            var end: usize = 0;
            while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.' or ((s[end] == '-' or s[end] == '+') and end == 0))) end += 1;
            const n = std.fmt.parseFloat(f64, s[0..end]) catch return null;
            const su = std.mem.trim(u8, s[end..], " ");
            const k: f64 = if (std.ascii.startsWithIgnoreCase(su, "k")) 1000 else 1;
            const wk: f64 = if (std.ascii.startsWithIgnoreCase(want, "k")) 1000 else 1;
            if (want.len > 0 and su.len > 0) {
                const a = if (k > 1) su[1..] else su;
                const c = if (wk > 1) want[1..] else want;
                if (a.len > 0 and c.len > 0 and !std.ascii.eqlIgnoreCase(a, c)) return null;
            }
            return n * k / wk;
        }
    };
    var best: ?f64 = null;
    var err: f64 = std.math.inf(f64);
    var prev: ?[2]f64 = null;
    const n = 32;
    for (0..n + 1) |i| {
        const u = @as(f64, @floatFromInt(i)) / n;
        const y = S.at(v, val, u, unit) orelse {
            prev = null;
            continue;
        };
        if (@abs(y - x) < err) {
            err = @abs(y - x);
            best = u;
        }
        if (prev) |q| if ((q[1] - x) * (y - x) < 0) {
            var lo = q[0];
            var hi = u;
            const rising = y > q[1];
            for (0..14) |_| {
                const m = (lo + hi) / 2;
                const ym = S.at(v, val, m, unit) orelse break;
                if (@abs(ym - x) < err) {
                    err = @abs(ym - x);
                    best = m;
                }
                if ((ym < x) == rising) lo = m else hi = m;
            }
        };
        prev = .{ u, y };
    }
    if (best) |b| return .{ .ok = b };
    return if (unit.len == 0 or std.mem.eql(u8, unit, "%")) .{ .ok = x / 100 } else .wrong_unit;
}

// ------------------------------------------------------------------ which value

/// The control whose number is drawn at (x, y) (kit `value_of`): it takes the hit when only a
/// panel is under the pointer.
pub fn labelAt(v: *const View, x: f32, y: f32) ?Target {
    var i = v.val.labels.items.len;
    while (i > 0) {
        i -= 1;
        const n = v.val.labels.items[i];
        if (n.rect.inset(-2).contains(x, y) and n.clip.contains(x, y)) return n.target;
    }
    return null;
}

/// The value the keys act on: the focused control (after Tab), else the one under the pointer.
pub fn current(v: *const View, p: *const core.Project) ?Target {
    if (v.dialog != .none or v.pal.open or v.ctx.open) return null;
    if (v.focus_visible and v.focus != .none) return if (read(v, p, v.focus) != null) v.focus else null;
    const t = v.hitTest(v.pointer[0], v.pointer[1]);
    switch (t) { // content, not fields: ⌘C there copies the clip or the notes
        .clip_gain, .piano_vel => return null,
        else => {},
    }
    return if (read(v, p, t) != null) t else null;
}

fn rectOf(v: *const View, t: Target) ?Rect {
    if (v.findNode(t)) |n| return n.rect.intersect(n.clip);
    for (v.val.labels.items) |n| if (std.meta.eql(n.target, t)) return n.rect;
    return null;
}

fn flash(v: *View, t: ?Target, comptime f: []const u8, args: anytype) void {
    const s = &v.val.flash;
    const txt = std.fmt.bufPrint(&s.text, f, args) catch return;
    s.len = @intCast(txt.len);
    s.frames = flash_frames;
    s.at = (if (t) |x| rectOf(v, x) else null) orelse .{ .x = v.pointer[0], .y = v.pointer[1], .w = 1, .h = 1 };
}

// ------------------------------------------------------------------ gestures

/// Double-click: the initial value. False when the target is not a value with one (its panel
/// then handles the press).
pub fn doubleClick(v: *View, p: *const core.Project, t: Target) bool {
    const val = read(v, p, t) orelse return false;
    if (t == .station) return false; // its own double-click: remove the cable
    if (val.unit == .choice) return false; // two quick clicks step twice
    const def = val.def orelse {
        flash(v, t, "{s} has no initial value", .{val.name});
        return true;
    };
    if (t == .send and val.x <= val.min) return false; // an unused send: double-click adds it at 0 dB (mixer_ui)
    reset(v, p, t, val, def, v.val.press_key);
    return true;
}

fn reset(v: *View, p: *const core.Project, t: Target, val: Val, def: f64, key: u64) void {
    v.val.edit = null;
    write(v, p, t, def, key);
    var b: [64]u8 = undefined;
    flash(v, t, "{s} reset: {s}", .{ val.name, if (t == .send) "off" else format(v, val, def, &b) });
}

fn copy(v: *View, t: Target, val: Val) void {
    const c = &v.val.copied;
    var b: [96]u8 = undefined;
    const s = format(v, val, val.x, &b);
    if (s.len == 0) return;
    const out = v.batch.allocator().dupe(u8, s) catch return;
    v.req(.{ .copy_text = .{ .text = out } });
    c.len = @intCast(@min(s.len, c.text.len));
    @memcpy(c.text[0..c.len], s[0..c.len]);
    c.x = val.x;
    c.unit = val.unit;
    flash(v, t, "Copied {s}", .{out});
}

/// Applies typed or pasted text; says why when it cannot.
fn put(v: *View, p: *const core.Project, t: Target, str: []const u8, verb: []const u8) void {
    const val = read(v, p, t) orelse return;
    var b: [64]u8 = undefined;
    const c = &v.val.copied;
    const clean = std.mem.trim(u8, str, " \t\r\n");
    const same = c.len > 0 and std.mem.eql(u8, clean, c.text[0..c.len]) and c.unit == val.unit and val.unit != .host and
        // the station's knobs share a unit, not a range: exact only where the number reads the same
        (val.unit != .station or std.mem.eql(u8, clean, format(v, val, c.x, &b)));
    const res: Parsed = if (same) .{ .ok = c.x } else parse(v, val, str);
    switch (res) {
        .ok => |x| {
            const y = std.math.clamp(x, val.min, val.max);
            write(v, p, t, y, 0);
            const limit = if (y != x) " (limit)" else "";
            flash(v, t, "{s} {s}: {s}{s}", .{ val.name, verb, format(v, val, y, &b), limit });
        },
        .not_a_number => flash(v, t, "\u{201c}{s}\u{201d} is not a value", .{clean[0..cut(clean, 24)]}),
        .wrong_unit => flash(v, t, "{s} does not fit {s}", .{ clean[0..cut(clean, 24)], val.name }),
    }
}

fn cut(s: []const u8, max: usize) usize {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and (s[n] & 0xc0) == 0x80) n -= 1;
    return n;
}

/// ⌘C / ⌘V / ⏎ / digits / ↑ ↓ with a value under the pointer or focused. True = taken.
pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    if (v.drag != .none) return false;
    const chord = (mods.cmd or mods.ctrl) and !mods.alt and !mods.shift;
    const plain = !mods.cmd and !mods.ctrl and !mods.alt;
    switch (key) {
        .c => if (chord) {
            if (current(v, p)) |t| {
                copy(v, t, read(v, p, t).?);
                return true;
            }
            return copyReadout(v);
        },
        .v => if (chord) if (current(v, p)) |t| {
            v.val.paste = .{ .target = t };
            return true;
        },
        .enter => if (plain and !mods.shift) if (current(v, p)) |t| {
            // a focused list keeps Return (browser: load, Session: launch)
            if (!v.focus_visible) switch (vw.arrsel.keyPanel(v)) {
                .browser, .session => return false,
                else => {},
            };
            return begin(v, p, t);
        },
        .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9 => if (plain and !mods.shift) if (current(v, p)) |t| {
            return begin(v, p, t); // the digit itself comes as text
        },
        .up, .down => if (plain and v.focus_visible) if (current(v, p)) |t| {
            const val = read(v, p, t).?;
            const dir: f64 = if (key == .up) 1 else -1;
            const k: f64 = if (mods.shift) 0.1 else 1;
            const x = switch (val.unit) {
                .choice => @mod(val.x + dir, @as(f64, @floatFromInt(@max(1, val.choices.len)))),
                .bbs, .bars => val.x + dir * @as(f64, @floatFromInt(if (mods.shift) tpq else tpq * @as(i64, val.bpb))),
                .pan => val.x + dir * 0.02 * @max(k, 0.5),
                .db => val.x + dir * k,
                .bpm, .st, .ct => val.x + dir * @max(k, val.step),
                else => if (val.log) val.x * std.math.pow(f64, 2, dir * k / 12) else val.x + dir * @max(val.step, (val.max - val.min) / 100 * k),
            };
            const y = std.math.clamp(x, val.min, val.max);
            write(v, p, t, y, nudgeKey(v, t));
            var b: [64]u8 = undefined;
            flash(v, t, "{s} {s}", .{ val.name, format(v, val, y, &b) });
            return true;
        },
        else => {},
    }
    return false;
}

fn nudgeKey(v: *const View, t: Target) u64 {
    var b: [128]u8 = undefined;
    return v.dragKey(0xD193, std.hash.Wyhash.hash(0, states.treeId(v, t, &b)));
}

/// ⌘C over a number that is only shown (a loudness or level readout): its text.
fn copyReadout(v: *View) bool {
    if (v.dialog != .none or v.pal.open or v.focus_visible) return false;
    var i = v.lk.elems.items.len;
    while (i > 0) {
        i -= 1;
        const el = &v.lk.elems.items[i];
        const s = el.text orelse continue;
        if (!el.o.readout or !vw.LK.rectOf(el).intersect(el.clip).contains(v.pointer[0], v.pointer[1])) continue;
        const out = v.batch.allocator().dupe(u8, s) catch return false;
        v.req(.{ .copy_text = .{ .text = out } });
        flash(v, null, "Copied {s}", .{out});
        return true;
    }
    return false;
}

/// Text events: a waiting ⌘V, or typing. True = taken.
pub fn textInput(v: *View, p: *const core.Project, s: []const u8) bool {
    if (v.val.paste) |pt| {
        v.val.paste = null;
        put(v, p, pt.target, s, "pasted");
        return true;
    }
    if (v.val.edit == null) return false;
    const g = &v.val.edit.?;
    for (s) |ch0| {
        const ch: u8 = if (ch0 == ',') '.' else ch0;
        if (ch < 0x20 or ch > 0x7e or g.len >= g.buf.len) continue;
        g.buf[g.len] = ch;
        g.len += 1;
    }
    return true;
}

// ------------------------------------------------------------------ typing

pub fn editing(v: *const View) bool {
    return v.val.edit != null;
}

/// Starts typing into a value (false: it is not one).
pub fn begin(v: *View, p: *const core.Project, t: Target) bool {
    const val = read(v, p, t) orelse return false;
    if (val.unit == .choice or !val.writable) return false;
    v.val.edit = .{ .target = t };
    v.val.flash.frames = 0;
    return true;
}

pub fn isEditing(v: *const View, t: Target) bool {
    return if (v.val.edit) |e| std.meta.eql(e.target, t) else false;
}

/// Takes what was typed (nothing typed: just stops).
pub fn commit(v: *View, p: *const core.Project) void {
    const g = v.val.edit orelse return;
    v.val.edit = null;
    if (g.len > 0) put(v, p, g.target, g.buf[0..g.len], "set");
}

/// A press on a number between − and + buttons (it has no control of its own): type it.
pub fn labelDown(v: *View, p: *const core.Project, t: Target) bool {
    const plain = switch (t) {
        .clip_gain_step => |s| s.delta == 0,
        .clip_transpose => |s| s.delta == 0,
        .clip_beats => |s| s.what == 2 and s.delta == 0,
        .clip_loop_step => |s| s.delta == 0,
        else => false,
    };
    return plain and begin(v, p, t);
}

pub fn cancel(v: *View) void {
    v.val.edit = null;
}

/// Keys while typing (⌘ chords have been let through before).
pub fn editKey(v: *View, p: *const core.Project, k: T.Key) void {
    if (v.val.edit == null) return;
    const g = &v.val.edit.?;
    switch (k) {
        .escape => v.val.edit = null,
        .enter, .tab => commit(v, p),
        .backspace, .delete => if (g.len > 0) {
            g.len -= 1;
        } else { // Live: Delete puts a control back to its default
            const t = g.target;
            v.val.edit = null;
            if (read(v, p, t)) |val| if (val.def) |d| reset(v, p, t, val, d, 0);
        },
        else => {},
    }
}

// ------------------------------------------------------------------ frame

/// Once a frame, after the events: a ⌘V whose text never came (nothing on the pasteboard, or a
/// driver that only sends keys) pastes the value last copied here.
pub fn beginFrame(v: *View, p: *const core.Project) void {
    if (v.val.flash.frames > 0) v.val.flash.frames -= 1;
    if (v.val.paste) |*pt| {
        pt.frames += 1;
        if (pt.frames < 3) return;
        const t = pt.target;
        v.val.paste = null;
        const c = v.val.copied;
        if (c.len > 0) put(v, p, t, c.text[0..c.len], "pasted") else flash(v, t, "No value to paste", .{});
    }
    if (v.val.edit) |e| if (read(v, p, e.target) == null) {
        v.val.edit = null;
    };
}

/// The typing field over its control, and the confirmation beside it.
pub fn emit(v: *View, e: *draw.Emitter) void {
    const t = &v.tok;
    const full = Rect{ .w = v.w, .h = v.h };
    v.val.flash.rect = .{};
    if (v.val.edit) |g| {
        const c = rectOf(v, g.target) orelse return cancel(v);
        const h: f32 = std.math.clamp(c.h, 16, 20);
        const w: f32 = @max(56, @min(c.w, 120));
        const r = Rect{ .x = std.math.clamp(c.x + (if (c.w < w) (c.w - w) / 2 else 0), 2, @max(2, v.w - w - 2)), .y = std.math.clamp(c.y + (c.h - h) / 2, 2, @max(2, v.h - h - 2)), .w = w, .h = h };
        e.rect(r.inset(-1), t.accent, t.radius_sm + 1, full);
        e.rect(r, t.surface_inset, t.radius_sm, full);
        const ink = vw.inkOn(t, t.surface_inset);
        const s = g.buf[0..g.len];
        // the tail stays visible while typing
        const x = r.x + 5 - @max(0, e.measure(.micro, s) + 12 - w);
        e.text(.micro, s, x, r.y + h / 2 + 3.5, ink, r);
        e.rect(.{ .x = x + e.measure(.micro, s) + 1, .y = r.y + 3, .w = 1, .h = h - 6 }, t.accent, 0, r);
        return;
    }
    const f = &v.val.flash;
    if (f.frames == 0 or f.len == 0) return;
    const s = f.text[0..f.len];
    const w = @min(e.measure(.xs_medium, s) + 16, v.w - 8);
    const above = f.at.y - 24;
    const r = Rect{ .x = std.math.clamp(f.at.x + f.at.w / 2 - w / 2, 4, @max(4, v.w - w - 4)), .y = if (above >= 4) above else @min(f.at.y + f.at.h + 4, v.h - 24), .w = w, .h = 20 };
    f.rect = r;
    const bg = t.text_primary | 0xff000000; // inverted, so it reads over any panel and look
    e.rect(r, bg, t.radius_md, full);
    vw.textFit(e, .xs_medium, s, r.x + 8, r.y + 14, vw.inkOn(t, bg), w - 15, full); // 1 pt over the measure: rounding must not cut it
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter) !void {
    var b: [320]u8 = undefined;
    if (v.val.edit) |g| {
        var ib: [128]u8 = undefined;
        var o: std.Io.Writer = .fixed(&b);
        try o.print("{{\"of\":\"{s}\",\"text\":", .{states.treeId(v, g.target, &ib)});
        try View.jsonStrPub(&o, g.buf[0..g.len]);
        try o.writeAll("}");
        try View.put(w, first, filter, .{ .id = "value.edit", .parent = "app", .role = "textfield", .name = "Type a value", .rect = rectOf(v, g.target) orelse .{}, .visible = true, .value = o.buffered(), .actions = "[\"type\"]" });
    }
    if (v.val.flash.frames > 0 and v.val.flash.rect.w > 0)
        try View.put(w, first, filter, .{ .id = "value.toast", .parent = "app", .role = "status", .name = v.val.flash.text[0..v.val.flash.len], .rect = v.val.flash.rect, .visible = true });
}
