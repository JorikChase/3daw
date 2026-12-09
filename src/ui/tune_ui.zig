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

const View = vw.View;
const Rect = draw.Rect;

const Readout = struct { detected_hz: f32, corrected_hz: f32, note: i32 };

fn decode(g: [3]f32) Readout {
    return .{ .detected_hz = g[0], .corrected_hz = g[1], .note = if (g[0] > 0) @intFromFloat(g[2]) else -1 };
}

/// Header items for a tune device (`g` = its `fx_gr` slots).
pub fn readout(v: *View, dev: *const core.Device, did: []const u8, g: [3]f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const ro = decode(g);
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
    k.text(cor_txt, .{ .face = .micro, .color = t.accent });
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

/// ±100 cents around the target note: centre tick, detected pitch (dim, top half) and corrected
/// pitch (accent, bottom half).
fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    if (t.look.skinned()) return drawMeterConsole(c, e, r, clip);
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    const mid = r.x + r.w / 2;
    e.rect(.{ .x = mid - 0.5, .y = r.y + 1, .w = 1, .h = r.h - 2 }, t.line_divider, 0, clip);
    if (c.ro.detected_hz <= 0) return;
    const dc = std.math.clamp(centsOff(c.ro.detected_hz, c.ro.note), -100, 100);
    e.rect(.{ .x = mid + dc / 100 * r.w / 2 - 2, .y = r.y + 1, .w = 4, .h = r.h / 2 - 1 }, t.text_dim, 1, clip);
    if (c.ro.corrected_hz > 0 and !c.bypass) {
        const cc = std.math.clamp(centsOff(c.ro.corrected_hz, c.ro.note), -100, 100);
        e.rect(.{ .x = mid + cc / 100 * r.w / 2 - 2, .y = r.y + r.h / 2, .w = 4, .h = r.h / 2 - 1 }, t.accent, 1, clip);
    }
}

/// Console: an LED strip of ±100 cents, the corrected pitch lit in Tune's neon, the detected
/// pitch as a dim cell, the centre cell always marked.
fn drawMeterConsole(c: *const MeterCtx, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const t = c.t;
    const neon = t.look.neon(.tune);
    e.rect(r, t.look.display_well, 0, clip);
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
        const col = if (cor != null and cor.? == i) neon else if (det != null and det.? == i) t.text_secondary else if (i == n / 2) tk.withAlpha(t.text_primary, 90) else tk.withAlpha(neon, 26);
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

/// The clip the graph shows: the selected clip if it is on the device's track, else the first
/// clip with notes, else the first clip.
fn clipOf(v: *const View, tr: *const core.Track, dev: Id) ?*const core.Clip {
    if (v.sel_clip) |sc| for (tr.clips.items) |*c| if (c.id == sc and c.lane == core.project.none) return c;
    for (tr.tune_notes.items) |n| if (n.device == dev) for (tr.clips.items) |*c| if (c.id == n.clip) return c;
    for (tr.clips.items) |*c| if (c.lane == core.project.none) return c;
    return null;
}

fn mediaRate(p: *const core.Project, c: *const core.Clip) f64 {
    for (p.media.items) |m| if (m.id == c.media) return m.sample_rate;
    return p.sample_rate;
}

const GraphCtx = struct {
    t: *const tk.Tokens,
    g: Geo,
    pts: ?[]const T.TunePt,
    neon: u32,
    key: i32,
    msk: u12,
};

const T = @import("types.zig");

/// The graph area: button bar + the pitch graph with its notes. `w`, `h` = the box size.
pub fn graph(v: *View, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8, w: f32, h: f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const neon = t.look.neon(.tune);
    const F = core.fx.tune;
    const clip = clipOf(v, tr, dev.id);
    // ---- bar: mode, voicing, buttons, clip
    {
        k.box(.{ .w = .fixed, .wv = w, .h = .fixed, .hv = bar_h, .gap = 6, .cross = .center });
        defer k.end();
        const mode: usize = @intFromFloat(std.math.clamp(@round(dev.fx[F.mode]), 0, 2));
        const live = mode == 1 or (mode == 0 and tr.arm and tr.kind == .audio);
        const lat_ms: f64 = if (live) 12 else @as(f64, @floatFromInt(dspLatencyMix(p.sample_rate))) / p.sample_rate * 1000;
        k.text(k.fmt("{s} · {s} detector · {d:.0} ms", .{ core.fx.tune_mode_names[mode], if (live) "Live" else "Mix", lat_ms }), .{ .face = .micro, .color = t.text_secondary });
        const learned = dev.fx[F.cal_learned] >= 0.5;
        const narrow = w < 640;
        if (!narrow) k.text(if (learned) "voicing: learned for this singer" else "voicing: default", .{ .face = .micro, .color = if (learned) neon else t.text_dim });
        k.leaf(.{ .w = .grow });
        if (clip != null and !narrow) if (clip) |c| k.text(k.fmt("{s}", .{if (c.name.slice().len > 0) c.name.slice() else "clip"}), .{ .face = .micro, .color = t.text_dim });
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
    const gh = @max(40, h - bar_h - 4);
    const gw = @max(40, w - keys_w);
    var g: Geo = .{ .dev = dev.id, .w = gw, .h = gh };
    var notes: std.ArrayList(TN) = .empty;
    if (clip) |c| {
        g.clip = c.id;
        const rate = mediaRate(p, c);
        g.f0 = @intCast(c.offset);
        g.f1 = g.f0 + @max(1, @as(i64, @intFromFloat(core.time.tickToSample(c.length, p.tempo_bpm, rate))));
        for (tr.tune_notes.items) |n| if (n.device == dev.id and n.clip == c.id) notes.append(k.arena.allocator(), n) catch {};
    }
    const pts: ?[]const T.TunePt = if (v.tune_provider) |tp| (if (clip) |c| tp.curve(tp.ctx, dev.id, c.id) else null) else null;
    // pitch range: notes, targets and the curve, ≥ 1 octave
    var lo: f32 = 127;
    var hi: f32 = 0;
    for (notes.items) |n| {
        lo = @min(lo, @min(n.centre, finalPitch(dev, n)));
        hi = @max(hi, @max(n.centre, finalPitch(dev, n)));
    }
    if (pts) |ps| for (ps) |q| if (q.conf >= 0.5 and q.midi > 0) {
        lo = @min(lo, q.midi);
        hi = @max(hi, q.midi);
    };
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
    k.box(.{ .w = .fixed, .wv = w, .h = .fixed, .hv = gh });
    defer k.end();
    // key lane (note names)
    k.leaf(.{ .w = .fixed, .wv = keys_w, .h = .fixed, .hv = gh, .custom = drawKeys, .custom_ctx = k.keep(GraphCtx, .{ .t = t, .g = g, .pts = null, .neon = neon, .key = key, .msk = msk }) });
    // the graph itself (the empty-space target: draw a note); notes float on it
    k.box(.{
        .id = k.fmt("{s}.tune.graph", .{did}),
        .tag = .{ .tune_grid = .{ .dev = dev.id, .clip = g.clip } },
        .role = "graph",
        .name = "Tune graph",
        .value = k.fmt("{{\"clip\":{d},\"notes\":{d},\"analysed\":{},\"lo\":{d},\"hi\":{d},\"frames\":[{d},{d}]}}", .{ g.clip, notes.items.len, pts != null, g.lo, g.hi, g.f0, g.f1 }),
        .actions = "[\"drag\"]",
        .w = .fixed,
        .wv = gw,
        .h = .fixed,
        .hv = gh,
        .clip = true,
        .custom = drawGraph,
        .custom_ctx = k.keep(GraphCtx, .{ .t = t, .g = g, .pts = pts, .neon = neon, .key = key, .msk = msk }),
    });
    defer k.end();
    // remember the mapping (relative to the graph box; its origin is resolved at draw time)
    v.tune_geo = g;
    v.tune_geo_pending = true;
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
            .custom_ctx = k.keep(NoteCtx, .{ .t = t, .neon = neon, .sel = sel, .shift_px = (n.centre - fin) * sp, .amount = n.amount, .edited = n.target >= 0, .dw = nw, .dh = nh }),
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

fn dspLatencyMix(fs: f64) usize {
    // dsp.tune.Tune.latencyFor(fs, .mix) without importing dsp into the UI: SwiftF0's look-ahead
    // (2816 samples at 16 kHz + resampler) + the shifter's margin (2.3 periods at 70 Hz)
    const half: f64 = if (fs == 16_000) 0 else @min(128, @ceil(16 * fs / 16_000)) + 1;
    return @intFromFloat(@ceil(2816 * fs / 16_000) + half + 1 + @ceil(2.3 * fs / 70) + 2);
}

fn drawKeys(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const GraphCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    e.rect(r, t.surface_inset, 0, clip);
    var g = c.g;
    g.y = r.y;
    const sp = g.stPx();
    var m: i32 = @intFromFloat(@ceil(g.lo));
    while (@as(f32, @floatFromInt(m)) <= g.hi) : (m += 1) {
        const y = g.yOf(@floatFromInt(m));
        const pc: u4 = @intCast(@mod(m, 12));
        const black = (@as(u12, 0x54a) >> pc) & 1 == 1;
        if (black) e.rect(.{ .x = r.x, .y = y - sp / 2, .w = r.w * 0.6, .h = sp }, tk.withAlpha(t.text_dim, 64), 0, clip);
        if (pc == 0) {
            var b: [8]u8 = undefined;
            const s = std.fmt.bufPrint(&b, "C{d}", .{@divFloor(m, 12) - 1}) catch "";
            e.text(.micro, s, r.x + 2, y + 4, t.text_secondary, clip);
        }
    }
}

fn drawGraph(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const GraphCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    e.rect(r, if (t.look.skinned()) t.look.display_well else t.surface_inset, 0, clip);
    var g = c.g;
    g.x = r.x;
    g.y = r.y;
    g.w = r.w;
    g.h = r.h;
    const sp = g.stPx();
    // semitone rows: in-scale rows lighter, C lines stronger
    var m: i32 = @intFromFloat(@ceil(g.lo));
    while (@as(f32, @floatFromInt(m)) <= g.hi) : (m += 1) {
        const y = g.yOf(@floatFromInt(m));
        const pc: u4 = @intCast(@mod(m - c.key, 12));
        if (c.msk & (@as(u12, 1) << pc) != 0) e.rect(.{ .x = r.x, .y = y - sp / 2, .w = r.w, .h = sp }, tk.withAlpha(c.neon, 10), 0, clip);
        e.rect(.{ .x = r.x, .y = y - 0.5, .w = r.w, .h = 1 }, if (@mod(m, 12) == 0) t.line_divider else tk.withAlpha(t.line_divider, 90), 0, clip);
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
                const x0 = @min(pv[0], pnt[0]);
                const y0 = @min(pv[1], pnt[1]);
                e.rect(.{ .x = x0, .y = y0 - 0.75, .w = @max(1, @abs(pnt[0] - pv[0])), .h = @max(1.5, @abs(pnt[1] - pv[1]) + 1.5) }, tk.withAlpha(t.text_secondary, 170), 0, clip);
            }
            prev = pnt;
        }
    } else {
        e.text(.micro, "Press Analyse to find the notes of this clip.", r.x + 10, r.y + 16, t.text_dim, clip);
    }
}

const NoteCtx = struct { t: *const tk.Tokens, neon: u32, sel: bool, shift_px: f32, amount: f32, edited: bool, dw: f32 = 0, dh: f32 = 0 };

/// A blob at the detected pitch; the corrected pitch as an outline `shift_px` away (up = sharper)
/// joined by a stem.
fn drawNote(ctx: ?*const anyopaque, e: *draw.Emitter, r_hit: Rect, clip: Rect) void {
    const c: *const NoteCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    // the blob at its own size, centred in the (larger) hit rect
    const dw = if (c.dw > 0) @min(c.dw, r_hit.w) else r_hit.w;
    const dh = if (c.dh > 0) @min(c.dh, r_hit.h) else r_hit.h;
    const r = Rect{ .x = r_hit.x + (r_hit.w - dw) / 2, .y = r_hit.y + (r_hit.h - dh) / 2, .w = dw, .h = dh };
    const fill = tk.withAlpha(c.neon, if (c.sel) 200 else 120);
    e.rect(r, fill, @min(4, r.h / 2), clip);
    if (c.sel) {
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, t.text_primary, 0, clip);
        e.rect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, t.text_primary, 0, clip);
    }
    if (@abs(c.shift_px) > 0.5) {
        const ty = r.y + c.shift_px;
        // stem from the blob to the corrected position, and the corrected outline
        const sx = r.x + @min(6, r.w / 2);
        e.rect(.{ .x = sx, .y = @min(r.y + r.h / 2, ty + r.h / 2), .w = 1, .h = @abs(c.shift_px) }, t.accent, 0, clip);
        e.rect(.{ .x = r.x, .y = ty, .w = r.w, .h = 1.5 }, if (c.edited) t.accent else tk.withAlpha(t.accent, 160), 0, clip);
        e.rect(.{ .x = r.x, .y = ty + r.h - 1.5, .w = r.w, .h = 1.5 }, if (c.edited) t.accent else tk.withAlpha(t.accent, 160), 0, clip);
    }
    if (c.amount < 0.999 and r.w > 24) {
        var b: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "{d:.0}%", .{c.amount * 100}) catch "";
        e.text(.micro, s, r.x + 3, r.y + r.h / 2 + 4, t.text_primary, clip);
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
