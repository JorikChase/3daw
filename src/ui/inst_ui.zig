//! Native instruments in the device panel (docs/instruments.md): the display beside the param
//! columns (fx_ui.body draws those for every native device kind).
//!
//!   * sampler  — zone map: each zone a box over its key range × velocity range above a keyboard,
//!                root keys marked, the last played key lit. Drop audio files on it: a zone each.
//!   * drums    — 4 × 4 pads (first pad bottom-left), lit on hits, with the selected pad's own
//!                chain (gain, pan, tune, envelope, filter, drive, crush, sends …) beside them.
//!                Click a pad: select + audition. Drop audio on a pad: its sample (several files
//!                fill the next pads).
//!   * specimen — specimen A and B (their real harmonic frames as strata), and the live orb
//!                between them: size = engine level, core colour = spectral centroid, swirl =
//!                LFO, liquid = the A → B morph. Drag the orb: ← → morph, ↑ ↓ grow, Shift + drag
//!                mutate (the orb controls of the Alien Studio look, D65/D78).
//! Every value is read from the project or the engine's readouts (`Status.fx_gr`), never faked.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const skin = @import("skin.zig");

const View = vw.View;
const Layout = vw.Layout;
const LK = vw.LK;
const Id = core.Id;
const F = core.fx;
const P = core.project;
const Rect = draw.Rect;
const G = core.genome;

const note_names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
/// "C1" for 36 (Live's naming: 60 = C3).
pub fn noteName(k: u8, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{d}", .{ note_names[k % 12], @as(i32, k / 12) - 2 }) catch "?";
}

fn readout(v: *const View, dev: Id) [3]f32 {
    for (v.status.fx_gr) |g| if (g.dev == dev) return g.gr;
    return .{ 0, 0, 0 };
}

pub fn display(v: *View, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    switch (dev.kind) {
        .sampler => sampler(v, tr, dev, did),
        .drums => drums(v, tr, dev, did),
        .specimen => specimen(v, dev, did),
        else => {},
    }
    _ = p;
}

// ------------------------------------------------------------------ sampler: zone map

const max_draw_zones = 48;
const ZoneCtx = struct {
    t: *const tk.Tokens,
    n: usize = 0,
    lo: [max_draw_zones]u8 = undefined,
    hi: [max_draw_zones]u8 = undefined,
    lv: [max_draw_zones]u8 = undefined,
    hv: [max_draw_zones]u8 = undefined,
    root: [max_draw_zones]u8 = undefined,
    rr: [max_draw_zones]u8 = undefined,
    last_key: i32 = -1,
    color: tk.Rgba,
};

fn drawZones(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const ZoneCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    const kb_h: f32 = @min(22, r.h * 0.25);
    const map = Rect{ .x = r.x, .y = r.y, .w = r.w, .h = r.h - kb_h - 2 };
    const kw = r.w / 128;
    // octave lines
    var o: usize = 0;
    while (o < 128) : (o += 12) e.rect(.{ .x = r.x + @as(f32, @floatFromInt(o)) * kw, .y = map.y, .w = 1, .h = map.h }, t.line_grid, 0, clip);
    // zones: key range × velocity range (velocity up)
    for (0..c.n) |i| {
        const x0 = r.x + @as(f32, @floatFromInt(c.lo[i])) * kw;
        const x1 = r.x + @as(f32, @floatFromInt(@as(u16, c.hi[i]) + 1)) * kw;
        const y0 = map.y + map.h * (1 - @as(f32, @floatFromInt(c.hv[i])) / 127);
        const y1 = map.y + map.h * (1 - @as(f32, @floatFromInt(c.lv[i] -| 1)) / 127);
        const zc = tk.mix(c.color, 0xffffffff, @as(f32, @floatFromInt(c.rr[i] % 4)) * 0.15);
        const zr = Rect{ .x = x0 + 1, .y = y0 + 1, .w = @max(2, x1 - x0 - 2), .h = @max(2, y1 - y0 - 2) };
        e.rect(zr, tk.withAlpha(zc, 70), 2, clip);
        e.rect(.{ .x = zr.x, .y = zr.y, .w = zr.w, .h = 1.5 }, zc, 0, clip);
        const rx = r.x + (@as(f32, @floatFromInt(c.root[i])) + 0.5) * kw;
        e.rect(.{ .x = rx - 0.75, .y = zr.y, .w = 1.5, .h = zr.h }, tk.withAlpha(zc, 200), 0, clip);
    }
    if (c.n == 0) { // polish-3: the long hint, else the short one, cut with an ellipsis in a narrow map
        const long = "Drop audio here: each file becomes a zone";
        const fit_w = r.w - 20;
        const hint = if (e.measure(.xs_medium, long) <= fit_w) long else "Drop audio";
        vw.textFit(e, .xs_medium, hint, r.x + 10, map.y + map.h / 2 + 4, t.text_dim, fit_w, clip);
    }
    // keyboard
    const ky = r.y + r.h - kb_h;
    for (0..128) |k| {
        const black = switch (k % 12) {
            1, 3, 6, 8, 10 => true,
            else => false,
        };
        const kr = Rect{ .x = r.x + @as(f32, @floatFromInt(k)) * kw, .y = ky, .w = @max(1, kw - 0.5), .h = if (black) kb_h * 0.62 else kb_h };
        const lit = c.last_key == @as(i32, @intCast(k));
        e.rect(kr, if (lit) c.color else if (black) tk.mix(t.surface_inset, 0xff000000, 0.5) else tk.mix(t.text_primary, t.surface_panel, 0.3), 0, clip);
    }
}

fn sampler(v: *View, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    var c: ZoneCtx = .{ .t = t, .color = t.look.neon(skin.toolNamed("sampler")) };
    var vb: std.ArrayList(u8) = .empty;
    const a = k.arena.allocator();
    vb.appendSlice(a, "{\"zones\":[") catch {};
    for (tr.zones.items) |z| if (z.device == dev.id) {
        if (c.n < max_draw_zones) {
            c.lo[c.n] = z.lo_key;
            c.hi[c.n] = z.hi_key;
            c.lv[c.n] = z.lo_vel;
            c.hv[c.n] = z.hi_vel;
            c.root[c.n] = z.root;
            c.rr[c.n] = z.rr;
            c.n += 1;
        }
        vb.print(a, "{s}{{\"id\":{d},\"media\":{d},\"root\":{d},\"keys\":[{d},{d}],\"vel\":[{d},{d}],\"rr\":{d},\"loop\":{}}}", .{ if (vb.items.len > 10) "," else "", z.id, z.media, z.root, z.lo_key, z.hi_key, z.lo_vel, z.hi_vel, z.rr, z.loop }) catch {};
    };
    const g = readout(v, dev.id);
    c.last_key = if (g[1] > 0) @intFromFloat(g[2]) else -1;
    vb.print(a, "],\"voices\":{d},\"level\":{d:.4}}}", .{ g[1], g[0] }) catch {};
    k.box(.{ .w = .grow, .h = .grow, .dir = .column, .gap = 4, .pad = .{ .l = 6, .r = 4 } });
    defer k.end();
    k.text(k.fmt("Zones {d} · voices {d:.0}", .{ c.n, g[1] }), .{ .face = .micro, .color = t.text_secondary });
    k.leaf(.{
        .id = k.fmt("{s}.zones", .{did}),
        .tag = .{ .inst_zones = dev.id },
        .role = "map",
        .name = "Zone map",
        .value = vb.items,
        .actions = "[\"drop\"]",
        .w = .grow,
        .h = .grow,
        .min_h = 60,
        .custom = drawZones,
        .custom_ctx = k.keep(ZoneCtx, c),
    });
}

// ------------------------------------------------------------------ drums: the Sampler Rack
//
// docs/sampler-rack.md. A 4 × 4 grid of the visible bank (16 notes from 4 + 16 × bank; bank 2
// starts at C1 = 36, bottom-left, as in Live), each pad with its name, note and a mini
// waveform; a bank strip, "Pick files…" and the computer-keyboard toggle above; the selected
// pad's editor beside. Drop files or folders on a pad (replace it) or on the strip (fill the
// empty pads); drag a pad onto another to swap (⌥ copies); right-click for its menu.

const PadCtx = struct {
    t: *const tk.Tokens,
    name: [32]u8 = undefined,
    name_len: u8 = 0,
    note: u8,
    sel: bool,
    lit: bool,
    sample: bool,
    choke: u8,
    mute: bool,
    color: tk.Rgba,
    hover: bool = false,
    pressed: bool = false,
    /// no pad at this note yet (an empty cell)
    vacant: bool = false,
    gate: bool = false,
    rev: bool = false,
    /// mini waveform (`Emitter.audio` params), null while the summary is not ready
    wave: ?[4]f32 = null,
    wave_alpha: f32 = 1,
    /// swap in progress: the pad being dragged / the drop target (1 swap, 2 copy)
    dragged: bool = false,
    drop: u8 = 0,
    renaming: bool = false,
};

fn drawPad(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const PadCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    const rc = r.intersect(clip);
    if (c.vacant) {
        e.rect(r, tk.withAlpha(t.surface_inset, 160), t.radius_sm, clip);
    } else {
        // D93: pads are the same raised buttons as notes and step cells (the look's chip shape in
        // skinned looks); lit when playback hits them, squashed while pressed, lifted on hover
        var st = t.look.shapeOf(.chip).style();
        st.stroke = 0;
        @import("note_btn.zig").draw_(e, r, .{
            .color = c.color,
            .velocity = 0.85,
            .on = c.sample,
            .selected = c.sel,
            .hover = c.hover,
            .pressed = c.pressed,
            .muted = c.mute or c.dragged,
            .lit = if (c.lit) 1 else 0,
            .focus = t.focus_ring,
            .shape = if (t.look.skinned()) st else null,
            .fill = false,
        }, clip);
    }
    // dark on a filled (sample) pad, the tool colour on an empty one
    if (c.wave) |w| e.audio(.{ .x = r.x + 4, .y = r.y + 14, .w = r.w - 8, .h = @max(6, r.h - 24) }, w, rc, if (c.sample) tk.mix(c.color, 0xff000000, 0.65) else c.color, .audio_clip, 1);
    const nm = if (c.name_len > 0) c.name[0..c.name_len] else (if (c.sample) "Sample" else "");
    if (c.renaming) {
        e.rect(.{ .x = r.x + 2, .y = r.y + 2, .w = r.w - 4, .h = 13 }, t.surface_inset, 2, clip);
        e.text(.micro, nm, r.x + 5, r.y + 12, t.text_primary, rc);
        e.rect(.{ .x = @min(r.x + r.w - 4, r.x + 5 + e.measure(.micro, nm) + 1), .y = r.y + 4, .w = 1, .h = 10 }, t.accent, 0, clip);
    } else vw.textFit(e, .micro, nm, r.x + 5, r.y + 12, if (c.sample) t.text_primary else t.text_dim, r.w - 8, rc);
    var nb: [8]u8 = undefined;
    e.text(.micro, noteName(c.note, &nb), r.x + 5, r.y + r.h - 5, t.text_dim, rc);
    var tags: [16]u8 = undefined;
    var tl: usize = 0;
    if (c.gate) {
        @memcpy(tags[tl..][0..2], "G ");
        tl += 2;
    }
    if (c.rev) {
        @memcpy(tags[tl..][0..2], "R ");
        tl += 2;
    }
    if (c.choke > 0) {
        const w: []const u8 = std.fmt.bufPrint(tags[tl..], "C{d}", .{c.choke}) catch "";
        tl += w.len;
    }
    if (tl > 0) e.text(.micro, tags[0..tl], r.x + r.w - 4 - e.measure(.micro, tags[0..tl]), r.y + r.h - 5, t.state_warn, rc);
    if (c.mute) e.rect(.{ .x = r.x + r.w - 8, .y = r.y + 4, .w = 4, .h = 4 }, t.text_dim, 2, clip);
    if (c.drop != 0) { // the drop target of a pad drag: outline + what will happen
        const col = if (c.drop == 2) t.state_warn else t.accent;
        for ([_]Rect{ .{ .x = r.x, .y = r.y, .w = r.w, .h = 2 }, .{ .x = r.x, .y = r.y + r.h - 2, .w = r.w, .h = 2 }, .{ .x = r.x, .y = r.y, .w = 2, .h = r.h }, .{ .x = r.x + r.w - 2, .y = r.y, .w = 2, .h = r.h } }) |b| e.rect(b, col, 0, clip);
        const lbl = if (c.drop == 2) "+ Copy" else "Swap";
        const lw = e.measure(.micro, lbl) + 10;
        e.rect(.{ .x = r.x + (r.w - lw) / 2, .y = r.y + r.h / 2 - 7, .w = lw, .h = 14 }, t.surface_panel, 3, clip);
        e.text(.micro, lbl, r.x + (r.w - lw) / 2 + 5, r.y + r.h / 2 + 3, col, rc);
    }
    if (c.dragged) { // the pad being moved: dimmed, says so
        e.rect(r, tk.withAlpha(0xff000000, 120), t.radius_sm, clip);
        e.text(.micro, "moving…", r.x + 5, r.y + r.h / 2 + 3, t.text_primary, rc);
    }
}

/// The note a bank's bottom-left pad plays (bank 2 = C1 = 36, as in Live's default view).
pub fn bankStart(bank: u8) u8 {
    return @intCast(@min(@as(u16, 4) + 16 * @as(u16, bank), 127));
}
pub const n_banks = 8;

pub fn padIdAt(p: *const core.Project, dev: Id, index: u8) ?Id {
    const loc = p.findDevice(dev) orelse return null;
    for (p.tracks.items[loc.track].pads.items) |pd| if (pd.device == dev and pd.index == index) return pd.id;
    return null;
}

fn hasSample(tr: *const core.Track, dev: Id, index: u8) bool {
    for (tr.zones.items) |z| if (z.device == dev and z.pad == index) return true;
    return false;
}

fn firstZone(tr: *const core.Track, dev: Id, index: u8) ?*const P.Zone {
    for (tr.zones.items) |*z| if (z.device == dev and z.pad == index) return z;
    return null;
}

/// `Emitter.audio` params for frames [f0, f1) of media `m` drawn `w` points wide.
fn waveParams(v: *const View, m: core.MediaId, f0: f64, f1: f64, w: f32) ?[4]f32 {
    const ml = v.media orelse return null;
    const mg = ml.get(ml.ctx, m) orelse return null;
    if (mg.levels == 0 or f1 <= f0) return null;
    const fpp = (f1 - f0) / @max(1, @as(f64, w) * 2);
    var k: u32 = 0;
    var span: f64 = @floatFromInt(mg.hop);
    while (k + 1 < mg.levels and span * 2 <= fpp) : (k += 1) span *= 2;
    return .{ @floatCast(f0 / span), @floatCast(f1 / span), @floatFromInt(mg.base[k]), @floatFromInt(mg.len[k]) };
}

/// The frames a pad plays (its zone cut by the pad's Start / End).
fn padSpan(p: *const core.Project, z: *const P.Zone, pd: *const P.Pad) ?[2]f64 {
    const m = p.findMedia(z.media) orelse return null;
    const e0: f64 = @floatFromInt(if (z.end == 0) m.frames else z.end);
    const s0: f64 = @floatFromInt(z.start);
    return .{ s0 + (e0 - s0) * pd.p[F.pad.start], s0 + (e0 - s0) * pd.p[F.pad.end] };
}

pub fn selectedPad(v: *const View, tr: *const core.Track, dev: Id) ?*const P.Pad {
    var first: ?*const P.Pad = null;
    for (tr.pads.items) |*pd| if (pd.device == dev) {
        if (v.inst_pad_sel) |s| if (s == pd.id) return pd;
        if (first == null or pd.index < first.?.index) first = pd;
    };
    return first;
}

fn drums(v: *View, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const p = v.project orelse return;
    const neon = t.look.neon(skin.toolNamed("drums"));
    const g = readout(v, dev.id);
    const sel = selectedPad(v, tr, dev.id);
    const bank = @min(v.rack_bank, n_banks - 1);
    const base = bankStart(bank);
    k.box(.{ .w = .grow, .h = .grow, .gap = 8, .pad = .{ .l = 6, .r = 4 } });
    defer k.end();
    // ---- left: the strip (banks, Pick files…, keys) over the 4 × 4 grid
    {
        k.box(.{ .w = .fixed, .wv = 4 * 66, .h = .grow, .dir = .column, .gap = 3 });
        defer k.end();
        {
            k.box(.{ .id = k.fmt("{s}.strip", .{did}), .tag = .{ .rack_pick = dev.id }, .name = "Sampler Rack strip", .w = .grow, .h = .fixed, .hv = 16, .gap = 2, .cross = .center, .actions = "[\"drop\"]" });
            defer k.end();
            for (0..n_banks) |b| {
                var used = false;
                const b0 = bankStart(@intCast(b));
                for (tr.pads.items) |pd| if (pd.device == dev.id and pd.note >= b0 and pd.note < b0 + 16 and hasSample(tr, dev.id, pd.index)) {
                    used = true;
                };
                var nb0: [8]u8 = undefined;
                var nb1: [8]u8 = undefined;
                wg.button(k, t, vw.LK.Opts{
                    .id = k.fmt("{s}.bank.{d}", .{ did, b }),
                    .tag = vw.Target{ .rack_bank = .{ .dev = dev.id, .bank = @intCast(b) } },
                    .role = "tab",
                    .name = k.fmt("Bank {d}: {s}–{s}", .{ b + 1, noteName(b0, &nb0), noteName(@min(127, b0 + 15), &nb1) }),
                    .value = k.fmt("{{\"bank\":{d},\"first_note\":{d},\"selected\":{},\"samples\":{}}}", .{ b, b0, b == bank, used }),
                    .actions = "[\"click\"]",
                    .w = .fixed,
                    .wv = 13,
                    .h = .fixed,
                    .hv = 14,
                }, if (used) "•" else "", b == bank, neon);
            }
            k.leaf(.{ .w = .grow, .h = .fixed, .hv = 1 });
            wg.button(k, t, vw.LK.Opts{ .id = k.fmt("{s}.keys", .{did}), .tag = .{ .rack_keys = dev.id }, .role = "switch", .name = "Computer MIDI keyboard (M)", .value = k.fmt("{{\"on\":{},\"octave\":{d},\"velocity\":{d}}}", .{ v.kbd.on, v.kbd.oct, v.kbd.vel }), .actions = "[\"click\"]", .w = .fixed, .wv = 34, .h = .fixed, .hv = 14 }, "Keys", v.kbd.on, neon);
            wg.button(k, t, vw.LK.Opts{ .id = k.fmt("{s}.pick", .{did}), .tag = .{ .rack_pick = dev.id }, .role = "button", .name = "Pick files…", .actions = "[\"click\",\"drop\"]", .w = .fixed, .wv = 70, .h = .fixed, .hv = 14 }, "Pick files…", false, neon);
        }
        var row: usize = 4;
        while (row > 0) {
            row -= 1;
            k.box(.{ .w = .grow, .h = .grow, .gap = 3 });
            defer k.end();
            for (0..4) |col| {
                const note16: u16 = @as(u16, base) + @as(u16, @intCast(row * 4 + col));
                if (note16 > 127) {
                    k.leaf(.{ .w = .fixed, .wv = 63, .h = .grow });
                    continue;
                }
                const note: u8 = @intCast(note16);
                const pi = P.padAtNote(tr, dev.id, note);
                const drag_over: u8 = switch (v.drag) {
                    .rack_pad => |d| if (d.moved and d.dev == dev.id and d.over != null and d.over.? == note and d.note != note) (if (d.copy) 2 else 1) else 0,
                    else => 0,
                };
                if (pi == null) {
                    const c: PadCtx = .{ .t = t, .note = note, .sel = false, .lit = false, .sample = false, .choke = 0, .mute = false, .color = neon, .vacant = true, .drop = drag_over };
                    k.leaf(.{
                        .id = k.fmt("{s}.cell.{d}", .{ did, note }),
                        .tag = .{ .rack_cell = .{ .dev = dev.id, .note = note } },
                        .role = "button",
                        .name = "Empty pad",
                        .value = k.fmt("{{\"note\":{d},\"sample\":false}}", .{note}),
                        .actions = "[\"drop\"]",
                        .w = .fixed,
                        .wv = 63,
                        .h = .grow,
                        .custom = drawPad,
                        .custom_ctx = k.keep(PadCtx, c),
                    });
                    continue;
                }
                const pd = &tr.pads.items[pi.?];
                const idx = pd.index;
                const has = hasSample(tr, dev.id, idx);
                const me: vw.Target = .{ .inst_pad = .{ .dev = dev.id, .index = idx } };
                var c: PadCtx = .{
                    .t = t,
                    .note = pd.note,
                    .sel = sel != null and sel.?.id == pd.id,
                    .lit = g[0] > 0.002 and @as(i32, @intFromFloat(g[1])) == idx,
                    .sample = has,
                    .choke = pd.choke,
                    .mute = pd.mute,
                    .color = neon,
                    .hover = std.meta.eql(v.hover, me),
                    .pressed = std.meta.eql(v.pressed, me),
                    .gate = pd.p[F.pad.mode] >= 0.5,
                    .rev = pd.p[F.pad.reverse] >= 0.5,
                    .wave_alpha = t.waveform_alpha,
                    .drop = drag_over,
                    .dragged = switch (v.drag) {
                        .rack_pad => |d| d.moved and d.dev == dev.id and d.note == note,
                        else => false,
                    },
                };
                const name = if (v.rack_rename) |rn| (if (rn.pad == pd.id) rn.buf[0..rn.len] else pd.name.slice()) else pd.name.slice();
                c.renaming = if (v.rack_rename) |rn| rn.pad == pd.id else false;
                c.name_len = @intCast(@min(name.len, c.name.len));
                @memcpy(c.name[0..c.name_len], name[0..c.name_len]);
                if (firstZone(tr, dev.id, idx)) |z| if (padSpan(p, z, pd)) |sp| {
                    c.wave = waveParams(v, z.media, if (c.rev) sp[1] else sp[0], if (c.rev) sp[0] else sp[1], 55);
                };
                k.leaf(.{
                    .id = k.fmt("{s}.pad.{d}", .{ did, idx }),
                    .tag = me,
                    .role = "button",
                    .name = if (pd.name.len > 0) k.fmt("{s}", .{pd.name.slice()}) else "Pad",
                    .value = k.fmt("{{\"pad\":{d},\"index\":{d},\"note\":{d},\"choke\":{d},\"sample\":{},\"selected\":{},\"lit\":{},\"mode\":\"{s}\",\"reverse\":{},\"wave\":{}}}", .{ pd.id, idx, pd.note, pd.choke, has, c.sel, c.lit, if (c.gate) "gate" else "one_shot", c.rev, c.wave != null }),
                    .actions = "[\"click\",\"drag\",\"drop\",\"right_click\"]",
                    .w = .fixed,
                    .wv = 63,
                    .h = .grow,
                    .custom = drawPad,
                    .custom_ctx = k.keep(PadCtx, c),
                });
            }
        }
    }
    // ---- right: the selected pad's editor
    const pd = sel orelse return;
    k.box(.{ .w = .grow, .h = .grow, .dir = .column, .clip = true, .gap = 2 });
    defer k.end();
    var nb: [8]u8 = undefined;
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .cross = .center });
        defer k.end();
        k.text(k.fmt("{s} · {s} · pad {d}", .{ noteName(pd.note, &nb), if (pd.name.len > 0) pd.name.slice() else "empty", pd.index + 1 }), .{ .face = .micro, .color = t.text_secondary });
    }
    // the sample: whole file, the played span (Start … End) bright
    if (firstZone(tr, dev.id, pd.index)) |z| if (p.findMedia(z.media)) |m| {
        const sp = padSpan(p, z, pd) orelse .{ 0, 0 };
        const fr: f64 = @floatFromInt(@max(1, m.frames));
        k.leaf(.{
            .id = k.fmt("{s}.wave", .{did}),
            .tag = .{ .rack_wave = pd.id },
            .role = "img",
            .name = "Pad sample",
            .value = k.fmt("{{\"frames\":{d},\"start\":{d:.4},\"end\":{d:.4}}}", .{ m.frames, pd.p[F.pad.start], pd.p[F.pad.end] }),
            .w = .grow,
            .h = .fixed,
            .hv = 20,
            .custom = drawWave,
            .custom_ctx = k.keep(WaveCtx, .{ .t = t, .color = neon, .wave = waveParams(v, z.media, 0, fr, 260), .u0 = @floatCast(sp[0] / fr), .u1 = @floatCast(sp[1] / fr), .alpha = t.waveform_alpha, .rev = pd.p[F.pad.reverse] >= 0.5 }),
        });
    };
    // simple controls first (Live's Simpler-on-a-pad set), then tone
    const cols = [_][]const u8{ &.{ F.pad.gain, F.pad.pan, F.pad.tune, F.pad.fine, F.pad.start, F.pad.end }, &.{ F.pad.mode, F.pad.attack, F.pad.decay, F.pad.release, F.pad.reverse, F.pad.vel_amp }, &.{ F.pad.filter, F.pad.cutoff, F.pad.reso, F.pad.drive, F.pad.crush }, &.{ F.pad.send_a, F.pad.send_b } };
    k.box(.{ .w = .grow, .h = .grow, .gap = 10 });
    defer k.end();
    for (cols, 0..) |list, ci| {
        k.box(.{ .w = .grow, .h = .grow, .dir = .column, .clip = true });
        defer k.end();
        for (list) |i| {
            const s0 = F.pad_specs[i];
            const x = pd.p[i];
            var buf: [32]u8 = undefined;
            const disp = F.formatSpec(s0, x, &buf);
            padRow(v, did, if (i == F.pad.tune) "Transpose" else s0.name, .{ .pad_param = .{ .pad = pd.id, .param = @intCast(i) } }, k.fmt("{s}.padparam.{d}", .{ did, i }), F.toNorm(s0, x), x, s0.min, s0.max, disp, neon);
        }
        if (ci == 2) { // the choke group: a pad cuts every other pad of its group
            var cb: [8]u8 = undefined;
            const disp = if (pd.choke == 0) "None" else std.fmt.bufPrint(&cb, "{d}", .{pd.choke}) catch "?";
            padRow(v, did, "Choke", .{ .rack_choke = pd.id }, k.fmt("{s}.choke", .{did}), @as(f32, @floatFromInt(pd.choke)) / 16, @floatFromInt(pd.choke), 0, 16, disp, t.state_warn);
        }
    }
}

fn padRow(v: *View, did: []const u8, label: []const u8, tag: vw.Target, id: []const u8, u: f32, x: f32, mn: f32, mx: f32, disp: []const u8, color: tk.Rgba) void {
    _ = did;
    const t = &v.tok;
    const k = &v.lk;
    k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .gap = 4, .cross = .center });
    defer k.end();
    k.box(.{ .w = .fixed, .wv = 54, .h = .fixed, .hv = 12, .clip = true, .cross = .center });
    k.text(label, .{ .face = .micro, .color = t.text_secondary });
    k.end();
    k.leaf(.{
        .id = id,
        .tag = tag,
        .role = "slider",
        .name = label,
        .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"display\":\"{s}\"}}", .{ u, x, mn, mx, disp }),
        .actions = "[\"click\",\"drag\",\"scroll\",\"double_click\"]",
        .w = .grow,
        .min_w = 30, // a narrow panel clips the column instead of squeezing the bar to 2 pt (polish-3)
        .max_w = 80,
        .h = .fixed,
        .hv = 12,
        .custom = wg.drawBar,
        .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u, .color = color }),
    });
    k.text(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = t.text_dim });
}

const WaveCtx = struct { t: *const tk.Tokens, color: tk.Rgba, wave: ?[4]f32, u0: f32, u1: f32, alpha: f32, rev: bool };

fn drawWave(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const WaveCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    if (c.wave) |w| e.audio(r, w, r.intersect(clip), c.color, .audio_clip, c.alpha * 0.45);
    // the played span: full strength, framed by the Start / End markers
    const x0 = r.x + r.w * std.math.clamp(c.u0, 0, 1);
    const x1 = r.x + r.w * std.math.clamp(c.u1, 0, 1);
    const sr = Rect{ .x = x0, .y = r.y, .w = @max(1, x1 - x0), .h = r.h };
    if (c.wave) |w| {
        const span = w[1] - w[0];
        e.audio(sr, .{ w[0] + span * c.u0, w[0] + span * c.u1, w[2], w[3] }, sr.intersect(clip), c.color, .audio_clip, c.alpha);
    }
    e.rect(.{ .x = x0 - 1, .y = r.y, .w = 2, .h = r.h }, t.text_primary, 0, clip);
    e.rect(.{ .x = x1 - 1, .y = r.y, .w = 2, .h = r.h }, t.text_primary, 0, clip);
    if (c.rev) e.text(.micro, "reversed", r.x + 4, r.y + 10, t.state_warn, clip);
}

// ------------------------------------------------------------------ Sampler Rack: pad menu

/// The pad menu's actions (ctx_menu `.pad`).
pub fn padAct(v: *View, p: *const core.Project, pad: Id, a: anytype) void {
    const l = P.findPad(p, pad) orelse return;
    const tr = &p.tracks.items[l.track];
    const pd = tr.pads.items[l.index];
    switch (a) {
        .pad_rename => {
            var r: @TypeOf(v.rack_rename.?) = .{ .pad = pad };
            const n = pd.name.slice();
            r.len = @intCast(@min(n.len, r.buf.len));
            @memcpy(r.buf[0..r.len], n[0..r.len]);
            v.rack_rename = r;
        },
        .pad_clear => v.edit(.{ .clear_pad = .{ .pad = pad } }, 0),
        .pad_duplicate => { // onto the next empty pad above it
            var n: u16 = @as(u16, pd.note) + 1;
            while (n <= 127) : (n += 1) {
                const i = P.padAtNote(tr, pd.device, @intCast(n)) orelse break;
                if (!hasSample(tr, pd.device, tr.pads.items[i].index)) break;
            }
            if (n > 127) return @import("areas_view.zig").say(v, "No empty pad above {d}", .{pd.note});
            v.edit(.{ .swap_pads = .{ .device = pd.device, .a = pd.note, .b = @intCast(n), .copy = true } }, 0);
        },
        .pad_reverse => v.edit(.{ .set_pad_param = .{ .pad = pad, .param = F.pad.reverse, .value = if (pd.p[F.pad.reverse] >= 0.5) 0 else 1 } }, 0),
        .pad_gate => v.edit(.{ .set_pad_param = .{ .pad = pad, .param = F.pad.mode, .value = if (pd.p[F.pad.mode] >= 0.5) 0 else 1 } }, 0),
        .pad_choke => |g| v.edit(.{ .set_pad = .{ .pad = pad, .choke = g } }, 0),
        else => {},
    }
}

pub fn renameKey(v: *View, key: @import("types.zig").Key, mods: @import("types.zig").Mods) void {
    const r = &(v.rack_rename orelse return);
    _ = r;
    const rr = &v.rack_rename.?;
    switch (key) {
        .escape => v.rack_rename = null,
        .enter => {
            v.edit(.{ .set_pad = .{ .pad = rr.pad, .name = core.Name.from(rr.buf[0..rr.len]) } }, 0);
            v.rack_rename = null;
        },
        .backspace, .delete => {
            if (mods.cmd or mods.alt) rr.len = 0 else rr.len -|= 1;
        },
        else => {},
    }
}

pub fn renameText(v: *View, s: []const u8) void {
    if (v.rack_rename == null) return;
    const rr = &v.rack_rename.?;
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        if (rr.len >= rr.buf.len) break;
        rr.buf[rr.len] = ch;
        rr.len += 1;
    }
}

// ------------------------------------------------------------------ computer MIDI keyboard

/// Live's computer MIDI keyboard: M toggles; A W S E D F T G Y H U J K O L P ; ' play a
/// chromatic octave and a half; Z / X octave down / up; C / V velocity down / up. It plays the
/// selected track's instrument; on a Sampler Rack, A is the visible bank's first pad.
pub const Kbd = struct {
    on: bool = false,
    oct: i8 = 0,
    vel: u8 = 100,
    /// the note each key started (so a key-up ends that note even after Z / X)
    held: [layout.len]?u8 = @splat(null),
    track: Id = 0,
};

const layout = [_]@import("types.zig").Key{ .a, .w, .s, .e, .d, .f, .t, .g, .y, .h, .u, .j, .k, .o, .l, .p, .semicolon, .quote };

fn kbdBase(v: *const View, p: *const core.Project, tid: Id) i32 {
    const tr = &p.tracks.items[p.trackIndex(tid) orelse return 60];
    if (P.instrumentIndex(tr)) |i| if (tr.devices.items[i].kind == .drums) return bankStart(@min(v.rack_bank, n_banks - 1));
    return 60;
}

/// True when the key was the keyboard's (consumed).
pub fn keyMidi(v: *View, p: *const core.Project, key: @import("types.zig").Key, mods: @import("types.zig").Mods, repeat: bool) bool {
    if (mods.cmd or mods.ctrl or mods.alt) return false;
    if (key == .m and !mods.shift) {
        if (repeat) return true;
        v.kbd.on = !v.kbd.on;
        if (!v.kbd.on) allOff(v);
        @import("areas_view.zig").say(v, "Computer MIDI keyboard {s}", .{if (v.kbd.on) "on (A … ' play, Z/X octave, C/V velocity)" else "off"});
        return true;
    }
    if (!v.kbd.on) return false;
    switch (key) {
        .z, .x => {
            if (!repeat) v.kbd.oct = std.math.clamp(v.kbd.oct + @as(i8, if (key == .x) 1 else -1), -4, 5);
            return true;
        },
        .c, .v => {
            if (!repeat) v.kbd.vel = if (key == .v) @min(127, v.kbd.vel + 20) else @max(1, v.kbd.vel -| 20);
            return true;
        },
        else => {},
    }
    const slot = std.mem.indexOfScalar(@import("types.zig").Key, &layout, key) orelse return false;
    if (repeat or v.kbd.held[slot] != null) return true;
    const tid = v.sel_track orelse return true;
    const n = kbdBase(v, p, tid) + 12 * @as(i32, v.kbd.oct) + @as(i32, @intCast(slot));
    if (n < 0 or n > 127) return true;
    v.kbd.held[slot] = @intCast(n);
    v.kbd.track = tid;
    v.req(.{ .audition = .{ .track = tid, .key = @intCast(n), .velocity = @as(f32, @floatFromInt(v.kbd.vel)) / 127, .on = true } });
    return true;
}

pub fn keyMidiUp(v: *View, key: @import("types.zig").Key) void {
    const slot = std.mem.indexOfScalar(@import("types.zig").Key, &layout, key) orelse return;
    const n = v.kbd.held[slot] orelse return;
    v.kbd.held[slot] = null;
    v.req(.{ .audition = .{ .track = v.kbd.track, .key = n, .on = false } });
}

fn allOff(v: *View) void {
    for (&v.kbd.held) |*h| if (h.*) |n| {
        v.req(.{ .audition = .{ .track = v.kbd.track, .key = n, .on = false } });
        h.* = null;
    };
}

// ------------------------------------------------------------------ specimen: orbs

const OrbCtx = struct {
    t: *const tk.Tokens,
    look: prim.OrbLook,
    aero: bool,
    time: f32,
    level: f32,
    centroid: f32,
    lfo: f32,
    morph: f32,
    mutate: f32,
    grow: f32,
    a: [8]f32,
    b: [8]f32,
    cur: [8]f32,
};

const band_cols = [_][]const u8{ "#ff6b7a", "#ff8a4a", "#ffb23a", "#c9f75f", "#86e05a", "#2fe6d6", "#4fb8ff", "#9ff3ff" };

/// 16 harmonics → 8 strata (normalised to their sum).
fn strataOf(h0: *const [G.n_harm]f32, h1: *const [G.n_harm]f32, wave: f32) [8]f32 {
    var o: [8]f32 = @splat(0);
    var sum: f32 = 0;
    for (0..G.n_harm) |i| {
        const x = h0[i] + (h1[i] - h0[i]) * wave;
        o[i / 2] += x;
        sum += x;
    }
    if (sum > 0) for (&o) |*x| {
        x.* /= sum;
    };
    return o;
}

/// Spectral centroid (Hz) → 0..1 on the 60 Hz – 12 kHz log axis.
fn centroidU(hz: f32) f32 {
    if (hz <= 0) return 0;
    return std.math.clamp(@log(hz / 60) / @log(@as(f32, 200)), 0, 1);
}

fn drawOrbs(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const OrbCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    if (!c.aero) e.rect(r, t.surface_inset, t.radius_sm, clip);
    const cy = r.y + r.h * 0.5;
    // radii follow the width too: at 1024 pt the display the columns leave is ~80 pt wide and A,
    // B and the live orb piled up (polish-3)
    const small = @min(@min(r.h * 0.22, 30), r.w * 0.12);
    const ax = r.x + small + 10;
    const bx = r.x + r.w - small - 10;
    const hues = [_]tk.Rgba{ tk.parseHex("#2fe6d6"), tk.parseHex("#ff4fd8") };
    // specimen A and B: their own spectra
    for ([_]f32{ ax, bx }, [_]*const [8]f32{ &c.a, &c.b }, 0..) |x, sp, i| {
        var st: [8]prim.Stratum = undefined;
        for (0..8) |b| st[b] = .{ .color = tk.parseHex(band_cols[b]), .frac = sp[b] * 0.8 };
        prim.orb(e, x, cy, small, hues[i], .{ .look = c.look, .level = 0.8, .time = c.time + @as(f32, @floatFromInt(i)) * 3, .strata = &st, .swell = 0.02 }, clip);
        e.text(.micro, if (i == 0) "A" else "B", x - 3, cy + small + 13, t.text_secondary, clip);
    }
    // morph track
    const mx = ax + (bx - ax) * c.morph;
    e.rect(.{ .x = ax + small + 4, .y = cy, .w = @max(0, bx - ax - 2 * small - 8), .h = 1 }, tk.withAlpha(t.text_dim, 120), 0, clip);
    // the live orb (engine values): size = level, core = centroid, swirl = LFO
    const lvl_db = if (c.level > 1e-5) 20 * std.math.log10(c.level) else -100;
    const lu = std.math.clamp((lvl_db + 60) / 60, 0, 1);
    const big = @min(@min(r.h * 0.36, 52), r.w * 0.2) * (0.75 + 0.25 * lu);
    const ramp = [_][]const u8{ "#ff6b7a", "#ffb23a", "#86e05a", "#2fe6d6", "#4fb8ff", "#9ff3ff" };
    const cu = centroidU(c.centroid);
    const core_c = tk.parseHex(ramp[@min(ramp.len - 1, @as(usize, @intFromFloat(cu * @as(f32, @floatFromInt(ramp.len)))))]);
    var st: [8]prim.Stratum = undefined;
    for (0..8) |b| st[b] = .{ .color = tk.parseHex(band_cols[b]), .frac = c.cur[b] * (0.25 + 0.7 * lu) };
    prim.orb(e, mx, cy, big, hues[0], .{
        .look = c.look,
        .level = 0.25 + 0.7 * lu,
        .time = c.time,
        .swirl = 0.5 + 0.5 * c.lfo,
        .tilt = c.lfo * 0.25,
        .strata = &st,
        .core = tk.withAlpha(core_c, @intFromFloat(80 + 170 * lu)),
        .col2 = hues[1],
        .mix = c.morph,
        .bubbles = c.mutate,
        .glow = if (c.look == .alien) 5 else 0,
    }, clip);
    // grow ring: how far the sound starts small
    prim.arc(e, mx, cy, big + 7, 0, std.math.tau * @max(0.02, c.grow), if (c.aero) tk.parseHex("#86e05a") else t.accent, .{ .thickness = 3 }, clip);
    var lb: [64]u8 = undefined;
    vw.textFit(e, .micro, std.fmt.bufPrint(&lb, "{d:.0} dB · {d:.0} Hz · LFO {d:.2}", .{ @max(-99, lvl_db), c.centroid, c.lfo }) catch "", r.x + 8, r.y + 12, t.text_secondary, r.w - 16, clip);
}

fn specimen(v: *View, dev: *const core.Device, did: []const u8) void {
    const t = &v.tok;
    const k = &v.lk;
    const g = readout(v, dev.id);
    const ga = G.Genome.fromSeed(@intFromFloat(@round(dev.fx[F.specimen.seed_a])));
    const gb = G.Genome.fromSeed(@intFromFloat(@round(dev.fx[F.specimen.seed_b])));
    const gc = G.genomeOf(&dev.fx, 0);
    const wave = dev.fx[F.specimen.wave];
    const aero = t.look.aeroOn();
    const c: OrbCtx = .{
        .t = t,
        .look = if (aero) t.look.aero.orb else .flat,
        .aero = aero,
        .time = v.anim.life(t.look.aero.motion),
        .level = g[0],
        .centroid = g[1],
        .lfo = g[2],
        .morph = dev.fx[F.specimen.morph],
        .mutate = dev.fx[F.specimen.mutate],
        .grow = dev.fx[F.specimen.grow],
        .a = strataOf(&ga.h0, &ga.h1, wave),
        .b = strataOf(&gb.h0, &gb.h1, wave),
        .cur = strataOf(&gc.h0, &gc.h1, wave),
    };
    k.box(.{ .w = .grow, .h = .grow, .dir = .column, .pad = .{ .l = 6, .r = 4 } });
    defer k.end();
    k.leaf(.{
        .id = k.fmt("{s}.orb", .{did}),
        .tag = .{ .inst_orb = dev.id },
        .role = "slider",
        .name = "Specimen orb",
        .value = k.fmt("{{\"level\":{d:.5},\"centroid_hz\":{d:.1},\"lfo\":{d:.3},\"morph\":{d:.3},\"grow\":{d:.3},\"mutate\":{d:.3},\"seed_a\":{d:.0},\"seed_b\":{d:.0}}}", .{ g[0], g[1], g[2], c.morph, c.grow, c.mutate, dev.fx[F.specimen.seed_a], dev.fx[F.specimen.seed_b] }),
        .actions = "[\"drag\"]",
        .w = .grow,
        .h = .grow,
        .min_h = 80,
        .custom = drawOrbs,
        .custom_ctx = k.keep(OrbCtx, c),
    });
}

// ------------------------------------------------------------------ input

fn devOf(p: *const core.Project, id: Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    return &p.tracks.items[loc.track].devices.items[loc.device];
}

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: @import("types.zig").Mods, clicks: u32) void {
    switch (target) {
        .inst_pad => |ip| {
            const loc = p.findDevice(ip.dev) orelse return;
            const tr = &p.tracks.items[loc.track];
            for (tr.pads.items) |pd| if (pd.device == ip.dev and pd.index == ip.index) {
                v.inst_pad_sel = pd.id;
                v.sel_device = ip.dev;
                v.sel_track = tr.id;
                // a click plays the pad, velocity from how high on the pad it was hit (Live)
                const vel: f32 = if (v.findNode(target)) |n| std.math.clamp(1 - (y - n.rect.y) / @max(1, n.rect.h) * 0.8, 0.2, 1) else 0.9;
                v.req(.{ .audition = .{ .track = tr.id, .key = pd.note, .velocity = vel, .on = true } });
                v.inst_audition = .{ .track = tr.id, .key = pd.note };
                // and may become a drag onto another pad (swap; ⌥ copy)
                v.drag = .{ .rack_pad = .{ .dev = ip.dev, .note = pd.note, .x0 = x, .y0 = y, .copy = mods.alt } };
            };
        },
        .rack_cell => |rc| v.sel_device = rc.dev,
        .rack_bank => |rb| v.rack_bank = rb.bank,
        .rack_pick => |id| v.req(.{ .rack_pick = .{ .device = id, .start = bankStart(@min(v.rack_bank, n_banks - 1)) } }),
        .rack_keys => _ = keyMidi(v, p, .m, .{}, false),
        .rack_wave => {},
        .rack_choke => |pid| {
            const pl = P.findPad(p, pid) orelse return;
            const pd = &p.tracks.items[pl.track].pads.items[pl.index];
            const g: u8 = if (clicks >= 2) 0 else if (mods.shift) (pd.choke + 16) % 17 else (pd.choke + 1) % 17;
            v.edit(.{ .set_pad = .{ .pad = pid, .choke = g } }, 0);
        },
        .pad_param => |pp| {
            const pl = P.findPad(p, pp.pad) orelse return;
            const pd = &p.tracks.items[pl.track].pads.items[pl.index];
            const s = F.pad_specs[pp.param];
            if (clicks >= 2) return v.edit(.{ .set_pad_param = .{ .pad = pp.pad, .param = pp.param, .value = s.def } }, 0);
            switch (s.scale) {
                .toggle => return v.edit(.{ .set_pad_param = .{ .pad = pp.pad, .param = pp.param, .value = if (pd.p[pp.param] >= 0.5) 0 else 1 } }, 0),
                .choice => return v.edit(.{ .set_pad_param = .{ .pad = pp.pad, .param = pp.param, .value = @mod(pd.p[pp.param] + 1, @as(f32, @floatFromInt(s.choices.len))) } }, 0),
                else => {},
            }
            v.drag = .{ .pad_param = .{ .pad = pp.pad, .param = pp.param, .x0 = x, .y0 = y, .v0 = F.toNorm(s, pd.p[pp.param]), .key = v.dragKey(13, pp.pad ^ (@as(u64, pp.param) << 48)) } };
        },
        .inst_orb => |id| {
            const d = devOf(p, id) orelse return;
            v.sel_device = id;
            v.drag = .{ .inst_orb = .{ .dev = id, .x0 = x, .y0 = y, .morph = d.fx[F.specimen.morph], .grow = d.fx[F.specimen.grow], .mutate = d.fx[F.specimen.mutate], .shift = mods.shift, .key = v.dragKey(14, id) } };
        },
        .inst_zones => |id| v.sel_device = id,
        else => {},
    }
}

pub fn pointerDrag(v: *View, x: f32, y: f32, shift: bool) void {
    switch (v.drag) {
        .pad_param => |d| {
            const s = F.pad_specs[d.param];
            const kk: f32 = if (shift) 0.1 else 1;
            const u = std.math.clamp(d.v0 + vw.dragDelta(d.x0, d.y0, x, y) / 90 * kk, 0, 1);
            v.edit(.{ .set_pad_param = .{ .pad = d.pad, .param = d.param, .value = F.fromNorm(s, u) } }, d.key);
        },
        .rack_pad => |*d| {
            d.copy = v.held.alt; // ⌥ switches swap ⇄ copy during the drag (Live)
            if (!d.moved and @abs(x - d.x0) + @abs(y - d.y0) > 5) {
                d.moved = true;
                if (v.inst_audition) |a| { // a drag is not a hit: stop the audition now
                    v.req(.{ .audition = .{ .track = a.track, .key = a.key, .on = false } });
                    v.inst_audition = null;
                }
            }
            d.over = switch (v.hitTest(x, y)) {
                .inst_pad => |ip| if (ip.dev == d.dev) noteOfPad(v, ip.dev, ip.index) else null,
                .rack_cell => |rc| if (rc.dev == d.dev) rc.note else null,
                else => null,
            };
        },
        .inst_orb => |d| {
            // ← → morph, ↑ ↓ grow; Shift: ↑ ↓ mutate (one undo step per gesture)
            const dm = (x - d.x0) / 220;
            const dg = (d.y0 - y) / 160;
            v.edit(.{ .set_fx_param = .{ .device = d.dev, .param = F.specimen.morph, .value = std.math.clamp(d.morph + dm, 0, 1) } }, d.key);
            if (d.shift) {
                v.edit(.{ .set_fx_param = .{ .device = d.dev, .param = F.specimen.mutate, .value = std.math.clamp(d.mutate + dg, 0, 1) } }, d.key);
            } else v.edit(.{ .set_fx_param = .{ .device = d.dev, .param = F.specimen.grow, .value = std.math.clamp(d.grow + dg, 0, 1) } }, d.key);
        },
        else => {},
    }
}

pub fn pointerUp(v: *View, p: *const core.Project, mods: @import("types.zig").Mods) void {
    _ = p;
    if (v.inst_audition) |a| {
        v.req(.{ .audition = .{ .track = a.track, .key = a.key, .on = false } });
        v.inst_audition = null;
    }
    switch (v.drag) {
        .rack_pad => |d| if (d.moved) if (d.over) |to| if (to != d.note) {
            v.edit(.{ .swap_pads = .{ .device = d.dev, .a = d.note, .b = to, .copy = mods.alt } }, 0); // Live: ⌥ held at the release copies (switchable mid-drag)
        },
        else => {},
    }
}

fn noteOfPad(v: *const View, dev: Id, index: u8) ?u8 {
    const p = v.project orelse return null;
    const loc = p.findDevice(dev) orelse return null;
    for (p.tracks.items[loc.track].pads.items) |pd| if (pd.device == dev and pd.index == index) return pd.note;
    return null;
}

pub fn wheel(v: *View, p: *const core.Project, pp: anytype, dy: f32, shift: bool) void {
    if (@TypeOf(pp) == Id) { // the choke group
        const pl = P.findPad(p, pp) orelse return;
        const c = p.tracks.items[pl.track].pads.items[pl.index].choke;
        if (dy < 0 and c < 16) v.edit(.{ .set_pad = .{ .pad = pp, .choke = c + 1 } }, 0);
        if (dy > 0 and c > 0) v.edit(.{ .set_pad = .{ .pad = pp, .choke = c - 1 } }, 0);
        return;
    }
    const pl = P.findPad(p, pp.pad) orelse return;
    const pd = &p.tracks.items[pl.track].pads.items[pl.index];
    const s = F.pad_specs[pp.param];
    const u = F.toNorm(s, pd.p[pp.param]);
    v.edit(.{ .set_pad_param = .{ .pad = pp.pad, .param = pp.param, .value = F.fromNorm(s, std.math.clamp(u - dy * (if (shift) @as(f32, 0.001) else 0.005), 0, 1)) } }, v.dragKey(15, pp.pad ^ (@as(u64, pp.param) << 48)));
}

/// A file drop over an instrument display: the target device and pad (null = not over one).
pub fn dropTarget(target: vw.Target) ?struct { dev: Id, pad: ?u8, note: ?u8 = null, fill: bool = false } {
    return switch (target) {
        .inst_pad => |ip| .{ .dev = ip.dev, .pad = ip.index },
        .inst_zones => |id| .{ .dev = id, .pad = null },
        .rack_cell => |rc| .{ .dev = rc.dev, .pad = null, .note = rc.note },
        .rack_pick, .rack_keys => |id| .{ .dev = id, .pad = null, .fill = true },
        .rack_bank => |b| .{ .dev = b.dev, .pad = null, .fill = true },
        else => null,
    };
}
