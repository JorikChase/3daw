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

pub const directions = [_][]const u8{ "A  Observatory", "B  Greenhouse", "C  Athanor" };
pub const screens = [_][]const u8{ "1 Genome", "2 Helix", "3 Network", "4 Learn", "5 Orb journey" };
pub const n_dir = directions.len;
pub const n_screen = screens.len;

/// `v.lab.proto`: 0 = off, else 1 + dir * 8 + screen.
pub fn encode(dir: usize, scr: usize) u8 {
    return @intCast(1 + dir * 8 + scr);
}
pub fn dirOf(p: u8) usize {
    return (p - 1) / 8;
}
pub fn screenOf(p: u8) usize {
    return (p - 1) % 8;
}

/// Reads `TDAW_SPECIMEN_PROTO` ("A1" … "C5", or "1" = A1) once.
pub fn fromEnv() u8 {
    const raw = std.c.getenv("TDAW_SPECIMEN_PROTO") orelse return 0;
    const s = std.mem.span(raw);
    if (s.len == 0) return 0;
    var d: usize = 0;
    var i: usize = 0;
    if (s[0] >= 'A' and s[0] <= 'C') {
        d = s[0] - 'A';
        i = 1;
    } else if (s[0] >= 'a' and s[0] <= 'c') {
        d = s[0] - 'a';
        i = 1;
    }
    var k: usize = 0;
    if (i < s.len and s[i] >= '1' and s[i] <= '5') k = s[i] - '1';
    return encode(d, k);
}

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

pub fn chipRect(r: Rect, k: usize) Rect {
    // directions first, then screens
    const x0 = r.x + 150;
    if (k < n_dir) return .{ .x = x0 + fi(k) * 112, .y = r.y + 5, .w = 106, .h = 18 };
    const j = k - n_dir;
    const xs = x0 + fi(n_dir) * 112 + 18;
    return .{ .x = xs + fi(j) * 96, .y = r.y + 5, .w = 90, .h = 18 };
}

pub fn drawStrip(v: *View, e: *E, r: Rect, cur: u8, code: fn (usize) u16) void {
    const bg = hex("#07090c");
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = strip_h }, bg, 0, r);
    e.rect(.{ .x = r.x, .y = r.y + strip_h - 1, .w = r.w, .h = 1 }, hex("#2a3038"), 0, r);
    e.text(.xs_medium, "SPECIMEN  DESIGN STUDY", r.x + 10, r.y + 18, hex("#e8ecf2"), r);
    const d = dirOf(cur);
    const s = screenOf(cur);
    for (0..n_dir + n_screen) |k| {
        const cr = chipRect(r, k);
        const on = if (k < n_dir) k == d else k - n_dir == s;
        const lab = if (k < n_dir) directions[k] else screens[k - n_dir];
        const acc = if (k < n_dir) dirAccent(k) else hex("#e8ecf2");
        e.rect(cr, if (on) alpha(acc, 60) else hex("#12161c"), 9, r);
        prim.shape(e, cr, alpha(acc, if (on) 230 else 60), .{ .corner = @splat(.round), .size = @splat(9), .stroke = 1 }, r);
        e.text(.micro, lab, cr.x + (cr.w - e.measure(.micro, lab)) / 2, cr.y + 12.5, if (on) hex("#ffffff") else hex("#8b95a3"), r);
        v.node(.{ .lab = code(k) }, cr, r);
    }
    const note = "prototype  ·  real genome, branches and coupling of this Specimen";
    e.text(.micro, note, r.x + r.w - e.measure(.micro, note) - 10, r.y + 17, hex("#6b7480"), r);
}

pub fn dirAccent(d: usize) Rgba {
    return switch (d) {
        0 => hex("#4fe3ff"),
        1 => hex("#b4ff39"),
        else => hex("#ff8a3d"),
    };
}

/// A chip press: returns the new `proto` value.
pub fn press(cur: u8, k: usize) u8 {
    if (k < n_dir) return encode(k, screenOf(cur));
    return encode(dirOf(cur), k - n_dir);
}

pub fn draw_(v: *View, e: *E, p: *const core.Project, dev: *const core.Device, r: Rect, code: fn (usize) u16) void {
    const cur = v.lab.proto;
    const body: Rect = .{ .x = r.x, .y = r.y + strip_h, .w = r.w, .h = r.h - strip_h };
    const c = ctxOf(v, e, p, dev, body, 0);
    switch (dirOf(cur)) {
        0 => @import("specimen_proto_a.zig").screen(&c, screenOf(cur)),
        1 => @import("specimen_proto_b.zig").screen(&c, screenOf(cur)),
        else => @import("specimen_proto_c.zig").screen(&c, screenOf(cur)),
    }
    drawStrip(v, e, r, cur, code);
}

test "D158 prototype: env codes round-trip" {
    for (0..n_dir) |d| for (0..n_screen) |s| {
        const x = encode(d, s);
        try std.testing.expectEqual(d, dirOf(x));
        try std.testing.expectEqual(s, screenOf(x));
        try std.testing.expectEqual(encode(1, s), press(x, 1));
        try std.testing.expectEqual(encode(d, 2), press(x, n_dir + 2));
    };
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
