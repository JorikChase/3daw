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

// ------------------------------------------------------------------ drums: pads

const PadCtx = struct {
    t: *const tk.Tokens,
    name: [24]u8 = undefined,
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
};

fn drawPad(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const PadCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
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
        .muted = c.mute,
        .lit = if (c.lit) 1 else 0,
        .focus = t.focus_ring,
        .shape = if (t.look.skinned()) st else null,
        .fill = false,
    }, clip);
    const nm = if (c.name_len > 0) c.name[0..c.name_len] else (if (c.sample) "Sample" else "Empty");
    e.text(.micro, nm, r.x + 5, r.y + 12, if (c.sample) t.text_primary else t.text_dim, r.intersect(clip));
    var nb: [8]u8 = undefined;
    e.text(.micro, noteName(c.note, &nb), r.x + 5, r.y + r.h - 5, t.text_dim, r.intersect(clip));
    if (c.choke > 0) {
        var cb: [6]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&cb, "C{d}", .{c.choke}) catch "", r.x + r.w - 18, r.y + r.h - 5, t.state_warn, r.intersect(clip));
    }
    if (c.mute) e.rect(.{ .x = r.x + r.w - 8, .y = r.y + 4, .w = 4, .h = 4 }, t.text_dim, 2, clip);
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
    const neon = t.look.neon(skin.toolNamed("drums"));
    const g = readout(v, dev.id);
    const sel = selectedPad(v, tr, dev.id);
    k.box(.{ .w = .grow, .h = .grow, .gap = 8, .pad = .{ .l = 6, .r = 4 } });
    defer k.end();
    // pad grid: rows top → bottom = pads 12..15, 8..11, 4..7, 0..3 (first pad bottom-left)
    {
        k.box(.{ .w = .fixed, .wv = 4 * 66, .h = .grow, .dir = .column, .gap = 3 });
        defer k.end();
        var row: usize = 4;
        while (row > 0) {
            row -= 1;
            k.box(.{ .w = .grow, .h = .grow, .gap = 3 });
            defer k.end();
            for (0..4) |col| {
                const idx: u8 = @intCast(row * 4 + col);
                var pad: ?*const P.Pad = null;
                for (tr.pads.items) |*pd| if (pd.device == dev.id and pd.index == idx) {
                    pad = pd;
                };
                const pd = pad orelse {
                    k.leaf(.{ .w = .fixed, .wv = 63, .h = .grow });
                    continue;
                };
                var has = false;
                for (tr.zones.items) |z| has = has or (z.device == dev.id and z.pad == idx);
                const me: vw.Target = .{ .inst_pad = .{ .dev = dev.id, .index = idx } };
                var c: PadCtx = .{ .t = t, .note = pd.note, .sel = sel != null and sel.?.id == pd.id, .lit = g[0] > 0.002 and @as(i32, @intFromFloat(g[1])) == idx, .sample = has, .choke = pd.choke, .mute = pd.mute, .color = neon, .hover = std.meta.eql(v.hover, me), .pressed = std.meta.eql(v.pressed, me) };
                c.name_len = @intCast(@min(pd.name.len, c.name.len));
                @memcpy(c.name[0..c.name_len], pd.name.slice()[0..c.name_len]);
                k.leaf(.{
                    .id = k.fmt("{s}.pad.{d}", .{ did, idx }),
                    .tag = .{ .inst_pad = .{ .dev = dev.id, .index = idx } },
                    .role = "button",
                    .name = if (pd.name.len > 0) k.fmt("{s}", .{pd.name.slice()}) else "Pad",
                    .value = k.fmt("{{\"pad\":{d},\"index\":{d},\"note\":{d},\"choke\":{d},\"sample\":{},\"selected\":{},\"lit\":{}}}", .{ pd.id, idx, pd.note, pd.choke, has, c.sel, c.lit }),
                    .actions = "[\"click\",\"drop\"]",
                    .w = .fixed,
                    .wv = 63,
                    .h = .grow,
                    .custom = drawPad,
                    .custom_ctx = k.keep(PadCtx, c),
                });
            }
        }
    }
    // the selected pad's chain
    const pd = sel orelse return;
    k.box(.{ .w = .grow, .h = .grow, .dir = .column, .clip = true, .gap = 2 });
    defer k.end();
    var nb: [8]u8 = undefined;
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .cross = .center });
        defer k.end();
        k.text(k.fmt("Pad {d} · {s} · {s}", .{ pd.index + 1, if (pd.name.len > 0) pd.name.slice() else "—", noteName(pd.note, &nb) }), .{ .face = .micro, .color = t.text_secondary });
    }
    // two columns of eight
    k.box(.{ .w = .grow, .h = .grow, .gap = 10 });
    defer k.end();
    for (0..2) |col| {
    k.box(.{ .w = .grow, .h = .grow, .dir = .column, .clip = true });
    defer k.end();
    for (F.pad_specs[col * 8 ..][0..8], col * 8..) |s, i| {
        const x = pd.p[i];
        const u = F.toNorm(s, x);
        var buf: [32]u8 = undefined;
        const disp = F.formatSpec(s, x, &buf);
        k.box(.{ .w = .grow, .h = .fixed, .hv = 16, .gap = 4, .cross = .center });
        defer k.end();
        k.box(.{ .w = .fixed, .wv = 62, .h = .fixed, .hv = 12, .clip = true, .cross = .center });
        k.text(s.name, .{ .face = .micro, .color = t.text_secondary });
        k.end();
        k.leaf(.{
            .id = k.fmt("{s}.padparam.{d}", .{ did, i }),
            .tag = .{ .pad_param = .{ .pad = pd.id, .param = @intCast(i) } },
            .role = "slider",
            .name = s.name,
            .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"display\":\"{s}\"}}", .{ u, x, s.min, s.max, disp }),
            .actions = "[\"click\",\"drag\",\"scroll\",\"double_click\"]",
            .w = .grow,
            .min_w = 36, // a narrow panel clips the column instead of squeezing the bar to 2 pt (polish-3)
            .max_w = 90,
            .h = .fixed,
            .hv = 12, // 12 pt target like the FX bars (was 9; polish-3)
            .custom = wg.drawBar,
            .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u, .color = neon }),
        });
        k.text(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = t.text_dim });
    }
    }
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
                v.req(.{ .audition = .{ .track = tr.id, .key = pd.note, .velocity = 0.9, .on = true } });
                v.inst_audition = .{ .track = tr.id, .key = pd.note };
            };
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

pub fn pointerUp(v: *View) void {
    if (v.inst_audition) |a| {
        v.req(.{ .audition = .{ .track = a.track, .key = a.key, .on = false } });
        v.inst_audition = null;
    }
}

pub fn wheel(v: *View, p: *const core.Project, pp: anytype, dy: f32, shift: bool) void {
    const pl = P.findPad(p, pp.pad) orelse return;
    const pd = &p.tracks.items[pl.track].pads.items[pl.index];
    const s = F.pad_specs[pp.param];
    const u = F.toNorm(s, pd.p[pp.param]);
    v.edit(.{ .set_pad_param = .{ .pad = pp.pad, .param = pp.param, .value = F.fromNorm(s, std.math.clamp(u - dy * (if (shift) @as(f32, 0.001) else 0.005), 0, 1)) } }, v.dragKey(15, pp.pad ^ (@as(u64, pp.param) << 48)));
}

/// A file drop over an instrument display: the target device and pad (null = not over one).
pub fn dropTarget(target: vw.Target) ?struct { dev: Id, pad: ?u8 } {
    return switch (target) {
        .inst_pad => |ip| .{ .dev = ip.dev, .pad = ip.index },
        .inst_zones => |id| .{ .dev = id, .pad = null },
        else => null,
    };
}
