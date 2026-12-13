//! Athanor 1b (D164, D165): the Specimen as a hand-drawn alchemy shop. Ink and watercolour on
//! paper over a dark walnut bench; genes are detailed glass vials with small automata living in
//! them; the cauldron and every finished sound are real 3D glass orbs; you grind herbs (the 12
//! branch directions), steer the brew across a map of the genome toward a learned sample, bottle
//! the results, and the bottles float onto MIDI or into a synth rack. Every step is clickable and
//! names the real synth function behind it. See specimen_proto.zig.
const std = @import("std");
const P = @import("specimen_proto.zig");
const prim = @import("prim.zig");
const tk = @import("tokens.zig");
const core = @import("core");

const Ctx = P.Ctx;
const Rect = P.Rect;
const Rgba = P.Rgba;
const G = P.G;
const S = P.S;
const Id = P.Id;
const hex = P.hex;
const alpha = P.alpha;
const fi = P.fi;
const rect = P.rect;
const fmt = P.fmt;
const ink = P.ink;
const inkC = P.ink_c;

const walnut = hex("#1c120c");
const parchment = hex("#eadbb8");
const parchment2 = hex("#e2cfa6");
const sepia = hex("#8a5a32");
const gold = hex("#c9963a");
const ember = hex("#e0632e");
const verdigris = hex("#3fa58c");
const amethyst = hex("#8a62d6");
const indigo = hex("#3b4f8a");
const seal = hex("#b0222c");
const faded = hex("#7a6248");
const cream = hex("#f0d9a8");
const tan = hex("#bfa57f");

fn bandCol(b: usize) Rgba {
    return switch (b) {
        0 => verdigris,
        1 => ember,
        else => amethyst,
    };
}
fn geneCol(k: usize) Rgba {
    return bandCol(G.dna[k].band);
}
fn caKind(k: usize) P.CaKind {
    return switch (G.dna[k].band) {
        0 => .strain,
        1 => .flame,
        else => .crystal,
    };
}
fn branchHue(b: usize) Rgba {
    const hs = [_][]const u8{ "#c9963a", "#d27a35", "#e0632e", "#c8434a", "#a04a8a", "#8a62d6", "#5d6fc4", "#3b8ab0", "#3fa58c", "#6aa84f", "#a8a83a", "#c9b24a" };
    return hex(hs[b % 12]);
}
fn sealed(c: *const Ctx, k: usize) bool {
    return (c.v.lab.play.seals >> @intCast(k)) & 1 != 0;
}

const gene_what = [_][]const u8{
    "how slowly each note blooms in",
    "how long its body rings before it fades",
    "how fast branches grow under the stars",
    "the sway's shape, smooth to sharp",
    "how much each note wanders in pitch",
    "the brightness tilt of the harmonics",
    "the modulator's ratio (Atonality frees it)",
    "how much FM bite the tone has",
    "the breath mixed into the tone",
    "the breath's colour, rumble to hiss",
    "where the filter opens",
    "how much the filter rings",
};

pub fn screen(c: *const Ctx, k: usize) void {
    // the bench: dark walnut with a watercolour grain
    c.e.rect(c.r, walnut, 0, c.r);
    P.wash(c, c.r.inset(-30), hex("#3a2416"), 0, 0.9);
    var h = P.hash(0xB3C);
    for (0..14) |i| {
        h = P.hash(h);
        const y = c.r.y + fi(i) / 14 * c.r.h + P.unit(h) * 20;
        ink(c, .{ c.r.x, y }, .{ c.r.x + c.r.w, y + (P.unit(P.hash(h)) - 0.5) * 30 }, 0.8, alpha(hex("#0e0805"), 90), h);
    }
    switch (k) {
        0 => genome(c),
        1 => helix(c),
        2 => network(c),
        3 => brew(c),
        4 => journey(c),
        else => rack(c),
    }
}

fn title(c: *const Ctx, s: []const u8, sub: []const u8) void {
    P.text(c, .xl, s, c.r.x + 24, c.r.y + 34, cream);
    P.text(c, .sm, sub, c.r.x + 28 + c.e.measure(.xl, s) + 12, c.r.y + 33, tan);
}
fn sheet(c: *const Ctx, r: Rect, ttl: []const u8) void {
    P.paper(c, r, parchment, 6);
    P.inkRect(c, r.inset(5), 0.9, alpha(inkC, 120), @intFromFloat(@abs(r.x + r.y * 7)));
    if (ttl.len > 0) {
        P.text(c, .xs_medium, ttl, r.x + 16, r.y + 22, inkC);
        ink(c, .{ r.x + 14, r.y + 28 }, .{ r.x + 14 + c.e.measure(.xs_medium, ttl) + 6, r.y + 29 }, 1.2, alpha(sepia, 200), @intFromFloat(@abs(r.x)));
    }
}
/// An inked button with a wash.
fn button(c: *const Ctx, r: Rect, s: []const u8, on: bool, col: Rgba, id: ?u8) void {
    P.wash(c, r, alpha(col, if (on) 230 else 110), 6, 0.3);
    P.inkRect(c, r, 1.1, inkC, @intFromFloat(@abs(r.x * 5 + r.y)));
    P.textC(c, .micro, s, r.x + r.w / 2, r.y + r.h / 2 + 3.5, inkC);
    if (id) |i| P.hot(c, i, r);
}
/// A hand-drawn dial (ink ring, wash fill arc, needle).
fn dial(c: *const Ctx, x: f32, y: f32, rad: f32, val: f32, col: Rgba, name: []const u8, what: []const u8) void {
    P.blob(c, x, y, rad, alpha(parchment2, 230));
    prim.arc(c.e, x, y, rad - 3, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * val, alpha(col, 200), .{ .thickness = 6, .round_caps = true }, c.r);
    P.inkCircle(c, x, y, rad, 1.3, inkC, @intFromFloat(@abs(x + y)));
    for (0..9) |i| {
        const a = prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * fi(i) / 8;
        ink(c, .{ x + (rad + 2) * @sin(a), y - (rad + 2) * @cos(a) }, .{ x + (rad + 6) * @sin(a), y - (rad + 6) * @cos(a) }, 1, inkC, i);
    }
    const a = prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * val;
    ink(c, .{ x, y }, .{ x + (rad - 6) * @sin(a), y - (rad - 6) * @cos(a) }, 2.2, inkC, 77);
    P.dot(c, x, y, 3, inkC);
    P.textC(c, .xs_medium, name, x, y + rad + 18, cream);
    P.textC(c, .micro, what, x, y + rad + 31, tan);
}
/// An inked plot of `ys` (0 = top) inside `r`.
fn inkPlot(c: *const Ctx, r: Rect, ys: []const f32, col: Rgba, fill: bool) void {
    if (fill) prim.plot(c.e, r, ys, alpha(col, 150), .{ .mode = .fill, .fill = 0.25, .width = 0.1, .no_line = true }, c.r);
    var prev = [2]f32{ r.x, r.y + ys[0] * r.h };
    for (ys[1..], 1..) |yv, i| {
        const q = [2]f32{ r.x + fi(i) / fi(ys.len - 1) * r.w, r.y + yv * r.h };
        ink(c, prev, q, 1.4, inkC, i);
        prev = q;
    }
}
/// The gene rail: seed tick, partner tick, branch range wash, value, the mutation trail.
fn rail(c: *const Ctx, r: Rect, k: usize) void {
    const sp = P.branchSpan(c, k);
    ink(c, .{ r.x, r.y + r.h / 2 }, .{ r.x + r.w, r.y + r.h / 2 }, 1, alpha(inkC, 160), k + 300);
    P.wash(c, rect(r.x + r.w * sp[0], r.y + 1, @max(4, r.w * (sp[1] - sp[0])), r.h - 2), alpha(geneCol(k), 140), (r.h - 2) / 2, 0.3);
    ink(c, .{ r.x + r.w * c.base[k], r.y - 2 }, .{ r.x + r.w * c.base[k], r.y + r.h + 2 }, 1.4, inkC, k + 310);
    ink(c, .{ r.x + r.w * c.partner[k], r.y }, .{ r.x + r.w * c.partner[k], r.y + r.h }, 1.4, gold, k + 320);
    const dm = c.dna[k] - c.premut[k];
    if (@abs(dm) > 0.004) ink(c, .{ r.x + r.w * c.premut[k], r.y + r.h + 4 }, .{ r.x + r.w * c.dna[k], r.y + r.h + 4 }, 1.6, amethyst, k + 330);
    P.blob(c, r.x + r.w * c.dna[k], r.y + r.h / 2, 5, geneCol(k));
    P.inkCircle(c, r.x + r.w * c.dna[k], r.y + r.h / 2, 5, 1, inkC, k + 340);
}

// ------------------------------------------------------------------ 1 the apothecary shelf

fn genome(c: *const Ctx) void {
    const r = c.r;
    var nb: [96]u8 = undefined;
    const pl = &c.v.lab.play;
    title(c, "The apothecary", fmt(&nb, "Specimen {d}, bred with {d}  ·  click a vial to read it, its seal to lock it", .{ c.seed_a, c.seed_b }));
    const top = r.y + 52;
    // ---- left: the cauldron on its stand, the four dials, the sealed jars (snapshots)
    const lx = r.x + 24;
    const lw: f32 = 270;
    const ocx = lx + lw / 2;
    const ocy = top + 120;
    for (0..5) |i| P.blob(c, ocx - 36 + fi(i) * 18, ocy + 122, 14 - fi(i % 2) * 4, alpha(if (i % 2 == 0) ember else gold, 200));
    ink(c, .{ ocx - 80, ocy + 132 }, .{ ocx + 80, ocy + 132 }, 2, inkC, 1);
    ink(c, .{ ocx - 62, ocy + 40 }, .{ ocx - 84, ocy + 134 }, 2.2, inkC, 2);
    ink(c, .{ ocx + 62, ocy + 40 }, .{ ocx + 84, ocy + 134 }, 2.2, inkC, 3);
    ink(c, .{ ocx, ocy + 90 }, .{ ocx, ocy + 134 }, 2.2, inkC, 4);
    const strata = [_]prim.Stratum{ .{ .color = verdigris, .frac = 0.25 + 0.15 * c.dna[0] }, .{ .color = ember, .frac = 0.25 + 0.15 * c.dna[7] }, .{ .color = amethyst, .frac = 0.5 } };
    P.orb3d(c, ocx, ocy, 92, .{ .col = hex("#b5642e"), .level = 0.42 + 0.35 * c.grow, .core = alpha(gold, 120), .strata = &strata, .bubbles = 0.45, .shadow = false });
    P.textC(c, .micro, "the cauldron: the sound as it plays now", ocx, ocy + 152, tan);
    dial(c, lx + 62, top + 330, 30, c.aton, ember, "Heat", "Atonality");
    dial(c, lx + lw - 62, top + 330, 30, c.grow, gold, "Time", "Grow All");
    dial(c, lx + 62, top + 440, 30, c.mutate, amethyst, "Chaos", "Mutate");
    dial(c, lx + lw - 62, top + 440, 30, c.morph, verdigris, "Blend", "Morph A>B");
    const jy = r.y + r.h - 96;
    P.text(c, .micro, "SEALED JARS  (snapshot slots)", lx + 8, jy - 6, cream);
    for (0..6) |i| {
        const used = c.dev.slots[i].used or i < 2;
        P.vial(c, lx + 24 + fi(i) * 44, jy + 4, 26, 64, .{ .level = if (used) 0.7 else 0, .col = branchHue(i * 2), .kind = .strain, .seed = 40 + i, .sealed = used });
    }
    // ---- middle: the shelves, one per band, with each vial's ledger card
    const mx = lx + lw + 18;
    const rw: f32 = 340;
    const mw = r.x + r.w - 24 - rw - 18 - mx;
    sheet(c, rect(mx, top, mw, r.h - 72), "");
    const avail = r.h - 72 - 20;
    var sy = top + 10;
    for (0..3) |b| {
        const sh = avail * (if (b == 2) @as(f32, 0.3) else 0.35);
        shelf(c, rect(mx + 12, sy, mw - 24, sh), b);
        sy += sh;
    }
    // ---- right: the ledger page for the picked gene (the Observatory's density, in ink)
    ledger(c, rect(r.x + r.w - 24 - rw, top, rw, r.h - 72), pl.gene);
}

fn shelf(c: *const Ctx, r: Rect, b: usize) void {
    var nb: [32]u8 = undefined;
    const pl = &c.v.lab.play;
    P.text(c, .xs_medium, G.bands[b], r.x + 8, r.y + 16, sepia);
    var n: usize = 0;
    for (G.dna) |gn| {
        if (gn.band == b) n += 1;
    }
    const plank_y = r.y + r.h * 0.58;
    P.wash(c, rect(r.x, plank_y, r.w, 10), hex("#7a4e2a"), 3, 0.4);
    ink(c, .{ r.x - 2, plank_y }, .{ r.x + r.w + 2, plank_y + 1 }, 1.5, inkC, b * 7);
    ink(c, .{ r.x - 2, plank_y + 10 }, .{ r.x + r.w + 2, plank_y + 10 }, 1.2, inkC, b * 7 + 1);
    const pw = r.w / fi(n);
    var i: usize = 0;
    for (G.dna, 0..) |gn, k| if (gn.band == b) {
        const x = r.x + pw * (fi(i) + 0.5);
        const vh = r.h * 0.58 - 30;
        const vw: f32 = @min(52, pw * 0.42);
        P.vial(c, x, plank_y - vh, vw, vh, .{ .level = 0.08 + 0.9 * c.dna[k], .col = geneCol(k), .kind = caKind(k), .seed = k * 101 + c.seed_a, .sealed = sealed(c, k), .selected = pl.gene == k });
        P.hot(c, Id.vial0 + @as(u8, @intCast(k)), rect(x - vw / 2 - 4, plank_y - vh - 10, vw + 8, vh + 10));
        const cr = rect(x - pw * 0.46, plank_y + 16, pw * 0.92, r.h * 0.42 - 22);
        P.paperTag(c, cr);
        c.e.text(.micro, gn.name, cr.x + 6, cr.y + 13, inkC, c.r);
        const vt = P.geneText(c, k, c.dna[k], &nb);
        c.e.text(.xs_medium, vt, cr.x + cr.w - c.e.measure(.xs_medium, vt) - 22, cr.y + 13, tk.mix(geneCol(k), inkC, 0.3), c.r);
        const sr = rect(cr.x + cr.w - 17, cr.y + 3, 13, 13);
        if (sealed(c, k)) P.blob(c, sr.x + 6.5, sr.y + 6.5, 6, seal) else P.inkCircle(c, sr.x + 6.5, sr.y + 6.5, 5, 1, alpha(inkC, 150), k);
        P.hot(c, Id.seal0 + @as(u8, @intCast(k)), sr);
        if (cr.h > 34) rail(c, rect(cr.x + 8, cr.y + 22, cr.w - 16, 7), k);
        const e = c.edit(k);
        if (cr.h > 46) {
            if (e != 0) c.e.text(.micro, fmt(&nb, "edited {s}{d:.2}", .{ if (e > 0) "+" else "", e }), cr.x + 6, cr.y + cr.h - 5, sepia, c.r) else c.e.text(.micro, "as bred", cr.x + 6, cr.y + cr.h - 5, faded, c.r);
        }
        i += 1;
    };
}

fn ledger(c: *const Ctx, r: Rect, k: usize) void {
    var nb: [80]u8 = undefined;
    sheet(c, r, "");
    var y = r.y + 30;
    P.text(c, .xl, G.dna[k].name, r.x + 18, y, inkC);
    P.textR(c, .xl, P.geneText(c, k, c.dna[k], &nb), r.x + r.w - 18, y, tk.mix(geneCol(k), inkC, 0.25));
    y += 18;
    P.text(c, .micro, gene_what[k], r.x + 18, y, sepia);
    y += 10;
    const pr = rect(r.x + 18, y, r.w - 36, 62);
    P.wash(c, pr, alpha(parchment2, 255), 4, 0.2);
    var ys: [48]f32 = undefined;
    switch (k) {
        0, 1 => P.envelope(c, &ys),
        10, 11 => P.filterCurve(c, &ys),
        5 => {
            const hm = P.harmonics(&c.genome, c.fx[S.wave]);
            for (&ys, 0..) |*q, i| q.* = 1 - 0.9 * std.math.sqrt(hm[i * 16 / 48]);
        },
        else => for (&ys, 0..) |*q, i| {
            q.* = 0.5 - 0.38 * @sin(fi(i) / 47 * std.math.tau * (1 + 3 * c.dna[k]));
        },
    }
    inkPlot(c, pr.inset(5), &ys, geneCol(k), true);
    y += 74;
    P.text(c, .micro, "seed  |  partner (gold)  |  branch range  |  now  |  mutation", r.x + 18, y, faded);
    y += 8;
    rail(c, rect(r.x + 22, y, r.w - 44, 9), k);
    y += 30;
    P.text(c, .xs_medium, "moves together with", r.x + 18, y, inkC);
    for (P.topCoupled(c, k)) |j| {
        y += 17;
        const w = c.coupling(k, j);
        P.text(c, .micro, G.dna[j].name, r.x + 26, y, inkC);
        const mid = r.x + r.w * 0.62;
        ink(c, .{ mid - 70, y - 3 }, .{ mid + 70, y - 3 }, 0.8, alpha(inkC, 120), j);
        P.wash(c, rect(if (w > 0) mid else mid + 70 * w, y - 7, @max(4, 70 * @abs(w)), 8), if (w > 0) verdigris else ember, 3, 0.3);
        P.textR(c, .micro, fmt(&nb, "{d:.2}", .{w}), r.x + r.w - 18, y, sepia);
    }
    y += 26;
    P.text(c, .xs_medium, "on each branch  (C ... B)", r.x + 18, y, inkC);
    y += 8;
    for (0..12) |b| {
        const d = c.branchDna(b);
        const bx = r.x + 26 + fi(b) * ((r.w - 52) / 11);
        ink(c, .{ bx, y }, .{ bx, y + 36 }, 0.8, alpha(inkC, 110), b);
        P.blob(c, bx, y + 36 - 36 * d[k], 4, branchHue(b));
    }
    y += 54;
    P.text(c, .xs_medium, "the whole brew", r.x + 18, y, inkC);
    y += 8;
    const half = (r.w - 44) / 2;
    var cyc: [64]f32 = undefined;
    P.cycle(c, c.fx[S.wave], &cyc);
    for (&cyc) |*q| q.* = 0.5 - q.* * 0.42;
    const r1 = rect(r.x + 18, y, half, 54);
    P.wash(c, r1, alpha(parchment2, 255), 4, 0.2);
    inkPlot(c, r1.inset(4), &cyc, ember, false);
    const r2 = rect(r.x + 26 + half, y, half, 54);
    P.wash(c, r2, alpha(parchment2, 255), 4, 0.2);
    const hm = P.harmonics(&c.genome, c.fx[S.wave]);
    for (hm, 0..) |a, i| {
        const bw = (r2.w - 8) / 16;
        const hh = (r2.h - 8) * std.math.sqrt(a);
        P.wash(c, rect(r2.x + 4 + fi(i) * bw, r2.y + r2.h - 4 - hh, bw - 2, hh), tk.mix(ember, gold, fi(i) / 16), 1, 0.2);
    }
    y += 66;
    P.text(c, .micro, "one cycle", r1.x, y, faded);
    P.text(c, .micro, "16 partials", r2.x, y, faded);
    y += 14;
    if (y + 40 < r.y + r.h) {
        P.text(c, .xs_medium, "keys play branches", r.x + 18, y + 4, inkC);
        P.keyMap(c, rect(r.x + 18, y + 12, r.w - 36, 28), 48, 24, &branchHue, if (c.mode == .off) .key else c.mode);
    }
}

// ------------------------------------------------------------------ 2 the ring

fn helix(c: *const Ctx) void {
    const r = c.r;
    var nb: [96]u8 = undefined;
    const pl = &c.v.lab.play;
    title(c, "The ring", "the helix closes around the cauldron; the twelve notes sit on the dial  ·  click a rung or a note");
    const cx = r.x + r.w * 0.47;
    const cy = r.y + 46 + (r.h - 46) / 2;
    const R0 = @min(((r.h - 46) / 2 - 96) / 1.16, r.w * 0.22);
    prim.shape(c.e, rect(cx - R0 * 1.62, cy - R0 * 1.62, R0 * 3.24, R0 * 3.24), parchment, .{ .corner = @splat(.round), .size = @splat(R0 * 1.62), .material = .paper, .mat = 0.8 }, c.r);
    P.inkCircle(c, cx, cy, R0 * 1.6, 1.4, inkC, 1);
    P.inkCircle(c, cx, cy, R0 * 1.55, 0.8, alpha(inkC, 140), 2);
    const gens = [_][]const u8{ "1", "1 x 2", "F3", "F3 + chaos" };
    for (gens, 0..) |g, i| {
        const rr = R0 * (0.5 + 0.08 * fi(i));
        P.inkCircle(c, cx, cy, rr, 0.7, alpha(faded, 120), 30 + i);
        P.text(c, .micro, g, cx + rr + 3, cy - 3 - fi(i) * 2, faded);
    }
    P.orb3d(c, cx, cy, R0 * 0.42, .{ .col = hex("#b5642e"), .level = 0.5, .core = alpha(gold, 140), .shadow = false });
    const h: P.Helix = .{ .axis = .{ .ring = .{ .cx = cx, .cy = cy, .r = R0, .a0 = 0, .a1 = std.math.tau } }, .amp = R0 * 0.16, .turns = 6 + 6 * c.aton, .phase = 0.4, .taper = 0 };
    P.strands(c, h, .{ .col = .{ sepia, verdigris }, .w = 6, .back = 60, .n = 300 }, false);
    for (0..G.n_dna) |k| {
        const s = (fi(k) + 0.5) / 12;
        const a = h.pt(s, 0);
        const b = h.pt(s, 1);
        const col = geneCol(k);
        ink(c, .{ a.x, a.y }, .{ b.x, b.y }, 1.2, inkC, k);
        c.e.segment(a.x, a.y, a.x + (b.x - a.x) * c.dna[k], a.y + (b.y - a.y) * c.dna[k], 5, alpha(col, 220), c.r);
        P.blob(c, a.x, a.y, 6, col);
        const mx = (a.x + b.x) / 2;
        const my = (a.y + b.y) / 2;
        if (sealed(c, k)) {
            P.blob(c, mx, my, 8, seal);
            P.rune(c, mx, my, 6, 1, alpha(hex("#ffd0c0"), 220), k);
        }
        if (pl.gene == k) P.inkCircle(c, mx, my, 20, 2, gold, k + 50);
        P.hot(c, Id.vial0 + @as(u8, @intCast(k)), rect(mx - 14, my - 14, 28, 28));
        const ang = s * std.math.tau;
        const lr = R0 + R0 * 0.16 + 24;
        P.textC(c, .micro, P.short[k], cx + lr * @sin(ang), cy - lr * @cos(ang), inkC);
        P.textC(c, .micro, P.geneText(c, k, c.dna[k], &nb), cx + lr * @sin(ang), cy - lr * @cos(ang) + 12, sepia);
    }
    P.strands(c, h, .{ .col = .{ sepia, verdigris }, .w = 6, .back = 60, .n = 300 }, true);
    const RB = R0 * 1.16 + 62;
    for (0..G.n_branch) |b| {
        const a = fi(b) / 12.0 * std.math.tau;
        const dist = G.branchDist(c.grow, b);
        const bx = cx + RB * @sin(a);
        const by = cy - RB * @cos(a);
        ink(c, .{ cx + (RB - 18) * @sin(a), cy - (RB - 18) * @cos(a) }, .{ cx + (RB - 18 - 34 * dist) * @sin(a), cy - (RB - 18 - 34 * dist) * @cos(a) }, 3, branchHue(b), b);
        P.blob(c, bx, by, 15, alpha(branchHue(b), if (pl.note == b) 255 else 150));
        P.inkCircle(c, bx, by, 15, if (pl.note == b) 2.2 else 1.2, inkC, b + 60);
        P.textC(c, .xs_medium, P.note_names[b], bx, by + 4, inkC);
        P.hot(c, Id.note0 + @as(u8, @intCast(b)), rect(bx - 16, by - 16, 32, 32));
    }
    const L = rect(r.x + 24, r.y + 60, 240, r.h - 80);
    sheet(c, L, fmt(&nb, "Branch {s}", .{P.note_names[pl.note]}));
    var y = L.y + 52;
    var hb: [64]u8 = undefined;
    P.text(c, .micro, P.herbName(&c.dirs, pl.note, &hb), L.x + 16, y, sepia);
    y += 18;
    P.text(c, .micro, fmt(&nb, "grown {d:.0}%  (Grow All x its share)", .{G.branchDist(c.grow, pl.note) * 100}), L.x + 16, y, inkC);
    y += 22;
    const bd = c.branchDna(pl.note);
    for (0..G.n_dna) |k| {
        P.text(c, .micro, G.dna[k].name, L.x + 16, y + 8, inkC);
        const br = rect(L.x + 110, y, L.w - 130, 8);
        ink(c, .{ br.x, br.y + 4 }, .{ br.x + br.w, br.y + 4 }, 0.7, alpha(inkC, 120), k);
        P.wash(c, rect(br.x, br.y, @max(4, br.w * bd[k]), br.h), geneCol(k), 3, 0.3);
        ink(c, .{ br.x + br.w * c.dna[k], br.y - 2 }, .{ br.x + br.w * c.dna[k], br.y + br.h + 2 }, 1.2, inkC, k + 9);
        y += 20;
    }
    y += 10;
    P.text(c, .micro, "bar = this branch, tick = as bred", L.x + 16, y, faded);
    y += 14;
    P.text(c, .micro, fmt(&nb, "Branches: {s}  ·  click a note to hear it", .{core.fx.branch_modes[@intFromEnum(c.mode)]}), L.x + 16, y, faded);
    const R = rect(r.x + r.w - 324, r.y + 60, 300, 380);
    sheet(c, R, "Reading the ring");
    const rows = [_]struct { a: []const u8, b: []const u8, new: bool }{
        .{ .a = "rung fill", .b = "the gene's value (drag)", .new = false },
        .{ .a = "red wax", .b = "a lock (click the rung)", .new = false },
        .{ .a = "turns", .b = "6 + 6 x Heat (Atonality)", .new = true },
        .{ .a = "note dial", .b = "12 branches, ray = growth", .new = false },
        .{ .a = "pencil rings", .b = "ancestors (click: step back)", .new = true },
        .{ .a = "the cauldron", .b = "the sound now, 3D glass", .new = true },
        .{ .a = "turn the ring", .b = "audition C ... B in order", .new = true },
        .{ .a = "graft", .b = "drag a rung from a jar", .new = true },
    };
    for (rows, 0..) |row, i| {
        const yy = R.y + 54 + fi(i) * 34;
        P.text(c, .micro, row.a, R.x + 18, yy, inkC);
        P.text(c, .micro, row.b, R.x + 110, yy, sepia);
        if (row.new) _ = P.newTag(c, R.x + R.w - 50, yy, sepia);
    }
}

// ------------------------------------------------------------------ 3 the rune circle (network)

fn network(c: *const Ctx) void {
    const r = c.r;
    var nb: [96]u8 = undefined;
    const pl = &c.v.lab.play;
    title(c, "The rune circle", "sources feed genes through valves; the sigil inside is how genes move together");
    const lw = r.w * 0.6;
    const cx = r.x + 24 + lw * 0.5;
    const cy = r.y + 46 + (r.h - 46) / 2;
    const R0 = @min((r.h - 46) / 2 - 40, lw * 0.3);
    prim.shape(c.e, rect(cx - R0 - 34, cy - R0 - 34, 2 * R0 + 68, 2 * R0 + 68), parchment, .{ .corner = @splat(.round), .size = @splat(R0 + 34), .material = .paper, .mat = 0.9 }, c.r);
    P.inkCircle(c, cx, cy, R0 + 26, 2, inkC, 1);
    P.inkCircle(c, cx, cy, R0 + 4, 1.4, inkC, 2);
    P.inkCircle(c, cx, cy, R0 * 0.56, 1, alpha(inkC, 160), 3);
    for (0..36) |i| {
        const a = (fi(i) + 0.5) / 36 * std.math.tau;
        P.rune(c, cx + (R0 + 15) * @sin(a), cy - (R0 + 15) * @cos(a), 9, 1.1, alpha(inkC, 210), i * 7 + 3);
    }
    var pos: [G.n_dna][2]f32 = undefined;
    for (0..G.n_dna) |k| {
        const a = fi(k) / 12.0 * std.math.tau;
        pos[k] = .{ cx + R0 * 0.82 * @sin(a), cy - R0 * 0.82 * @cos(a) };
    }
    for (0..G.n_dna) |j| for (j + 1..G.n_dna) |k| {
        const w = c.coupling(j, k);
        if (@abs(w) < 0.2) continue;
        ink(c, pos[j], pos[k], 0.6 + 2.6 * @abs(w), alpha(if (w > 0) sepia else amethyst, @intFromFloat(70 + 170 * @abs(w))), j * 12 + k);
    };
    var sp: [P.n_src][2]f32 = undefined;
    for (0..P.n_src) |s| {
        const left = s < 5;
        const i = if (left) s else s - 5;
        const x = if (left) r.x + 70 else cx + R0 + 72;
        const y = r.y + 92 + fi(i) * ((r.h - 120) / 5);
        sp[s] = .{ x, y + 40 };
    }
    for (0..P.n_src) |s| {
        const on = pl.src == s;
        for (0..G.n_dna) |g| if ((pl.routes[s] >> @intCast(g)) & 1 != 0) {
            const a = sp[s];
            const b = pos[g];
            const elbow = [2]f32{ if (a[0] < cx) a[0] + 44 else a[0] - 44, a[1] };
            const sel = on and pl.route_gene == g;
            const pc = if (sel) ember else if (on) gold else hex("#9a6a3e");
            ink(c, a, elbow, if (on) 3 else 2, pc, s * 31 + g);
            ink(c, elbow, b, if (on) 3 else 2, pc, s * 37 + g);
            const vx = (elbow[0] + b[0]) / 2;
            const vy = (elbow[1] + b[1]) / 2;
            P.blob(c, vx, vy, 7, parchment2);
            P.inkCircle(c, vx, vy, 7, 1.2, inkC, s + g);
            ink(c, .{ vx - 6, vy }, .{ vx + 6, vy }, 1.2, inkC, s * g);
            ink(c, .{ vx, vy - 6 }, .{ vx, vy + 6 }, 1.2, inkC, s * g + 1);
        };
    }
    for (0..P.n_src) |s| {
        const on = pl.src == s;
        const x = sp[s][0];
        const y = sp[s][1] - 40;
        P.vial(c, x, y, 26, 56, .{ .level = 0.35 + 0.06 * fi(s), .col = branchHue(s * 5 % 12), .kind = if (s % 3 == 0) .flame else if (s % 3 == 1) .strain else .crystal, .seed = s * 17 + 5, .selected = on, .gens = 20 });
        P.textC(c, .micro, P.src_names[s], x, y + 70, if (on) hex("#ffd9a0") else hex("#d8c19a"));
        P.hot(c, Id.src0 + @as(u8, @intCast(s)), rect(x - 30, y - 8, 60, 84));
    }
    for (0..G.n_dna) |k| {
        P.blob(c, pos[k][0], pos[k][1], 20, alpha(parchment2, 255));
        prim.arc(c.e, pos[k][0], pos[k][1], 18, 0, std.math.tau * c.dna[k], alpha(geneCol(k), 230), .{ .thickness = 5 }, c.r);
        P.inkCircle(c, pos[k][0], pos[k][1], 20, 1.4, inkC, k + 80);
        P.rune(c, pos[k][0], pos[k][1] - 3, 10, 1.2, inkC, k + 200);
        P.textC(c, .micro, P.short[k], pos[k][0], pos[k][1] + 14, inkC);
        if (sealed(c, k)) P.blob(c, pos[k][0] + 16, pos[k][1] - 16, 6, seal);
    }
    P.orb3d(c, cx, cy, R0 * 0.22, .{ .col = hex("#b5642e"), .level = 0.5, .helix = false, .core = alpha(gold, 140), .shadow = false });
    // ---- right: the route ledger (clear routing, ticked by hand)
    const lw2 = r.w - lw - 70;
    const L = rect(r.x + r.w - 24 - lw2, r.y + 56, lw2, r.h - 76);
    sheet(c, L, "Routes");
    var y = L.y + 46;
    const how = [_][]const u8{ "1  pick a source (a row, or its vial)", "2  tick a gene (a column): a pipe is laid", "3  turn its valve (depth, below)" };
    for (how) |hw| {
        P.text(c, .micro, hw, L.x + 18, y, sepia);
        y += 14;
    }
    y += 10;
    const cell = @min(22, (L.w - 120) / 12);
    const gx0 = L.x + 104;
    for (0..G.n_dna) |k| P.textC(c, .micro, P.short[k], gx0 + fi(k) * cell + cell / 2, y, tk.mix(geneCol(k), inkC, 0.3));
    y += 8;
    for (0..P.n_src) |s| {
        const yy = y + fi(s) * (cell + 3);
        const on = pl.src == s;
        if (on) P.wash(c, rect(L.x + 12, yy - 1, L.w - 24, cell + 2), alpha(gold, 120), 4, 0.3);
        P.text(c, .micro, P.src_names[s], L.x + 18, yy + cell / 2 + 3.5, inkC);
        ink(c, .{ gx0, yy + cell + 1.5 }, .{ gx0 + 12 * cell, yy + cell + 1.5 }, 0.6, alpha(inkC, 100), s + 900);
        for (0..G.n_dna) |g| {
            const cr = rect(gx0 + fi(g) * cell + 1, yy, cell - 2, cell);
            if (s == 0) ink(c, .{ gx0 + fi(g) * cell, yy - 2 }, .{ gx0 + fi(g) * cell, yy + fi(P.n_src) * (cell + 3) }, 0.6, alpha(inkC, 100), g + 950);
            if ((pl.routes[s] >> @intCast(g)) & 1 != 0) {
                P.blob(c, cr.x + cr.w / 2, cr.y + cr.h / 2, cell * 0.32, if (on and pl.route_gene == g) ember else sepia);
            }
            P.hot(c, Id.route0 + @as(u8, @intCast(s * 12 + g)), cr);
        }
    }
    y += fi(P.n_src) * (cell + 3) + 18;
    P.text(c, .xs_medium, fmt(&nb, "{s}  ->  {s}", .{ P.src_names[pl.src], G.dna[pl.route_gene].name }), L.x + 18, y, inkC);
    const live = (pl.routes[pl.src] >> @intCast(pl.route_gene)) & 1 != 0;
    P.textR(c, .micro, if (live) "valve open" else "no pipe yet: tick it", L.x + L.w - 18, y, if (live) verdigris else seal);
    y += 10;
    const pr = rect(L.x + 18, y, L.w * 0.42, @min(150, @max(60, L.y + L.h - y - 70)));
    P.wash(c, pr, alpha(parchment2, 255), 4, 0.2);
    var ys: [48]f32 = undefined;
    for (&ys, 0..) |*q, i| q.* = 0.9 - 0.8 * std.math.pow(f32, fi(i) / 47, 1.7);
    inkPlot(c, pr.inset(6), &ys, ember, true);
    P.text(c, .micro, "source in -> gene out", pr.x + 4, pr.y + pr.h + 12, faded);
    const knobs = [_][]const u8{ "Depth", "Curve", "Smooth", "Range" };
    for (knobs, 0..) |kn, i| {
        const kx = pr.x + pr.w + 40 + fi(i % 2) * 70;
        const ky = pr.y + 22 + fi(i / 2) * 62;
        const val = 0.35 + 0.15 * fi(i);
        P.blob(c, kx, ky, 17, alpha(parchment2, 255));
        prim.arc(c.e, kx, ky, 15, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * val, alpha(ember, 220), .{ .thickness = 4, .round_caps = true }, c.r);
        P.inkCircle(c, kx, ky, 17, 1.1, inkC, i + 400);
        P.textC(c, .micro, kn, kx, ky + 30, inkC);
    }
    const notes = [_][]const u8{ "16 valves, fixed slots: realtime-safe", "each valve is a device param (undo, automation)", "a red seal blocks every valve into its gene" };
    var ny = L.y + L.h - 44;
    for (notes) |n| {
        P.text(c, .micro, n, L.x + 18, ny, faded);
        ny += 13;
    }
}

// ------------------------------------------------------------------ 4 brew & learn

fn brew(c: *const Ctx) void {
    const r = c.r;
    var nb: [96]u8 = undefined;
    const pl = &c.v.lab.play;
    title(c, "Brew & learn", "pour in a sample, grind herbs, steer the brew across the map toward it, bottle what you like");
    const top = r.y + 52;
    const th = r.h * 0.4;
    // ---- the herb shelf: the sample jar + 12 herbs (the branch directions)
    const H = rect(r.x + 24, top, r.w * 0.44, th);
    sheet(c, H, "Ingredients");
    P.vial(c, H.x + 56, H.y + 50, 52, th - 92, .{ .level = 0.8, .col = hex("#c9a04a"), .kind = .strain, .seed = 7, .label = "pluck_take3", .selected = pl.poured });
    button(c, rect(H.x + 16, H.y + H.h - 32, 82, 22), if (pl.poured) "poured in" else "Pour in", pl.poured, gold, Id.sample);
    var wv: [96]f32 = undefined;
    P.sampleWave(42, &wv);
    for (&wv) |*q| q.* = 0.5 - q.* * 0.45;
    inkPlot(c, rect(H.x + 16, H.y + H.h - 56, 82, 18), &wv, gold, false);
    const hx0 = H.x + 116;
    const hw = (H.x + H.w - 14 - hx0) / 6;
    for (0..G.n_branch) |b| {
        const x = hx0 + hw * (fi(b % 6) + 0.5);
        const y = H.y + 38 + fi(b / 6) * (th - 46) / 2;
        const vh = (th - 46) / 2 - 34;
        P.vial(c, x, y, @min(28, hw * 0.4), vh, .{ .level = 0.3 + 0.6 * G.branchDist(c.grow, b), .col = branchHue(b), .kind = if (b % 2 == 0) .strain else .crystal, .seed = b * 9 + 1, .gens = 18 });
        P.textC(c, .micro, P.herbName(&c.dirs, b, &nb), x, y + vh + 14, inkC);
        P.hot(c, Id.herb0 + @as(u8, @intCast(b)), rect(x - hw / 2 + 2, y - 8, hw - 4, vh + 26));
    }
    // ---- mortar, cauldron, buttons
    const M = rect(H.x + H.w + 14, top, r.w * 0.24, th);
    sheet(c, M, "Mortar & cauldron");
    const mx = M.x + 70;
    const my = M.y + th * 0.62;
    P.wash(c, rect(mx - 44, my - 8, 88, 46), hex("#9a8a78"), 22, 0.4);
    P.wash(c, rect(mx - 36, my - 4, 72 * P.grindAmount(pl), 12), alpha(gold, 230), 6, 0.6);
    ink(c, .{ mx - 46, my - 8 }, .{ mx + 46, my - 8 }, 1.6, inkC, 3);
    var prev = [2]f32{ mx - 46, my - 8 };
    for (1..13) |i| {
        const a = std.math.pi - fi(i) / 12 * std.math.pi;
        const q = [2]f32{ mx + 46 * @cos(a), my - 8 + 44 * @sin(a) };
        ink(c, prev, q, 1.6, inkC, i + 20);
        prev = q;
    }
    ink(c, .{ mx + 6, my }, .{ mx + 40, my - 56 }, 6, hex("#7a6a58"), 30);
    ink(c, .{ mx + 6, my }, .{ mx + 40, my - 56 }, 1.4, inkC, 31);
    button(c, rect(mx - 46, my + 48, 92, 22), fmt(&nb, "Grind {d:.0}%", .{P.grindAmount(pl) * 100}), true, gold, Id.grind);
    const now = if (pl.n_path > 0) pl.path[pl.n_path - 1] else P.mapPos(&c.dna);
    const ocx = M.x + M.w - 74;
    const ocy = M.y + th * 0.4;
    for (0..5) |i| P.blob(c, ocx - 30 + fi(i) * 15, ocy + 66, 11 - fi(i % 2) * 3, alpha(if (i % 2 == 0) ember else gold, 210));
    ink(c, .{ ocx - 46, ocy + 30 }, .{ ocx - 58, ocy + 76 }, 2, inkC, 41);
    ink(c, .{ ocx + 46, ocy + 30 }, .{ ocx + 58, ocy + 76 }, 2, inkC, 42);
    ink(c, .{ ocx - 64, ocy + 76 }, .{ ocx + 64, ocy + 76 }, 2, inkC, 43);
    P.orb3d(c, ocx, ocy, 52, .{ .col = brewCol(now), .level = 0.5 + 0.04 * fi(pl.n_path % 6), .core = alpha(gold, 140), .bubbles = 0.5 });
    button(c, rect(ocx - 60, M.y + th - 56, 56, 22), "Stir", pl.poured, ember, Id.stir);
    button(c, rect(ocx + 4, M.y + th - 56, 56, 22), "Bottle", false, verdigris, Id.bottle);
    button(c, rect(ocx - 60, M.y + th - 30, 120, 20), "Empty (back to seed)", false, parchment2, Id.empty);
    // ---- bottles (the family)
    const B = rect(M.x + M.w + 14, top, r.x + r.w - 24 - (M.x + M.w + 14), th);
    sheet(c, B, fmt(&nb, "Bottles  ({d})", .{pl.bottles}));
    const bw = (B.w - 24) / 4;
    for (0..8) |i| {
        const x = B.x + 12 + bw * (fi(i % 4) + 0.5);
        const y = B.y + 40 + fi(i / 4) * (th - 50) / 2;
        const vh = (th - 50) / 2 - 26;
        if (i < pl.bottles) {
            P.vial(c, x, y, @min(30, bw * 0.45), vh, .{ .level = 0.75, .col = brewCol(pl.bottle_at[i]), .kind = .flame, .seed = i * 3 + 2, .sealed = true, .selected = pl.pick == i });
            P.textC(c, .micro, fmt(&nb, "F{d}", .{i + 1}), x, y + vh + 14, inkC);
            P.hot(c, Id.bottle0 + @as(u8, @intCast(i)), rect(x - bw / 2 + 2, y - 8, bw - 4, vh + 24));
        } else {
            P.inkCircle(c, x, y + vh * 0.55, @min(14, bw * 0.25), 0.8, alpha(inkC, 90), i + 70);
        }
    }
    // ---- the map
    const mr = rect(r.x + 24, top + th + 14, r.w - 48, r.y + r.h - top - th - 34);
    var cm = c.*;
    cm.r = mr;
    mapView(&cm, mr);
}

fn brewCol(q: [2]f32) Rgba {
    return tk.mix(tk.mix(indigo, ember, q[0]), verdigris, 1 - q[1]);
}

fn mapView(c: *const Ctx, m: Rect) void {
    var nb: [80]u8 = undefined;
    const pl = &c.v.lab.play;
    sheet(c, m, "The map  (genome space: dark -> bright across, short -> long down)");
    const a = rect(m.x + 50, m.y + 40, m.w - 320, m.h - 58);
    // terrain: regions in wash, contours in pencil
    // regions as overlapping watercolour pools: dark (left), bright and short (top right), long (low)
    const pools = [_]struct { x: f32, y: f32, r: f32, col: Rgba }{
        .{ .x = 0.12, .y = 0.35, .r = 0.16, .col = indigo }, .{ .x = 0.22, .y = 0.62, .r = 0.14, .col = indigo }, .{ .x = 0.08, .y = 0.8, .r = 0.1, .col = indigo },
        .{ .x = 0.72, .y = 0.22, .r = 0.15, .col = gold },   .{ .x = 0.86, .y = 0.3, .r = 0.11, .col = gold },   .{ .x = 0.62, .y = 0.38, .r = 0.1, .col = gold },
        .{ .x = 0.4, .y = 0.86, .r = 0.14, .col = verdigris }, .{ .x = 0.56, .y = 0.78, .r = 0.11, .col = verdigris },
    };
    for (pools) |pp| {
        const q = toS(a, .{ pp.x, pp.y });
        const rr = pp.r * a.w * 0.62;
        P.wash(c, rect(q[0] - rr, q[1] - rr * 0.7, 2 * rr, 1.4 * rr), alpha(pp.col, 80), rr * 0.7, 1);
    }
    P.text(c, .micro, "the dark wood", toS(a, .{ 0.1, 0.32 })[0], toS(a, .{ 0.1, 0.32 })[1], alpha(indigo, 255));
    P.text(c, .micro, "the bright heights", toS(a, .{ 0.68, 0.14 })[0], toS(a, .{ 0.68, 0.14 })[1], sepia);
    P.text(c, .micro, "the long valley", toS(a, .{ 0.38, 0.94 })[0], toS(a, .{ 0.38, 0.94 })[1], tk.mix(verdigris, inkC, 0.4));
    for (0..6) |ci| {
        const lvl = 0.2 + 0.12 * fi(ci);
        var prev: ?[2]f32 = null;
        for (0..80) |i| {
            const t = fi(i) / 79 * std.math.tau;
            const rr = lvl * (1 + 0.18 * @sin(t * 3 + fi(ci)) + 0.1 * @sin(t * 5 + 1.3));
            const q = toS(a, .{ 0.45 + rr * 0.75 * @cos(t), 0.5 + rr * 0.85 * @sin(t) });
            if (prev) |pp| c.e.segment(pp[0], pp[1], q[0], q[1], 0.8, alpha(sepia, 120), c.r);
            prev = q;
        }
    }
    // the dissonant marsh: its size is the Heat (Atonality)
    const marsh = toS(a, .{ 0.88, 0.8 });
    const mr = 30 + 90 * c.aton;
    P.wash(c, rect(marsh[0] - mr, marsh[1] - mr * 0.6, 2 * mr, 1.2 * mr), alpha(amethyst, 90), mr * 0.6, 1);
    var hh: f32 = -mr * 0.8;
    while (hh < mr * 0.8) : (hh += 9) ink(c, .{ marsh[0] + hh, marsh[1] - mr * 0.35 }, .{ marsh[0] + hh + 10, marsh[1] + mr * 0.35 }, 0.8, alpha(amethyst, 200), @intFromFloat(hh + 200));
    P.textC(c, .micro, "the dissonant marsh (grows with Heat)", marsh[0], marsh[1] + mr * 0.6 + 12, inkC);
    P.text(c, .micro, "dark", a.x, a.y - 6, sepia);
    P.textR(c, .micro, "bright", a.x + a.w, a.y - 6, sepia);
    P.text(c, .micro, "short", a.x - 40, a.y + 10, sepia);
    P.text(c, .micro, "long", a.x - 36, a.y + a.h - 4, sepia);
    const cr = [2]f32{ a.x + a.w - 40, a.y + 40 };
    P.inkCircle(c, cr[0], cr[1], 24, 1, inkC, 9);
    for (0..8) |i| {
        const ang = fi(i) / 8 * std.math.tau;
        const l: f32 = if (i % 2 == 0) 30 else 16;
        ink(c, cr, .{ cr[0] + l * @sin(ang), cr[1] - l * @cos(ang) }, 1, inkC, i + 90);
    }
    // landmarks
    const seed_p = toS(a, P.mapPos(&c.base));
    P.blob(c, seed_p[0], seed_p[1], 7, sepia);
    P.inkCircle(c, seed_p[0], seed_p[1], 10, 1.2, inkC, 101);
    P.text(c, .micro, fmt(&nb, "seed {d}", .{c.seed_a}), seed_p[0] + 14, seed_p[1] + 4, inkC);
    const now_p = toS(a, P.mapPos(&c.dna));
    P.dot(c, now_p[0], now_p[1], 3, inkC);
    P.text(c, .micro, "as bred", now_p[0] + 8, now_p[1] - 6, faded);
    if (pl.poured) {
        const t = toS(a, P.target);
        for (0..12) |i| {
            const ang = fi(i) / 12 * std.math.tau;
            ink(c, .{ t[0] + 10 * @sin(ang), t[1] - 10 * @cos(ang) }, .{ t[0] + 20 * @sin(ang), t[1] - 20 * @cos(ang) }, 1.4, gold, i + 120);
        }
        P.blob(c, t[0], t[1], 9, gold);
        P.inkCircle(c, t[0], t[1], 9, 1.4, inkC, 130);
        P.text(c, .micro, "the sample (learned: 91 % match here)", t[0] + 24, t[1] + 4, inkC);
    }
    for (0..pl.bottles) |i| {
        const q = toS(a, pl.bottle_at[i]);
        P.vial(c, q[0], q[1] - 26, 12, 24, .{ .level = 0.8, .col = gold, .kind = .flame, .seed = i, .gens = 10 });
        P.text(c, .micro, fmt(&nb, "F{d}", .{i + 1}), q[0] + 9, q[1] - 6, inkC);
    }
    if (pl.n_path > 1) for (pl.path[0 .. pl.n_path - 1], pl.path[1..pl.n_path], 0..) |p0, p1, i| {
        const s0 = toS(a, p0);
        const s1 = toS(a, p1);
        const n: usize = 8;
        for (0..n) |j| {
            if (j % 2 == 1) continue;
            const t0 = fi(j) / fi(n);
            const t1 = fi(j + 1) / fi(n);
            ink(c, .{ P.lerp(s0[0], s1[0], t0), P.lerp(s0[1], s1[1], t0) }, .{ P.lerp(s0[0], s1[0], t1), P.lerp(s0[1], s1[1], t1) }, 2, ember, i * 10 + j);
        }
        P.dot(c, s1[0], s1[1], 2.5, ember);
    };
    if (pl.n_path > 0) {
        const q = toS(a, pl.path[pl.n_path - 1]);
        P.orb3d(c, q[0], q[1], 13, .{ .col = brewCol(pl.path[pl.n_path - 1]), .level = 0.6, .helix = false, .bubbles = 0.3 });
    }
    const L = rect(m.x + m.w - 260, m.y + 44, 240, m.h - 56);
    const rows = [_][2][]const u8{
        .{ "herb", "a branch direction (C ... B)" },
        .{ "grind", "how far it pushes (25-100 %)" },
        .{ "the map", "two real axes of the genome" },
        .{ "pour in", "learn: the sample's place" },
        .{ "stir", "fit: a step toward the sample" },
        .{ "heat", "Atonality: the marsh grows" },
        .{ "bottle", "store a slot (one undo step)" },
        .{ "a bottle", "a variation to keep or rack" },
    };
    for (rows, 0..) |row, i| {
        const yy = L.y + fi(i) * 19;
        P.text(c, .micro, row[0], L.x, yy, inkC);
        P.text(c, .micro, row[1], L.x + 62, yy, sepia);
    }
    P.text(c, .micro, fmt(&nb, "steps {d}  ·  bottles {d}", .{ if (pl.n_path > 0) pl.n_path - 1 else 0, pl.bottles }), L.x, L.y + fi(rows.len) * 19 + 8, faded);
}
fn toS(ar: Rect, q: [2]f32) [2]f32 {
    return .{ ar.x + q[0] * ar.w, ar.y + q[1] * ar.h };
}

// ------------------------------------------------------------------ 5 the journey

fn journey(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    const pl = &c.v.lab.play;
    title(c, "The journey", "the orb lives on its track; open it to brew; finished orbs float onto MIDI or into the rack");
    const T = rect(r.x + 24, r.y + r.h * 0.44, r.w - 48, r.h * 0.56 - 20);
    sheet(c, T, "");
    const head_w: f32 = 190;
    const names = [_][]const u8{ "Drums", "Specimen", "Bass", "F3 (new track)" };
    const cols = [_]Rgba{ gold, ember, indigo, verdigris };
    const th = (T.h - 40) / 4;
    for (0..17) |b| {
        const bx = T.x + head_w + fi(b) * (T.w - head_w - 16) / 16;
        ink(c, .{ bx, T.y + 14 }, .{ bx, T.y + T.h - 14 }, 0.5, alpha(inkC, 70), b);
        if (b % 4 == 0 and b < 16) P.text(c, .micro, fmt(&nb, "{d}", .{b + 1}), bx + 3, T.y + 24, sepia);
    }
    var spec_clip: Rect = .{};
    var new_clip: Rect = .{};
    for (0..4) |i| {
        const ty = T.y + 30 + fi(i) * th;
        P.wash(c, rect(T.x + 14, ty + 3, head_w - 24, th - 6), alpha(cols[i], 90), 6, 0.3);
        P.inkRect(c, rect(T.x + 14, ty + 3, head_w - 24, th - 6), 1, inkC, i + 500);
        P.text(c, .xs_medium, names[i], T.x + 24, ty + th / 2 + 4, inkC);
        const lx = T.x + head_w;
        const lw = T.w - head_w - 16;
        switch (i) {
            0 => for (0..4) |q| clip(c, rect(lx + fi(q) * lw / 4 + 3, ty + 6, lw / 4 - 6, th - 12), cols[i], false),
            1 => {
                spec_clip = rect(lx + lw * 0.25 + 3, ty + 6, lw * 0.5 - 6, th - 12);
                clip(c, rect(lx + 3, ty + 6, lw * 0.25 - 6, th - 12), cols[i], false);
                clip(c, spec_clip, cols[i], false);
            },
            2 => clip(c, rect(lx + 3, ty + 6, lw - 6, th - 12), cols[i], false),
            else => {
                new_clip = rect(lx + lw * 0.75 + 3, ty + 6, lw * 0.25 - 6, th - 12);
                if (pl.step >= 4) clip(c, new_clip, cols[i], true) else {
                    P.inkRect(c, new_clip, 0.8, alpha(inkC, 90), 600);
                    P.textC(c, .micro, "a bottle lands here", new_clip.x + new_clip.w / 2, new_clip.y + new_clip.h / 2 + 3, faded);
                }
            },
        }
    }
    // the bench above: the workspace with the brew going on
    const W = rect(r.x + r.w * 0.3, r.y + 52, r.w * 0.42, r.h * 0.44 - 74);
    sheet(c, W, "The bench (the Lab, full size)");
    P.orb3d(c, W.x + W.w * 0.24, W.y + W.h * 0.56, @min(W.h * 0.3, 60), .{ .col = hex("#b5642e"), .level = 0.5, .core = alpha(gold, 140), .shadow = false });
    for (0..5) |k| P.vial(c, W.x + W.w * 0.5 + fi(k) * 36, W.y + 44, 22, W.h - 70, .{ .level = 0.2 + 0.7 * c.dna[k * 2], .col = geneCol(k * 2), .kind = caKind(k * 2), .seed = k + 900, .gens = 18 });
    // the specimen's own orb on its track header, breathing
    const so = [2]f32{ T.x + head_w - 40, T.y + 30 + th * 1.5 - 2 };
    P.inkCircle(c, so[0], so[1], th * 0.52, 0.8, alpha(gold, 160), 5);
    P.inkCircle(c, so[0], so[1], th * 0.6, 0.6, alpha(gold, 90), 6);
    P.orb3d(c, so[0], so[1], th * 0.4, .{ .col = hex("#b5642e"), .level = 0.5, .core = alpha(gold, 140), .shadow = true });
    const land1 = [2]f32{ spec_clip.x + 14, spec_clip.y };
    const land2 = [2]f32{ new_clip.x + 14, new_clip.y };
    dashed(c, .{ so[0], so[1] - th * 0.45 }, .{ so[0] - 20, W.y + W.h * 0.5 }, .{ W.x, W.y + W.h * 0.55 }, gold);
    dashed(c, .{ W.x + W.w * 0.5, W.y + W.h }, .{ land1[0] + 60, W.y + W.h + 30 }, .{ land1[0] + 4, land1[1] + 4 }, verdigris);
    dashed(c, .{ W.x + W.w, W.y + W.h * 0.7 }, .{ land2[0] - 60, W.y + W.h + 30 }, .{ land2[0] + 4, land2[1] + 4 }, verdigris);
    if (pl.step >= 3) {
        P.orb3d(c, land1[0] + 4, land1[1] + 18, 14, .{ .col = verdigris, .level = 0.65, .shadow = true });
        P.text(c, .micro, "F3 floated onto this clip: it now plays F3", land1[0] + 26, land1[1] + 22, inkC);
    } else P.orb3d(c, (W.x + W.w + land1[0]) / 2 + 70, W.y + W.h + 34, 17, .{ .col = verdigris, .level = 0.65, .shadow = true });
    if (pl.step >= 4) P.orb3d(c, land2[0] + 4, land2[1] + 18, 14, .{ .col = gold, .level = 0.65, .shadow = true });
    // the steps
    const steps = [_][2][]const u8{
        .{ "It breathes", "the orb shows the sound playing" },
        .{ "Open", "double-click: the Lab on this device" },
        .{ "Brew", "grind, steer, learn, seal genes" },
        .{ "Bottle & float", "a slot; it floats onto the MIDI clip" },
        .{ "Or a new track", "a bottle dropped on an empty lane" },
        .{ "Or the rack", "a free place in the synth rack" },
    };
    const sx = r.x + 24;
    const sw: f32 = r.w * 0.3 - 44;
    for (steps, 0..) |s, i| {
        const y = r.y + 70 + fi(i) * ((r.h * 0.44 - 96) / 6);
        const on = i == pl.step;
        if (on) P.wash(c, rect(sx - 4, y - 14, sw + 8, 32), alpha(gold, 160), 6, 0.3);
        P.text(c, .xs_medium, fmt(&nb, "{d}  {s}", .{ i + 1, s[0] }), sx + 4, y, if (on) inkC else cream);
        P.text(c, .micro, s[1], sx + 18, y + 13, if (on) inkC else tan);
    }
    button(c, rect(r.x + r.w - 24 - 196, r.y + 60, 90, 24), "Back", false, parchment2, Id.prev);
    button(c, rect(r.x + r.w - 24 - 96, r.y + 60, 90, 24), "Next", true, gold, Id.next);
    if (pl.step == 5) P.textR(c, .micro, "-> see 6 Rack", r.x + r.w - 24, r.y + 102, cream);
}

fn dashed(c: *const Ctx, a: [2]f32, q: [2]f32, b: [2]f32, col: Rgba) void {
    var prev = a;
    const n = 36;
    for (1..n + 1) |i| {
        const t = fi(i) / n;
        const u = 1 - t;
        const pnt = [2]f32{ u * u * a[0] + 2 * u * t * q[0] + t * t * b[0], u * u * a[1] + 2 * u * t * q[1] + t * t * b[1] };
        if (i % 2 == 0) ink(c, prev, pnt, 2, col, i);
        prev = pnt;
    }
}

fn clip(c: *const Ctx, r: Rect, col: Rgba, audio: bool) void {
    P.wash(c, r, alpha(col, 140), 5, 0.4);
    P.inkRect(c, r, 1, inkC, @intFromFloat(@abs(r.x + r.y * 3)));
    if (audio) {
        var wv: [96]f32 = undefined;
        P.sampleWave(5, &wv);
        for (&wv) |*q| q.* = 0.5 - q.* * 0.45;
        inkPlot(c, r.inset(4), &wv, col, false);
        return;
    }
    var h = P.hash(@intFromFloat(@abs(r.x * 5 + r.y)));
    var x = r.x + 6;
    while (x < r.x + r.w - 10) : (x += 11) {
        h = P.hash(h);
        const y = r.y + 6 + P.unit(h) * (r.h - 12);
        ink(c, .{ x, y }, .{ x + 7, y }, 2, inkC, h);
    }
}

// ------------------------------------------------------------------ 6 the rack

fn rack(c: *const Ctx) void {
    const r = c.r;
    var nb: [96]u8 = undefined;
    const pl = &c.v.lab.play;
    title(c, "The rack", "finished orbs sit in a synth rack that always keeps places free for your own samples  ·  click a free place");
    const K = rect(r.x + r.w * 0.22, r.y + 60, r.w * 0.56, r.h * 0.56);
    P.wash(c, K, hex("#6b4226"), 14, 0.5);
    P.inkRect(c, K, 2, inkC, 1);
    P.inkRect(c, K.inset(10), 1, alpha(inkC, 160), 2);
    const names = [_][]const u8{ "", "this Specimen", "F3", "F5", "kick.wav", "pad sample", "F1", "F4", "F2" };
    const cols = [_]Rgba{ 0, hex("#b5642e"), verdigris, gold, hex("#a8a8a0"), indigo, ember, amethyst, hex("#6aa84f") };
    var free: usize = 0;
    for (pl.rack) |s| {
        if (s == 0) free += 1;
    }
    for (0..8) |i| {
        const sx = K.x + 20 + (K.w - 40) * (fi(i % 4) + 0.5) / 4;
        const sy = K.y + 24 + (K.h - 56) * (fi(i / 4) + 0.5) / 2;
        const rad = @min((K.w - 40) / 4, (K.h - 56) / 2) * 0.25;
        P.blob(c, sx, sy + rad * 0.45, rad * 1.15, alpha(hex("#2a180c"), 230));
        P.inkCircle(c, sx, sy + rad * 0.45, rad * 1.15, 1.4, inkC, i + 10);
        const slot = pl.rack[i];
        if (slot != 0) {
            const sample = slot == 4 or slot == 5;
            P.orb3d(c, sx, sy, rad, .{ .col = cols[slot], .level = if (sample) 0.7 else 0.55, .helix = !sample, .bubbles = if (sample) 0.1 else 0.4, .shadow = true });
            P.textC(c, .micro, names[slot], sx, sy + rad * 1.75, cream);
            P.textC(c, .micro, fmt(&nb, "plays on {s}1", .{P.note_names[i]}), sx, sy + rad * 1.75 + 13, tan);
        } else {
            var q: f32 = 0;
            while (q < 1) : (q += 1.0 / 16.0) {
                const a0 = q * std.math.tau;
                ink(c, .{ sx + rad * @cos(a0), sy + rad * @sin(a0) }, .{ sx + rad * @cos(a0 + 0.2), sy + rad * @sin(a0 + 0.2) }, 1.2, cream, @intFromFloat(q * 100));
            }
            P.textC(c, .micro, "free", sx, sy + 3, cream);
            P.textC(c, .micro, "drop a sample", sx, sy + rad * 1.75, tan);
        }
        if (pl.rack_sel == i) P.inkCircle(c, sx, sy, rad * 1.45, 2, gold, i + 40);
        P.hot(c, Id.slot0 + @as(u8, @intCast(i)), rect(sx - rad * 1.4, sy - rad * 1.4, rad * 2.8, rad * 2.8 + 26));
    }
    P.textC(c, .micro, fmt(&nb, "{d} places free  ·  a new row appears when only two are left", .{free}), K.x + K.w / 2, K.y + K.h - 10, cream);
    const L = rect(r.x + 24, r.y + 60, r.w * 0.22 - 40, r.h * 0.56);
    sheet(c, L, "Bottles waiting");
    for (0..3) |i| {
        const y = L.y + 60 + fi(i) * (L.h - 80) / 3;
        P.orb3d(c, L.x + 50, y + 20, 22, .{ .col = cols[6 + i], .level = 0.6, .shadow = true });
        const fnum = [_]usize{ 1, 4, 2 };
        P.text(c, .xs_medium, fmt(&nb, "F{d}", .{fnum[i]}), L.x + 86, y + 18, inkC);
        P.text(c, .micro, if (pl.pick % 3 == i) "next into the rack" else "waiting", L.x + 86, y + 32, sepia);
    }
    const R = rect(r.x + r.w * 0.78 + 16, r.y + 60, r.w * 0.22 - 40, r.h * 0.56);
    sheet(c, R, "What it is");
    const lines = [_][]const u8{ "a synth rack of Specimens", "and samples, one per key", "", "an orb keeps its genome:", "double-click it to open it", "on the bench again", "", "free places take any", "sample you drag in", "", "every place is project", "state: undo, save, collab" };
    for (lines, 0..) |ln, i| P.text(c, .micro, ln, R.x + 16, R.y + 48 + fi(i) * 15, inkC);
    const Mc = rect(r.x + 24, K.y + K.h + 16, r.w - 48, r.y + r.h - (K.y + K.h + 16) - 20);
    sheet(c, Mc, "The rack's MIDI clip  (each row is a rack place)");
    const rows: usize = 8;
    const rh = (Mc.h - 44) / fi(rows);
    for (0..rows) |i| {
        const y = Mc.y + 34 + fi(i) * rh;
        const slot = pl.rack[i];
        P.text(c, .micro, if (slot != 0) names[slot] else "(free)", Mc.x + 16, y + rh / 2 + 3.5, if (slot != 0) inkC else faded);
        ink(c, .{ Mc.x + 120, y + rh }, .{ Mc.x + Mc.w - 16, y + rh }, 0.5, alpha(inkC, 70), i + 700);
        if (slot == 0) continue;
        var h = P.hash(i * 31 + 7);
        var x = Mc.x + 124;
        while (x < Mc.x + Mc.w - 30) : (x += 26) {
            h = P.hash(h);
            if (P.unit(h) < 0.45) {
                P.wash(c, rect(x, y + 2, 20, rh - 4), alpha(cols[slot], 200), 3, 0.3);
                P.inkRect(c, rect(x, y + 2, 20, rh - 4), 0.7, inkC, h);
            }
        }
    }
}
