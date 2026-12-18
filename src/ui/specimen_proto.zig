//! D158/D159/D161 phase 1: design prototypes of the Specimen experience, drawn with 3DAW's own
//! renderer so the showcase (docs/showcase/) shows real renders, not mock-ups from another tool.
//!
//! Three directions (A Observatory, B Greenhouse, C Athanor), five screens each (genome work
//! section, helix, gene network, learn a sample, the orb journey). Every screen reads the real
//! Specimen device it is opened on: its genome (seeds A/B, morph, mutate, DNA edits), locks,
//! Atonality, Grow All, branch mode and stars; the 12 branch directions and the coupling between
//! genes are the real `core.genome` maths. What the engine does not have yet (learning a sample,
//! lineage, the network v2 routes) is drawn from deterministic stand-in data and labelled.
//!
//! Prototype only: the Lab shows it when `TDAW_SPECIMEN_PROTO` is set (e.g. `A1`), and the strip
//! at the top switches direction and screen. Nothing here edits the project.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");

pub const View = vw.View;
pub const Rect = draw.Rect;
pub const Rgba = tk.Rgba;
pub const E = draw.Emitter;
pub const G = core.genome;
pub const S = core.fx.specimen;
pub const hex = tk.parseHex;
pub const alpha = tk.withAlpha;
pub const mix = tk.mix;
pub const tau = std.math.tau;
pub const pi = std.math.pi;

pub const screens = [_][]const u8{ "1 Genome", "2 Helix", "3 Network", "4 Learn", "5 Orb journey", "6 Rack" };
pub const n_screen = screens.len;

/// The three looks (D164: all stay in development).
pub const looks = [_][]const u8{ "A  Observatory", "B  Greenhouse", "C  Athanor" };
pub const n_look = looks.len;

/// `v.lab.proto`: 0 = off, else 1 + look * 8 + screen.
pub fn encode(look: usize, scr: usize) u8 {
    const l: usize = @min(look, n_look - 1);
    const s: usize = @min(scr, n_screen - 1);
    return @intCast(1 + l * 8 + s);
}
pub fn screenOf(p: u8) usize {
    return @min(n_screen - 1, (p - 1) % 8);
}
pub fn lookOf(p: u8) usize {
    return @min(n_look - 1, (p - 1) / 8);
}

/// Reads `TDAW_SPECIMEN_PROTO` ("A1" … "C6"; a bare digit means Athanor) once.
pub fn fromEnv() u8 {
    if (comptime @import("builtin").target.cpu.arch.isWasm()) return 0; // no environment on the web
    const raw = std.c.getenv("TDAW_SPECIMEN_PROTO") orelse return 0;
    const s = std.mem.span(raw);
    if (s.len == 0) return 0;
    var look: usize = 2;
    var scr: usize = 0;
    for (s) |ch| switch (ch) {
        'A'...'C' => look = ch - 'A',
        'a'...'c' => look = ch - 'a',
        '1'...'6' => scr = ch - '1',
        else => {},
    };
    return encode(look, scr);
}

// ------------------------------------------------------------------ prototype play state
//
// D164: the workflow is clickable. The prototype keeps its own state (phase 2 moves each piece to
// device params / project state); every clickable thing is a node `lab.proto.<id>` in the MCP tree.

/// Clickable ids (the low byte of the `.proto` Lab hit code).
pub const Id = struct {
    pub const look0: u8 = 248; // 248..250: the look
    pub const classic: u8 = 251; // back to the classic Lab
    pub const large: u8 = 252; // the Lab's area full size (and back)
    pub const depth: u8 = 253; // the selected route's depth dial (drag)
    pub const float: u8 = 254; // float the last bottle onto MIDI (a new track playing it)
    pub const serve: u8 = 255; // the shop counter: bottle the brew, float it, next order
    pub const order0: u8 = 204; // 204..207: the shop counter's order tickets
    pub const vial0: u8 = 8; // 8..19: select gene k
    pub const seal0: u8 = 20; // 20..31: toggle the (prototype) seal on gene k
    pub const route0: u8 = 32; // 32..151: route cell src * 12 + gene
    pub const herb0: u8 = 152; // 152..163: add branch b's herb to the brew
    pub const sample: u8 = 164; // pour in the sample (learn)
    pub const grind: u8 = 165; // grind: cycles 25 / 50 / 75 / 100 %
    pub const stir: u8 = 166; // stir toward the learned target
    pub const bottle: u8 = 167; // bottle the brew
    pub const empty: u8 = 168; // empty the cauldron (back to the seed)
    pub const bottle0: u8 = 170; // 170..177: pick bottle i
    pub const slot0: u8 = 220; // 220..235: rack place i (phase 1c: 16 a page)
    pub const ract0: u8 = 180; // 180..186: rack place actions
    pub const page0: u8 = 236; // 236..238: rack pages
    pub const jalt0: u8 = 240; // 240..242: Athanor journey alternative
    pub const next: u8 = 190; // journey: next step
    pub const prev: u8 = 191;
    pub const note0: u8 = 192; // 192..203: a branch / note medallion
    pub const src0: u8 = 210; // 210..219: select a source row
};
/// The route sources (core.fx.route_sources without "Off"): source s = route source s + 1.
pub const n_src = core.fx.route_sources.len - 1;
pub const src_names = core.fx.route_sources[1..];

pub const Play = struct {
    gene: u8 = 7,
    seals: u16 = 0,
    seals_init: bool = false,
    /// Routes: bit g of `routes[s]` = source s feeds gene g.
    /// Derived each frame from the device's route params (bit g of `routes[s]`).
    routes: [n_src]u16 = @splat(0),
    /// D164 phase 2: what was learned (the target genes) and from which sample.
    target: G.Dna = @splat(0.5),
    learn_name: [48]u8 = undefined,
    learn_len: u8 = 0,
    /// The key of the current press (one undo step per click).
    key: u64 = 0,
    /// The snapshot slot of the last bottle (what Float puts on MIDI).
    last_slot: ?u8 = null,
    /// The shop counter (D179): the order being brewed, how many were served and how well.
    order: u8 = 0,
    served: u8 = 0,
    score: f32 = 0,
    last_match: f32 = 0,
    src: u8 = 2,
    route_gene: u8 = 7,
    /// The brew: a path on the map (map units 0..1), the last point is the brew now.
    path: [24][2]f32 = undefined,
    n_path: u8 = 0,
    grind: u8 = 2,
    poured: bool = false,
    bottles: u8 = 0,
    bottle_at: [8][2]f32 = undefined,
    pick: u8 = 0,
    rack: [16]u8 = .{ 1, 2, 3, 6, 4, 5, 9, 0, 8, 7, 0, 10, 11, 0, 0, 7 },
    rack2: [16]u8 = .{ 4, 10, 5, 9, 13, 14, 7, 15, 16, 0, 0, 0, 12, 0, 0, 0 },
    rack_sel: u8 = 0,
    page: u8 = 0,
    mute: u16 = 0,
    solo: u16 = 0,
    choke: [16]u8 = .{ 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0 },
    span: [16]u8 = .{ 0, 0, 0, 3, 3, 0, 1, 0, 0, 0, 0, 3, 0, 0, 0, 0 },
    jalt: u8 = 1,
    step: u8 = 2,
    note: u8 = 0,
    nodes: [256]Rect = @splat(.{}),
    /// The design-to-panel scale of the last frame (1 = drawn at its own size).
    k: f32 = 1,
    live: [256]bool = @splat(false),
};

// ------------------------------------------------------------------ the data a screen draws

pub const Ctx = struct {
    v: *View,
    e: *E,
    p: *const core.Project,
    dev: *const core.Device,
    /// The body (below the switch strip).
    r: Rect,
    fx: *const [core.fx.max_params]f32,
    genome: G.Genome,
    /// The genes as they sound (seeds, morph, mutate, edits), and Seed A alone, and Seed B.
    dna: G.Dna,
    base: G.Dna,
    partner: G.Dna,
    /// The genes before Mutate (what the mutation moved = dna − premut, edits aside).
    premut: G.Dna,
    dirs: G.Dirs,
    locks: u32,
    aton: f32,
    grow: f32,
    mutate: f32,
    morph: f32,
    mode: G.BranchMode,
    seed_a: u32,
    seed_b: u32,
    /// Seconds for idle motion (0 where the look has no motion: renders are still).
    t: f32,
    code: *const fn (u8) u16 = undefined,

    pub fn edit(c: *const Ctx, k: usize) f32 {
        return c.fx[S.dna0 + k];
    }
    pub fn locked(c: *const Ctx, k: usize) bool {
        return G.locked(c.locks, k);
    }
    /// Branch `b`'s genes at its current growth.
    pub fn branchDna(c: *const Ctx, b: usize) G.Dna {
        const off = G.branchOffset(&c.dirs, b, G.branchDist(c.grow, b), c.locks);
        var o: G.Dna = undefined;
        for (&o, c.dna, off) |*x, d, f| x.* = std.math.clamp(d + f, 0, 1);
        return o;
    }
    /// Gene–gene coupling: how strongly genes j and k move together across the 12 branch
    /// directions (cosine, −1..1). The real coupling the branches carry.
    pub fn coupling(c: *const Ctx, j: usize, k: usize) f32 {
        var a: f32 = 0;
        var nj: f32 = 0;
        var nk: f32 = 0;
        for (c.dirs) |d| {
            a += d[j] * d[k];
            nj += d[j] * d[j];
            nk += d[k] * d[k];
        }
        return a / @max(1e-6, @sqrt(nj * nk));
    }
};

pub fn ctxOf(v: *View, e: *E, p: *const core.Project, dev: *const core.Device, r: Rect, t: f32) Ctx {
    const fx = &dev.fx;
    var no_mut = fx.*;
    no_mut[S.mutate] = 0;
    const sa: u32 = @intFromFloat(@round(fx[S.seed_a]));
    const sb: u32 = @intFromFloat(@round(fx[S.seed_b]));
    const g = G.genomeOf(fx, 0);
    return .{
        .v = v,
        .e = e,
        .p = p,
        .dev = dev,
        .r = r,
        .fx = fx,
        .genome = g,
        .dna = G.toDna(&g),
        .base = G.toDna(&G.Genome.fromSeed(sa)),
        .partner = G.toDna(&G.Genome.fromSeed(sb)),
        .premut = G.toDna(&G.genomeOf(&no_mut, 0)),
        .dirs = G.branchDirs(sa),
        .locks = G.locksOf(fx),
        .aton = fx[S.atonality],
        .grow = fx[S.branch_grow],
        .mutate = fx[S.mutate],
        .morph = fx[S.morph],
        .mode = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(fx[S.branch_mode]), 0, 4)))),
        .seed_a = sa,
        .seed_b = sb,
        .t = t,
    };
}

// ------------------------------------------------------------------ small helpers

pub const note_names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
pub const short = [_][]const u8{ "ATK", "DEC", "GRW", "LFO", "DRF", "TON", "RAT", "IDX", "NOI", "COL", "CUT", "RES" };

pub fn fmt(buf: []u8, comptime f: []const u8, a: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, a) catch buf[0..0];
}
pub fn text(c: *const Ctx, face: draw.Face, s: []const u8, x: f32, y: f32, col: Rgba) void {
    c.e.text(face, s, x, y, col, c.r);
}
pub fn textC(c: *const Ctx, face: draw.Face, s: []const u8, cx: f32, y: f32, col: Rgba) void {
    c.e.text(face, s, cx - c.e.measure(face, s) / 2, y, col, c.r);
}
pub fn textR(c: *const Ctx, face: draw.Face, s: []const u8, rx: f32, y: f32, col: Rgba) void {
    c.e.text(face, s, rx - c.e.measure(face, s), y, col, c.r);
}
pub fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}
pub fn fi(i: usize) f32 {
    return @floatFromInt(i);
}
pub fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}
pub fn hash(x: u64) u64 {
    return G.seedHash(x);
}
pub fn unit(h: u64) f32 {
    return @as(f32, @floatFromInt(h >> 40)) / @as(f32, @floatFromInt(@as(u64, 1) << 24));
}

/// A filled circle (a fully rounded rect).
pub fn dot(c: *const Ctx, x: f32, y: f32, r: f32, col: Rgba) void {
    c.e.rect(.{ .x = x - r, .y = y - r, .w = 2 * r, .h = 2 * r }, col, r, c.r);
}
pub fn ring(c: *const Ctx, x: f32, y: f32, r: f32, w: f32, col: Rgba) void {
    prim.arc(c.e, x, y, r, 0, tau, col, .{ .thickness = w }, c.r);
}
pub fn dashedRing(c: *const Ctx, x: f32, y: f32, r: f32, w: f32, col: Rgba, n: usize) void {
    prim.arc(c.e, x, y, r, 0, tau, col, .{ .thickness = w, .tick_step = tau / fi(n), .tick_w = 2 * pi * r / fi(n) * 0.5 }, c.r);
}
/// A polyline through `pts` (x, y pairs).
pub fn poly(c: *const Ctx, pts: []const [2]f32, w: f32, col: Rgba) void {
    if (pts.len < 2) return;
    for (pts[0 .. pts.len - 1], pts[1..]) |a, b| c.e.segment(a[0], a[1], b[0], b[1], w, col, c.r);
}
/// A quadratic curve from a to b bending through control q.
pub fn curve(c: *const Ctx, a: [2]f32, q: [2]f32, b: [2]f32, w: f32, col: Rgba) void {
    var prev = a;
    const n = 18;
    for (1..n + 1) |i| {
        const t = fi(i) / n;
        const u = 1 - t;
        const pnt = [2]f32{ u * u * a[0] + 2 * u * t * q[0] + t * t * b[0], u * u * a[1] + 2 * u * t * q[1] + t * t * b[1] };
        c.e.segment(prev[0], prev[1], pnt[0], pnt[1], w, col, c.r);
        prev = pnt;
    }
}
/// A tag for something this design adds (not in the synth yet).
pub fn newTag(c: *const Ctx, x: f32, y: f32, col: Rgba) f32 {
    const s = "NEW";
    const w = c.e.measure(.micro, s) + 8;
    c.e.rect(.{ .x = x, .y = y - 9, .w = w, .h = 12 }, alpha(col, 50), 6, c.r);
    prim.shape(c.e, .{ .x = x, .y = y - 9, .w = w, .h = 12 }, alpha(col, 200), .{ .corner = @splat(.round), .size = @splat(6), .stroke = 1 }, c.r);
    c.e.text(.micro, s, x + 4, y, col, c.r);
    return w;
}
/// A text label followed by a NEW tag.
pub fn labelNew(c: *const Ctx, face: draw.Face, s: []const u8, x: f32, y: f32, col: Rgba, tag: Rgba) void {
    text(c, face, s, x, y, col);
    _ = newTag(c, x + c.e.measure(face, s) + 6, y - 1, tag);
}
/// A horizontal value bar 0..1.
pub fn bar(c: *const Ctx, r: Rect, val: f32, col: Rgba, track: Rgba) void {
    c.e.rect(r, track, r.h / 2, c.r);
    c.e.rect(.{ .x = r.x, .y = r.y, .w = @max(r.h, r.w * std.math.clamp(val, 0, 1)), .h = r.h }, col, r.h / 2, c.r);
}
/// A vertical gradient (top colour to bottom colour) in `bands` steps.
pub fn gradient(c: *const Ctx, r: Rect, top: Rgba, bottom: Rgba, bands: usize) void {
    const h = r.h / fi(bands);
    for (0..bands) |i| c.e.rect(.{ .x = r.x, .y = r.y + fi(i) * h, .w = r.w, .h = h + 1 }, mix(top, bottom, fi(i) / fi(bands - 1)), 0, c.r);
}

// ------------------------------------------------------------------ sound pictures (real maths)

/// The carrier's harmonic amplitudes at Wave `w` (0..1), normalised to the loudest = 1.
pub fn harmonics(g: *const G.Genome, w: f32) [G.n_harm]f32 {
    var o: [G.n_harm]f32 = undefined;
    var m: f32 = 1e-6;
    for (&o, g.h0, g.h1) |*x, a, b| {
        x.* = a + (b - a) * w;
        m = @max(m, x.*);
    }
    for (&o) |*x| x.* /= m;
    return o;
}
/// Amplitude envelope samples (0 = top … 1 = bottom for `prim.plot`).
pub fn envelope(c: *const Ctx, out: []f32) void {
    const a = c.fx[S.amp_a] * c.genome.att_mul / 1000;
    const d = c.fx[S.amp_d] * c.genome.dec_mul / 1000;
    const s = c.fx[S.amp_s];
    const rl = c.fx[S.amp_r] / 1000;
    const total = a + d + 0.35 + rl;
    for (out, 0..) |*y, i| {
        const t = fi(i) / fi(out.len - 1) * total;
        const lv = if (t < a) t / @max(1e-4, a) else if (t < a + d) 1 - (1 - s) * (1 - @exp(-4 * (t - a) / @max(1e-4, d))) else if (t < a + d + 0.35) s else s * @exp(-4 * (t - a - d - 0.35) / @max(1e-3, rl));
        y.* = 1 - std.math.clamp(lv, 0, 1) * 0.92;
    }
}
/// Filter response in dB-ish 0..1 over log frequency.
pub fn filterCurve(c: *const Ctx, out: []f32) void {
    const fc = std.math.clamp(c.fx[S.cutoff] * c.genome.cut_mul, 30, 19000);
    const q = 0.7 + (c.fx[S.reso] + c.genome.res_add) * 9;
    for (out, 0..) |*y, i| {
        const f = 20 * std.math.pow(f32, 1000, fi(i) / fi(out.len - 1));
        const x = f / fc;
        const den = @sqrt((1 - x * x) * (1 - x * x) + (x / q) * (x / q));
        const db = std.math.clamp(20 * std.math.log10(1 / @max(1e-4, den)), -36, 18);
        y.* = 1 - (db + 36) / 54;
    }
}
/// One cycle of the carrier (additive), −1..1, for drawing.
pub fn cycle(c: *const Ctx, w: f32, out: []f32) void {
    const h = harmonics(&c.genome, w);
    var m: f32 = 1e-6;
    for (out, 0..) |*y, i| {
        const ph = fi(i) / fi(out.len) * tau;
        var s: f32 = 0;
        for (h, 0..) |a, k| s += a * @sin(ph * fi(k + 1)) / fi(k + 1) * 2;
        y.* = s;
        m = @max(m, @abs(s));
    }
    for (out) |*y| y.* /= m;
}
/// A stand-in recorded sample (a plucked, slightly noisy tone, seeded), −1..1.
pub fn sampleWave(seed: u64, out: []f32) void {
    var h = hash(seed);
    for (out, 0..) |*y, i| {
        const t = fi(i) / fi(out.len);
        h = hash(h);
        const env = (1 - @exp(-t * 60)) * @exp(-t * 3.2);
        const tone = @sin(t * 220) * 0.7 + @sin(t * 440 + 0.5) * 0.25 + @sin(t * 1310) * 0.12 * @exp(-t * 9);
        y.* = env * (tone + (unit(h) - 0.5) * 0.35 * @exp(-t * 14));
    }
}

/// The family a learned sound grows (deterministic): child `i` of the Specimen and a partner.
pub fn familyDna(c: *const Ctx, i: usize) G.Dna {
    const partner = G.toDna(&G.Genome.fromSeed(@intCast(1 + (c.seed_a * 31 + @as(u32, @intCast(i)) * 977) % 9999)));
    return G.breed(&c.dna, &partner, c.locks, 0.15 + 0.12 * fi(i % 4), hash(0xFA1 + i * 7919 + c.seed_a));
}
pub fn distance(a: *const G.Dna, b: *const G.Dna) f32 {
    var s: f32 = 0;
    for (a, b) |x, y| s += (x - y) * (x - y);
    return @sqrt(s / fi(G.n_dna));
}

// ------------------------------------------------------------------ helix geometry

pub const Pt = struct { x: f32, y: f32, z: f32 };

pub const Axis = union(enum) {
    line: struct { x0: f32, y0: f32, x1: f32, y1: f32 },
    ring: struct { cx: f32, cy: f32, r: f32, a0: f32, a1: f32 },
    /// A line that bends like a vine (sideways sway `sway` over the length).
    vine: struct { x0: f32, y0: f32, x1: f32, y1: f32, sway: f32 },

    pub fn at(a: Axis, s: f32) struct { x: f32, y: f32, nx: f32, ny: f32 } {
        switch (a) {
            .line => |l| {
                const dx = l.x1 - l.x0;
                const dy = l.y1 - l.y0;
                const n = @max(1e-6, @sqrt(dx * dx + dy * dy));
                return .{ .x = l.x0 + dx * s, .y = l.y0 + dy * s, .nx = -dy / n, .ny = dx / n };
            },
            .ring => |r| {
                const ang = r.a0 + (r.a1 - r.a0) * s;
                return .{ .x = r.cx + r.r * @sin(ang), .y = r.cy - r.r * @cos(ang), .nx = @sin(ang), .ny = -@cos(ang) };
            },
            .vine => |l| {
                const dx = l.x1 - l.x0;
                const dy = l.y1 - l.y0;
                const n = @max(1e-6, @sqrt(dx * dx + dy * dy));
                const nx = -dy / n;
                const ny = dx / n;
                const off = l.sway * @sin(s * pi * 1.6 + 0.4);
                const d_off = l.sway * pi * 1.6 * @cos(s * pi * 1.6 + 0.4);
                // tangent includes the sway's slope
                const tx = dx / n + nx * d_off / n;
                const ty = dy / n + ny * d_off / n;
                const tn = @max(1e-6, @sqrt(tx * tx + ty * ty));
                return .{ .x = l.x0 + dx * s + nx * off, .y = l.y0 + dy * s + ny * off, .nx = -ty / tn, .ny = tx / tn };
            },
        }
    }
};

pub const Helix = struct {
    axis: Axis,
    amp: f32,
    turns: f32,
    phase: f32 = 0,
    /// Amplitude taper at the ends (0 = none).
    taper: f32 = 0.08,

    /// Strand `which` (0 or 1) at `s` (0..1 along the axis); z = depth (1 = front).
    pub fn pt(h: Helix, s: f32, which: u1) Pt {
        const p = h.axis.at(s);
        const ph = h.phase + s * h.turns * tau + @as(f32, @floatFromInt(which)) * pi;
        const tp = if (h.taper > 0) std.math.clamp(@min(s, 1 - s) / h.taper, 0, 1) else 1;
        const off = h.amp * @sin(ph) * (0.25 + 0.75 * tp);
        return .{ .x = p.x + p.nx * off, .y = p.y + p.ny * off, .z = @cos(ph) };
    }
};

pub const StrandStyle = struct { col: [2]Rgba, w: f32 = 3, back: u8 = 70, front: u8 = 255, n: usize = 220, glow: bool = false };

/// Draws the back (z < 0) or front half of both strands.
pub fn strands(c: *const Ctx, h: Helix, st: StrandStyle, front: bool) void {
    for (0..2) |wi| {
        const w: u1 = @intCast(wi);
        var prev = h.pt(0, w);
        for (1..st.n + 1) |i| {
            const s = fi(i) / fi(st.n);
            const q = h.pt(s, w);
            const z = (prev.z + q.z) / 2;
            if ((z >= 0) == front) {
                const k = (z + 1) / 2;
                const a: u8 = @intFromFloat(lerp(@floatFromInt(st.back), @floatFromInt(st.front), k));
                const width = st.w * (0.55 + 0.45 * k);
                if (st.glow and front) c.e.segment(prev.x, prev.y, q.x, q.y, width * 3.2, alpha(st.col[wi], 34), c.r);
                c.e.segment(prev.x, prev.y, q.x, q.y, width, alpha(mix(st.col[wi], hex("#000000"), (1 - k) * 0.45), a), c.r);
            }
            prev = q;
        }
    }
}

/// Where gene `k`'s rung sits along the axis (12 rungs, evenly spread with margins).
pub fn rungS(k: usize, n: usize) f32 {
    return 0.06 + 0.88 * (fi(k) + 0.5) / fi(n);
}

// ------------------------------------------------------------------ the strip + dispatch

pub const strip_h: f32 = 28;

/// Screen chip `k` (0..5), or look chip `n_screen + l`.
pub fn chipRect(r: Rect, k: usize) Rect {
    // the chips share what the area has (3 looks + 6 screens), at most 104 pt each
    const step = std.math.clamp((r.w - 160 - 14 - 72) / 9, 48, 104); // 72: Large, always shown
    if (k >= n_screen) return .{ .x = r.x + 150 + fi(k - n_screen) * step, .y = r.y + 5, .w = step - 6, .h = 18 };
    return .{ .x = r.x + 150 + 3 * step + 14 + fi(k) * step, .y = r.y + 5, .w = step - 6, .h = 18 };
}

/// A clickable prototype node (recorded for the MCP tree). Screens draw at a design size; the
/// rect is mapped back to the panel's points (`play.k`).
pub fn hot(c: *const Ctx, id: u8, r: Rect) void {
    const k = c.v.lab.play.k;
    const a: Rect = .{ .x = r.x * k, .y = r.y * k, .w = r.w * k, .h = r.h * k };
    const cl: Rect = .{ .x = c.r.x * k, .y = c.r.y * k, .w = c.r.w * k, .h = c.r.h * k };
    c.v.node(.{ .lab = c.code(id) }, a, cl);
    c.v.lab.play.nodes[id] = a;
    c.v.lab.play.live[id] = true;
}

fn chip(v: *View, e: *E, full: Rect, cr: Rect, s: []const u8, on: bool, acc: Rgba, id: u8, code: *const fn (u8) u16) void {
    e.rect(cr, if (on) alpha(acc, 80) else hex("#1d1510"), 9, full);
    prim.shape(e, cr, alpha(acc, if (on) 240 else 80), .{ .corner = @splat(.round), .size = @splat(9), .stroke = 1 }, full);
    e.text(.micro, s, cr.x + (cr.w - e.measure(.micro, s)) / 2, cr.y + 12.5, if (on) hex("#ffffff") else hex("#a8907a"), full);
    v.node(.{ .lab = code(id) }, cr, full);
    v.lab.play.nodes[id] = cr;
    v.lab.play.live[id] = true;
}

/// The Lab's header (D164 round 2): Classic and the three looks always one click away, the six
/// screens of the shown look, and Large (the area full size). Drawn over the classic Lab too.
pub fn switcher(v: *View, e: *E, full: Rect, cur: u8, code: *const fn (u8) u16) void {
    e.rect(.{ .x = full.x, .y = full.y, .w = full.w, .h = strip_h }, hex("#120c09"), 0, full);
    e.rect(.{ .x = full.x, .y = full.y + strip_h - 1, .w = full.w, .h = 1 }, hex("#5a3f2a"), 0, full);
    chip(v, e, full, .{ .x = full.x + 8, .y = full.y + 5, .w = 66, .h = 18 }, "Classic", cur == 0, hex("#d8c19a"), Id.classic, code);
    e.text(.xs_medium, "SPECIMEN", full.x + 82, full.y + 18, hex("#f0d9a8"), full);
    for (0..n_look) |l| chip(v, e, full, chipRect(full, n_screen + l), looks[l], cur != 0 and l == lookOf(cur), lookAccent(l), Id.look0 + @as(u8, @intCast(l)), code);
    if (cur != 0) for (0..n_screen) |k| chip(v, e, full, chipRect(full, k), screens[k], k == screenOf(cur), hex("#e0b860"), @intCast(k), code);
    const lr: Rect = .{ .x = full.x + full.w - 64, .y = full.y + 5, .w = 56, .h = 18 };
    const last = chipRect(full, if (cur == 0) n_screen + n_look - 1 else n_screen - 1);
    chip(v, e, full, lr, if (v.lab.large) "Restore" else "Large", v.lab.large, hex("#e0b860"), Id.large, code);
    const note = "cycle looks: ⌘⌥⇧Y";
    if (full.x + full.w - 74 - e.measure(.micro, note) > last.x + last.w + 12) e.text(.micro, note, lr.x - 10 - e.measure(.micro, note), full.y + 17, hex("#8a7360"), full);
}

/// D164 phase 2: the route bitmasks the device holds (a slot with a source and a depth).
pub fn routesOf(fx: *const [core.fx.max_params]f32) [n_src]u16 {
    var o: [n_src]u16 = @splat(0);
    for (0..S.n_routes) |k| {
        const r = G.routeOf(fx, k);
        if (r.src == .off or r.depth == 0) continue;
        o[@intFromEnum(r.src) - 1] |= @as(u16, 1) << @intCast(r.gene);
    }
    return o;
}

fn setP(v: *View, dev: core.Id, param: usize, value: f32, key: u64) void {
    v.edit(.{ .set_fx_param = .{ .device = dev, .param = @intCast(param), .value = value } }, key);
}
fn label(v: *View, key: u64, l: []const u8) void {
    v.req(.{ .label_step = .{ .key = key, .label = l } });
}

/// What learning a sample's analysis gives (D164 phase 2): the 12 genes, normalised 0..1. A pure
/// heuristic fit from the sample's summary (crest and transients -> attack, length -> decay,
/// spectral centroid -> tone and cutoff, the top bands -> noise and its colour, the upper mids ->
/// FM bite). Deterministic: the same sample always learns the same genome.
pub fn fitFromStats(st: @import("aero_ui.zig").MediaStats) G.Dna {
    var o: G.Dna = @splat(0.5);
    const crest = st.peak / @max(0.02, st.rms);
    const percussive = st.transients > 0 and crest > 2.2;
    o[0] = if (percussive) std.math.clamp(0.22 - 0.03 * crest, 0.02, 0.3) else std.math.clamp(0.35 + 0.12 * (3 - crest), 0.3, 0.85);
    o[1] = std.math.clamp(0.35 + 0.22 * std.math.log2(@max(0.05, st.seconds) + 0.5), 0.05, 0.95);
    o[2] = 0.5;
    o[3] = 0.5;
    o[4] = std.math.clamp(0.05 + 0.1 * (1 - crest / 6), 0, 0.3);
    o[5] = std.math.clamp(0.15 + 0.8 * st.centroid, 0, 1);
    o[6] = 0.3;
    o[7] = std.math.clamp((st.bands[4] + st.bands[5]) * 2.2, 0, 1);
    const top = st.bands[6] + st.bands[7];
    o[8] = std.math.clamp(top * 3, 0, 1);
    o[9] = if (top > 1e-4) std.math.clamp(st.bands[7] / top, 0, 1) else 0.5;
    o[10] = std.math.clamp(0.1 + 0.85 * st.centroid, 0, 1);
    o[11] = std.math.clamp(0.15 + 0.3 * st.bands[3], 0, 0.6);
    return o;
}

/// The sample the Lab learns from: the selected audio clip's, else the project's first.
fn learnSource(v: *const View) ?struct { media: core.MediaId, name: []const u8 } {
    const p = v.project orelse return null;
    if (v.sel_clip) |cid| if (p.findClip(cid)) |loc| {
        const c = &p.tracks.items[loc.track].clips.items[loc.clip];
        return .{ .media = c.media, .name = c.name.slice() };
    };
    for (p.tracks.items) |*t| for (t.clips.items) |*c| return .{ .media = c.media, .name = c.name.slice() };
    return null;
}

/// Move the DNA edits so the genes reach `want` by `amount` (0..1); locked genes stay put. All in
/// one undo step (`key`).
fn steer(v: *View, d: *const core.Device, want: *const G.Dna, amount: f32, key: u64) void {
    const cur = G.toDna(&G.genomeOf(&d.fx, 0));
    const locks = G.locksOf(&d.fx);
    for (0..G.n_dna) |k| {
        if (G.locked(locks, k) or k == G.tone) continue;
        const e = d.fx[S.dna0 + k];
        const ne = std.math.clamp(e + (want[k] - cur[k]) * amount, -1, 1);
        if (ne != e) setP(v, d.id, S.dna0 + k, ne, key);
    }
}

/// A press on prototype node `id` (`key` = this click's undo key): returns the new `proto`.
/// D164 phase 2: locks, routes, herbs, stirring, learning and bottling edit the device (one undo
/// step each); selection, the map path and the rack stay view state.
pub fn press(v: *View, cur: u8, id: u8, dev: ?*const core.Device, key: u64) u8 {
    const pl = &v.lab.play;
    pl.key = key;
    switch (id) {
        0...7 => return if (cur == 0) encode(0, id) else encode(lookOf(cur), id),
        Id.look0...Id.look0 + 2 => return encode(id - Id.look0, if (cur == 0) 0 else screenOf(cur)),
        Id.classic => return 0,
        Id.vial0...Id.vial0 + 11 => pl.gene = id - Id.vial0,
        Id.note0...Id.note0 + 11 => pl.note = id - Id.note0,
        Id.src0...Id.src0 + n_src - 1 => pl.src = id - Id.src0,
        Id.grind => pl.grind = (pl.grind + 1) % 4,
        Id.bottle0...Id.bottle0 + 7 => pl.pick = id - Id.bottle0,
        Id.slot0...Id.slot0 + 15, Id.page0...Id.page0 + 2, Id.ract0...Id.ract0 + 6 => rackPress(pl, id),
        Id.jalt0...Id.jalt0 + 2 => pl.jalt = id - Id.jalt0,
        Id.next => pl.step = @min(5, pl.step + 1),
        Id.prev => pl.step -|= 1,
        else => {},
    }
    const d = dev orelse return cur;
    switch (id) {
        Id.seal0...Id.seal0 + 11 => {
            const k: u5 = @intCast(id - Id.seal0);
            setP(v, d.id, S.locks, @floatFromInt(G.locksOf(&d.fx) ^ (@as(u32, 1) << k)), key);
        },
        Id.route0...Id.route0 + n_src * 12 - 1 => {
            const k = id - Id.route0;
            const src: usize = k / 12;
            const g: usize = k % 12;
            pl.src = @intCast(src);
            pl.route_gene = @intCast(g);
            // remove the route if it is there, else lay it in the first free slot (depth +50 %)
            var free: ?usize = null;
            for (0..S.n_routes) |r| {
                const ro = G.routeOf(&d.fx, r);
                const off = ro.src == .off or ro.depth == 0;
                if (!off and @intFromEnum(ro.src) == src + 1 and ro.gene == g) {
                    setP(v, d.id, S.route(r, S.route_src), 0, key);
                    setP(v, d.id, S.route(r, S.route_depth), 0, key);
                    label(v, key, "remove_route");
                    return cur;
                }
                if (off and free == null) free = r;
            }
            if (free) |r| {
                setP(v, d.id, S.route(r, S.route_src), @floatFromInt(src + 1), key);
                setP(v, d.id, S.route(r, S.route_gene), @floatFromInt(g), key);
                setP(v, d.id, S.route(r, S.route_depth), 0.5, key);
                label(v, key, "add_route");
            }
        },
        Id.herb0...Id.herb0 + 11 => {
            // a herb pushes the genome along its branch's direction, as far as the grind says
            const b = id - Id.herb0;
            const dirs = G.branchDirs(@intFromFloat(@round(d.fx[S.seed_a])));
            const locks = G.locksOf(&d.fx);
            const amt = grindAmount(pl) * 0.35;
            for (0..G.n_dna) |k| {
                if (G.locked(locks, k) or k == G.tone) continue;
                const e = d.fx[S.dna0 + k];
                const ne = std.math.clamp(e + dirs[b][k] * amt, -1, 1);
                if (ne != e) setP(v, d.id, S.dna0 + k, ne, key);
            }
            label(v, key, "brew_herb");
            brewAdd(pl, d, b);
        },
        Id.sample => {
            const src = learnSource(v) orelse return cur;
            const st = v.aero.media.get(src.media) orelse return cur;
            pl.target = fitFromStats(st);
            const n = @min(src.name.len, pl.learn_name.len);
            @memcpy(pl.learn_name[0..n], src.name[0..n]);
            pl.learn_len = @intCast(n);
            pl.poured = true;
            // Observatory and Greenhouse learn in one go; Athanor pours, then you stir toward it
            if (cur == 0 or lookOf(cur) != 2) {
                steer(v, d, &pl.target, 1, key);
                label(v, key, "learn_specimen");
            }
        },
        Id.stir => if (pl.poured) {
            steer(v, d, &pl.target, 0.45, key);
            label(v, key, "brew_stir");
            brewStir(pl, d);
        },
        Id.empty => {
            for (0..G.n_dna) |k| if (d.fx[S.dna0 + k] != 0) setP(v, d.id, S.dna0 + k, 0, key);
            label(v, key, "brew_empty");
            pl.n_path = 0;
        },
        Id.order0...Id.order0 + 3 => {
            pl.order = id - Id.order0;
            pl.target = orders[pl.order].dna;
            pl.poured = true;
            const n = @min(orders[pl.order].name.len, pl.learn_name.len);
            @memcpy(pl.learn_name[0..n], orders[pl.order].name[0..n]);
            pl.learn_len = @intCast(n);
        },
        Id.bottle, Id.serve => {
            if (id == Id.serve) {
                // the drink served: how close the brew is to the order, then the next order
                const m = orderMatch(d, pl.order);
                pl.last_match = m;
                pl.score += m;
                pl.served +%= 1;
                pl.order = (pl.order + 1) % @as(u8, orders.len);
                pl.target = orders[pl.order].dna;
                pl.poured = true;
                label(v, key, "serve_order");
            }
            // a bottle is a snapshot slot (the first free one; when all are full, the oldest)
            var free: ?usize = null;
            for (d.slots, 0..) |sl, i| if (!sl.used and free == null) {
                free = i;
            };
            const slot: usize = free orelse (@as(usize, pl.served) % d.slots.len);
            pl.last_slot = @intCast(slot);
            for (d.slots[slot .. slot + 1], slot..) |_, i| {
                v.edit(.{ .specimen_slot = .{ .device = d.id, .slot = @intCast(i), .op = .store } }, key);
                if (pl.bottles < pl.bottle_at.len) {
                    pl.bottle_at[pl.bottles] = mapPos(&G.toDna(&G.genomeOf(&d.fx, 0)));
                    pl.bottles += 1;
                    pl.pick = pl.bottles - 1;
                }
            }
        },
        else => {},
    }
    return cur;
}

// ---- the brew map (D164): genome space seen on two real axes
//   x: dark -> bright = mean of Tone, Cutoff, FM Index;  y: short -> long = mean of Attack, Decay.
pub fn mapPos(d: *const G.Dna) [2]f32 {
    return .{ (d[5] + d[10] + d[7]) / 3, (d[0] + d[1]) / 2 };
}
/// Where branch `b`'s herb pushes the brew (its direction projected on the map), per unit grind.
pub fn herbMove(dirs: *const G.Dirs, b: usize) [2]f32 {
    const d = dirs[b];
    return .{ (d[5] + d[10] + d[7]) / 3 * 0.85, (d[0] + d[1]) / 2 * 0.85 };
}
/// The herb's name: its note and what its branch does most (the gene it moves furthest, which way).
pub fn herbName(dirs: *const G.Dirs, b: usize, buf: []u8) []const u8 {
    var best: usize = 0;
    for (0..G.n_dna) |k| if (@abs(dirs[b][k]) > @abs(dirs[b][best])) {
        best = k;
    };
    const up = dirs[b][best] > 0;
    const w = switch (best) {
        0 => if (up) "slow bloom" else "quick bite",
        1 => if (up) "long tail" else "short tail",
        2 => if (up) "fast growth" else "slow growth",
        3 => if (up) "sharp sway" else "soft sway",
        4 => if (up) "drifting" else "steady",
        5 => if (up) "bright" else "dark",
        6 => if (up) "high ratio" else "low ratio",
        7 => if (up) "more bite" else "less bite",
        8 => if (up) "breathy" else "clean",
        9 => if (up) "hiss" else "rumble",
        10 => if (up) "open" else "closed",
        else => if (up) "ringing" else "plain",
    };
    return fmt(buf, "{s} {s}", .{ note_names[b], w });
}
pub fn grindAmount(pl: *const Play) f32 {
    return 0.25 * fi(pl.grind + 1);
}
fn brewStart(pl: *Play, d: *const core.Device) void {
    if (pl.n_path > 0) return;
    const g = G.genomeOf(&d.fx, 0);
    pl.path[0] = mapPos(&G.toDna(&g));
    pl.n_path = 1;
}
pub fn brewAdd(pl: *Play, d: *const core.Device, b: usize) void {
    brewStart(pl, d);
    if (pl.n_path >= pl.path.len) return;
    const dirs = G.branchDirs(@intFromFloat(@round(d.fx[S.seed_a])));
    const m = herbMove(&dirs, b);
    const last = pl.path[pl.n_path - 1];
    const k = grindAmount(pl);
    pl.path[pl.n_path] = .{ std.math.clamp(last[0] + m[0] * k, 0.02, 0.98), std.math.clamp(last[1] + m[1] * k, 0.02, 0.98) };
    pl.n_path += 1;
}
/// The learned sample's place on the map (stand-in: a bright, short pluck).
pub const target: [2]f32 = .{ 0.74, 0.26 };
pub fn brewStir(pl: *Play, d: *const core.Device) void {
    brewStart(pl, d);
    if (pl.n_path >= pl.path.len or !pl.poured) return;
    const last = pl.path[pl.n_path - 1];
    const t = mapPos(&pl.target);
    pl.path[pl.n_path] = .{ last[0] + (t[0] - last[0]) * 0.45, last[1] + (t[1] - last[1]) * 0.45 };
    pl.n_path += 1;
}

/// The size the screens are designed for (points): a smaller panel draws them at this size scaled
/// down to fit (text included), a larger one lays them out wider (D164 round 2).
pub const design_w: f32 = 1040;
pub const design_h: f32 = 600;

pub fn draw_(v: *View, e: *E, p: *const core.Project, dev: *const core.Device, r: Rect, code: *const fn (u8) u16) void {
    const cur = v.lab.proto;
    const body: Rect = .{ .x = r.x, .y = r.y + strip_h, .w = r.w, .h = r.h - strip_h };
    v.lab.play.live = @splat(false);
    const k = @min(1, @min(body.w / design_w, body.h / design_h));
    v.lab.play.k = k;
    const s0 = e.s;
    const ts0 = e.ts;
    e.s = s0 * k;
    e.ts = ts0 * k;
    var c = ctxOf(v, e, p, dev, .{ .x = body.x / k, .y = body.y / k, .w = body.w / k, .h = body.h / k }, 0);
    c.code = code;
    // D164 phase 2: locks and routes are the device's (undo, automation, save, collab)
    v.lab.play.seals = @intCast(G.locksOf(&dev.fx));
    v.lab.play.routes = routesOf(&dev.fx);
    switch (lookOf(cur)) {
        0 => @import("specimen_proto_a.zig").screen(&c, screenOf(cur)),
        1 => @import("specimen_proto_b.zig").screen(&c, screenOf(cur)),
        else => @import("specimen_proto_c.zig").screen(&c, screenOf(cur)),
    }
    e.s = s0;
    e.ts = ts0;
    switcher(v, e, r, cur, code);
}

/// The name of prototype node `id`, for the MCP tree.
pub fn nodeName(id: u8) []const u8 {
    return switch (id) {
        0...7 => if (id < n_screen) screens[id] else "screen",
        Id.look0...Id.look0 + 2 => looks[id - Id.look0],
        Id.classic => "Classic Lab",
        Id.large => "Large",
        Id.depth => "Route depth",
        Id.float => "Float onto MIDI",
        Id.serve => "Serve",
        Id.order0...Id.order0 + 3 => "Order",
        Id.vial0...Id.vial0 + 11 => "Gene vial",
        Id.seal0...Id.seal0 + 11 => "Seal (lock)",
        Id.route0...Id.route0 + n_src * 12 - 1 => "Route",
        Id.src0...Id.src0 + n_src - 1 => "Source",
        Id.herb0...Id.herb0 + 11 => "Herb (branch)",
        Id.sample => "Pour in the sample",
        Id.grind => "Grind",
        Id.stir => "Stir toward the sample",
        Id.bottle => "Bottle",
        Id.empty => "Empty the cauldron",
        Id.bottle0...Id.bottle0 + 7 => "Bottle (pick)",
        Id.slot0...Id.slot0 + 15 => "Rack place",
        Id.ract0...Id.ract0 + 6 => rack_acts[id - Id.ract0],
        Id.page0...Id.page0 + 2 => "Rack page",
        Id.jalt0...Id.jalt0 + 2 => "Journey alternative",
        Id.next => "Next step",
        Id.prev => "Previous step",
        Id.note0...Id.note0 + 11 => "Note medallion",
        else => "node",
    };
}

pub fn lookAccent(l: usize) Rgba {
    return switch (l) {
        0 => hex("#4fe3ff"),
        1 => hex("#b4ff39"),
        else => hex("#e0b860"),
    };
}

// ------------------------------------------------------------------ hand-drawn toolkit (D164)

pub const ink_c = hex("#2a1b12");

/// A hand-inked line: wobbles a little and breathes in width (deterministic per `seed`).
pub fn ink(c: *const Ctx, a: [2]f32, b: [2]f32, w: f32, col: Rgba, seed: u64) void {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 0.5) return;
    const n: usize = @intFromFloat(std.math.clamp(len / 14, 2, 40));
    const nx = -dy / len;
    const ny = dx / len;
    var h = hash(seed *% 0x9E37 +% 11);
    var prev = a;
    const amp = @min(1.6, len * 0.012);
    for (1..n + 1) |i| {
        const t = fi(i) / fi(n);
        h = hash(h);
        const o = if (i == n) 0 else (unit(h) - 0.5) * 2 * amp * @sin(t * pi);
        const q = [2]f32{ a[0] + dx * t + nx * o, a[1] + dy * t + ny * o };
        const wv = w * (0.75 + 0.45 * unit(hash(h + 5)));
        c.e.segment(prev[0], prev[1], q[0], q[1], wv, col, c.r);
        prev = q;
    }
}
/// A hand-drawn circle: slightly elliptical, the stroke overshoots where it closes.
pub fn inkCircle(c: *const Ctx, cx: f32, cy: f32, r: f32, w: f32, col: Rgba, seed: u64) void {
    const n: usize = @intFromFloat(std.math.clamp(r * 0.5, 16, 96));
    const h0 = hash(seed + 3);
    const ex = 1 + (unit(h0) - 0.5) * 0.05;
    const a0 = unit(hash(h0)) * tau;
    var prev: [2]f32 = .{ cx + r * ex * @cos(a0), cy + r * @sin(a0) };
    var h = h0;
    for (1..n + 3) |i| {
        const a = a0 + fi(i) / fi(n) * tau;
        h = hash(h);
        const rr = r * (1 + (unit(h) - 0.5) * 0.012) * (1 + 0.012 * fi(i) / fi(n));
        const q = [2]f32{ cx + rr * ex * @cos(a), cy + rr * @sin(a) };
        c.e.segment(prev[0], prev[1], q[0], q[1], w * (0.7 + 0.5 * unit(hash(h + 1))), col, c.r);
        prev = q;
    }
}
pub fn inkRect(c: *const Ctx, r: Rect, w: f32, col: Rgba, seed: u64) void {
    const o: f32 = 3;
    ink(c, .{ r.x - o, r.y }, .{ r.x + r.w + o, r.y + 0.5 }, w, col, seed);
    ink(c, .{ r.x + r.w, r.y - o }, .{ r.x + r.w - 0.5, r.y + r.h + o }, w, col, seed + 1);
    ink(c, .{ r.x + r.w + o, r.y + r.h }, .{ r.x - o, r.y + r.h - 0.5 }, w, col, seed + 2);
    ink(c, .{ r.x, r.y + r.h + o }, .{ r.x + 0.5, r.y - o }, w, col, seed + 3);
}
/// A watercolour wash over `r` (rounded by `rad`), `wet` 0..1.
pub fn wash(c: *const Ctx, r: Rect, col: Rgba, rad: f32, wet: f32) void {
    prim.shape(c.e, r, col, .{ .corner = @splat(.round), .size = @splat(rad), .material = .watercolour, .mat = wet }, c.r);
}
pub fn blob(c: *const Ctx, x: f32, y: f32, rad: f32, col: Rgba) void {
    wash(c, .{ .x = x - rad, .y = y - rad, .w = 2 * rad, .h = 2 * rad }, col, rad, 0.6);
}
/// A sheet of cold-press paper.
pub fn paper(c: *const Ctx, r: Rect, col: Rgba, rad: f32) void {
    prim.shape(c.e, .{ .x = r.x + 3, .y = r.y + 5, .w = r.w, .h = r.h }, alpha(hex("#000000"), 90), .{ .corner = @splat(.round), .size = @splat(rad), .glow = 10, .material = .shadow }, c.r);
    prim.shape(c.e, r, col, .{ .corner = @splat(.round), .size = @splat(rad), .material = .paper, .mat = 0.8 }, c.r);
}
/// A rune: 3-5 ink strokes on a 3x3 grid, chosen by `seed` (original glyphs, not a script).
pub fn rune(c: *const Ctx, cx: f32, cy: f32, sz: f32, w: f32, col: Rgba, seed: u64) void {
    var h = hash(seed *% 0x5851F42D +% 0x7E1);
    const n: usize = @intCast(3 + h % 3);
    var last: usize = 4;
    for (0..n) |i| {
        h = hash(h +% i);
        const nxt: usize = @intCast(h % 9);
        const a = [2]f32{ cx + (fi(last % 3) - 1) * sz * 0.5, cy + (fi(last / 3) - 1) * sz * 0.6 };
        const b = [2]f32{ cx + (fi(nxt % 3) - 1) * sz * 0.5, cy + (fi(nxt / 3) - 1) * sz * 0.6 };
        if (nxt != last) ink(c, a, b, w, col, h);
        last = if (h % 4 == 0) 4 else nxt;
    }
    if (h % 3 == 0) dot(c, cx + (unit(h) - 0.5) * sz * 0.6, cy + sz * 0.55, w * 0.9, col);
}

// ---- cellular automata living in the vials (D105, D164): pure functions of (seed, generations)

pub const ca_w = 10;
pub const ca_h = 22;
pub const CaKind = enum { flame, strain, crystal };
pub const Ca = [ca_h][ca_w]f32;

/// `gens` generations of a small automaton; `power` 0..1 (the gene's value) feeds it.
pub fn automaton(kind: CaKind, seed: u64, gens: usize, power: f32, out: *Ca) void {
    out.* = std.mem.zeroes(Ca);
    var h = hash(seed ^ 0xCA11);
    switch (kind) {
        .flame => {
            var nxt: Ca = undefined;
            for (0..gens) |g| {
                // heat enters at the bottom row
                for (0..ca_w) |x| {
                    h = hash(h +% x +% g * 31);
                    out[ca_h - 1][x] = if (unit(h) < 0.35 + 0.6 * power) 0.7 + 0.3 * unit(hash(h)) else 0.1;
                }
                for (0..ca_h - 1) |y| for (0..ca_w) |x| {
                    const l = out[y + 1][if (x == 0) 0 else x - 1];
                    const m = out[y + 1][x];
                    const r = out[y + 1][@min(ca_w - 1, x + 1)];
                    const b2 = if (y + 2 < ca_h) out[y + 2][x] else m;
                    h = hash(h +% y *% 7 +% x);
                    nxt[y][x] = (l + m + r + b2) / 4 * (0.86 + 0.1 * power) - 0.012 + (unit(h) - 0.5) * 0.04;
                };
                for (0..ca_h - 1) |y| out[y] = nxt[y];
            }
        },
        .strain, .crystal => {
            // growth from seeds on the floor: a cell joins when a neighbour below / beside holds
            for (0..ca_w) |x| {
                h = hash(h + x);
                if (unit(h) < 0.35) out[ca_h - 1][x] = 1;
            }
            var age: f32 = 1;
            for (0..gens) |g| {
                age += 1;
                var nxt = out.*;
                for (0..ca_h) |y| for (0..ca_w) |x| {
                    if (out[y][x] > 0) continue;
                    const below = y + 1 < ca_h and out[y + 1][x] > 0;
                    const side = (x > 0 and out[y][x - 1] > 0) or (x + 1 < ca_w and out[y][x + 1] > 0);
                    const diag = y + 1 < ca_h and ((x > 0 and out[y + 1][x - 1] > 0) or (x + 1 < ca_w and out[y + 1][x + 1] > 0));
                    h = hash(h +% (y * ca_w + x) +% g * 977);
                    const pr: f32 = if (kind == .strain) (if (below) 0.32 + 0.5 * power else if (side) 0.06 else 0) else (if (diag) 0.25 + 0.4 * power else if (below) 0.05 else 0);
                    if (unit(h) < pr) nxt[y][x] = age;
                };
                out.* = nxt;
            }
            // normalise: newer growth brighter
            for (out) |*row| for (row) |*v| if (v.* > 0) {
                v.* = 0.35 + 0.65 * v.* / age;
            };
        },
    }
}

// ---- detailed volumetric vial (D164)

pub const VialStyle = struct {
    level: f32,
    col: Rgba,
    kind: CaKind = .flame,
    seed: u64 = 1,
    gens: usize = 26,
    sealed: bool = false,
    label: []const u8 = "",
    selected: bool = false,
};

/// A hand-drawn glass vial with a cylindrical liquid volume, a meniscus, an automaton living in
/// the liquid, a cork (or a wax seal), glass highlights and an inked outline. (x, y) = top of the
/// neck's centre; the body is `w` wide and `h` tall below it.
pub fn vial(c: *const Ctx, x: f32, y: f32, w: f32, h: f32, st: VialStyle) void {
    const neck_w = w * 0.46;
    const neck_h = h * 0.12;
    const bx = x - w / 2;
    const by = y + neck_h;
    const bh = h - neck_h;
    // shadow on the table
    prim.shape(c.e, .{ .x = bx - 4, .y = by + bh - 4, .w = w + 8, .h = 10 }, alpha(hex("#000000"), 120), .{ .corner = @splat(.round), .size = @splat(5), .glow = 6, .material = .shadow }, c.r);
    // back glass (seen through): faint, darker at the sides
    c.e.rect(.{ .x = bx, .y = by, .w = w, .h = bh }, alpha(hex("#1a120c"), 70), w / 2.2, c.r);
    // liquid volume: vertical strips shaded like a cylinder (dark sides, lit core)
    const lv = std.math.clamp(st.level, 0, 1);
    const inner = 3.0;
    const lh = (bh - 2 * inner) * lv;
    const ly = by + bh - inner - lh;
    if (lh > 1) {
        const n: usize = 9;
        const sw = (w - 2 * inner) / fi(n);
        for (0..n) |i| {
            const u = (fi(i) + 0.5) / fi(n) * 2 - 1; // -1..1 across
            const shade = 0.45 + 0.75 * @sqrt(@max(0, 1 - u * u)) - 0.12 * u;
            const col = if (shade <= 1) tk.mix(hex("#000000"), st.col, @max(0, shade)) else tk.mix(st.col, hex("#ffffff"), @min(0.5, shade - 1));
            const rb: f32 = if (i == 0 or i == n - 1) sw * 0.9 else 0;
            c.e.rect(.{ .x = bx + inner + fi(i) * sw - 0.2, .y = ly, .w = sw + 0.4, .h = lh }, alpha(col, 225), rb, c.r);
        }
        // rounded bottom of the liquid
        c.e.rect(.{ .x = bx + inner, .y = by + bh - inner - @min(lh, w * 0.5), .w = w - 2 * inner, .h = @min(lh, w * 0.5) }, alpha(tk.mix(st.col, hex("#000000"), 0.35), 120), (w - 2 * inner) / 2, c.r);
        // the automaton living in the liquid
        var ca: Ca = undefined;
        automaton(st.kind, st.seed, st.gens, lv, &ca);
        const cw = (w - 2 * inner - 4) / fi(ca_w);
        const ch = (lh - 4) / fi(ca_h);
        if (ch > 0.6) for (0..ca_h) |cy| for (0..ca_w) |cx| {
            const val = ca[cy][cx];
            if (val < 0.12) continue;
            const u = (fi(cx) + 0.5) / fi(ca_w) * 2 - 1;
            if (@abs(u) > 0.92) continue;
            const hot_c = switch (st.kind) {
                .flame => tk.mix(hex("#7a1a08"), if (val > 0.6) hex("#ffe9a0") else hex("#ff7a2a"), std.math.clamp(val * 1.3, 0, 1)),
                .strain => tk.mix(tk.mix(st.col, hex("#ffffff"), 0.35), hex("#fff6d8"), val * 0.6),
                .crystal => tk.mix(tk.mix(st.col, hex("#ffffff"), 0.5), hex("#ffffff"), val * 0.7),
            };
            const a: u8 = @intFromFloat(std.math.clamp(val * 255 * (1 - 0.35 * @abs(u)), 0, 255));
            c.e.rect(.{ .x = bx + inner + 2 + fi(cx) * cw, .y = ly + 2 + fi(cy) * ch, .w = cw * 0.86, .h = ch * 0.86 }, alpha(hot_c, a), cw * 0.3, c.r);
        };
        // meniscus: a lit ellipse on top of the liquid
        c.e.rect(.{ .x = bx + inner, .y = ly - 2.5, .w = w - 2 * inner, .h = 5 }, alpha(tk.mix(st.col, hex("#ffffff"), 0.55), 220), 2.5, c.r);
        c.e.rect(.{ .x = bx + inner + 2, .y = ly - 1, .w = w - 2 * inner - 4, .h = 2 }, alpha(tk.mix(st.col, hex("#000000"), 0.3), 160), 1, c.r);
    }
    // glass: neck, body tint, highlights
    c.e.rect(.{ .x = x - neck_w / 2, .y = y, .w = neck_w, .h = neck_h + 2 }, alpha(hex("#f4ead8"), 34), 2, c.r);
    prim.shape(c.e, .{ .x = bx, .y = by, .w = w, .h = bh }, alpha(hex("#fff6e6"), 26), .{ .corner = .{ .round, .round, .round, .round }, .size = .{ w * 0.3, w * 0.3, w / 2, w / 2 }, .material = .glass, .mat = 0.5 }, c.r);
    c.e.rect(.{ .x = bx + w * 0.16, .y = by + 6, .w = @max(1.5, w * 0.09), .h = bh * 0.72 }, alpha(hex("#ffffff"), 150), w * 0.05, c.r);
    c.e.rect(.{ .x = bx + w * 0.74, .y = by + bh * 0.2, .w = @max(1, w * 0.05), .h = bh * 0.45 }, alpha(hex("#ffffff"), 70), w * 0.03, c.r);
    // inked outline: shoulders, sides, rounded bottom
    const iw: f32 = @max(1.1, w * 0.035);
    const sd = st.seed *% 13;
    ink(c, .{ x - neck_w / 2, y }, .{ x - neck_w / 2, by }, iw, ink_c, sd);
    ink(c, .{ x + neck_w / 2, y }, .{ x + neck_w / 2, by }, iw, ink_c, sd + 1);
    ink(c, .{ x - neck_w / 2, by }, .{ bx, by + w * 0.25 }, iw, ink_c, sd + 2);
    ink(c, .{ x + neck_w / 2, by }, .{ bx + w, by + w * 0.25 }, iw, ink_c, sd + 3);
    ink(c, .{ bx, by + w * 0.25 }, .{ bx, by + bh - w / 2 }, iw, ink_c, sd + 4);
    ink(c, .{ bx + w, by + w * 0.25 }, .{ bx + w, by + bh - w / 2 }, iw, ink_c, sd + 5);
    var prev = [2]f32{ bx, by + bh - w / 2 };
    for (1..13) |i| {
        const a = pi - fi(i) / 12 * pi;
        const q = [2]f32{ x + w / 2 * @cos(a), by + bh - w / 2 + w / 2 * @sin(a) };
        c.e.segment(prev[0], prev[1], q[0], q[1], iw, ink_c, c.r);
        prev = q;
    }
    // cork, or a wax seal (the lock)
    if (st.sealed) {
        blob(c, x, y - 2, neck_w * 0.85, hex("#b0222c"));
        dot(c, x, y - 2, neck_w * 0.45, alpha(hex("#7a1018"), 200));
        rune(c, x, y - 2, neck_w * 0.5, 1, alpha(hex("#ffd0c0"), 200), st.seed + 99);
    } else {
        wash(c, .{ .x = x - neck_w * 0.6, .y = y - neck_h * 0.9, .w = neck_w * 1.2, .h = neck_h * 1.1 }, hex("#9a6a3e"), 3, 0.4);
        inkRect(c, .{ .x = x - neck_w * 0.6, .y = y - neck_h * 0.9, .w = neck_w * 1.2, .h = neck_h * 1.1 }, iw * 0.8, ink_c, sd + 9);
    }
    if (st.selected) {
        // a gold underline and brackets: picked
        inkRect(c, .{ .x = bx - 7, .y = y - neck_h - 4, .w = w + 14, .h = h + neck_h + 10 }, 1.8, hex("#c9963a"), st.seed + 7);
    }
    // paper label tied on with string
    if (st.label.len > 0) {
        const tw = c.e.measure(.micro, st.label) + 10;
        const lr: Rect = .{ .x = x - tw / 2, .y = by + bh * 0.62, .w = tw, .h = 14 };
        ink(c, .{ x - neck_w / 2, by + 2 }, .{ lr.x + 4, lr.y }, 0.8, alpha(ink_c, 180), sd + 20);
        paperTag(c, lr);
        c.e.text(.micro, st.label, lr.x + 5, lr.y + 10.5, ink_c, c.r);
    }
}
pub fn paperTag(c: *const Ctx, r: Rect) void {
    prim.shape(c.e, r, hex("#efe2c4"), .{ .corner = @splat(.chamfer), .size = @splat(3), .material = .paper, .mat = 0.6 }, c.r);
    inkRect(c, r, 0.8, alpha(ink_c, 200), @intFromFloat(@abs(r.x * 3 + r.y)));
}

// ---- the 3D orb (D165): body, a 3D helix inside, then the glass shell

pub const OrbOpts = struct {
    col: Rgba,
    level: f32 = 0.55,
    helix: bool = true,
    bubbles: f32 = 0.35,
    core: ?Rgba = null,
    tilt: f32 = 0,
    strata: []const prim.Stratum = &.{},
    shadow: bool = true,
    /// Helix strand colours.
    sa: Rgba = hex("#ffd9a0"),
    sb: Rgba = hex("#7fe0c8"),
};
pub fn orb3d(c: *const Ctx, x: f32, y: f32, r: f32, o: OrbOpts) void {
    const pad: f32 = if (o.shadow) r * 0.35 else 0;
    const st: prim.OrbStyle = .{ .look = .sphere, .level = o.level, .tilt = o.tilt, .time = c.t, .swirl = 0.3, .bubbles = o.bubbles, .core = o.core, .strata = o.strata, .glow = pad, .swell = 0.025, .pass = .body };
    prim.orb(c.e, x, y, r, o.col, st, c.r);
    if (o.helix) {
        // a real 3D helix (tilted toward the viewer), its back half dimmer, inside the glass
        const h: Helix = .{ .axis = .{ .line = .{ .x0 = x - r * 0.62, .y0 = y + r * 0.08, .x1 = x + r * 0.62, .y1 = y - r * 0.08 } }, .amp = r * 0.3, .turns = 1.6 + 2 * c.aton, .phase = 0.5, .taper = 0.22 };
        const w = @max(1.2, r / 16);
        strands(c, h, .{ .col = .{ o.sa, o.sb }, .w = w, .back = 70, .n = 90 }, false);
        for (0..G.n_dna) |k| {
            const s = rungS(k, G.n_dna);
            const a = h.pt(s, 0);
            const b = h.pt(s, 1);
            const z = (a.z + b.z) / 2;
            c.e.segment(a.x, a.y, b.x, b.y, w * 0.7, alpha(tk.mix(o.sa, o.sb, c.dna[k]), @intFromFloat(110 + 110 * (z + 1) / 2)), c.r);
        }
        strands(c, h, .{ .col = .{ o.sa, o.sb }, .w = w, .back = 70, .n = 90, .glow = true }, true);
    }
    var sh = st;
    sh.pass = .shell;
    prim.orb(c.e, x, y, r, o.col, sh, c.r);
}

// ------------------------------------------------------------------ shared pieces

/// Gene `k` at normalised `val` in its own units.
pub fn geneText(c: *const Ctx, k: usize, val: f32, buf: []u8) []const u8 {
    const x = G.geneReal(k, val);
    return switch (k) {
        0, 1, 2, 10 => fmt(buf, "x{d:.2}", .{x}),
        5 => fmt(buf, "{d:.0}%", .{(val - 0.5) * 200}),
        6 => fmt(buf, "{d:.2}:1", .{G.ratioAt(x, c.aton)}),
        7 => fmt(buf, "{d:.2}", .{x}),
        8, 9 => fmt(buf, "{d:.0}%", .{x * 100}),
        else => fmt(buf, "{d:.2}", .{x}),
    };
}

/// The lowest and highest value gene `k` reaches across the 12 branches.
pub fn branchSpan(c: *const Ctx, k: usize) [2]f32 {
    var lo: f32 = 1;
    var hi: f32 = 0;
    for (0..G.n_branch) |b| {
        const d = c.branchDna(b);
        lo = @min(lo, d[k]);
        hi = @max(hi, d[k]);
    }
    return .{ lo, hi };
}

/// The three genes most coupled to `k` (by |coupling|).
pub fn topCoupled(c: *const Ctx, k: usize) [3]usize {
    var o: [3]usize = .{ 0, 0, 0 };
    var best: [3]f32 = .{ -1, -1, -1 };
    for (0..G.n_dna) |j| if (j != k) {
        const w = @abs(c.coupling(j, k));
        var at: ?usize = null;
        for (0..3) |q| if (w > best[q]) {
            at = q;
            break;
        };
        if (at) |q| {
            var i: usize = 2;
            while (i > q) : (i -= 1) {
                best[i] = best[i - 1];
                o[i] = o[i - 1];
            }
            best[q] = w;
            o[q] = j;
        }
    };
    return o;
}

/// A one-octave-and-a-bit keyboard under `r` coloured by the branch each key plays.
pub fn keyMap(c: *const Ctx, r: Rect, lo_key: u8, n_keys: usize, hue: *const fn (usize) Rgba, mode: G.BranchMode) void {
    const kw = r.w / fi(n_keys);
    for (0..n_keys) |i| {
        const key: u8 = @intCast(lo_key + i);
        var out: [4]u8 = undefined;
        const n = G.pickBranches(mode, key, 0.8, &out);
        const black = switch (key % 12) {
            1, 3, 6, 8, 10 => true,
            else => false,
        };
        const kr: Rect = .{ .x = r.x + fi(i) * kw + 0.5, .y = r.y, .w = kw - 1, .h = r.h };
        c.e.rect(kr, if (black) hex("#1a1d22") else hex("#c9cfd8"), 2, c.r);
        if (n > 0) c.e.rect(.{ .x = kr.x + 1, .y = kr.y + kr.h - 7, .w = kr.w - 2, .h = 5 }, hue(out[0]), 2, c.r);
    }
}

test "D164 prototype: the brew walks the real branch directions and stays on the map" {
    var pl: Play = .{};
    var d: core.Device = undefined;
    d.fx = core.fx.defaults(.specimen);
    for (0..12) |b| brewAdd(&pl, &d, b);
    try std.testing.expectEqual(@as(u8, 13), pl.n_path);
    for (pl.path[0..pl.n_path]) |q| try std.testing.expect(q[0] >= 0 and q[0] <= 1 and q[1] >= 0 and q[1] <= 1);
    try std.testing.expect(pl.path[1][0] != pl.path[0][0] or pl.path[1][1] != pl.path[0][1]);
    pl.poured = true;
    pl.target = @splat(0.9);
    const t = mapPos(&pl.target);
    const before = pl.path[pl.n_path - 1];
    brewStir(&pl, &d);
    const after = pl.path[pl.n_path - 1];
    const d0 = @abs(before[0] - t[0]) + @abs(before[1] - t[1]);
    const d1 = @abs(after[0] - t[0]) + @abs(after[1] - t[1]);
    try std.testing.expect(d1 < d0);
}

// ------------------------------------------------------------------ the rack (D165, phase 1c), any look

pub const RackTheme = struct {
    panel: *const fn (c: *const Ctx, r: Rect, title: []const u8) void,
    cabinet: Rgba,
    socket: Rgba,
    /// Text on panels / on the cabinet.
    ink: Rgba,
    dim: Rgba,
    on_cab: Rgba,
    on_cab_dim: Rgba,
    accent: Rgba,
    /// Hand-inked outlines (Athanor).
    inked: bool = false,
    /// How the places are laid out (D164 round 2: a rack variant per look).
    variant: RackVariant = .grid,
};
pub const RackVariant = enum { grid, list, ring };
pub const RackKind = enum { free, specimen, sample, kit, plugin, loop, layer, bounce };
pub const RackItem = struct { name: []const u8, kind: RackKind, col: Rgba };
/// What can sit in a rack place (index 0 = free).
pub const rack_items = [_]RackItem{
    .{ .name = "free", .kind = .free, .col = 0 },
    .{ .name = "this Specimen", .kind = .specimen, .col = hex("#c0703a") },
    .{ .name = "F3", .kind = .specimen, .col = hex("#3fa58c") },
    .{ .name = "F5", .kind = .specimen, .col = hex("#c9963a") },
    .{ .name = "kick kit", .kind = .kit, .col = hex("#d0604a") },
    .{ .name = "snare.wav", .kind = .sample, .col = hex("#b8b8b0") },
    .{ .name = "pad sample", .kind = .sample, .col = hex("#5d6fc4") },
    .{ .name = "plug-in slot", .kind = .plugin, .col = hex("#8a8f99") },
    .{ .name = "F1", .kind = .specimen, .col = hex("#e0632e") },
    .{ .name = "vox chop", .kind = .sample, .col = hex("#c86a9a") },
    .{ .name = "perc kit", .kind = .kit, .col = hex("#6aa84f") },
    .{ .name = "F2", .kind = .specimen, .col = hex("#8a62d6") },
    .{ .name = "F4", .kind = .specimen, .col = hex("#3b8ab0") },
    .{ .name = "drum loop", .kind = .loop, .col = hex("#d0904a") },
    .{ .name = "F1 + F3 layer", .kind = .layer, .col = hex("#e0632e") },
    .{ .name = "F5 bounce", .kind = .bounce, .col = hex("#c9963a") },
    .{ .name = "texture loop", .kind = .loop, .col = hex("#6aa84f") },
};
pub fn kindName(k: RackKind) []const u8 {
    return switch (k) {
        .free => "drop a sample",
        .specimen => "Specimen orb",
        .sample => "sample",
        .kit => "kit (4 pads)",
        .plugin => "plug-in slot (later)",
        .loop => "loop (follows tempo)",
        .layer => "layer (2 orbs, 1 key)",
        .bounce => "bounce (frozen audio)",
    };
}
pub const rack_pages = [_][]const u8{ "1  Leads & pads", "2  Kits & chops", "3  empty" };
pub const macros = [_][]const u8{ "Grow", "Heat", "Tone", "Space", "Drive", "Width", "Swing", "Mix" };
pub const choke_names = [_][]const u8{ "-", "A", "B", "C" };
pub const rack_acts = [_][]const u8{ "Mute", "Solo", "Choke group", "Swap with next", "Key range +1", "Open in the Lab", "Remove" };

/// The place at `i` (0..15) on the shown page.
fn placeOf(pl: *const Play, i: usize) u8 {
    return if (pl.page == 0) pl.rack[i] else if (pl.page == 1) pl.rack2[i] else 0;
}
pub fn rackPress(pl: *Play, id: u8) void {
    const pg: *[16]u8 = if (pl.page == 1) &pl.rack2 else &pl.rack;
    switch (id) {
        Id.slot0...Id.slot0 + 15 => {
            const i = id - Id.slot0;
            if (pl.page < 2 and pg[i] == 0) {
                const next = [_]u8{ 8, 11, 12 };
                pg[i] = next[pl.pick % 3];
                pl.pick +%= 1;
            }
            pl.rack_sel = i;
        },
        Id.page0...Id.page0 + 2 => pl.page = id - Id.page0,
        Id.ract0...Id.ract0 + rack_acts.len - 1 => {
            const i = pl.rack_sel;
            const bit = @as(u16, 1) << @intCast(i);
            switch (id - Id.ract0) {
                0 => pl.mute ^= bit,
                1 => pl.solo ^= bit,
                2 => pl.choke[i] = (pl.choke[i] + 1) % 4,
                3 => if (pl.page < 2) {
                    const j = (i + 1) % 16;
                    std.mem.swap(u8, &pg[i], &pg[j]);
                    pl.rack_sel = @intCast(j);
                },
                4 => pl.span[i] = (pl.span[i] + 1) % 6,
                6 => if (pl.page < 2) {
                    pg[i] = 0;
                },
                else => {},
            }
        },
        else => {},
    }
}
fn keyName(buf: []u8, key: usize) []const u8 {
    return fmt(buf, "{s}{d}", .{ note_names[key % 12], key / 12 - 1 });
}
/// The lowest key place `i` plays (C1 + i) and its span.
fn placeKeys(pl: *const Play, i: usize) [2]usize {
    const lo = 24 + i;
    return .{ lo, lo + pl.span[i] };
}

fn placeIcon(c: *const Ctx, th: RackTheme, it: RackItem, x: f32, y: f32, rad: f32, muted: bool) void {
    switch (it.kind) {
        .free => {},
        .specimen => orb3d(c, x, y, rad, .{ .col = it.col, .level = 0.55, .bubbles = 0.4, .shadow = true }),
        .sample => {
            orb3d(c, x, y, rad, .{ .col = it.col, .level = 0.7, .helix = false, .bubbles = 0.05, .shadow = true });
            var wv: [32]f32 = undefined;
            sampleWave(@intFromFloat(@abs(x)), &wv);
            for (&wv) |*q| q.* = 0.5 - q.* * 0.4;
            prim.plot(c.e, rect(x - rad * 0.6, y + rad * 0.05, rad * 1.2, rad * 0.5), &wv, alpha(hex("#ffffff"), 200), .{ .width = 1 }, c.r);
        },
        .kit => {
            const o = [_][2]f32{ .{ -0.45, -0.3 }, .{ 0.45, -0.3 }, .{ -0.45, 0.42 }, .{ 0.45, 0.42 } };
            for (o, 0..) |q, k| orb3d(c, x + q[0] * rad, y + q[1] * rad, rad * 0.46, .{ .col = tk.mix(it.col, hex("#ffffff"), fi(k) * 0.12), .level = 0.6, .helix = false, .bubbles = 0, .shadow = k >= 2 });
        },
        .loop => {
            orb3d(c, x, y, rad, .{ .col = it.col, .level = 0.65, .helix = false, .bubbles = 0.15, .shadow = true });
            prim.arc(c.e, x, y, rad * 1.18, 0.4, std.math.tau - 0.4, alpha(th.accent, 220), .{ .thickness = 2, .round_caps = true }, c.r);
            c.e.segment(x - rad * 0.35, y - rad * 1.15, x - rad * 0.08, y - rad * 1.28, 2, th.accent, c.r);
        },
        .layer => {
            orb3d(c, x - rad * 0.32, y + rad * 0.1, rad * 0.78, .{ .col = it.col, .level = 0.55, .helix = false, .bubbles = 0.2, .shadow = true });
            orb3d(c, x + rad * 0.34, y - rad * 0.12, rad * 0.7, .{ .col = hex("#3fa58c"), .level = 0.55, .helix = false, .bubbles = 0.2, .shadow = false });
        },
        .bounce => {
            orb3d(c, x, y, rad, .{ .col = it.col, .level = 0.75, .helix = false, .bubbles = 0, .shadow = true });
            ring(c, x, y, rad * 1.15, 1.2, alpha(hex("#bfefff"), 160));
            dot(c, x + rad * 0.7, y - rad * 0.7, rad * 0.22, hex("#bfefff"));
        },
        .plugin => {
            const pr = rect(x - rad * 0.95, y - rad * 0.7, rad * 1.9, rad * 1.4);
            prim.shape(c.e, pr, hex("#20242c"), .{ .corner = @splat(.round), .size = @splat(6), .material = .gradient, .mat = 0.5, .glow = 4 }, c.r);
            prim.shape(c.e, pr, alpha(th.accent, 140), .{ .corner = @splat(.round), .size = @splat(6), .stroke = 1 }, c.r);
            for (0..3) |k| {
                const kx = pr.x + pr.w * (0.25 + 0.25 * fi(k));
                ring(c, kx, pr.y + pr.h * 0.42, rad * 0.16, 1.5, alpha(hex("#ffffff"), 160));
            }
            dot(c, pr.x + 8, pr.y + 8, 2.5, hex("#4fe36a"));
            textC(c, .micro, "plug-in", x, pr.y + pr.h - 6, alpha(hex("#ffffff"), 200));
        },
    }
    if (muted and it.kind != .free) dot(c, x, y, rad * 1.05, alpha(hex("#000000"), 140));
}

fn chipsRow(c: *const Ctx, th: RackTheme, x: f32, y: f32, i: usize) void {
    const pl = &c.v.lab.play;
    const muted = (pl.mute >> @intCast(i)) & 1 != 0;
    const solo = (pl.solo >> @intCast(i)) & 1 != 0;
    const chips = [_]struct { s: []const u8, on: bool }{ .{ .s = "M", .on = muted }, .{ .s = "S", .on = solo }, .{ .s = choke_names[pl.choke[i]], .on = pl.choke[i] != 0 } };
    for (chips, 0..) |ch, k| {
        const cr = rect(x + fi(k) * 22, y, 18, 13);
        c.e.rect(cr, if (ch.on) th.accent else alpha(th.on_cab, 40), 4, c.r);
        textC(c, .micro, ch.s, cr.x + 9, cr.y + 10, if (ch.on) hex("#101010") else th.on_cab);
    }
}
fn keysText(pl: *const Play, i: usize, nb: []u8) []const u8 {
    var kb: [8]u8 = undefined;
    var kb2: [8]u8 = undefined;
    const ks = placeKeys(pl, i);
    if (ks[1] == ks[0]) return fmt(nb, "{s}", .{keyName(&kb, ks[0])});
    return fmt(nb, "{s}-{s}", .{ keyName(&kb, ks[0]), keyName(&kb2, ks[1]) });
}
/// One rack place as a cell (grid and ring variants).
fn placeCell(c: *const Ctx, th: RackTheme, cell: Rect, i: usize) void {
    var nb: [24]u8 = undefined;
    const pl = &c.v.lab.play;
    const it = rack_items[placeOf(pl, i)];
    const sel = pl.rack_sel == i;
    const muted = (pl.mute >> @intCast(i)) & 1 != 0;
    c.e.rect(cell, alpha(th.socket, if (sel) 200 else 120), 10, c.r);
    if (sel) prim.shape(c.e, cell, th.accent, .{ .corner = @splat(.round), .size = @splat(10), .stroke = 2, .glow = 6 }, c.r);
    if (th.inked) inkRect(c, cell, 0.9, alpha(ink_c, 200), i + 40);
    const rad = @min(cell.h * 0.3, cell.w * 0.2);
    const ox = cell.x + rad + 12;
    const oy = cell.y + cell.h / 2 - 2;
    if (it.kind == .free) {
        dashedRing(c, ox, oy, rad, 1.4, alpha(th.on_cab, 170), 16);
        textC(c, .micro, "+", ox, oy + 4, th.on_cab);
    } else placeIcon(c, th, it, ox, oy, rad, muted);
    const tx = ox + rad + 10;
    text(c, .xs_medium, if (it.kind == .free) "free" else it.name, tx, cell.y + 16, if (muted) th.on_cab_dim else th.on_cab);
    if (cell.h > 40) text(c, .micro, kindName(it.kind), tx, cell.y + 29, th.on_cab_dim);
    if (cell.h > 52) text(c, .micro, keysText(pl, i, &nb), tx, cell.y + 41, th.on_cab);
    if (it.kind != .free and cell.h > 64) chipsRow(c, th, tx, cell.y + cell.h - 17, i);
    hot(c, Id.slot0 + @as(u8, @intCast(i)), cell);
}
/// One rack place as a list row (the list variant).
fn placeRow(c: *const Ctx, th: RackTheme, row: Rect, i: usize) void {
    var nb: [24]u8 = undefined;
    const pl = &c.v.lab.play;
    const it = rack_items[placeOf(pl, i)];
    const sel = pl.rack_sel == i;
    const muted = (pl.mute >> @intCast(i)) & 1 != 0;
    c.e.rect(row, alpha(th.socket, if (sel) 220 else 110), 6, c.r);
    if (sel) prim.shape(c.e, row, th.accent, .{ .corner = @splat(.round), .size = @splat(6), .stroke = 1.5 }, c.r);
    text(c, .micro, fmt(&nb, "{d}", .{i + 1}), row.x + 6, row.y + row.h / 2 + 3.5, th.on_cab_dim);
    const rad = @min(row.h * 0.38, 16);
    const ox = row.x + 30 + rad;
    if (it.kind == .free) dashedRing(c, ox, row.y + row.h / 2, rad, 1.2, alpha(th.on_cab, 150), 12) else placeIcon(c, th, it, ox, row.y + row.h / 2, rad, muted);
    const tx = ox + rad + 10;
    text(c, .xs_medium, if (it.kind == .free) "free" else it.name, tx, row.y + row.h / 2 - 1, if (muted) th.on_cab_dim else th.on_cab);
    text(c, .micro, kindName(it.kind), tx, row.y + row.h / 2 + 11, th.on_cab_dim);
    text(c, .micro, keysText(pl, i, &nb), row.x + row.w * 0.56, row.y + row.h / 2 + 3.5, th.on_cab);
    if (it.kind != .free) {
        chipsRow(c, th, row.x + row.w * 0.7, row.y + row.h / 2 - 6, i);
        const lv = 0.25 + 0.6 * unit(hash(i * 7 + placeOf(pl, i)));
        const br = rect(row.x + row.w - 46, row.y + row.h / 2 - 3, 38, 6);
        c.e.rect(br, alpha(th.on_cab, 40), 3, c.r);
        c.e.rect(rect(br.x, br.y, br.w * (if (muted) 0 else lv), br.h), th.accent, 3, c.r);
    }
    hot(c, Id.slot0 + @as(u8, @intCast(i)), row);
}

/// Finished orbs land in a synth rack of many places: Specimen orbs, samples, kits and (later)
/// plug-in slots, each on a key or a key range, with mute / solo / choke groups, pages of 16 and
/// the rack's own macros. It always keeps places free for the producer's own samples.
pub fn rackScreen(c: *const Ctx, th: RackTheme) void {
    const r = c.r;
    var nb: [96]u8 = undefined;
    var kb: [8]u8 = undefined;
    var kb2: [8]u8 = undefined;
    const pl = &c.v.lab.play;
    text(c, .xl, "The rack", r.x + 24, r.y + 34, th.on_cab);
    text(c, .sm, "a synth rack of orbs, samples, kits and plug-in slots, 16 places a page, always some free  ·  click a place, then its actions", r.x + 28 + c.e.measure(.xl, "The rack") + 12, r.y + 33, th.on_cab_dim);
    // ---- the cabinet: pages, macros, 4 x 4 places
    const K = rect(r.x + 24, r.y + 56, r.w * 0.66, r.h - 56 - 118);
    prim.shape(c.e, K, th.cabinet, .{ .corner = @splat(.round), .size = @splat(16), .material = .gradient, .mat = 0.4, .glow = 8 }, c.r);
    if (th.inked) inkRect(c, K.inset(4), 1.6, ink_c, 1) else prim.shape(c.e, K.inset(8), alpha(th.accent, 80), .{ .corner = @splat(.round), .size = @splat(12), .stroke = 1 }, c.r);
    // pages
    for (rack_pages, 0..) |pg, k| {
        const pr = rect(K.x + 18 + fi(k) * 132, K.y + 14, 124, 22);
        const on = pl.page == k;
        c.e.rect(pr, alpha(th.accent, if (on) 120 else 30), 11, c.r);
        textC(c, .micro, pg, pr.x + pr.w / 2, pr.y + 14.5, th.on_cab);
        hot(c, Id.page0 + @as(u8, @intCast(k)), pr);
    }
    textR(c, .micro, "+ page  ·  pages scroll with the keyboard's octave", K.x + K.w - 18, K.y + 29, th.on_cab_dim);
    // macros
    const my = K.y + 64;
    const mvals = [_]f32{ c.grow, c.aton, c.dna[5], 0.42, 0.18, 0.6, 0.1, 0.8 };
    for (macros, 0..) |m, k| {
        const mx = K.x + 50 + fi(k) * (K.w - 100) / 7;
        dot(c, mx, my, 15, alpha(th.socket, 230));
        prim.arc(c.e, mx, my, 17, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * mvals[k], th.accent, .{ .thickness = 3, .round_caps = true }, c.r);
        if (th.inked) inkCircle(c, mx, my, 15, 1, ink_c, k + 3);
        textC(c, .micro, m, mx, my + 30, th.on_cab);
    }
    textC(c, .micro, "the rack's macros: each reaches every place that has the matching gene or control", K.x + K.w / 2, my + 46, th.on_cab_dim);
    // places
    const gy = my + 58;
    const gw = (K.w - 36) / 4;
    const gh = (K.y + K.h - 12 - gy) / 4;
    var free: usize = 0;
    for (0..16) |i| {
        if (placeOf(pl, i) == 0) free += 1;
    }
    switch (th.variant) {
        .grid => for (0..16) |i| placeCell(c, th, rect(K.x + 18 + fi(i % 4) * gw, gy + fi(i / 4) * gh, gw - 8, gh - 8), i),
        .list => {
            // two columns of 8 rows: every place, its type, keys, M / S / choke and a level
            const lw = (K.w - 44) / 2;
            const lh = (K.y + K.h - 12 - gy) / 8;
            for (0..16) |i| placeRow(c, th, rect(K.x + 18 + fi(i / 8) * (lw + 8), gy + fi(i % 8) * lh, lw, lh - 3), i);
        },
        .ring => {
            // the places orbit the rack's own orb (back half first)
            const cx = K.x + K.w / 2;
            const cy = gy + (K.y + K.h - 12 - gy) / 2;
            const rx = K.w * 0.4;
            const ry = (K.y + K.h - 12 - gy) * 0.4;
            for ([_]bool{ false, true }) |front| {
                if (front) orb3d(c, cx, cy, @min(rx, ry) * 0.42, .{ .col = hex("#21b3a8"), .level = 0.5, .core = alpha(th.accent, 120), .bubbles = 0.4 });
                for (0..16) |i| {
                    const ang = fi(i) / 16 * std.math.tau - std.math.pi / 2.0;
                    if ((@sin(ang) > 0) != front) continue;
                    const px = cx + rx * @cos(ang);
                    const py = cy + ry * @sin(ang);
                    const cs = std.math.clamp(ry * 0.32, 22, 40);
                    placeCell(c, th, rect(px - cs * 1.6, py - cs * 0.9, cs * 3.2, cs * 1.8), i);
                }
            }
        },
    }
    // ---- the keyboard: which keys each place plays, choke groups in colour
    const kbr = rect(K.x, K.y + K.h + 12, K.w, 44);
    th.panel(c, rect(kbr.x, kbr.y - 4, kbr.w, kbr.h + 50), "");
    const n_keys: usize = 40;
    const kw = (kbr.w - 32) / fi(n_keys);
    for (0..n_keys) |k| {
        const key = 24 + k;
        const kr = rect(kbr.x + 16 + fi(k) * kw, kbr.y + 22, kw - 1.5, 30);
        const black = switch (key % 12) {
            1, 3, 6, 8, 10 => true,
            else => false,
        };
        c.e.rect(kr, if (black) hex("#22252a") else hex("#d8d4cc"), 2, c.r);
        for (0..16) |i| {
            const ks = placeKeys(pl, i);
            const it = rack_items[placeOf(pl, i)];
            if (it.kind != .free and key >= ks[0] and key <= ks[1]) {
                c.e.rect(rect(kr.x + 1, kr.y + kr.h - 9, kr.w - 2, 7), it.col, 2, c.r);
                if (pl.rack_sel == i) c.e.rect(rect(kr.x, kr.y - 4, kr.w, 3), th.accent, 1, c.r);
                break;
            }
        }
    }
    text(c, .micro, fmt(&nb, "keys C1 ...  ·  page {d}  ·  {d} places free  ·  the rack adds a page when fewer than 4 are free", .{ pl.page + 1, free }), kbr.x + 16, kbr.y + 14, th.ink);
    // ---- right: the picked place and its actions
    const R = rect(K.x + K.w + 16, r.y + 56, r.x + r.w - 24 - (K.x + K.w + 16), r.h - 76);
    th.panel(c, R, "");
    const it = rack_items[placeOf(pl, pl.rack_sel)];
    placeIcon(c, th, it, R.x + 52, R.y + 58, 30, false);
    if (it.kind == .free) dashedRing(c, R.x + 52, R.y + 58, 30, 1.5, th.dim, 16);
    text(c, .xl, if (it.kind == .free) "free place" else it.name, R.x + 96, R.y + 56, th.ink);
    const ks = placeKeys(pl, pl.rack_sel);
    text(c, .micro, fmt(&nb, "place {d}  ·  keys {s} to {s}  ·  choke {s}", .{ pl.rack_sel + 1, keyName(&kb, ks[0]), keyName(&kb2, ks[1]), choke_names[pl.choke[pl.rack_sel]] }), R.x + 96, R.y + 74, th.dim);
    var y = R.y + 108;
    for (rack_acts, 0..) |a, k| {
        const ar = rect(R.x + 18, y, R.w - 36, 26);
        const on = switch (k) {
            0 => (pl.mute >> @intCast(pl.rack_sel)) & 1 != 0,
            1 => (pl.solo >> @intCast(pl.rack_sel)) & 1 != 0,
            2 => pl.choke[pl.rack_sel] != 0,
            else => false,
        };
        c.e.rect(ar, alpha(th.accent, if (on) 150 else 40), 8, c.r);
        if (th.inked) inkRect(c, ar, 0.9, ink_c, k + 70);
        text(c, .xs_medium, a, ar.x + 12, ar.y + 17, th.ink);
        const st = switch (k) {
            0 => if (on) "muted" else "",
            1 => if (on) "solo" else "",
            2 => choke_names[pl.choke[pl.rack_sel]],
            4 => fmt(&kb, "{d} keys", .{pl.span[pl.rack_sel] + 1}),
            else => "",
        };
        textR(c, .micro, st, ar.x + ar.w - 12, ar.y + 17, th.ink);
        hot(c, Id.ract0 + @as(u8, @intCast(k)), ar);
        y += 32;
    }
    y += 14;
    text(c, .xs_medium, "Place types", R.x + 18, y, th.ink);
    const types = [_][2][]const u8{
        .{ "Specimen orb", "a bottle from the Lab; keeps its genome" },
        .{ "sample", "any audio you drag in" },
        .{ "kit", "four pads in one place (a kit)" },
        .{ "plug-in slot", "a hosted instrument (later)" },
        .{ "loop", "audio that follows the tempo" },
        .{ "layer", "two orbs played by one key" },
        .{ "bounce", "an orb frozen to audio" },
        .{ "free", "always a few; drop anything" },
    };
    for (types) |t| {
        y += 17;
        text(c, .micro, t[0], R.x + 22, y, th.ink);
        text(c, .micro, t[1], R.x + 112, y, th.dim);
    }
    y += 26;
    if (y + 40 < R.y + R.h) {
        text(c, .micro, "every place, macro and mapping is project state:", R.x + 18, y, th.dim);
        text(c, .micro, "undo, automation, save and collab", R.x + 18, y + 14, th.dim);
    }
}

/// Bottle (a snapshot slot) and Float onto MIDI (a new track plays it), shared by the looks.
pub fn floatButtons(c: *const Ctx, x: f32, y: f32, col: Rgba, txt: Rgba) void {
    const b = [_]struct { s: []const u8, id: u8, dx: f32, w: f32 }{ .{ .s = "Bottle", .id = Id.bottle, .dx = 0, .w = 76 }, .{ .s = "Float onto MIDI", .id = Id.float, .dx = 82, .w = 118 } };
    for (b) |q| {
        const r = rect(x + q.dx, y, q.w, 24);
        c.e.rect(r, alpha(col, 150), 12, c.r);
        prim.shape(c.e, r, col, .{ .corner = @splat(.round), .size = @splat(12), .stroke = 1 }, c.r);
        textC(c, .micro, q.s, r.x + r.w / 2, r.y + 15.5, txt);
        hot(c, q.id, r);
    }
}

/// Journey step buttons shared by the looks (`Id.prev` / `Id.next`).
pub fn stepButtons(c: *const Ctx, x: f32, y: f32, col: Rgba, txt: Rgba) void {
    const b = [_]struct { s: []const u8, id: u8, dx: f32 }{ .{ .s = "Back", .id = Id.prev, .dx = 0 }, .{ .s = "Next", .id = Id.next, .dx = 96 } };
    for (b) |q| {
        const r = rect(x + q.dx, y, 90, 24);
        c.e.rect(r, alpha(col, if (q.id == Id.next) 200 else 70), 12, c.r);
        prim.shape(c.e, r, col, .{ .corner = @splat(.round), .size = @splat(12), .stroke = 1 }, c.r);
        textC(c, .micro, q.s, r.x + r.w / 2, r.y + 15.5, txt);
        hot(c, q.id, r);
    }
}

/// The prototype's lock state for gene `k` (starts as the device's locks; seals toggle it).
/// The learned sample's name, or a hint when nothing was learned yet.
pub fn learnedName(c: *const Ctx) []const u8 {
    const pl = &c.v.lab.play;
    return if (pl.poured and pl.learn_len > 0) pl.learn_name[0..pl.learn_len] else "select an audio clip, then Drop";
}

pub fn sealedK(c: *const Ctx, k: usize) bool {
    return G.locked(c.locks, k);
}

test "D164 phase 2: learning is deterministic and reads the sample (a bright pluck vs a dark pad)" {
    const MS = @import("aero_ui.zig").MediaStats;
    var pluck: MS = .{ .valid = true, .peak = 0.9, .rms = 0.2, .centroid = 0.75, .transients = 3, .seconds = 0.6 };
    pluck.bands = .{ 0.05, 0.08, 0.1, 0.12, 0.15, 0.15, 0.2, 0.15 };
    var pad: MS = .{ .valid = true, .peak = 0.5, .rms = 0.4, .centroid = 0.25, .transients = 0, .seconds = 6 };
    pad.bands = .{ 0.3, 0.25, 0.2, 0.1, 0.06, 0.04, 0.03, 0.02 };
    const a = fitFromStats(pluck);
    const b = fitFromStats(pad);
    try std.testing.expectEqualSlices(f32, &a, &fitFromStats(pluck));
    try std.testing.expect(a[0] < b[0]); // the pluck attacks faster
    try std.testing.expect(a[1] < b[1]); // the pad rings longer
    try std.testing.expect(a[10] > b[10] and a[5] > b[5]); // the pluck is brighter
    try std.testing.expect(a[8] > b[8]); // and breathier
    for (a) |x| try std.testing.expect(x >= 0 and x <= 1);
}

/// The route slot holding the selected source -> gene route, if it is laid.
pub fn selectedRoute(fx: *const [core.fx.max_params]f32, pl: *const Play) ?usize {
    for (0..S.n_routes) |k| {
        const r = G.routeOf(fx, k);
        if (r.src != .off and r.depth != 0 and @intFromEnum(r.src) == pl.src + 1 and r.gene == pl.route_gene) return k;
    }
    return null;
}
/// A route editor dial's value 0..1: the depth dial shows the selected route's real depth
/// (bipolar, 0.5 = none); the others are not built yet.
pub fn knobValue(c: *const Ctx, i: usize) f32 {
    if (i != 0) return 0.5;
    const k = selectedRoute(c.fx, &c.v.lab.play) orelse return 0.5;
    return (G.routeOf(c.fx, k).depth + 1) / 2;
}
/// The depth dial's readout and its drag target (D164 round 2: drag up / down sets the depth).
pub fn depthKnob(c: *const Ctx, x: f32, y: f32, r: f32, col: Rgba) void {
    var nb: [16]u8 = undefined;
    const s = if (selectedRoute(c.fx, &c.v.lab.play)) |k| fmt(&nb, "{d:.0}%", .{G.routeOf(c.fx, k).depth * 100}) else "-";
    textC(c, .micro, s, x, y + 3.5, col);
    hot(c, Id.depth, rect(x - r, y - r, 2 * r, 2 * r));
}

// ---- the shop counter's orders (D179): each a drink of its own, a target genome to brew toward
pub const Order = struct { name: []const u8, wants: []const u8, dna: G.Dna };
pub const orders = [_]Order{
    .{ .name = "a bright, short pluck", .wants = "quick bite, short tail, bright and open", .dna = .{ 0.05, 0.3, 0.5, 0.5, 0.05, 0.8, 0.3, 0.35, 0.15, 0.6, 0.85, 0.25 } },
    .{ .name = "a dark, slow pad", .wants = "slow bloom, long tail, dark and soft", .dna = .{ 0.75, 0.85, 0.4, 0.3, 0.2, 0.25, 0.2, 0.1, 0.25, 0.3, 0.3, 0.15 } },
    .{ .name = "a breathy, hollow lead", .wants = "medium bite, breath, ringing filter", .dna = .{ 0.2, 0.55, 0.6, 0.6, 0.15, 0.55, 0.5, 0.4, 0.6, 0.7, 0.55, 0.45 } },
    .{ .name = "a ringing metal bell", .wants = "quick bite, long ring, lots of FM", .dna = .{ 0.03, 0.8, 0.5, 0.5, 0.05, 0.7, 0.75, 0.8, 0.05, 0.5, 0.75, 0.35 } },
};
/// How close the Specimen is to order `k`, 0..1 (1 = the drink as ordered).
pub fn orderMatch(d: *const core.Device, k: usize) f32 {
    const cur = G.toDna(&G.genomeOf(&d.fx, 0));
    return std.math.clamp(1 - distance(&cur, &orders[k].dna) * 2.2, 0, 1);
}

test "D179 the shop counter: brewing toward an order raises the match" {
    var d: core.Device = undefined;
    d.fx = core.fx.defaults(.specimen);
    const before = orderMatch(&d, 0);
    // steer every gene half way toward the order (as Stir does)
    const cur = G.toDna(&G.genomeOf(&d.fx, 0));
    for (0..G.n_dna) |k| if (k != G.tone) {
        d.fx[S.dna0 + k] = std.math.clamp(d.fx[S.dna0 + k] + (orders[0].dna[k] - cur[k]) * 0.5, -1, 1);
    };
    try std.testing.expect(orderMatch(&d, 0) > before);
}
