//! Direction B, Greenhouse: the Specimen as a living plant under glass (the Alien Studio's
//! Aero lineage). Bright lagoon glass, gel keys, orbs; genes grow as plants in three beds, the
//! helix is a vine with branch tendrils and fruit, the network is a root system fed by weather,
//! a learned sample is pollinated into a bunch of fruit. See specimen_proto.zig.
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
const hex = P.hex;
const alpha = P.alpha;
const fi = P.fi;
const rect = P.rect;
const fmt = P.fmt;

const ink = hex("#f4fbff");
const dim = hex("#a9d4de");
const deep = hex("#06303b");
const leaf = hex("#7fe08a");
const lime = hex("#c4ff4a");
const sun = hex("#ffd25a");
const sky = hex("#5fd4ff");
const coral = hex("#ff7ac8");
const violet = hex("#b79bff");
const lock_c = hex("#ffffff");

fn bandCol(b: usize) Rgba {
    return switch (b) {
        0 => leaf,
        1 => sun,
        else => sky,
    };
}
fn geneCol(k: usize) Rgba {
    return bandCol(G.dna[k].band);
}
fn branchHue(b: usize) Rgba {
    const hs = [_][]const u8{ "#c4ff4a", "#7fe08a", "#3fe0b0", "#5fd4ff", "#7fa8ff", "#b79bff", "#e08aff", "#ff7ac8", "#ff8f7a", "#ffb35a", "#ffd25a", "#e8f25a" };
    return hex(hs[b % 12]);
}

pub fn screen(c: *const Ctx, k: usize) void {
    // lagoon: deep water below, light above
    P.gradient(c, c.r, hex("#13708a"), hex("#052530"), 24);
    // caustic light bands
    for (0..7) |i| {
        const x = c.r.x + fi(i) * c.r.w / 6 - 80;
        c.e.segment(x, c.r.y, x + 260, c.r.y + c.r.h, 60, alpha(hex("#ffffff"), 6), c.r);
    }
    // bubbles
    var h = P.hash(0xB0B);
    for (0..40) |_| {
        h = P.hash(h);
        const x = c.r.x + P.unit(h) * c.r.w;
        h = P.hash(h);
        const y = c.r.y + P.unit(h) * c.r.h;
        h = P.hash(h);
        const rr = 2 + P.unit(h) * 6;
        prim.shape(c.e, rect(x, y, 2 * rr, 2 * rr), alpha(hex("#ffffff"), 40), .{ .corner = @splat(.round), .size = @splat(rr), .material = .bubble, .mat = 0.8 }, c.r);
    }
    switch (k) {
        0 => genome(c),
        1 => helix(c),
        2 => network(c),
        3 => learn(c),
        else => journey(c),
    }
}

fn glass(c: *const Ctx, r: Rect, rad: f32) void {
    prim.shape(c.e, r, alpha(hex("#000000"), 70), .{ .corner = @splat(.round), .size = @splat(rad), .glow = 10, .material = .shadow }, c.r);
    prim.shape(c.e, r, alpha(hex("#bfefff"), 70), .{ .corner = @splat(.round), .size = @splat(rad), .material = .glass, .mat = 0.9 }, c.r);
}
fn well(c: *const Ctx, r: Rect, rad: f32) void {
    c.e.rect(r, alpha(deep, 200), rad, c.r);
    prim.shape(c.e, r, alpha(hex("#9fe8ff"), 60), .{ .corner = @splat(.round), .size = @splat(rad), .stroke = 1 }, c.r);
}
fn gel(c: *const Ctx, r: Rect, s: []const u8, on: bool, col: Rgba) void {
    prim.shape(c.e, r, if (on) col else alpha(hex("#d8f6ff"), 120), .{ .corner = @splat(.round), .size = @splat(r.h / 2), .material = .gel, .mat = 1 }, c.r);
    P.textC(c, .micro, s, r.x + r.w / 2, r.y + r.h / 2 + 3.5, if (on) deep else hex("#0b3a47"));
}
fn heading(c: *const Ctx, s: []const u8, sub: []const u8) void {
    P.text(c, .xl, s, c.r.x + 24, c.r.y + 36, ink);
    P.text(c, .sm, sub, c.r.x + 26 + c.e.measure(.xl, s) + 12, c.r.y + 35, dim);
}
fn specimenOrb(c: *const Ctx, x: f32, y: f32, rad: f32) void {
    const strata = [_]prim.Stratum{ .{ .color = alpha(leaf, 220), .frac = 0.25 + 0.2 * c.dna[0] }, .{ .color = alpha(sun, 210), .frac = 0.2 + 0.2 * c.dna[7] }, .{ .color = alpha(sky, 210), .frac = 0.2 + 0.2 * c.dna[10] } };
    prim.orb(c.e, x, y, rad, hex("#2aa5a0"), .{ .look = .aero, .level = 0.45 + 0.4 * c.grow, .swell = 0.03, .strata = &strata, .bubbles = 0.4, .core = alpha(lime, 120) }, c.r);
}
/// A small cloche (glass dome) over a locked gene.
fn cloche(c: *const Ctx, x: f32, base_y: f32, w: f32, h: f32) void {
    prim.shape(c.e, rect(x - w / 2, base_y - h, w, h), alpha(lock_c, 50), .{ .corner = .{ .round, .round, .square, .square }, .size = .{ w / 2, w / 2, 0, 0 }, .material = .glass, .mat = 1 }, c.r);
    prim.shape(c.e, rect(x - w / 2, base_y - h, w, h), alpha(lock_c, 170), .{ .corner = .{ .round, .round, .square, .square }, .size = .{ w / 2, w / 2, 0, 0 }, .stroke = 1.2 }, c.r);
    P.dot(c, x, base_y - h - 3, 3, alpha(lock_c, 220));
}

// ------------------------------------------------------------------ 1 genome: three beds

fn genome(c: *const Ctx) void {
    const r = c.r;
    var nb: [64]u8 = undefined;
    heading(c, "Genome garden", fmt(&nb, "Specimen #{d}  ·  three beds, one plant per gene", .{c.seed_a}));
    const top = r.y + 58;
    // left: the specimen + weather (the global genes)
    const L = rect(r.x + 24, top, 300, r.h - 80);
    glass(c, L, 22);
    specimenOrb(c, L.x + L.w / 2, L.y + 120, 92);
    // growth rings: one per branch, its length = growth
    for (0..G.n_branch) |b| {
        const a0 = fi(b) / 12.0 * std.math.tau + 0.04;
        prim.arc(c.e, L.x + L.w / 2, L.y + 120, 108, a0, a0 + (std.math.tau / 12.0 - 0.08) * G.branchDist(c.grow, b), branchHue(b), .{ .thickness = 6, .round_caps = true }, c.r);
    }
    P.textC(c, .sm, fmt(&nb, "#{d}", .{c.seed_a}), L.x + L.w / 2, L.y + 250, ink);
    P.textC(c, .micro, fmt(&nb, "crossed with #{d}  ·  morph {d:.0}%", .{ c.seed_b, c.morph * 100 }), L.x + L.w / 2, L.y + 266, dim);
    const weather = [_]struct { n: []const u8, f: []const u8, v: f32, col: Rgba }{
        .{ .n = "Climate", .f = "Atonality", .v = c.aton, .col = coral },
        .{ .n = "Sunlight", .f = "Grow All", .v = c.grow, .col = sun },
        .{ .n = "Pollen", .f = "Mutate", .v = c.mutate, .col = violet },
        .{ .n = "Graft", .f = "Morph A>B", .v = c.morph, .col = sky },
    };
    var y = L.y + 290;
    for (weather) |w| {
        P.text(c, .xs_medium, w.n, L.x + 18, y + 10, ink);
        P.text(c, .micro, w.f, L.x + 18, y + 23, dim);
        const tr = rect(L.x + 110, y + 4, L.w - 170, 14);
        prim.shape(c.e, tr, alpha(deep, 160), .{ .corner = @splat(.round), .size = @splat(7) }, c.r);
        prim.shape(c.e, rect(tr.x, tr.y, @max(14, tr.w * w.v), tr.h), w.col, .{ .corner = @splat(.round), .size = @splat(7), .material = .gel, .mat = 1 }, c.r);
        P.textR(c, .micro, fmt(&nb, "{d:.0}%", .{w.v * 100}), L.x + L.w - 16, y + 15, ink);
        y += 34;
    }
    y += 6;
    P.text(c, .micro, "SEED TRAY (snapshots)", L.x + 18, y + 8, dim);
    y += 18;
    for (0..6) |i| {
        const used = c.dev.slots[i].used or i < 2;
        const sx = L.x + 34 + fi(i) * 46;
        if (used) prim.orb(c.e, sx, y + 16, 14, branchHue(i * 2), .{ .look = .aero, .level = 0.6 }, c.r) else P.ring(c, sx, y + 16, 14, 1.2, alpha(ink, 90));
    }
    y += 44;
    const acts = [_][]const u8{ "Cross", "Pollinate", "Feed sample", "Harvest" };
    const aw = (L.w - 36 - 3 * 6) / 4;
    for (acts, 0..) |a, i| gel(c, rect(L.x + 18 + fi(i) * (aw + 6), y, aw, 24), a, i == 0, lime);
    P.text(c, .micro, "Cross = Breed  ·  Pollinate = Mutate  ·  Harvest = Render", L.x + 18, y + 42, dim);

    // middle: three beds
    const mx = L.x + L.w + 18;
    const mw = r.x + r.w - 24 - 300 - 18 - mx;
    var by = top;
    const avail = r.h - 80;
    for (0..3) |b| {
        const hh = avail * (if (b == 2) @as(f32, 0.28) else 0.35) - 10;
        bed(c, rect(mx, by, mw, hh), b);
        by += hh + 14;
    }
    // right: the flower (the spectrum as petals) and the gene card
    const R = rect(r.x + r.w - 24 - 300, top, 300, r.h - 80);
    glass(c, R, 22);
    P.text(c, .xs_medium, "Its flower", R.x + 18, R.y + 24, ink);
    P.text(c, .micro, "16 partials as petals (Wave, Tone)", R.x + 18, R.y + 38, dim);
    const fcx = R.x + R.w / 2;
    const fcy = R.y + 150;
    const hm = P.harmonics(&c.genome, c.fx[S.wave]);
    for (hm, 0..) |a, i| {
        const ang = fi(i) / 16.0 * std.math.tau;
        const len = 18 + 88 * std.math.sqrt(a);
        const ex = fcx + len * @sin(ang);
        const ey = fcy - len * @cos(ang);
        c.e.segment(fcx, fcy, ex, ey, 10, alpha(tk.mix(coral, sun, fi(i) / 16), 150), c.r);
        P.dot(c, ex, ey, 5, tk.mix(coral, sun, fi(i) / 16));
    }
    prim.orb(c.e, fcx, fcy, 20, sun, .{ .look = .aero, .level = 0.7 }, c.r);
    var yy = R.y + 280;
    const er = rect(R.x + 16, yy, R.w - 32, 70);
    well(c, er, 12);
    var env: [80]f32 = undefined;
    P.envelope(c, &env);
    prim.plot(c.e, er.inset(8), &env, leaf, .{ .mode = .fill, .fill = 0.25, .width = 2, .glow = 3 }, c.r);
    P.text(c, .micro, "how it lives (amp envelope)", er.x + 10, er.y + 14, dim);
    yy += 84;
    const fr = rect(R.x + 16, yy, R.w - 32, 70);
    well(c, fr, 12);
    var fc: [80]f32 = undefined;
    P.filterCurve(c, &fc);
    prim.plot(c.e, fr.inset(8), &fc, sky, .{ .mode = .fill, .fill = 0.25, .width = 2, .glow = 3 }, c.r);
    P.text(c, .micro, "its shade (filter)", fr.x + 10, fr.y + 14, dim);
    yy += 92;
    P.text(c, .xs_medium, "Picked: FM Index", R.x + 18, yy, ink);
    P.textR(c, .sm, P.geneText(c, 7, c.dna[7], &nb), R.x + R.w - 18, yy, sun);
    yy += 18;
    P.text(c, .micro, "under a cloche: Mutate, branches and", R.x + 18, yy, dim);
    P.text(c, .micro, "crossing leave it as it is (a lock)", R.x + 18, yy + 13, dim);
    yy += 34;
    P.text(c, .micro, "grows with", R.x + 18, yy, dim);
    for (P.topCoupled(c, 7), 0..) |j, i| {
        const w = c.coupling(7, j);
        const gx = R.x + 40 + fi(i) * 86;
        prim.orb(c.e, gx, yy + 28, 12 + 8 * @abs(w), geneCol(j), .{ .look = .aero, .level = c.dna[j] }, c.r);
        P.textC(c, .micro, P.short[j], gx, yy + 56, ink);
        P.textC(c, .micro, fmt(&nb, "{d:.2}", .{w}), gx, yy + 69, if (w > 0) lime else coral);
    }
}

fn bed(c: *const Ctx, r: Rect, b: usize) void {
    var nb: [32]u8 = undefined;
    glass(c, r, 20);
    P.text(c, .xs_medium, G.bands[b], r.x + 18, r.y + 22, ink);
    var n: usize = 0;
    for (G.dna) |gn| {
        if (gn.band == b) n += 1;
    }
    // soil
    const soil = rect(r.x + 14, r.y + r.h - 34, r.w - 28, 22);
    prim.shape(c.e, soil, hex("#3b2a1e"), .{ .corner = @splat(.round), .size = @splat(11), .material = .gradient, .mat = 0.6 }, c.r);
    const pw = (r.w - 28) / fi(n);
    var i: usize = 0;
    for (G.dna, 0..) |gn, k| if (gn.band == b) {
        const px = r.x + 14 + pw * (fi(i) + 0.5);
        const base_y = soil.y + 4;
        const max_h = r.h - 34 - 48;
        const h = 12 + max_h * c.dna[k];
        const col = geneCol(k);
        // branch span: the shadow of how tall the branches make it
        const sp = P.branchSpan(c, k);
        c.e.rect(rect(px - 9, base_y - 12 - max_h * sp[1], 18, max_h * (sp[1] - sp[0]) + 2), alpha(col, 40), 9, c.r);
        // seed height marker
        c.e.rect(rect(px - 16, base_y - 12 - max_h * c.base[k], 32, 1.5), alpha(ink, 140), 0, c.r);
        // stem with a sway
        var prev = [2]f32{ px, base_y };
        for (1..13) |q| {
            const t = fi(q) / 12;
            const pnt = [2]f32{ px + 6 * @sin(t * 3 + fi(k)) * t, base_y - h * t };
            c.e.segment(prev[0], prev[1], pnt[0], pnt[1], 3, hex("#3fae5a"), c.r);
            prev = pnt;
        }
        // leaves
        for (0..3) |q| {
            const t = 0.3 + 0.2 * fi(q);
            const sx = px + 6 * @sin(t * 3 + fi(k)) * t;
            const sy = base_y - h * t;
            const dir: f32 = if (q % 2 == 0) 1 else -1;
            c.e.segment(sx, sy, sx + dir * 14, sy - 8, 5, alpha(leaf, 200), c.r);
        }
        // the bulb: its colour is the band, its size how far the gene was edited
        const e = c.edit(k);
        prim.orb(c.e, prev[0], prev[1], 11 + 6 * @abs(e), col, .{ .look = .aero, .level = c.dna[k], .glow = if (e != 0) 6 else 0 }, c.r);
        // mutation pollen
        const dm = c.dna[k] - c.premut[k];
        if (@abs(dm) > 0.004) for (0..6) |q| {
            const a = fi(q) * 1.1 + fi(k);
            P.dot(c, prev[0] + 20 * @cos(a), prev[1] + 18 * @sin(a), 2, violet);
        };
        if (c.locked(k)) cloche(c, px, base_y, 44, h + 30);
        P.textC(c, .micro, gn.name, px, soil.y + 15, ink);
        P.textC(c, .micro, P.geneText(c, k, c.dna[k], &nb), prev[0], prev[1] - 18, ink);
        i += 1;
    };
}

// ------------------------------------------------------------------ 2 helix: the vine

fn helix(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    heading(c, "The vine", "the helix grows up from its roots; branches are tendrils, their fruit the notes they play");
    const cx = r.x + r.w * 0.42;
    const ground = r.y + r.h - 170;
    const tip = r.y + 80;
    const h: P.Helix = .{ .axis = .{ .vine = .{ .x0 = cx, .y0 = ground, .x1 = cx, .y1 = tip, .sway = 40 } }, .amp = 56, .turns = 2 + 3 * c.aton, .phase = 0.3, .taper = 0.12 };
    // soil and roots (lineage)
    const soil = rect(r.x + 24, ground, r.w - 48, r.y + r.h - ground - 20);
    prim.shape(c.e, soil, hex("#2b1d14"), .{ .corner = @splat(.round), .size = @splat(22), .material = .gradient, .mat = 0.7 }, c.r);
    P.text(c, .micro, "ROOTS = LINEAGE", soil.x + 18, soil.y + 22, hex("#e9c9a0"));
    _ = P.newTag(c, soil.x + 120, soil.y + 22, lime);
    const anc = [_]struct { n: []const u8, x: f32, d: f32 }{ .{ .n = "#1 planted", .x = -330, .d = 1 }, .{ .n = "#2 (partner)", .x = -170, .d = 0.8 }, .{ .n = "F3 learned", .x = 150, .d = 0.75 }, .{ .n = "F3 x #2203", .x = 320, .d = 0.95 } };
    for (anc) |a| {
        const ex = cx + a.x;
        const ey = soil.y + 40 + 70 * a.d;
        P.curve(c, .{ cx, ground + 4 }, .{ cx + a.x * 0.2, ey }, .{ ex, ey }, 4, hex("#a87c55"));
        P.curve(c, .{ ex, ey }, .{ ex + 20, ey + 20 }, .{ ex + 40, ey + 16 }, 2, hex("#a87c55"));
        prim.orb(c.e, ex, ey, 11, hex("#d9a56a"), .{ .look = .aero, .level = 0.5 }, c.r);
        P.textC(c, .micro, a.n, ex, ey + 26, hex("#f1dcc0"));
    }
    // back strands, rungs, tendrils, front strands
    P.strands(c, h, .{ .col = .{ hex("#46c25c"), hex("#9be86a") }, .w = 7, .back = 120 }, false);
    for (0..G.n_dna) |k| {
        const s = P.rungS(k, G.n_dna);
        const a = h.pt(s, 0);
        const b = h.pt(s, 1);
        const col = geneCol(k);
        c.e.segment(a.x, a.y, b.x, b.y, 3, alpha(col, 120), c.r);
        // a leaf on strand A: its size = the gene
        const lw = 8 + 22 * c.dna[k];
        const dir: f32 = if (a.x < b.x) -1 else 1;
        prim.shape(c.e, rect(if (dir < 0) a.x - lw else a.x, a.y - lw * 0.3, lw, lw * 0.6), alpha(col, 230), .{ .corner = .{ .round, .square, .round, .square }, .size = @splat(lw * 0.3), .material = .gel, .mat = 0.8 }, c.r);
        if (c.locked(k)) cloche(c, (a.x + b.x) / 2, @max(a.y, b.y) + 12, 40, @abs(a.y - b.y) + 34);
        const dm = c.dna[k] - c.premut[k];
        if (@abs(dm) > 0.004) for (0..5) |q| {
            const ang = fi(q) * 1.3 + fi(k);
            P.dot(c, b.x + 14 * @cos(ang), b.y + 14 * @sin(ang), 2.2, violet);
        };
        const lx = if (dir < 0) @min(a.x, b.x) - lw - 64 else @max(a.x, b.x) + lw + 10;
        P.text(c, .micro, G.dna[k].name, lx, (a.y + b.y) / 2, col);
        P.text(c, .micro, P.geneText(c, k, c.dna[k], &nb), lx, (a.y + b.y) / 2 + 12, ink);
    }
    // tendrils: the 12 branches, sprouting where they attach and ending in fruit (the note)
    for (0..G.n_branch) |b| {
        const j = b / 2;
        const s = 0.1 + 0.15 * fi(j) + (if (b % 2 == 0) @as(f32, 0) else 0.07);
        const at = h.axis.at(s);
        const side: f32 = if (b % 2 == 0) 1 else -1;
        const dist = G.branchDist(c.grow, b);
        const len = 170 + 200 * dist;
        const ex = at.x + side * len;
        const ey = at.y - 46;
        P.curve(c, .{ at.x, at.y }, .{ at.x + side * len * 0.4, at.y + 50 }, .{ ex, ey }, 2.5, alpha(branchHue(b), 200));
        // a leaf where the fruit hangs
        c.e.segment(ex, ey, ex + side * 16, ey - 10, 5, alpha(leaf, 200), c.r);
        prim.orb(c.e, ex, ey + 18, 10 + 10 * dist, branchHue(b), .{ .look = .aero, .level = 0.3 + 0.6 * dist, .glow = 4 }, c.r);
        P.textC(c, .micro, P.note_names[b], ex, ey + 46 + 10 * dist, ink);
    }
    P.strands(c, h, .{ .col = .{ hex("#46c25c"), hex("#9be86a") }, .w = 7, .back = 120, .glow = true }, true);
    // the bud at the top: the specimen itself
    specimenOrb(c, cx + 40 * @sin(1.6 * std.math.pi + 0.4), tip - 6, 30);
    // right: legend + what you can do on the vine
    const R = rect(r.x + r.w - 330, r.y + 70, 306, 330);
    glass(c, R, 20);
    P.text(c, .xs_medium, "On the vine", R.x + 18, R.y + 24, ink);
    const rows = [_]struct { a: []const u8, b: []const u8, new: bool }{
        .{ .a = "leaf size", .b = "the gene's value (drag it)", .new = false },
        .{ .a = "cloche", .b = "a gene lock (tap the leaf)", .new = false },
        .{ .a = "violet pollen", .b = "what Mutate moved", .new = false },
        .{ .a = "twist", .b = "Atonality (2 + 3 x a turns)", .new = true },
        .{ .a = "tendril length", .b = "the branch's growth", .new = false },
        .{ .a = "fruit", .b = "a note; tap to hear it", .new = false },
        .{ .a = "graft", .b = "drag a leaf from the partner", .new = true },
        .{ .a = "roots", .b = "ancestors; tap to go back", .new = true },
        .{ .a = "prune", .b = "cut a tendril: branch off", .new = true },
    };
    for (rows, 0..) |row, i| {
        const yy = R.y + 50 + fi(i) * 28;
        P.text(c, .micro, row.a, R.x + 18, yy, ink);
        P.text(c, .micro, row.b, R.x + 120, yy, dim);
        if (row.new) _ = P.newTag(c, R.x + R.w - 42, yy, lime);
    }
    var tb: [64]u8 = undefined;
    P.text(c, .micro, fmt(&tb, "{d:.1} turns  ·  Atonality {d:.0}%  ·  Branches: {s}", .{ h.turns, c.aton * 100, core.fx.branch_modes[@intFromEnum(c.mode)] }), R.x + 18, R.y + R.h - 16, dim);
}

// ------------------------------------------------------------------ 3 network: roots and weather

fn network(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    heading(c, "Root network", "weather feeds the roots, roots feed the genes, genes grow the sound (routes v2)");
    _ = P.newTag(c, r.x + r.w - 70, r.y + 34, lime);
    // weather row (sources)
    const srcs = [_]struct { n: []const u8, f: []const u8, col: Rgba, real: bool }{
        .{ .n = "Sun 1", .f = "Star 1", .col = sun, .real = true },
        .{ .n = "Sun 2", .f = "Star 2", .col = sky, .real = true },
        .{ .n = "Rain", .f = "Velocity", .col = hex("#7fc8ff"), .real = false },
        .{ .n = "Wind", .f = "Pressure", .col = hex("#d6f6ff"), .real = false },
        .{ .n = "Season", .f = "Key", .col = coral, .real = false },
        .{ .n = "Echo", .f = "Env follower", .col = violet, .real = false },
        .{ .n = "Memory", .f = "Learned contour", .col = lime, .real = false },
    };
    const sy = r.y + 120;
    var sx: [srcs.len]f32 = undefined;
    for (srcs, 0..) |s, i| {
        sx[i] = r.x + 120 + fi(i) * (r.w - 560) / fi(srcs.len - 1);
        prim.orb(c.e, sx[i], sy, 22, s.col, .{ .look = .aero, .level = 0.7, .glow = if (s.real) 8 else 3 }, c.r);
        P.textC(c, .xs_medium, s.n, sx[i], sy + 40, ink);
        P.textC(c, .micro, s.f, sx[i], sy + 54, dim);
    }
    // the genes in three clusters (beds)
    var pos: [G.n_dna][2]f32 = undefined;
    const gy = r.y + r.h * 0.62;
    const span = r.w - 560;
    var cnt = [_]usize{ 0, 0, 0 };
    for (G.dna, 0..) |gn, k| {
        const b = gn.band;
        const n: f32 = if (b == 2) 2 else 5;
        const cx = r.x + 120 + span * (fi(b) / 3 + 1.0 / 6.0);
        const t = (fi(cnt[b]) - (n - 1) / 2);
        const step = @min(78, span / 3 / n);
        pos[k] = .{ cx + t * step, gy + 34 * @cos(t * 1.3) };
        cnt[b] += 1;
    }
    // soil line
    const soil_y = gy - 70;
    c.e.rect(rect(r.x + 24, soil_y, r.w - 380, 2), alpha(hex("#e9c9a0"), 120), 1, c.r);
    P.text(c, .micro, "soil", r.x + 30, soil_y - 6, hex("#e9c9a0"));
    // coupling: roots between genes (real)
    for (0..G.n_dna) |j| for (j + 1..G.n_dna) |k| {
        const w = c.coupling(j, k);
        if (@abs(w) < 0.22) continue;
        const mid = [2]f32{ (pos[j][0] + pos[k][0]) / 2, @max(pos[j][1], pos[k][1]) + 70 + 160 * @abs(w) };
        P.curve(c, pos[j], mid, pos[k], 1 + 4 * @abs(w), alpha(if (w > 0) hex("#d9a56a") else coral, @intFromFloat(60 + 160 * @abs(w))));
    };
    // routes from weather (real stars + example v2 routes)
    const routes = [_]struct { s: usize, g: usize, d: f32 }{ .{ .s = 0, .g = 10, .d = 0.8 }, .{ .s = 1, .g = 7, .d = 0.7 }, .{ .s = 2, .g = 7, .d = 0.6 }, .{ .s = 2, .g = 0, .d = -0.4 }, .{ .s = 3, .g = 11, .d = 0.5 }, .{ .s = 4, .g = 5, .d = 0.35 }, .{ .s = 5, .g = 8, .d = 0.45 }, .{ .s = 6, .g = 1, .d = 0.7 }, .{ .s = 6, .g = 10, .d = 0.5 } };
    for (routes) |rt| {
        const a = [2]f32{ sx[rt.s], sy + 22 };
        const b = pos[rt.g];
        const col = srcs[rt.s].col;
        P.curve(c, a, .{ (a[0] + b[0]) / 2, soil_y }, b, 1.5 + 3 * @abs(rt.d), alpha(col, if (srcs[rt.s].real) 230 else 140));
        // a nutrient drop along the route
        const t: f32 = 0.55;
        const q = [2]f32{ (a[0] + b[0]) / 2, soil_y };
        const u = 1 - t;
        P.dot(c, u * u * a[0] + 2 * u * t * q[0] + t * t * b[0], u * u * a[1] + 2 * u * t * q[1] + t * t * b[1], 4, col);
    }
    for (0..G.n_dna) |k| {
        prim.orb(c.e, pos[k][0], pos[k][1], 20, geneCol(k), .{ .look = .aero, .level = c.dna[k], .glow = 4 }, c.r);
        if (c.locked(k)) {
            P.ring(c, pos[k][0], pos[k][1], 25, 2, alpha(lock_c, 220));
            P.dot(c, pos[k][0], pos[k][1] - 26, 3, lock_c);
        }
        P.textC(c, .micro, G.dna[k].name, pos[k][0], pos[k][1] + 36, ink);
    }
    for (0..3) |b| {
        const cx = r.x + 120 + span * (fi(b) / 3 + 1.0 / 6.0);
        P.textC(c, .xs_medium, G.bands[b], cx, gy - 44, bandCol(b));
    }
    // right: a route opened, and the rules
    const R = rect(r.x + r.w - 330, r.y + 70, 306, r.h - 90);
    glass(c, R, 20);
    P.text(c, .xs_medium, "Rain  ->  FM Index", R.x + 18, R.y + 26, ink);
    P.text(c, .micro, "Velocity drives FM Index, per note", R.x + 18, R.y + 42, dim);
    const pr = rect(R.x + 16, R.y + 54, R.w - 32, 110);
    well(c, pr, 12);
    var ys: [64]f32 = undefined;
    for (&ys, 0..) |*q, i| q.* = 0.9 - 0.8 * std.math.pow(f32, fi(i) / 63, 1.6);
    prim.plot(c.e, pr.inset(10), &ys, hex("#7fc8ff"), .{ .mode = .fill, .fill = 0.25, .width = 2.5, .glow = 4 }, c.r);
    const knobs = [_][]const u8{ "Depth", "Curve", "Smooth", "Range" };
    for (knobs, 0..) |kn, i| {
        const kx = R.x + 46 + fi(i) * 70;
        const ky = R.y + 206;
        prim.orb(c.e, kx, ky, 20, hex("#d6f6ff"), .{ .look = .aero, .level = 0.3 + 0.15 * fi(i) }, c.r);
        prim.arc(c.e, kx, ky, 26, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * (0.3 + 0.15 * fi(i)), hex("#7fc8ff"), .{ .thickness = 3, .round_caps = true }, c.r);
        P.textC(c, .micro, kn, kx, ky + 42, ink);
    }
    var yy = R.y + 270;
    const notes = [_][]const u8{
        "weather = mod sources; a root = a route",
        "brown roots between genes = coupling",
        "  (the real 12 branch directions)",
        "16 routes, fixed slots: realtime-safe",
        "every route is a device param",
        "a cloche (lock) blocks routes too",
        "grow a new root: drag sun -> gene",
        "Sun 1/2 are today's stars, now",
        "  free to feed any gene",
    };
    for (notes) |n| {
        P.text(c, .micro, n, R.x + 18, yy, if (n[0] == ' ') dim else ink);
        yy += 16;
    }
    yy += 12;
    P.text(c, .micro, fmt(&nb, "Atonality {d:.0}% bends pitch-like routes", .{c.aton * 100}), R.x + 18, yy, coral);
}

// ------------------------------------------------------------------ 4 learn: pollinate a bunch

fn learn(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    heading(c, "Feed it a sample", "the Specimen tastes a sound, grows the closest plant, then fruits variations");
    _ = P.newTag(c, r.x + r.w - 70, r.y + 34, lime);
    // left: capture
    const L = rect(r.x + 24, r.y + 70, 330, r.h - 90);
    glass(c, L, 20);
    P.text(c, .xs_medium, "1  Taste", L.x + 18, L.y + 26, ink);
    const wr = rect(L.x + 16, L.y + 40, L.w - 32, 120);
    well(c, wr, 14);
    var wv: [256]f32 = undefined;
    P.sampleWave(42, &wv);
    var ys: [256]f32 = undefined;
    for (&ys, wv) |*y, w| y.* = 0.5 - w * 0.45;
    prim.plot(c.e, wr.inset(6), &ys, lime, .{ .width = 1.2, .glow = 3 }, c.r);
    P.text(c, .micro, "pluck_take3.wav  ·  drop, record, or a clip", L.x + 18, wr.y + wr.h + 18, dim);
    gel(c, rect(L.x + 16, wr.y + wr.h + 30, 92, 26), "Drop", true, lime);
    gel(c, rect(L.x + 114, wr.y + wr.h + 30, 92, 26), "Record", false, coral);
    gel(c, rect(L.x + 212, wr.y + wr.h + 30, 102, 26), "From clip", false, sky);
    P.text(c, .xs_medium, "2  It listens", L.x + 18, wr.y + wr.h + 90, ink);
    const reads = [_][2][]const u8{ .{ "pitch", "A3 220 Hz" }, .{ "bite (attack)", "6 ms" }, .{ "life (decay)", "410 ms" }, .{ "shine", "1.9 kHz" }, .{ "breath (noise)", "18 %" } };
    for (reads, 0..) |rd, i| {
        const yy = wr.y + wr.h + 112 + fi(i) * 20;
        P.text(c, .micro, rd[0], L.x + 18, yy, dim);
        P.textR(c, .micro, rd[1], L.x + L.w - 18, yy, ink);
    }
    var yy = wr.y + wr.h + 222;
    P.text(c, .xs_medium, "3  It grows the closest plant", L.x + 18, yy, ink);
    yy += 12;
    const gr = rect(L.x + 16, yy, L.w - 32, 120);
    well(c, gr, 14);
    for (0..G.n_dna) |k| {
        const bw = (gr.w - 20) / 12;
        const hh = (gr.h - 30) * c.dna[k];
        const bx = gr.x + 10 + fi(k) * bw;
        prim.shape(c.e, rect(bx + 2, gr.y + gr.h - 12 - hh, bw - 4, hh), geneCol(k), .{ .corner = @splat(.round), .size = @splat(4), .material = .gel, .mat = 0.8 }, c.r);
    }
    P.text(c, .micro, "match 91 %", gr.x + 10, gr.y + 16, ink);
    // centre: the bunch (family) radiating from the seed pod
    const cx = r.x + r.w * 0.47;
    const cy = r.y + r.h * 0.52;
    const R0 = @min(r.h * 0.33, 300);
    P.text(c, .xs_medium, "4  It fruits a family", cx - 80, r.y + 76, ink);
    for (0..8) |i| {
        const a = fi(i) / 8.0 * std.math.tau - std.math.pi / 2.0;
        const d = P.familyDna(c, i);
        const dist = P.distance(&d, &c.dna);
        const rr = R0 * (0.6 + 1.2 * dist);
        const fx_ = cx + rr * @cos(a);
        const fy = cy + rr * @sin(a);
        P.curve(c, .{ cx, cy }, .{ cx + rr * 0.5 * @cos(a + 0.3), cy + rr * 0.5 * @sin(a + 0.3) }, .{ fx_, fy }, 3, alpha(hex("#46c25c"), 200));
        const pick = i == 2;
        const strata = [_]prim.Stratum{ .{ .color = alpha(leaf, 220), .frac = 0.15 + 0.3 * d[0] }, .{ .color = alpha(sun, 210), .frac = 0.15 + 0.3 * d[7] }, .{ .color = alpha(sky, 210), .frac = 0.1 + 0.3 * d[10] } };
        if (pick) P.ring(c, fx_, fy, 44, 3, lime);
        _ = strata;
        prim.orb(c.e, fx_, fy, 34, branchHue(i * 5 % 12), .{ .look = .aero, .level = 0.35 + 0.55 * d[1], .core = alpha(geneCol(7), @intFromFloat(60 + 160 * d[7])), .glow = if (pick) 10 else 3 }, c.r);
        if (pick) for (0..4) |q| {
            const a2 = a - 0.9 + fi(q) * 0.6;
            const gx = fx_ + 78 * @cos(a2);
            const gy = fy + 78 * @sin(a2);
            c.e.segment(fx_ + 34 * @cos(a2), fy + 34 * @sin(a2), gx, gy, 2, alpha(hex("#46c25c"), 200), c.r);
            prim.orb(c.e, gx, gy, 13, branchHue((i * 5 + q + 1) % 12), .{ .look = .aero, .level = 0.6 }, c.r);
            P.textC(c, .micro, fmt(&nb, "F3.{d}", .{q + 1}), gx, gy + 26, ink);
        };
        P.textC(c, .xs_medium, fmt(&nb, "F{d}", .{i + 1}), fx_, fy + 52, ink);
        P.textC(c, .micro, fmt(&nb, "{d:.0}% like it", .{std.math.clamp(100 - dist * 160, 0, 100)}), fx_, fy + 65, dim);
    }
    prim.orb(c.e, cx, cy, 54, hex("#3fae5a"), .{ .look = .aero, .level = 0.65, .bubbles = 0.6, .glow = 8, .core = alpha(lime, 160) }, c.r);
    P.textC(c, .micro, "the sample's plant", cx, cy + 74, ink);
    P.textC(c, .micro, "drag outward: wilder  ·  drag in: closer", cx, r.y + r.h - 30, dim);
    // right: compare & keep
    const R = rect(r.x + r.w - 354, r.y + 70, 330, r.h - 90);
    glass(c, R, 20);
    P.text(c, .xs_medium, "5  Compare and keep", R.x + 18, R.y + 26, ink);
    // a balance: sample vs F3
    const bx = R.x + R.w / 2;
    const by = R.y + 120;
    c.e.segment(bx, by + 50, bx, by - 6, 3, hex("#d6f6ff"), c.r);
    c.e.segment(bx - 110, by + 6, bx + 110, by - 10, 3, hex("#d6f6ff"), c.r);
    prim.orb(c.e, bx - 110, by + 34, 26, hex("#3fae5a"), .{ .look = .aero, .level = 0.65 }, c.r);
    prim.orb(c.e, bx + 110, by + 18, 26, branchHue(6), .{ .look = .aero, .level = 0.55 }, c.r);
    P.textC(c, .micro, "sample", bx - 110, by + 76, ink);
    P.textC(c, .micro, "F3", bx + 110, by + 60, ink);
    gel(c, rect(R.x + 18, by + 92, (R.w - 42) / 2, 26), "Hear A", true, lime);
    gel(c, rect(R.x + 24 + (R.w - 42) / 2, by + 92, (R.w - 42) / 2, 26), "Hear B", false, sky);
    // customise F3: gene leaves with cloches
    var gy = by + 140;
    P.text(c, .xs_medium, "Shape F3 before you keep it", R.x + 18, gy, ink);
    gy += 10;
    const f3 = P.familyDna(c, 2);
    for (0..G.n_dna) |k| {
        const yy2 = gy + 8 + fi(k) * 19;
        P.text(c, .micro, G.dna[k].name, R.x + 18, yy2 + 9, ink);
        const tr = rect(R.x + 112, yy2 + 2, R.w - 160, 10);
        prim.shape(c.e, tr, alpha(deep, 160), .{ .corner = @splat(.round), .size = @splat(5) }, c.r);
        prim.shape(c.e, rect(tr.x, tr.y, @max(10, tr.w * f3[k]), tr.h), geneCol(k), .{ .corner = @splat(.round), .size = @splat(5), .material = .gel, .mat = 1 }, c.r);
        if (c.locked(k)) P.ring(c, R.x + R.w - 28, yy2 + 7, 6, 1.5, lock_c) else P.ring(c, R.x + R.w - 28, yy2 + 7, 6, 1, alpha(ink, 70));
    }
    gy += 8 + 12 * 19 + 14;
    const keeps = [_][]const u8{ "Into the seed tray (slot)", "Plant on a new track", "Replace this Specimen" };
    for (keeps, 0..) |kp, i| gel(c, rect(R.x + 18, gy + fi(i) * 32, R.w - 36, 26), kp, i == 0, lime);
}

// ------------------------------------------------------------------ 5 orb journey

fn journey(c: *const Ctx) void {
    const r = c.r;
    heading(c, "From the timeline into the greenhouse", "one journey: the orb floats on its track, opens into the greenhouse, fruit drops back");
    // timeline (glass lanes)
    const ar = rect(r.x + 24, r.y + r.h - 290, r.w - 48, 270);
    glass(c, ar, 22);
    const head_w: f32 = 190;
    const tracks = [_]struct { n: []const u8, col: Rgba }{ .{ .n = "Beat", .col = sun }, .{ .n = "Specimen", .col = lime }, .{ .n = "Bass", .col = sky }, .{ .n = "Harvest", .col = coral } };
    const th = (ar.h - 24) / 4;
    for (tracks, 0..) |t, i| {
        const ty = ar.y + 12 + fi(i) * th;
        prim.shape(c.e, rect(ar.x + 12, ty + 3, head_w - 20, th - 6), alpha(hex("#ffffff"), 50), .{ .corner = @splat(.round), .size = @splat((th - 6) / 2), .material = .gel, .mat = 0.6 }, c.r);
        P.text(c, .xs_medium, t.n, ar.x + 30, ty + th / 2 + 4, deep);
        const lx = ar.x + head_w;
        const lw = ar.w - head_w - 14;
        switch (i) {
            0 => for (0..4) |q| clip(c, rect(lx + fi(q) * lw / 4 + 3, ty + 4, lw / 4 - 6, th - 8), t.col),
            1 => {
                clip(c, rect(lx + 3, ty + 4, lw * 0.62 - 6, th - 8), t.col);
                // the orb floats above its own lane, bubbles rising
                const ox = lx + lw * 0.78;
                const oy = ty + th / 2 - 4;
                for (0..6) |q| {
                    const bx = ox - 20 + fi(q) * 9;
                    const by = oy - 40 - fi(q % 3) * 22;
                    prim.shape(c.e, rect(bx, by, 7, 7), alpha(hex("#ffffff"), 90), .{ .corner = @splat(.round), .size = @splat(3.5), .material = .bubble, .mat = 1 }, c.r);
                }
                floatingOrb(c, ox, oy, th * 0.62);
            },
            2 => clip(c, rect(lx + 3, ty + 4, lw - 6, th - 8), t.col),
            else => {
                clip(c, rect(lx + lw * 0.62 + 3, ty + 4, lw * 0.2 - 6, th - 8), t.col);
                prim.orb(c.e, lx + lw * 0.62 + 14, ty + 12, 9, coral, .{ .look = .aero, .level = 0.6 }, c.r);
            },
        }
    }
    // the greenhouse dome (the workspace), above
    const dw = r.w * 0.44;
    const dome = rect(r.x + r.w * 0.5 - dw / 2, r.y + 70, dw, r.h - 290 - 70 - 40);
    prim.shape(c.e, dome, alpha(hex("#bfefff"), 60), .{ .corner = .{ .round, .round, .square, .square }, .size = .{ dw / 2.6, dw / 2.6, 0, 0 }, .material = .glass, .mat = 1, .glow = 12 }, c.r);
    prim.shape(c.e, dome, alpha(hex("#ffffff"), 140), .{ .corner = .{ .round, .round, .square, .square }, .size = .{ dw / 2.6, dw / 2.6, 0, 0 }, .stroke = 1.5 }, c.r);
    // inside: the vine, small
    const vh: P.Helix = .{ .axis = .{ .vine = .{ .x0 = dome.x + dome.w / 2, .y0 = dome.y + dome.h - 20, .x1 = dome.x + dome.w / 2, .y1 = dome.y + 70, .sway = 18 } }, .amp = 30, .turns = 2 + 3 * c.aton, .phase = 0.3 };
    P.strands(c, vh, .{ .col = .{ hex("#46c25c"), hex("#9be86a") }, .w = 4, .back = 120, .n = 120 }, false);
    P.strands(c, vh, .{ .col = .{ hex("#46c25c"), hex("#9be86a") }, .w = 4, .back = 120, .n = 120 }, true);
    for (0..6) |b| {
        const s = 0.2 + 0.12 * fi(b);
        const at = vh.axis.at(s);
        const side: f32 = if (b % 2 == 0) 1 else -1;
        const ex = at.x + side * (60 + 70 * G.branchDist(c.grow, b * 2));
        P.curve(c, .{ at.x, at.y }, .{ at.x + side * 30, at.y + 30 }, .{ ex, at.y - 20 }, 2, branchHue(b * 2));
        prim.orb(c.e, ex, at.y - 6, 9, branchHue(b * 2), .{ .look = .aero, .level = 0.6 }, c.r);
    }
    P.textC(c, .xs_medium, "the greenhouse (the Lab, full size)", dome.x + dome.w / 2, dome.y + dome.h + 18, ink);
    // the path: orb -> dome -> fruit back down
    const ox = ar.x + head_w + (ar.w - head_w - 14) * 0.78;
    const oy = ar.y + 12 + th * 1.5;
    dashed(c, .{ ox + 20, oy - 40 }, .{ ox + 90, dome.y + dome.h * 0.5 }, .{ dome.x + dome.w - 20, dome.y + dome.h * 0.45 }, lime);
    dashed(c, .{ dome.x + 40, dome.y + dome.h * 0.7 }, .{ dome.x - 40, ar.y - 40 }, .{ ar.x + head_w + (ar.w - head_w - 14) * 0.66, ar.y + 12 + th * 3 }, coral);
    // steps along the path, each a real function
    const steps = [_]struct { t: []const u8, f: []const u8, x: f32, y: f32, col: Rgba }{
        .{ .t = "1  It floats and breathes", .f = "playing: size = level, twist = Atonality", .x = r.x + r.w * 0.5 + 40, .y = r.y + r.h - 340, .col = lime },
        .{ .t = "2  Tap: it opens", .f = "the Lab opens on this device", .x = r.x + r.w - 380, .y = r.y + 150, .col = lime },
        .{ .t = "3  Tend it", .f = "Grow All, Breed, Learn, locks", .x = r.x + r.w - 380, .y = r.y + 230, .col = ink },
        .{ .t = "4  Pick a fruit", .f = "a snapshot slot (one undo step)", .x = r.x + 40, .y = r.y + 150, .col = coral },
        .{ .t = "5  It drops onto a lane", .f = "a clip recalling the slot, or audio", .x = r.x + 40, .y = r.y + 230, .col = coral },
    };
    for (steps) |s| {
        const sr = rect(s.x, s.y - 18, 340, 50);
        glass(c, sr, 16);
        P.text(c, .xs_medium, s.t, sr.x + 16, sr.y + 21, ink);
        P.text(c, .micro, s.f, sr.x + 16, sr.y + 38, s.col);
    }
}

fn dashed(c: *const Ctx, a: [2]f32, q: [2]f32, b: [2]f32, col: Rgba) void {
    var prev = a;
    const n = 40;
    for (1..n + 1) |i| {
        const t = fi(i) / n;
        const u = 1 - t;
        const pnt = [2]f32{ u * u * a[0] + 2 * u * t * q[0] + t * t * b[0], u * u * a[1] + 2 * u * t * q[1] + t * t * b[1] };
        if (i % 2 == 0) c.e.segment(prev[0], prev[1], pnt[0], pnt[1], 3, alpha(col, 220), c.r);
        prev = pnt;
    }
    P.dot(c, b[0], b[1], 5, col);
}

fn clip(c: *const Ctx, r: Rect, col: Rgba) void {
    prim.shape(c.e, r, alpha(col, 120), .{ .corner = @splat(.round), .size = @splat(8), .material = .gel, .mat = 0.6 }, c.r);
    var h = P.hash(@intFromFloat(@abs(r.x * 7 + r.y)));
    var x = r.x + 8;
    while (x < r.x + r.w - 10) : (x += 10) {
        h = P.hash(h);
        c.e.rect(rect(x, r.y + 8 + P.unit(h) * (r.h - 18), 7, 3), alpha(deep, 200), 1.5, c.r);
    }
}

fn floatingOrb(c: *const Ctx, x: f32, y: f32, rad: f32) void {
    prim.shape(c.e, rect(x - rad * 0.8, y + rad * 0.9, rad * 1.6, rad * 0.3), alpha(hex("#000000"), 60), .{ .corner = @splat(.round), .size = @splat(rad * 0.15), .glow = 8, .material = .shadow }, c.r);
    P.ring(c, x, y, rad * 1.25, 1, alpha(hex("#ffffff"), 60));
    specimenOrb(c, x, y, rad);
    const h: P.Helix = .{ .axis = .{ .vine = .{ .x0 = x, .y0 = y + rad * 0.7, .x1 = x, .y1 = y - rad * 0.7, .sway = rad * 0.1 } }, .amp = rad * 0.3, .turns = 1.5 + 2 * c.aton, .phase = 0.3, .taper = 0.2 };
    P.strands(c, h, .{ .col = .{ hex("#46c25c"), hex("#c4ff4a") }, .w = 2, .back = 80, .n = 60 }, false);
    P.strands(c, h, .{ .col = .{ hex("#46c25c"), hex("#c4ff4a") }, .w = 2, .back = 80, .n = 60 }, true);
    prim.arc(c.e, x, y, rad + 5, 0, std.math.tau * c.grow, sun, .{ .thickness = 3, .round_caps = true }, c.r);
}
