//! M5 pitch: the live readout row of the pitch-correction ("Tune") device. The device's
//! parameters (key, scale, retune speed, humanize, mix, formant) are ordinary FX params drawn by
//! the generic FX panel (`fx_ui.zig`, `core.fx.tune`); this adds, in that panel's header, the
//! detected and the corrected pitch and a ±100-cent meter. The values come through the FX meter
//! path (`Status.fx_gr`: detected Hz, corrected Hz, target note) and are redrawn each frame
//! (D36: nothing is animated).
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const skin = @import("skin.zig");
const theme = @import("theme.zig");

const View = vw.View;
const Rect = draw.Rect;

const Readout = struct { detected_hz: f32, corrected_hz: f32, note: i32 };

fn decode(g: [3]f32) Readout {
    return .{ .detected_hz = g[0], .corrected_hz = g[1], .note = if (g[0] > 0) @intFromFloat(g[2]) else -1 };
}

fn hzToMidi(hz: f32) f32 {
    return if (hz > 0) @floatCast(69.0 + 12.0 * @log2(@as(f64, hz) / 440.0)) else 0;
}

/// Theme-adaptive colors for Tune UI with WCAG AA >= 4.5:1 contrast across both dark themes
/// (Studio Dark, Console, Terminal) and light themes (Win 3.11, Warm Paper, Swiss Grid).
pub const Palette = struct {
    well_bg: tk.Rgba,
    key_bg: tk.Rgba,
    key_black: tk.Rgba,
    key_text: tk.Rgba,
    grid_c: tk.Rgba,
    grid_st: tk.Rgba,
    scale_tint: tk.Rgba,
    input_trace: tk.Rgba,
    cor_trace: tk.Rgba,
    ribbon_fill: tk.Rgba,
    accent_on_well: tk.Rgba,
    accent_on_panel: tk.Rgba,
    neon_on_panel: tk.Rgba,
    hint_on_well: tk.Rgba,
    note_fill: tk.Rgba,
    note_fill_sel: tk.Rgba,
    note_text: tk.Rgba,
    note_text_sel: tk.Rgba,
    warp_grid: tk.Rgba,
    light_well: bool,
};

pub fn palette(t: *const tk.Tokens) Palette {
    const well_bg = if (t.look.skinned()) t.look.display_well else t.surface_inset;
    const key_bg = t.surface_inset;
    const light_well = theme.luminance(well_bg) > 0.35;
    const light_key = theme.luminance(key_bg) > 0.35;
    const neon = t.look.neon(.tune);
    const cor_trace = skin.legibleAt(t, neon, well_bg, 4.5);
    const input_trace = skin.legibleAt(t, t.text_secondary, well_bg, 4.5);
    const accent_on_well = skin.legibleAt(t, t.accent, well_bg, 4.5);
    const accent_on_panel = skin.legibleAt(t, t.accent, t.surface_panel, 4.5);
    const neon_on_panel = skin.legibleAt(t, neon, t.surface_panel, 4.5);
    const hint_on_well = skin.legibleAt(t, t.text_dim, well_bg, 4.5);
    const key_text = skin.legibleAt(t, t.text_secondary, key_bg, 4.5);
    const note_fill = tk.withAlpha(cor_trace, if (light_well) 140 else 128);
    const note_fill_sel = tk.withAlpha(cor_trace, if (light_well) 215 else 205);
    const note_comp = theme.over(note_fill, well_bg);
    const note_comp_sel = theme.over(note_fill_sel, well_bg);
    return .{
        .well_bg = well_bg,
        .key_bg = key_bg,
        .key_black = tk.withAlpha(t.text_primary, if (light_key) 34 else 48),
        .key_text = key_text,
        .grid_c = tk.withAlpha(t.line_divider, if (light_well) 170 else 230),
        .grid_st = tk.withAlpha(t.line_divider, if (light_well) 70 else 96),
        .scale_tint = tk.withAlpha(cor_trace, if (light_well) 22 else 14),
        .input_trace = input_trace,
        .cor_trace = cor_trace,
        .ribbon_fill = tk.withAlpha(cor_trace, if (light_well) 68 else 72),
        .accent_on_well = accent_on_well,
        .accent_on_panel = accent_on_panel,
        .neon_on_panel = neon_on_panel,
        .hint_on_well = hint_on_well,
        .note_fill = note_fill,
        .note_fill_sel = note_fill_sel,
        .note_text = theme.bw(note_comp),
        .note_text_sel = theme.bw(note_comp_sel),
        .warp_grid = tk.withAlpha(accent_on_well, if (light_well) 75 else 65),
        .light_well = light_well,
    };
}

// ---- Live scrolling Input vs. Corrected Pitch Trace (D36: advances on transport/signal only)

pub const LivePt = struct {
    det_midi: f32 = 0,
    cor_midi: f32 = 0,
    target: i16 = -1,
    voiced: bool = false,
};

pub const LiveTrace = struct {
    pub const len = 192;
    pub const slots = 16;

    const Slot = struct {
        view_key: usize = 0,
        dev: core.Id = 0,
        pts: [len]LivePt = @splat(.{}),
        n: usize = 0,
        age: u32 = 0,
        last_playhead: core.Tick = -1,
        live_mode: bool = false,
    };

    slot: [slots]Slot = @splat(.{}),
    clock: u32 = 0,

    fn findOrAlloc(lt: *LiveTrace, view_key: usize, dev: core.Id) *Slot {
        lt.clock +%= 1;
        var oldest: u32 = std.math.maxInt(u32);
        var idx: usize = 0;
        for (&lt.slot, 0..) |*s, i| {
            if (s.view_key == view_key and s.dev == dev) {
                s.age = lt.clock;
                return s;
            }
            if (s.age < oldest) {
                oldest = s.age;
                idx = i;
            }
        }
        lt.slot[idx] = .{ .view_key = view_key, .dev = dev, .age = lt.clock };
        return &lt.slot[idx];
    }

    pub fn record(lt: *LiveTrace, view_key: usize, dev: core.Id, ro: Readout, playing: bool, playhead: core.Tick) []const LivePt {
        const s = lt.findOrAlloc(view_key, dev);
        const voiced = ro.detected_hz > 0;
        // D36: freeze cleanly when transport stops and signal is silent
        const advance = (playing and (playhead != s.last_playhead or voiced)) or (!playing and voiced);
        if (advance) {
            s.last_playhead = playhead;
            const pt: LivePt = .{
                .det_midi = hzToMidi(ro.detected_hz),
                .cor_midi = if (ro.corrected_hz > 0) hzToMidi(ro.corrected_hz) else hzToMidi(ro.detected_hz),
                .target = @intCast(std.math.clamp(ro.note, -128, 127)),
                .voiced = voiced,
            };
            if (s.n == len) {
                std.mem.copyForwards(LivePt, s.pts[0 .. len - 1], s.pts[1..len]);
                s.pts[len - 1] = pt;
            } else {
                s.pts[s.n] = pt;
                s.n += 1;
            }
        }
        return s.pts[0..s.n];
    }

    pub fn slice(lt: *LiveTrace, view_key: usize, dev: core.Id) []const LivePt {
        const s = lt.findOrAlloc(view_key, dev);
        return s.pts[0..s.n];
    }

    pub fn isLiveView(lt: *LiveTrace, view_key: usize, dev: core.Id) bool {
        return lt.findOrAlloc(view_key, dev).live_mode;
    }

    pub fn toggleLiveView(lt: *LiveTrace, view_key: usize, dev: core.Id) void {
        const s = lt.findOrAlloc(view_key, dev);
        s.live_mode = !s.live_mode;
    }
};

var g_live_trace: LiveTrace = .{};

/// Header items for a tune device (`g` = its `fx_gr` slots).
pub fn readout(v: *View, dev: *const core.Device, did: []const u8, g: [3]f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const pal = palette(t);
    const ro = decode(g);
    _ = g_live_trace.record(@intFromPtr(v), dev.id, ro, v.status.playing, v.status.playhead);
    var nb: [8]u8 = undefined;
    const dc = centsOff(ro.detected_hz, ro.note);
    const cc = centsOff(ro.corrected_hz, ro.note);
    const det_txt = if (ro.detected_hz > 0) k.fmt("{d:.1} Hz {s} {s}{d:.0} c", .{ ro.detected_hz, noteName(ro.note, &nb), sign(dc), @abs(dc) }) else "unvoiced";
    const cor_txt = if (ro.corrected_hz > 0) k.fmt("{d:.1} Hz {s}{d:.1} c", .{ ro.corrected_hz, sign(cc), @abs(cc) }) else "-";
    k.text("In", .{ .face = .micro, .color = t.text_dim });
    k.leaf(.{ .id = k.fmt("{s}.detected", .{did}), .role = "text", .name = "Detected pitch", .value = k.fmt("{{\"hz\":{d:.2},\"note\":{d}}}", .{ ro.detected_hz, ro.note }), .w = .fixed, .wv = 0 });
    k.text(det_txt, .{ .face = .micro, .color = t.text_primary });
    k.leaf(.{
        .id = k.fmt("{s}.pitch_meter", .{did}),
        .role = "meter",
        .name = "Pitch meter",
        .value = k.fmt("{{\"detected_cents\":{d:.1},\"corrected_cents\":{d:.1}}}", .{ dc, cc }),
        .w = .fixed,
        .wv = 140,
        .h = .fixed,
        .hv = 14,
        .custom = drawMeter,
        .custom_ctx = k.keep(MeterCtx, .{ .t = t, .ro = ro, .bypass = dev.bypass }),
    });
    k.text("Out", .{ .face = .micro, .color = t.text_dim });
    k.leaf(.{ .id = k.fmt("{s}.corrected", .{did}), .role = "text", .name = "Corrected pitch", .value = k.fmt("{{\"hz\":{d:.2}}}", .{ro.corrected_hz}), .w = .fixed, .wv = 0 });
    k.text(cor_txt, .{ .face = .micro, .color = pal.accent_on_panel });
}

const names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// Note name and cents of a tune device's `fx_gr` slots (Console readout).
pub fn noteAndCents(g: [3]f32, buf: []u8) struct { name: []const u8, cents: f32 } {
    const ro = decode(g);
    if (ro.detected_hz <= 0) return .{ .name = "", .cents = 0 };
    return .{ .name = noteName(ro.note, buf), .cents = centsOff(ro.detected_hz, ro.note) };
}

fn noteName(note: i32, buf: []u8) []const u8 {
    if (note < 0) return "-";
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[@intCast(@mod(note, 12))], @divFloor(note, 12) - 1 }) catch "?";
}

fn sign(x: f32) []const u8 {
    return if (x < 0) "-" else "+";
}

fn centsOff(hz: f32, note: i32) f32 {
    if (note < 0 or hz <= 0) return 0;
    const m = 69 + 12 * @log2(@as(f64, hz) / 440);
    return @floatCast(100 * (m - @as(f64, @floatFromInt(note))));
}

const MeterCtx = struct { t: *const tk.Tokens, ro: Readout, bypass: bool };

/// ±100 cents around the target note: centre tick, translucent correction ribbon, detected
/// pitch (top half) and corrected pitch (bottom half), contrast-adapted for light & dark themes.
fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    if (t.look.skinned()) return drawMeterConsole(c, e, r, clip);
    const pal = palette(t);
    e.rect(r, pal.well_bg, t.radius_sm, clip);
    const mid = r.x + r.w / 2;
    e.rect(.{ .x = mid - 0.5, .y = r.y + 1, .w = 1, .h = r.h - 2 }, pal.grid_c, 0, clip);
    if (c.ro.detected_hz <= 0) return;
    const dc = std.math.clamp(centsOff(c.ro.detected_hz, c.ro.note), -100, 100);
    const dx = mid + dc / 100 * r.w / 2;
    if (c.ro.corrected_hz > 0 and !c.bypass) {
        const cc = std.math.clamp(centsOff(c.ro.corrected_hz, c.ro.note), -100, 100);
        const cx = mid + cc / 100 * r.w / 2;
        const x0 = @min(dx, cx);
        const rw = @abs(cx - dx);
        if (rw > 1) e.rect(.{ .x = x0, .y = r.y + 2, .w = rw, .h = r.h - 4 }, pal.ribbon_fill, 0, clip);
        e.rect(.{ .x = cx - 2, .y = r.y + r.h / 2, .w = 4, .h = r.h / 2 - 1 }, pal.cor_trace, 1, clip);
    }
    e.rect(.{ .x = dx - 2, .y = r.y + 1, .w = 4, .h = r.h / 2 - 1 }, pal.input_trace, 1, clip);
}

/// Console: an LED strip of ±100 cents, the corrected pitch lit in Tune's neon, the detected
/// pitch as a dim cell, the centre cell always marked.
fn drawMeterConsole(c: *const MeterCtx, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const t = c.t;
    const pal = palette(t);
    const neon = pal.cor_trace;
    e.rect(r, pal.well_bg, 0, clip);
    const n: usize = 25;
    const cw = (r.w - 2) / @as(f32, @floatFromInt(n));
    const cell = struct {
        fn at(cents: f32, nn: usize) usize {
            const u = std.math.clamp((cents + 100) / 200, 0, 0.9999);
            return @intFromFloat(u * @as(f32, @floatFromInt(nn)));
        }
    }.at;
    const det: ?usize = if (c.ro.detected_hz > 0) cell(centsOff(c.ro.detected_hz, c.ro.note), n) else null;
    const cor: ?usize = if (c.ro.detected_hz > 0 and c.ro.corrected_hz > 0 and !c.bypass) cell(centsOff(c.ro.corrected_hz, c.ro.note), n) else null;
    for (0..n) |i| {
        const x = r.x + 1 + @as(f32, @floatFromInt(i)) * cw;
        const in_ribbon = det != null and cor != null and i >= @min(det.?, cor.?) and i <= @max(det.?, cor.?);
        const col = if (cor != null and cor.? == i)
            neon
        else if (det != null and det.? == i)
            pal.input_trace
        else if (in_ribbon)
            pal.ribbon_fill
        else if (i == n / 2)
            tk.withAlpha(pal.input_trace, 130)
        else
            tk.withAlpha(neon, 26);
        e.rect(.{ .x = x, .y = r.y + 2, .w = @max(1, cw - 1), .h = r.h - 4 }, col, 0, clip);
    }
}

// ================================================================ the graph editor (D82, D67)
//
// In the full Tune editor area: the analysed pitch curve of a clip (SwiftF0, dim line), its notes
// as blobs at their detected pitch, and each note's correction as an arrow to where it ends up
// (its own target, or the key/scale, times its retune amount). Drag a blob up/down = new target
// (semitones; Shift = cents); drag its edges = move the note's span; double-click = split; drag
// on empty space = draw a note; scroll on a blob = per-note retune amount; Delete = remove.
// Buttons: Analyse (segment the clip into notes), Learn voicing (D87), Default voicing.

const LK = vw.LK;
const wg = @import("layout/widgets.zig");
const Id = core.Id;
const TN = core.project.TuneNote;

/// Pixel ↔ (source frame, MIDI) mapping of the last drawn graph of a device.
pub const Geo = struct {
    dev: Id = 0,
    clip: Id = 0,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 1,
    h: f32 = 1,
    f0: i64 = 0,
    f1: i64 = 1,
    lo: f32 = 48,
    hi: f32 = 72,

    pub fn xOf(g: Geo, frame: i64) f32 {
        return g.x + @as(f32, @floatFromInt(frame - g.f0)) / @as(f32, @floatFromInt(@max(1, g.f1 - g.f0))) * g.w;
    }
    pub fn frameOf(g: Geo, x: f32) i64 {
        const u = std.math.clamp((x - g.x) / g.w, 0, 1);
        return g.f0 + @as(i64, @intFromFloat(@round(u * @as(f32, @floatFromInt(g.f1 - g.f0)))));
    }
    pub fn yOf(g: Geo, midi: f32) f32 {
        return g.y + (g.hi - midi) / (g.hi - g.lo) * g.h;
    }
    pub fn midiOf(g: Geo, y: f32) f32 {
        return g.hi - (y - g.y) / g.h * (g.hi - g.lo);
    }
    pub fn stPx(g: Geo) f32 {
        return g.h / (g.hi - g.lo);
    }
};

pub const keys_w: f32 = 30;
pub const bar_h: f32 = 20;

/// Where a note ends up (MIDI): its target, else the nearest key/scale note, moved by `amount`.
pub fn finalPitch(dev: *const core.Device, n: TN) f32 {
    const tgt = if (n.target >= 0) n.target else scaleNearest(dev, n.centre);
    return n.centre + (tgt - n.centre) * n.amount;
}

fn scaleNearest(dev: *const core.Device, m: f32) f32 {
    const key: i32 = @intFromFloat(std.math.clamp(@round(dev.fx[core.fx.tune.key]), 0, 11));
    const sc: usize = @intFromFloat(std.math.clamp(@round(dev.fx[core.fx.tune.scale]), 0, @as(f32, @floatFromInt(core.fx.scale_names.len - 1))));
    const masks = [_]u12{ 0xfff, 0xab5, 0x5ad, 0x9ad, 0x6ad, 0x6b5, 0x295, 0x4a9, 0x4e9 };
    const msk = masks[sc];
    const base: i32 = @intFromFloat(@round(m));
    var best: f32 = @floatFromInt(base);
    var bd: f32 = std.math.inf(f32);
    var d: i32 = -6;
    while (d <= 6) : (d += 1) {
        const n = base + d;
        const pc: u4 = @intCast(@mod(n - key, 12));
        if (msk & (@as(u12, 1) << pc) == 0) continue;
        const dist = @abs(m - @as(f32, @floatFromInt(n)));
        if (dist < bd) {
            bd = dist;
            best = @floatFromInt(n);
        }
    }
    return best;
}

fn noteMatchesClip(n: TN, c: *const core.Clip) bool {
    return n.clip == c.id or (c.link != core.project.none and n.clip == c.link);
}

/// The clip the graph shows: the selected clip if it is on the device's track, else the first
/// clip with notes (including linked clips), else the first clip.
fn clipOf(v: *const View, tr: *const core.Track, dev: Id) ?*const core.Clip {
    if (v.sel_clip) |sc| for (tr.clips.items) |*c| if (c.id == sc and c.lane == core.project.none) return c;
    for (tr.tune_notes.items) |n| if (n.device == dev) for (tr.clips.items) |*c| if (c.lane == core.project.none and noteMatchesClip(n, c)) return c;
    for (tr.clips.items) |*c| if (c.lane == core.project.none) return c;
    return null;
}

fn mediaRate(p: *const core.Project, c: *const core.Clip) f64 {
    for (p.media.items) |m| if (m.id == c.media) return m.sample_rate;
    return p.sample_rate;
}

const GraphCtx = struct {
    t: *const tk.Tokens,
    pal: Palette,
    g: Geo,
    pts: ?[]const T.TunePt,
    live_pts: []const LivePt,
    live_view: bool,
    bypass: bool,
    warp_frames: []const i64 = &.{},
    key: i32,
    msk: u12,
};

const T = @import("types.zig");

/// The graph area: button bar + the pitch graph with its notes (or Live Input vs. Corrected
/// Pitch Trace in Auto mode / when Live tab is selected). `w`, `h` = the box size.
pub fn graph(v: *View, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8, w: f32, h: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const pal = palette(t);
    const neon = pal.neon_on_panel;
    const F = core.fx.tune;
    const clip = clipOf(v, tr, dev.id);
    const live_slice = g_live_trace.slice(@intFromPtr(v), dev.id);
    var notes: std.ArrayList(TN) = .empty;
    var warp_frames: std.ArrayList(i64) = .empty;
    const gh = @max(40, h - bar_h - 4);
    const gw = @max(40, w - keys_w);
    var g: Geo = .{ .dev = dev.id, .w = gw, .h = gh };
    if (clip) |c| {
        g.clip = c.id;
        const rate = mediaRate(p, c);
        g.f0 = @intCast(c.offset);
        g.f1 = g.f0 + @max(1, @as(i64, @intFromFloat(core.time.tickToSample(c.length, p.tempo_bpm, rate))));
        for (tr.tune_notes.items) |n| if (n.device == dev.id and noteMatchesClip(n, c)) notes.append(k.arena.allocator(), n) catch {};
        if (c.warp.on) {
            const key_id = core.project.contentKey(c.link, c.id);
            for (tr.warp_markers.items) |wm| {
                if ((wm.clip == c.id or wm.clip == key_id) and wm.frame >= g.f0 and wm.frame <= g.f1) {
                    warp_frames.append(k.arena.allocator(), wm.frame) catch {};
                }
            }
        }
    }
    const pts: ?[]const T.TunePt = if (v.tune_provider) |tp| (if (clip) |c| tp.curve(tp.ctx, dev.id, c.id) else null) else null;
    const has_graph = pts != null or notes.items.len > 0;
    const live_view = g_live_trace.isLiveView(@intFromPtr(v), dev.id) or !has_graph;

    // ---- bar: mode, voicing, warp transpose badge, Live/Graph toggle, presets, buttons
    {
        k.box(.{ .w = .fixed, .wv = w, .h = .fixed, .hv = bar_h, .gap = 6, .cross = .center });
        defer k.end();
        const mode: usize = @intFromFloat(std.math.clamp(@round(dev.fx[F.mode]), 0, 2));
        const live = mode == 1 or (mode == 0 and tr.arm and tr.kind == .audio);
        const lat_ms: f64 = if (live) 12 else @as(f64, @floatFromInt(dspLatencyMix(p.sample_rate))) / p.sample_rate * 1000;
        k.text(k.fmt("{s} · {s} detector · {d:.0} ms", .{ core.fx.tune_mode_names[mode], if (live) "Live" else "Mix", lat_ms }), .{ .face = .micro, .color = t.text_secondary });
        const learned = dev.fx[F.cal_learned] >= 0.5;
        const narrow = w < 640;
        if (!narrow) k.text(if (learned) "voicing: learned for this singer" else "voicing: default", .{ .face = .micro, .color = if (learned) pal.neon_on_panel else t.text_dim });
        if (clip) |c| if (c.warp.on and (c.warp.transpose != 0 or @abs(c.warp.detune) >= 0.5)) {
            const st_txt = if (@abs(c.warp.detune) >= 0.5)
                k.fmt("warp {s}{d} st {s}{d:.0}c", .{ if (c.warp.transpose >= 0) "+" else "", c.warp.transpose, if (c.warp.detune >= 0) "+" else "", c.warp.detune })
            else
                k.fmt("warp {s}{d} st", .{ if (c.warp.transpose >= 0) "+" else "", c.warp.transpose });
            k.text(st_txt, .{ .face = .micro, .color = pal.accent_on_panel });
        };
        k.leaf(.{ .w = .grow });
        if (clip != null and !narrow) if (clip) |c| k.text(k.fmt("{s}", .{if (c.name.slice().len > 0) c.name.slice() else "clip"}), .{ .face = .micro, .color = t.text_dim });
        wg.button(k, t, LK.Opts{
            .id = k.fmt("{s}.tune.live", .{did}),
            .tag = .{ .tune_btn = .{ .dev = dev.id, .op = 3 } },
            .role = "button",
            .name = "Live pitch trace",
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = 44,
            .h = .fixed,
            .hv = 16,
        }, "Live", live_view, neon);
        const btns = [_]struct { op: u8, label: []const u8, id: []const u8 }{
            .{ .op = 0, .label = "Analyse", .id = "analyse" },
            .{ .op = 1, .label = if (narrow) "Learn" else "Learn voicing", .id = "learn" },
            .{ .op = 2, .label = if (narrow) "Default" else "Default voicing", .id = "forget" },
        };
        // factory presets (one undo step each)
        if (!narrow) for (core.fx.tune_presets, 0..) |pr, pi| wg.button(k, t, LK.Opts{
            .id = k.fmt("{s}.tune.preset.{d}", .{ did, pi }),
            .tag = .{ .tune_btn = .{ .dev = dev.id, .op = @intCast(10 + pi) } },
            .role = "button",
            .name = pr.name,
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = @as(f32, @floatFromInt(pr.name.len)) * 6 + 14,
            .h = .fixed,
            .hv = 16,
        }, pr.name, false, neon);
        for (btns) |b| wg.button(k, t, LK.Opts{
            .id = k.fmt("{s}.tune.{s}", .{ did, b.id }),
            .tag = .{ .tune_btn = .{ .dev = dev.id, .op = b.op } },
            .role = "button",
            .name = b.label,
            .actions = "[\"click\"]",
            .w = .fixed,
            .wv = if (b.op == 0) 64 else if (narrow) 56 else 100,
            .h = .fixed,
            .hv = 16,
        }, b.label, b.op == 1 and learned, neon);
    }

    // pitch range: notes/curve in Graph view, or live trace in Live view (>= 1 octave)
    var lo: f32 = 127;
    var hi: f32 = 0;
    if (live_view) {
        for (live_slice) |pt| if (pt.voiced and pt.det_midi > 0) {
            lo = @min(lo, @min(pt.det_midi, pt.cor_midi));
            hi = @max(hi, @max(pt.det_midi, pt.cor_midi));
        };
    } else {
        for (notes.items) |n| {
            lo = @min(lo, @min(n.centre, finalPitch(dev, n)));
            hi = @max(hi, @max(n.centre, finalPitch(dev, n)));
        }
        if (pts) |ps| for (ps) |q| if (q.conf >= 0.5 and q.midi > 0) {
            lo = @min(lo, q.midi);
            hi = @max(hi, q.midi);
        };
    }
    if (hi < lo) {
        lo = 55;
        hi = 67;
    }
    const mid = (lo + hi) / 2;
    const span = @max(12, hi - lo + 4);
    g.lo = @floor(mid - span / 2);
    g.hi = @ceil(mid + span / 2);
    const key: i32 = @intFromFloat(std.math.clamp(@round(dev.fx[F.key]), 0, 11));
    const masks = [_]u12{ 0xfff, 0xab5, 0x5ad, 0x9ad, 0x6ad, 0x6b5, 0x295, 0x4a9, 0x4e9 };
    const msk = masks[@intFromFloat(std.math.clamp(@round(dev.fx[F.scale]), 0, 8))];
    const gctx = GraphCtx{
        .t = t,
        .pal = pal,
        .g = g,
        .pts = pts,
        .live_pts = live_slice,
        .live_view = live_view,
        .bypass = dev.bypass,
        .warp_frames = warp_frames.items,
        .key = key,
        .msk = msk,
    };
    k.box(.{ .w = .fixed, .wv = w, .h = .fixed, .hv = gh });
    defer k.end();
    // key lane (note names)
    k.leaf(.{ .w = .fixed, .wv = keys_w, .h = .fixed, .hv = gh, .custom = drawKeys, .custom_ctx = k.keep(GraphCtx, gctx) });
    // the graph itself (the empty-space target: draw a note); notes float on it
    k.box(.{
        .id = k.fmt("{s}.tune.graph", .{did}),
        .tag = .{ .tune_grid = .{ .dev = dev.id, .clip = g.clip } },
        .role = "graph",
        .name = "Tune graph",
        .value = k.fmt("{{\"clip\":{d},\"notes\":{d},\"analysed\":{},\"live\":{},\"lo\":{d},\"hi\":{d},\"frames\":[{d},{d}]}}", .{ g.clip, notes.items.len, pts != null, live_view, g.lo, g.hi, g.f0, g.f1 }),
        .actions = "[\"drag\"]",
        .w = .fixed,
        .wv = gw,
        .h = .fixed,
        .hv = gh,
        .clip = true,
        .custom = drawGraph,
        .custom_ctx = k.keep(GraphCtx, gctx),
    });
    defer k.end();
    // remember the mapping (relative to the graph box; its origin is resolved at draw time)
    v.tune_geo = g;
    v.tune_geo_pending = true;
    if (live_view) return;
    const sp = g.stPx();
    for (notes.items) |n| {
        const x0 = g.xOf(n.start) - g.x;
        const x1 = g.xOf(n.end) - g.x;
        const nw = @max(4, x1 - x0);
        const yc = g.yOf(n.centre) - g.y;
        const nh = @max(6, sp * 0.8);
        const sel = v.tune_sel == n.id;
        const fin = finalPitch(dev, n);
        // the target is at least 12x12 pt round the drawn blob (a short note at a small zoom was
        // 6x9; polish-3); drawNote draws the blob at its own size in the middle
        const hw = @max(12, nw);
        const hh = @max(12, nh);
        k.leaf(.{
            .id = k.fmt("{s}.tune.note.{d}", .{ did, n.id }),
            .tag = .{ .tune_note = .{ .dev = dev.id, .note = n.id, .part = 0 } },
            .role = "note",
            .name = "Tune note",
            .value = k.fmt("{{\"id\":{d},\"start\":{d},\"end\":{d},\"centre\":{d:.2},\"target\":{d:.2},\"amount\":{d:.2},\"final\":{d:.2},\"selected\":{}}}", .{ n.id, n.start, n.end, n.centre, n.target, n.amount, fin, sel }),
            .actions = "[\"click\",\"drag\",\"double_click\",\"scroll\"]",
            .w = .fixed,
            .wv = hw,
            .h = .fixed,
            .hv = hh,
            .floating = .{ .offset = .{ x0 - (hw - nw) / 2, yc - hh / 2 }, .z = 2 },
            .custom = drawNote,
            .custom_ctx = k.keep(NoteCtx, .{ .t = t, .pal = pal, .sel = sel, .shift_px = (n.centre - fin) * sp, .amount = n.amount, .edited = n.target >= 0, .dw = nw, .dh = nh }),
        });
        for ([_]u8{ 1, 2 }) |part| k.leaf(.{
            .id = k.fmt("{s}.tune.note.{d}.{s}", .{ did, n.id, if (part == 1) "start" else "end" }),
            .tag = .{ .tune_note = .{ .dev = dev.id, .note = n.id, .part = part } },
            .role = "handle",
            .name = if (part == 1) "Note start" else "Note end",
            .actions = "[\"drag\"]",
            .w = .fixed,
            .wv = 6,
            .h = .fixed,
            .hv = hh,
            .floating = .{ .offset = .{ if (part == 1) x0 - 3 else x0 + nw - 3, yc - hh / 2 }, .z = 3 },
        });
    }
}

pub fn dspLatencyMix(fs: f64) usize {
    // Matches dsp.tune.Tune.latencyFor(fs, .mix) without importing dsp into UI: SwiftF0's 4-frame
    // + 6-slice look-ahead (2261 smp @ 16 kHz + resampler) + GCI PSOLA margin (1.15 periods @ 70 Hz + 2).
    const half: f64 = if (fs == 16_000) 0 else @min(128, @ceil(16 * fs / 16_000)) + 1;
    return @intFromFloat(@ceil(2261 * fs / 16_000) + half + 1 + @ceil(1.15 * fs / 70) + 2);
}

fn drawKeys(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const GraphCtx = @ptrCast(@alignCast(ctx));
    const pal = c.pal;
    e.rect(r, pal.key_bg, 0, clip);
    var g = c.g;
    g.y = r.y;
    const sp = g.stPx();
    var m: i32 = @intFromFloat(@ceil(g.lo));
    while (@as(f32, @floatFromInt(m)) <= g.hi) : (m += 1) {
        const y = g.yOf(@floatFromInt(m));
        const pc: u4 = @intCast(@mod(m, 12));
        const black = (@as(u12, 0x54a) >> pc) & 1 == 1;
        if (black) e.rect(.{ .x = r.x, .y = y - sp / 2, .w = r.w * 0.6, .h = sp }, pal.key_black, 0, clip);
        if (pc == 0) {
            var b: [8]u8 = undefined;
            const s = std.fmt.bufPrint(&b, "C{d}", .{@divFloor(m, 12) - 1}) catch "";
            e.text(.micro, s, r.x + 2, y + 4, pal.key_text, clip);
        }
    }
}

fn drawLiveTrace(c: *const GraphCtx, e: *draw.Emitter, r: Rect, g: Geo, clip: Rect) void {
    const pal = c.pal;
    const pts = c.live_pts;
    var any_voiced = false;
    for (pts) |pt| if (pt.voiced and pt.det_midi > 0) {
        any_voiced = true;
        break;
    };
    if (!any_voiced) {
        e.text(.micro, "Auto mode · live pitch trace (press Analyse for offline notes)", r.x + 10, r.y + 16, pal.hint_on_well, clip);
        return;
    }
    const cw = r.w / @as(f32, @floatFromInt(LiveTrace.len));
    const x0 = r.x + r.w - @as(f32, @floatFromInt(pts.len)) * cw;
    var prev_det: ?[2]f32 = null;
    var prev_cor: ?[2]f32 = null;
    for (pts, 0..) |pt, j| {
        if (!pt.voiced or pt.det_midi <= 0) {
            prev_det = null;
            prev_cor = null;
            continue;
        }
        const x = x0 + (@as(f32, @floatFromInt(j)) + 0.5) * cw;
        const yd = g.yOf(pt.det_midi);
        const yc = if (c.bypass) yd else g.yOf(pt.cor_midi);
        // Translucent correction gap ribbon between Input and Corrected pitch ("Pitch Lens")
        if (!c.bypass and @abs(yc - yd) > 0.5) {
            e.rect(.{ .x = x - cw * 0.5, .y = @min(yd, yc), .w = @max(1.2, cw), .h = @abs(yc - yd) }, pal.ribbon_fill, 0, clip);
        }
        // Input pitch trace (thin secondary line)
        const pd = [2]f32{ x, yd };
        if (prev_det) |p0| e.segment(p0[0], p0[1], pd[0], pd[1], 1.3, pal.input_trace, clip);
        prev_det = pd;
        // Corrected pitch trace (crisp accent/neon line)
        if (!c.bypass) {
            const pc = [2]f32{ x, yc };
            if (prev_cor) |p0| e.segment(p0[0], p0[1], pc[0], pc[1], 2.2, pal.cor_trace, clip);
            prev_cor = pc;
        }
    }
}

fn drawGraph(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const GraphCtx = @ptrCast(@alignCast(ctx));
    const pal = c.pal;
    e.rect(r, pal.well_bg, 0, clip);
    var g = c.g;
    g.x = r.x;
    g.y = r.y;
    g.w = r.w;
    g.h = r.h;
    const sp = g.stPx();
    // semitone rows: in-scale rows tinted, C lines stronger (adapted for light & dark themes)
    var m: i32 = @intFromFloat(@ceil(g.lo));
    while (@as(f32, @floatFromInt(m)) <= g.hi) : (m += 1) {
        const y = g.yOf(@floatFromInt(m));
        const pc: u4 = @intCast(@mod(m - c.key, 12));
        if (c.msk & (@as(u12, 1) << pc) != 0) e.rect(.{ .x = r.x, .y = y - sp / 2, .w = r.w, .h = sp }, pal.scale_tint, 0, clip);
        e.rect(.{ .x = r.x, .y = y - 0.5, .w = r.w, .h = 1 }, if (@mod(m, 12) == 0) pal.grid_c else pal.grid_st, 0, clip);
    }
    if (c.live_view) {
        drawLiveTrace(c, e, r, g, clip);
        return;
    }
    // warped beat marker hairlines
    for (c.warp_frames) |wf| {
        const wx = g.xOf(wf);
        e.rect(.{ .x = wx - 0.5, .y = r.y, .w = 1, .h = r.h }, pal.warp_grid, 0, clip);
    }
    // the analysed pitch curve
    if (c.pts) |ps| {
        var prev: ?[2]f32 = null;
        for (ps) |q| {
            if (q.conf < 0.5 or q.midi <= 0 or q.frame < g.f0 or q.frame > g.f1) {
                prev = null;
                continue;
            }
            const pnt = [2]f32{ g.xOf(q.frame), g.yOf(q.midi) };
            if (prev) |pv| {
                e.segment(pv[0], pv[1], pnt[0], pnt[1], 1.5, pal.input_trace, clip);
            }
            prev = pnt;
        }
    } else {
        e.text(.micro, "Press Analyse to find the notes of this clip.", r.x + 10, r.y + 16, pal.hint_on_well, clip);
    }
}

const NoteCtx = struct { t: *const tk.Tokens, pal: Palette, sel: bool, shift_px: f32, amount: f32, edited: bool, dw: f32 = 0, dh: f32 = 0 };

/// A blob at the detected pitch; the corrected pitch as an outline `shift_px` away (up = sharper)
/// joined by a stem.
fn drawNote(ctx: ?*const anyopaque, e: *draw.Emitter, r_hit: Rect, clip: Rect) void {
    const c: *const NoteCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    const pal = c.pal;
    // the blob at its own size, centred in the (larger) hit rect
    const dw = if (c.dw > 0) @min(c.dw, r_hit.w) else r_hit.w;
    const dh = if (c.dh > 0) @min(c.dh, r_hit.h) else r_hit.h;
    const r = Rect{ .x = r_hit.x + (r_hit.w - dw) / 2, .y = r_hit.y + (r_hit.h - dh) / 2, .w = dw, .h = dh };
    const fill = if (c.sel) pal.note_fill_sel else pal.note_fill;
    e.rect(r, fill, @min(4, r.h / 2), clip);
    if (c.sel) {
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, t.text_primary, 0, clip);
        e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, t.text_primary, 0, clip);
    }
    if (@abs(c.shift_px) > 0.5) {
        const ty = r.y + c.shift_px;
        // stem from the blob to the corrected position, and the corrected outline
        const sx = r.x + @min(6, r.w / 2);
        e.rect(.{ .x = sx, .y = @min(r.y + r.h / 2, ty + r.h / 2), .w = 1, .h = @abs(c.shift_px) }, pal.accent_on_well, 0, clip);
        e.rect(.{ .x = r.x, .y = ty, .w = r.w, .h = 1.5 }, if (c.edited) pal.accent_on_well else tk.withAlpha(pal.accent_on_well, 180), 0, clip);
        e.rect(.{ .x = r.x, .y = ty + r.h - 1.5, .w = r.w, .h = 1.5 }, if (c.edited) pal.accent_on_well else tk.withAlpha(pal.accent_on_well, 180), 0, clip);
    }
    if (c.amount < 0.999 and r.w > 24) {
        var b: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "{d:.0}%", .{c.amount * 100}) catch "";
        e.text(.micro, s, r.x + 3, r.y + r.h / 2 + 4, if (c.sel) pal.note_text_sel else pal.note_text, clip);
    }
}

// ---------------------------------------------------------------- input

fn devOf(p: *const core.Project, id: Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    return &p.tracks.items[loc.track].devices.items[loc.device];
}

fn noteOf(p: *const core.Project, id: Id) ?TN {
    const l = core.project.findTuneNote(p, id) orelse return null;
    return p.tracks.items[l.track].tune_notes.items[l.index];
}

/// The graph's current mapping with its on-screen origin (the graph node's rect).
fn liveGeo(v: *const View, dev: Id) ?Geo {
    var g = v.tune_geo orelse return null;
    if (g.dev != dev) return null;
    const n = v.findNode(.{ .tune_grid = .{ .dev = dev, .clip = g.clip } }) orelse return null;
    g.x = n.rect.x;
    g.y = n.rect.y;
    g.w = n.rect.w;
    g.h = n.rect.h;
    return g;
}

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: anytype, clicks: u32) void {
    switch (target) {
        .tune_btn => |b| {
            if (b.op >= 10) {
                const pi = b.op - 10;
                if (pi >= core.fx.tune_presets.len) return;
                const key = v.dragKey(43, b.dev ^ (@as(u64, pi) << 40) ^ v.tune_preset_n);
                v.tune_preset_n +%= 1;
                for (core.fx.tune_presets[pi].set) |kv| v.edit(.{ .set_fx_param = .{ .device = b.dev, .param = kv[0], .value = kv[1] } }, key);
                return;
            }
            if (b.op == 3) {
                g_live_trace.toggleLiveView(@intFromPtr(v), b.dev);
                return;
            }
            v.req(switch (b.op) {
                0 => .{ .tune_analyse = .{ .device = b.dev } },
                1 => .{ .tune_learn = .{ .device = b.dev } },
                else => .{ .tune_forget = .{ .device = b.dev } },
            });
        },
        .tune_note => |tn| {
            const n = noteOf(p, tn.note) orelse return;
            const g = liveGeo(v, tn.dev) orelse return;
            v.tune_sel = tn.note;
            if (clicks >= 2 and tn.part == 0) {
                const at = g.frameOf(x);
                if (at > n.start and at < n.end) v.edit(.{ .split_tune_note = .{ .note = n.id, .at = at } }, 0);
                return;
            }
            _ = mods;
            v.drag = .{ .tune_note = .{ .dev = tn.dev, .part = tn.part, .x0 = x, .y0 = y, .n0 = n, .key = v.dragKey(41, tn.note) } };
        },
        .tune_grid => |tg| {
            if (liveGeo(v, tg.dev) == null or tg.clip == 0) return;
            v.tune_sel = null;
            v.drag = .{ .tune_draw = .{ .dev = tg.dev, .clip = tg.clip, .x0 = x, .y0 = y, .x = x } };
        },
        else => {},
    }
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32, shift: bool) void {
    switch (v.drag) {
        .tune_note => |d| {
            const g = liveGeo(v, d.dev) orelse return;
            _ = p;
            const n = d.n0;
            var s = n.start;
            var e = n.end;
            var tgt = n.target;
            switch (d.part) {
                0 => {
                    const from = if (n.target >= 0) n.target else finalPitchRaw(n);
                    var m = from + (d.y0 - y) / g.stPx();
                    if (!shift) m = @round(m);
                    tgt = std.math.clamp(m, 0, 127);
                },
                1 => s = @min(g.frameOf(x), e - 1),
                else => e = @max(g.frameOf(x), s + 1),
            }
            v.edit(.{ .set_tune_note = .{ .note = n.id, .start = s, .end = e, .target = tgt, .amount = n.amount, .speed_ms = n.speed_ms, .keep = n.keep } }, d.key);
        },
        .tune_draw => |*d| d.x = x,
        else => {},
    }
}

fn finalPitchRaw(n: TN) f32 {
    return @round(n.centre);
}

pub fn pointerUp(v: *View, x: f32, y: f32) void {
    switch (v.drag) {
        .tune_draw => |d| {
            const g = liveGeo(v, d.dev) orelse return;
            const a = g.frameOf(@min(d.x0, x));
            const b = g.frameOf(@max(d.x0, x));
            if (b - a < 16) return;
            const m = std.math.clamp(@round(g.midiOf(d.y0)), 0, 127);
            v.edit(.{ .add_tune_note = .{ .device = d.dev, .clip = d.clip, .start = a, .end = b, .centre = m, .target = m } }, 0);
            _ = y;
        },
        else => {},
    }
}

/// Scroll on a note: its retune amount (per-note retune), 5 % a step (Shift 1 %).
pub fn wheel(v: *View, p: *const core.Project, target: vw.Target, dy: f32, shift: bool) bool {
    switch (target) {
        .tune_note => |tn| {
            const n = noteOf(p, tn.note) orelse return true;
            const step: f32 = if (shift) 0.01 else 0.05;
            const a = std.math.clamp(n.amount - std.math.sign(dy) * step, 0, 1);
            v.edit(.{ .set_tune_note = .{ .note = n.id, .start = n.start, .end = n.end, .target = n.target, .amount = a, .speed_ms = n.speed_ms, .keep = n.keep } }, v.dragKey(42, n.id));
            return true;
        },
        else => return false,
    }
}

/// Delete / Backspace on the selected note.
pub fn deleteSelected(v: *View, p: *const core.Project) bool {
    const id = v.tune_sel orelse return false;
    if (core.project.findTuneNote(p, id) == null) {
        v.tune_sel = null;
        return false;
    }
    v.edit(.{ .remove_tune_note = .{ .note = id } }, 0);
    v.tune_sel = null;
    return true;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "tune_ui (R38): contrast >= 4.5:1 on light themes (Win 3.11, Warm Paper, Swiss Grid) and Studio Dark" {
    const cases = [_]struct {
        name: []const u8,
        panel: []const u8,
        inset: []const u8,
        text_p: []const u8,
        text_s: []const u8,
        text_d: []const u8,
        accent: []const u8,
        tune_neon: []const u8,
    }{
        .{ .name = "studio-dark", .panel = "#26272a", .inset = "#161719", .text_p = "#e6e6e3", .text_s = "#a4a5a8", .text_d = "#6b6c71", .accent = "#f2a33a", .tune_neon = "#b58cff" },
        .{ .name = "win311", .panel = "#c0c0c0", .inset = "#ffffff", .text_p = "#000000", .text_s = "#202020", .text_d = "#3c3c3c", .accent = "#000080", .tune_neon = "#aaaaff" },
        .{ .name = "warm-paper", .panel = "#faf6ee", .inset = "#e8dfd0", .text_p = "#2b2620", .text_s = "#544c42", .text_d = "#6a6054", .accent = "#c2410c", .tune_neon = "#c2185b" },
        .{ .name = "swiss-grid", .panel = "#f7f7f5", .inset = "#ffffff", .text_p = "#0a0a0a", .text_s = "#333330", .text_d = "#545450", .accent = "#d91c1c", .tune_neon = "#b01872" },
    };
    for (cases) |cs| {
        var t = tk.defaults();
        t.surface_panel = tk.parseHex(cs.panel);
        t.surface_inset = tk.parseHex(cs.inset);
        t.text_primary = tk.parseHex(cs.text_p);
        t.text_secondary = tk.parseHex(cs.text_s);
        t.text_dim = tk.parseHex(cs.text_d);
        t.accent = tk.parseHex(cs.accent);
        t.look.tool[@intFromEnum(@import("look.zig").Tool.tune)].a = tk.parseHex(cs.tune_neon);

        const pal = palette(&t);
        try testing.expect(theme.contrast(pal.cor_trace, pal.well_bg) >= 4.5);
        try testing.expect(theme.contrast(pal.input_trace, pal.well_bg) >= 4.5);
        try testing.expect(theme.contrast(pal.accent_on_well, pal.well_bg) >= 4.5);
        try testing.expect(theme.contrast(pal.hint_on_well, pal.well_bg) >= 4.5);
        try testing.expect(theme.contrast(pal.key_text, pal.key_bg) >= 4.5);
        try testing.expect(theme.contrast(pal.accent_on_panel, t.surface_panel) >= 4.5);
        try testing.expect(theme.contrast(pal.neon_on_panel, t.surface_panel) >= 4.5);
        try testing.expect(theme.contrast(pal.note_text, theme.over(pal.note_fill, pal.well_bg)) >= 4.5);
        try testing.expect(theme.contrast(pal.note_text_sel, theme.over(pal.note_fill_sel, pal.well_bg)) >= 4.5);
    }
}

test "tune_ui (R38): LiveTrace advances on playing/signal, freezes when stopped & silent, Mix latency <= 160 ms" {
    var lt: LiveTrace = .{};
    const vk: usize = 0x1234;
    const dev: core.Id = 7;
    // Playing + voiced: records input vs corrected MIDI
    const s1 = lt.record(vk, dev, .{ .detected_hz = 223.8, .corrected_hz = 220.0, .note = 57 }, true, 100);
    try testing.expectEqual(@as(usize, 1), s1.len);
    try testing.expect(s1[0].voiced);
    try testing.expectApproxEqAbs(@as(f32, 57.0), s1[0].cor_midi, 0.02);
    try testing.expect(s1[0].det_midi > s1[0].cor_midi + 0.2);

    // Stopped + silent (D36): must freeze without pushing empty frames
    const s2 = lt.record(vk, dev, .{ .detected_hz = 0, .corrected_hz = 0, .note = -1 }, false, 100);
    try testing.expectEqual(@as(usize, 1), s2.len);
    try testing.expect(s2[0].voiced);

    // Live monitoring while stopped (voiced input): records
    const s3 = lt.record(vk, dev, .{ .detected_hz = 440.0, .corrected_hz = 440.0, .note = 69 }, false, 100);
    try testing.expectEqual(@as(usize, 2), s3.len);

    // Mix latency display matches R38 <= 160 ms budget
    const lat48 = dspLatencyMix(48_000);
    try testing.expectEqual(@as(usize, 7624), lat48);
    try testing.expect(@as(f64, @floatFromInt(lat48)) / 48_000.0 * 1000.0 <= 160.0);
}
