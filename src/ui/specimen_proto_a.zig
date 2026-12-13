//! Direction A, Observatory: the Specimen as an instrument under glass. Dark, precise, every
//! number on show; the helix lies flat across the bench like a specimen slide, the network is a
//! chord ring, learning is a five-stage pipeline. See specimen_proto.zig.
const std = @import("std");
const P = @import("specimen_proto.zig");
const prim = @import("prim.zig");
const tk = @import("tokens.zig");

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

const bg = hex("#070b10");
const panel_c = hex("#0d141c");
const edge = hex("#1f2b38");
const ink = hex("#e6edf5");
const dim = hex("#7d8a99");
const faint = hex("#3a4757");
const cyan = hex("#4fe3ff");
const amber = hex("#ffb547");
const violet = hex("#b48cff");
const magenta = hex("#ff5fa2");
const lime = hex("#a8f25a");

fn bandCol(b: usize) Rgba {
    return switch (b) {
        0 => cyan,
        1 => amber,
        else => violet,
    };
}
fn geneCol(k: usize) Rgba {
    return bandCol(G.dna[k].band);
}
fn branchHue(b: usize) Rgba {
    const hs = [_][]const u8{ "#4fe3ff", "#4fb8ff", "#7d8cff", "#b48cff", "#e07dff", "#ff5fa2", "#ff7a6b", "#ffb547", "#e8dd55", "#a8f25a", "#5ff2a8", "#4ff2dc" };
    return hex(hs[b % 12]);
}

pub fn screen(c: *const Ctx, k: usize) void {
    c.e.rect(c.r, bg, 0, c.r);
    // fine instrument grid
    var x = c.r.x;
    while (x < c.r.x + c.r.w) : (x += 24) c.e.rect(rect(x, c.r.y, 1, c.r.h), hex("#0c1219"), 0, c.r);
    var y = c.r.y;
    while (y < c.r.y + c.r.h) : (y += 24) c.e.rect(rect(c.r.x, y, c.r.w, 1), hex("#0c1219"), 0, c.r);
    switch (k) {
        0 => genome(c),
        1 => helix(c),
        2 => network(c),
        3 => learn(c),
        else => journey(c),
    }
}

fn panel(c: *const Ctx, r: Rect, ttl: []const u8) void {
    c.e.rect(r, panel_c, 6, c.r);
    prim.shape(c.e, r, edge, .{ .corner = @splat(.round), .size = @splat(6), .stroke = 1 }, c.r);
    if (ttl.len > 0) {
        P.text(c, .micro, ttl, r.x + 10, r.y + 15, dim);
        c.e.rect(rect(r.x + 10, r.y + 21, r.w - 20, 1), edge, 0, c.r);
    }
}
fn chip(c: *const Ctx, r: Rect, s: []const u8, on: bool, col: Rgba) void {
    c.e.rect(r, if (on) alpha(col, 46) else hex("#111a24"), r.h / 2, c.r);
    prim.shape(c.e, r, alpha(col, if (on) 220 else 80), .{ .corner = @splat(.round), .size = @splat(r.h / 2), .stroke = 1 }, c.r);
    P.textC(c, .micro, s, r.x + r.w / 2, r.y + r.h / 2 + 3.5, if (on) ink else dim);
}
fn lockGlyph(c: *const Ctx, x: f32, y: f32, on: bool) void {
    const col = if (on) hex("#ff5c6a") else faint;
    prim.arc(c.e, x + 4, y + 3, 3.2, -std.math.pi / 2.0, std.math.pi / 2.0, col, .{ .thickness = 1.3 }, c.r);
    c.e.rect(rect(x, y + 3, 8, 6), col, 1.5, c.r);
}
fn title(c: *const Ctx, s: []const u8, sub: []const u8) void {
    P.text(c, .xl, s, c.r.x + 20, c.r.y + 34, ink);
    P.text(c, .sm, sub, c.r.x + 22 + c.e.measure(.xl, s) + 12, c.r.y + 33, dim);
}

// ------------------------------------------------------------------ 1 genome work section

fn genome(c: *const Ctx) void {
    const r = c.r;
    var nb: [64]u8 = undefined;
    title(c, "Genome", fmt(&nb, "Specimen #{d} x #{d}  ·  the bench", .{ c.seed_a, c.seed_b }));
    const top = r.y + 50;
    const lw: f32 = 270;
    const rw: f32 = 330;
    const mid_x = r.x + 20 + lw + 14;
    const mid_w = r.w - lw - rw - 68;
    // ---- left: identity
    const L = rect(r.x + 20, top, lw, r.h - 70);
    panel(c, L, "SPECIMEN");
    prim.orb(c.e, L.x + lw / 2, L.y + 104, 66, hex("#0f6f8f"), .{ .look = .alien, .level = 0.55, .swell = 0.02, .glow = 8, .core = alpha(cyan, 160), .strata = &.{ .{ .color = alpha(cyan, 200), .frac = 0.3 }, .{ .color = alpha(amber, 180), .frac = 0.25 }, .{ .color = alpha(violet, 180), .frac = 0.2 } } }, c.r);
    // a ring of the 12 genes around the orb
    for (0..G.n_dna) |k| {
        const a0 = fi(k) / 12 * std.math.tau + 0.03;
        prim.arc(c.e, L.x + lw / 2, L.y + 104, 84, a0, a0 + std.math.tau / 12.0 - 0.06, alpha(geneCol(k), 50), .{ .thickness = 8 }, c.r);
        prim.arc(c.e, L.x + lw / 2, L.y + 104, 84, a0, a0 + (std.math.tau / 12.0 - 0.06) * c.dna[k], geneCol(k), .{ .thickness = 8 }, c.r);
    }
    var y = L.y + 210;
    const rows = [_]struct { n: []const u8, v: f32, col: Rgba }{
        .{ .n = "Atonality", .v = c.aton, .col = magenta },
        .{ .n = "Grow All", .v = c.grow, .col = lime },
        .{ .n = "Morph A>B", .v = c.morph, .col = amber },
        .{ .n = "Mutate", .v = c.mutate, .col = violet },
    };
    for (rows) |row| {
        P.text(c, .micro, row.n, L.x + 12, y + 8, ink);
        P.bar(c, rect(L.x + 90, y + 2, lw - 140, 7), row.v, row.col, hex("#1a2531"));
        P.textR(c, .micro, fmt(&nb, "{d:.0}%", .{row.v * 100}), L.x + lw - 12, y + 9, dim);
        y += 20;
    }
    y += 8;
    P.text(c, .micro, "SNAPSHOTS", L.x + 12, y + 8, dim);
    y += 14;
    const sw = (lw - 24 - 5 * 5) / 6;
    for (0..6) |i| {
        const used = c.dev.slots[i].used or i < 2;
        const sr = rect(L.x + 12 + fi(i) * (sw + 5), y, sw, 26);
        c.e.rect(sr, if (used) alpha(amber, 40) else hex("#111a24"), 4, c.r);
        prim.shape(c.e, sr, alpha(amber, if (used) 200 else 50), .{ .corner = @splat(.round), .size = @splat(4), .stroke = 1 }, c.r);
        P.textC(c, .micro, fmt(&nb, "{d}", .{i + 1}), sr.x + sw / 2, sr.y + 16, if (used) ink else faint);
    }
    y += 40;
    P.text(c, .micro, "LINEAGE", L.x + 12, y + 8, dim);
    _ = P.newTag(c, L.x + 62, y + 8, lime);
    y += 18;
    const gens = [_][]const u8{ "#1", "#1x#2", "F3", "#this" };
    for (gens, 0..) |g, i| {
        const gx = L.x + 24 + fi(i) * 62;
        P.dot(c, gx, y + 10, 7, if (i == gens.len - 1) cyan else alpha(cyan, 90));
        if (i > 0) c.e.segment(gx - 55, y + 10, gx - 7, y + 10, 1.5, alpha(cyan, 120), c.r);
        P.text(c, .micro, g, gx - 9, y + 30, if (i == gens.len - 1) ink else dim);
    }
    y += 44;
    const acts = [_][]const u8{ "Breed", "Mutate", "Learn", "Render" };
    const aw = (lw - 24 - 3 * 6) / 4;
    for (acts, 0..) |a, i| chip(c, rect(L.x + 12 + fi(i) * (aw + 6), y, aw, 22), a, i == 0, cyan);

    // ---- middle: three bands of gene cards
    var by = top;
    const band_h = [_]f32{ 0, 0, 0 };
    _ = band_h;
    for (0..3) |b| {
        const n_genes: usize = switch (b) {
            0 => 5,
            1 => 5,
            else => 2,
        };
        const avail = r.h - 70 - 20;
        const hh: f32 = avail * (if (b == 2) @as(f32, 0.28) else 0.36);
        const br = rect(mid_x, by, mid_w, hh);
        panel(c, br, "");
        c.e.rect(rect(br.x, br.y, 3, br.h), bandCol(b), 1.5, c.r);
        P.text(c, .xs_medium, G.bands[b], br.x + 12, br.y + 18, ink);
        var n_edit: usize = 0;
        var n_lock: usize = 0;
        for (G.dna, 0..) |gn, k| if (gn.band == b) {
            if (c.edit(k) != 0) n_edit += 1;
            if (c.locked(k)) n_lock += 1;
        };
        P.textR(c, .micro, fmt(&nb, "{d} edited  ·  {d} locked", .{ n_edit, n_lock }), br.x + br.w - 12, br.y + 17, dim);
        // band graph at the right of the band header
        const cw = (br.w - 24 - fi(n_genes - 1) * 8 - (if (b == 2) @as(f32, 300) else 0)) / fi(n_genes);
        var gx = br.x + 12;
        for (G.dna, 0..) |gn, k| if (gn.band == b) {
            geneCard(c, rect(gx, br.y + 28, cw, hh - 38), k);
            gx += cw + 8;
        };
        if (b == 2) {
            // filter response, big, next to the two filter genes
            const fr = rect(gx, br.y + 28, br.x + br.w - 12 - gx, hh - 38);
            c.e.rect(fr, hex("#0a1017"), 4, c.r);
            var ys: [96]f32 = undefined;
            P.filterCurve(c, &ys);
            prim.plot(c.e, fr.inset(6), &ys, violet, .{ .mode = .fill, .fill = 0.18, .width = 2, .glow = 3 }, c.r);
            P.text(c, .micro, "response (Cutoff x Resonance, live)", fr.x + 8, fr.y + 14, dim);
        }
        by += hh + 10;
    }
    // ---- right: live pictures + inspector
    const R = rect(r.x + r.w - rw - 20, top, rw, r.h - 70);
    panel(c, R, "WHAT IT SOUNDS LIKE");
    var cyc: [128]f32 = undefined;
    P.cycle(c, c.fx[S.wave], &cyc);
    const wr = rect(R.x + 12, R.y + 30, rw - 24, 70);
    c.e.rect(wr, hex("#0a1017"), 4, c.r);
    for (&cyc) |*v| v.* = 0.5 - v.* * 0.42;
    prim.plot(c.e, wr, &cyc, cyan, .{ .width = 1.8, .glow = 3 }, c.r);
    P.text(c, .micro, "one cycle", wr.x + 6, wr.y + 12, dim);
    const hr = rect(R.x + 12, wr.y + wr.h + 8, rw - 24, 70);
    c.e.rect(hr, hex("#0a1017"), 4, c.r);
    const hm = P.harmonics(&c.genome, c.fx[S.wave]);
    const bw = (hr.w - 12) / 16;
    for (hm, 0..) |a, i| {
        const hgt = (hr.h - 20) * std.math.sqrt(a);
        c.e.rect(rect(hr.x + 6 + fi(i) * bw + 1, hr.y + hr.h - 4 - hgt, bw - 3, hgt), tk.mix(amber, magenta, fi(i) / 16), 1.5, c.r);
    }
    P.text(c, .micro, "16 partials (Wave, Tone)", hr.x + 6, hr.y + 12, dim);
    const er = rect(R.x + 12, hr.y + hr.h + 8, rw - 24, 60);
    c.e.rect(er, hex("#0a1017"), 4, c.r);
    var env: [80]f32 = undefined;
    P.envelope(c, &env);
    prim.plot(c.e, er.inset(4), &env, cyan, .{ .mode = .fill, .fill = 0.15, .width = 1.6 }, c.r);
    P.text(c, .micro, "amp envelope", er.x + 6, er.y + 12, dim);
    // inspector for FM Ratio
    var iy = er.y + er.h + 18;
    const gk: usize = 6;
    P.text(c, .micro, "GENE INSPECTOR", R.x + 12, iy, dim);
    iy += 18;
    P.text(c, .sm, G.dna[gk].name, R.x + 12, iy, ink);
    P.textR(c, .sm, P.geneText(c, gk, c.dna[gk], &nb), R.x + rw - 12, iy, amber);
    iy += 16;
    P.text(c, .micro, "Atonality bends it off the half-step lattice:", R.x + 12, iy, dim);
    iy += 10;
    const lr = rect(R.x + 12, iy, rw - 24, 26);
    c.e.rect(lr, hex("#0a1017"), 4, c.r);
    for (0..16) |i| {
        const lx = lr.x + 6 + fi(i) / 15 * (lr.w - 12);
        c.e.rect(rect(lx, lr.y + 6, 1, lr.h - 12), faint, 0, c.r);
    }
    const raw = G.geneReal(gk, c.dna[gk]);
    const lat = (std.math.clamp(@round(raw * 2) / 2, 0.5, 8) - 0.5) / 7.5;
    const now = (G.ratioAt(raw, c.aton) - 0.5) / 7.5;
    P.dot(c, lr.x + 6 + lat * (lr.w - 12), lr.y + lr.h / 2, 4, alpha(amber, 110));
    P.dot(c, lr.x + 6 + now * (lr.w - 12), lr.y + lr.h / 2, 5, amber);
    iy += 40;
    P.text(c, .micro, "moves together with", R.x + 12, iy, dim);
    iy += 6;
    for (P.topCoupled(c, gk)) |j| {
        iy += 16;
        const w = c.coupling(gk, j);
        P.text(c, .micro, G.dna[j].name, R.x + 22, iy, ink);
        const mid = R.x + rw / 2 + 40;
        c.e.rect(rect(mid - 60, iy - 6, 120, 5), hex("#1a2531"), 2.5, c.r);
        c.e.rect(rect(if (w > 0) mid else mid + 60 * w, iy - 6, 60 * @abs(w), 5), if (w > 0) cyan else magenta, 2.5, c.r);
        P.textR(c, .micro, fmt(&nb, "{d:.2}", .{w}), R.x + rw - 12, iy, dim);
    }
    iy += 22;
    P.text(c, .micro, "on each branch (C ... B)", R.x + 12, iy, dim);
    iy += 8;
    for (0..12) |b| {
        const d = c.branchDna(b);
        const bx = R.x + 16 + fi(b) * ((rw - 32) / 11);
        c.e.rect(rect(bx - 1, iy, 2, 34), hex("#1a2531"), 1, c.r);
        P.dot(c, bx, iy + 34 - 34 * d[gk], 3.2, branchHue(b));
    }
    iy += 58;
    P.text(c, .micro, "KEYS -> BRANCHES (click a key to hear its branch)", R.x + 12, iy, dim);
    P.keyMap(c, rect(R.x + 12, iy + 8, rw - 24, 40), 48, 24, &branchHue, if (c.mode == .off) .key else c.mode);
    iy += 66;
    P.text(c, .micro, "MUTATION (violet trail = what Mutate moved)", R.x + 12, iy, dim);
    iy += 8;
    for (0..G.n_dna) |k| {
        const dm = c.dna[k] - c.premut[k];
        const bx = R.x + 16 + fi(k) * ((rw - 32) / 11);
        c.e.rect(rect(bx - 1, iy, 2, 30), hex("#1a2531"), 1, c.r);
        c.e.rect(rect(bx - 2.5, iy + 15 - @max(0, dm) * 150, 5, @max(1, @abs(dm) * 150)), violet, 2, c.r);
        P.textC(c, .micro, P.short[k][0..1], bx, iy + 44, geneCol(k));
    }
}

fn geneCard(c: *const Ctx, r: Rect, k: usize) void {
    var nb: [32]u8 = undefined;
    const col = geneCol(k);
    const lk = c.locked(k);
    c.e.rect(r, hex("#0a1017"), 5, c.r);
    if (lk) prim.shape(c.e, r, alpha(hex("#ff5c6a"), 160), .{ .corner = @splat(.round), .size = @splat(5), .stroke = 1 }, c.r);
    P.text(c, .micro, G.dna[k].name, r.x + 8, r.y + 14, ink);
    lockGlyph(c, r.x + r.w - 16, r.y + 5, lk);
    P.text(c, .sm, P.geneText(c, k, c.dna[k], &nb), r.x + 8, r.y + 34, col);
    // a small picture of what the gene does
    const pr = rect(r.x + 6, r.y + 42, r.w - 12, r.h - 92);
    if (pr.h > 12) {
        var ys: [48]f32 = undefined;
        switch (k) {
            0, 1 => {
                for (&ys, 0..) |*v, i| {
                    const t = fi(i) / 47;
                    const a = 0.03 + 0.25 * c.dna[0];
                    const d = 0.1 + 0.6 * c.dna[1];
                    v.* = 1 - (if (t < a) t / a else @exp(-(t - a) / d));
                }
                prim.plot(c.e, pr, &ys, col, .{ .mode = .fill, .fill = 0.14, .width = 1.4 }, c.r);
            },
            3 => {
                for (&ys, 0..) |*v, i| {
                    const ph = fi(i) / 47 * 2;
                    const sn = @sin(ph * std.math.tau);
                    const tri = 1 - 4 * @abs(ph - @floor(ph) - 0.5);
                    v.* = 0.5 - 0.4 * P.lerp(sn, tri, c.dna[3]);
                }
                prim.plot(c.e, pr, &ys, col, .{ .width = 1.4 }, c.r);
            },
            5 => {
                const hm = P.harmonics(&c.genome, c.fx[S.wave]);
                for (hm, 0..) |a, i| {
                    const bw = pr.w / 16;
                    const h = pr.h * std.math.sqrt(a);
                    c.e.rect(rect(pr.x + fi(i) * bw, pr.y + pr.h - h, bw - 1.5, h), alpha(col, 200), 1, c.r);
                }
            },
            6 => {
                for (0..8) |i| {
                    const lx = pr.x + fi(i) / 7 * pr.w;
                    c.e.rect(rect(lx, pr.y, 1, pr.h), faint, 0, c.r);
                }
                const x = (G.ratioAt(G.geneReal(6, c.dna[6]), c.aton) - 0.5) / 7.5;
                P.dot(c, pr.x + x * pr.w, pr.y + pr.h / 2, 4, col);
            },
            7, 8 => {
                var h = P.hash(k * 77 + c.seed_a);
                for (&ys) |*v| {
                    h = P.hash(h);
                    v.* = 0.5 + (P.unit(h) - 0.5) * c.dna[k] * 0.9;
                }
                prim.plot(c.e, pr, &ys, col, .{ .width = 1.1 }, c.r);
            },
            10, 11 => {
                P.filterCurve(c, &ys);
                prim.plot(c.e, pr, &ys, col, .{ .mode = .fill, .fill = 0.14, .width = 1.4 }, c.r);
            },
            else => {
                for (&ys, 0..) |*v, i| v.* = 0.5 - 0.35 * @sin(fi(i) / 47 * std.math.tau * (1 + 3 * c.dna[k]));
                prim.plot(c.e, pr, &ys, col, .{ .width = 1.4 }, c.r);
            },
        }
    }
    // the value rail: seed tick, partner tick, the range the branches reach, the sounding value
    const rail = rect(r.x + 8, r.y + r.h - 40, r.w - 16, 6);
    const span = P.branchSpan(c, k);
    c.e.rect(rail, hex("#1a2531"), 3, c.r);
    c.e.rect(rect(rail.x + rail.w * span[0], rail.y, @max(2, rail.w * (span[1] - span[0])), rail.h), alpha(col, 70), 3, c.r);
    c.e.rect(rect(rail.x + rail.w * c.base[k] - 0.5, rail.y - 4, 1.5, rail.h + 8), ink, 0, c.r);
    c.e.rect(rect(rail.x + rail.w * c.partner[k] - 0.5, rail.y - 3, 1.5, rail.h + 6), amber, 0, c.r);
    P.dot(c, rail.x + rail.w * c.dna[k], rail.y + 3, 5, col);
    // mutation delta
    const dm = c.dna[k] - c.premut[k] - 0;
    if (@abs(dm) > 0.004) {
        const x0 = rail.x + rail.w * c.premut[k];
        c.e.segment(x0, rail.y + 13, rail.x + rail.w * c.dna[k], rail.y + 13, 1.5, violet, c.r);
        P.dot(c, x0, rail.y + 13, 1.8, violet);
    }
    P.text(c, .micro, "seed", r.x + 8, r.y + r.h - 8, dim);
    P.text(c, .micro, "partner", r.x + 34, r.y + r.h - 8, amber);
    const e = c.edit(k);
    if (e != 0) P.textR(c, .micro, fmt(&nb, "edit {d:.2}", .{e}), r.x + r.w - 8, r.y + r.h - 8, col);
}

// ------------------------------------------------------------------ 2 the helix

fn helixOf(c: *const Ctx, x0: f32, x1: f32, y: f32, amp: f32) P.Helix {
    return .{ .axis = .{ .line = .{ .x0 = x0, .y0 = y, .x1 = x1, .y1 = y } }, .amp = amp, .turns = 2 + 3 * c.aton, .phase = 0.7 };
}

fn helix(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    title(c, "Helix", fmt(&nb, "strand A = this Specimen (#{d})  ·  strand B = its partner (#{d})", .{ c.seed_a, c.seed_b }));
    const x0 = r.x + 200;
    const x1 = r.x + r.w - 60;
    const hy = r.y + 210;
    // ghosts of the last two generations (lineage)
    for (0..2) |gi| {
        var gh = helixOf(c, x0, x1, hy, 92);
        gh.phase += 0.5 + fi(gi) * 0.45;
        gh.turns += 0.25 * fi(gi + 1);
        P.strands(c, gh, .{ .col = .{ alpha(cyan, 40), alpha(amber, 40) }, .w = 1.2, .back = 14, .front = 40, .n = 160 }, true);
    }
    const h = helixOf(c, x0, x1, hy, 92);
    P.strands(c, h, .{ .col = .{ cyan, amber }, .w = 3.2, .back = 60 }, false);
    // rungs: one per gene
    for (0..G.n_dna) |k| {
        const s = P.rungS(k, G.n_dna);
        const a = h.pt(s, 0);
        const b = h.pt(s, 1);
        const col = geneCol(k);
        const mx = (a.x + b.x) / 2;
        const my = (a.y + b.y) / 2;
        // A half and B half, filled by the gene's value
        c.e.segment(a.x, a.y, mx, my, 5, alpha(col, 60), c.r);
        c.e.segment(a.x, a.y, a.x + (mx - a.x) * c.dna[k] * 1.0, a.y + (my - a.y) * c.dna[k], 5, col, c.r);
        c.e.segment(b.x, b.y, mx, my, 5, alpha(amber, 40), c.r);
        c.e.segment(b.x, b.y, b.x + (mx - b.x) * c.partner[k], b.y + (my - b.y) * c.partner[k], 5, alpha(amber, 150), c.r);
        P.dot(c, a.x, a.y, 4 + 4 * c.dna[k], col);
        P.dot(c, b.x, b.y, 3 + 3 * c.partner[k], alpha(amber, 200));
        if (c.locked(k)) {
            // a clamp around the rung
            P.ring(c, mx, my, 13, 2, hex("#ff5c6a"));
            c.e.rect(rect(mx - 2, my - 17, 4, 8), hex("#ff5c6a"), 1, c.r);
        }
        if (c.edit(k) != 0) {
            P.ring(c, a.x, a.y, 11 + 4 * c.dna[k], 1.2, alpha(ink, 180));
        }
        const dm = c.dna[k] - c.premut[k];
        if (@abs(dm) > 0.004) {
            // mutation sparks
            for (0..5) |q| {
                const ang = fi(q) * 1.25 + fi(k);
                const rr = 14 + 10 * @abs(dm) * 10;
                c.e.segment(a.x + 9 * @cos(ang), a.y + 9 * @sin(ang), a.x + rr * @cos(ang), a.y + rr * @sin(ang), 1.3, violet, c.r);
            }
        }
        // labels below
        P.textC(c, .micro, P.short[k], (a.x + b.x) / 2, hy + 128, col);
        P.textC(c, .micro, P.geneText(c, k, c.dna[k], &nb), (a.x + b.x) / 2, hy + 141, dim);
    }
    P.strands(c, h, .{ .col = .{ cyan, amber }, .w = 3.2, .back = 60, .glow = true }, true);
    // band brackets above
    for (0..3) |b| {
        var lo: f32 = 1e9;
        var hi: f32 = -1e9;
        for (G.dna, 0..) |gn, k| if (gn.band == b) {
            const s = P.rungS(k, G.n_dna);
            lo = @min(lo, x0 + (x1 - x0) * s);
            hi = @max(hi, x0 + (x1 - x0) * s);
        };
        c.e.rect(rect(lo - 18, hy - 120, hi - lo + 36, 2), bandCol(b), 1, c.r);
        P.text(c, .micro, G.bands[b], lo - 18, hy - 126, bandCol(b));
    }
    // left rail: lineage (generations stacked)
    const lr = rect(r.x + 20, r.y + 60, 160, 300);
    panel(c, lr, "LINEAGE");
    _ = P.newTag(c, lr.x + 62, lr.y + 15, lime);
    const gens = [_]struct { n: []const u8, how: []const u8 }{
        .{ .n = "#1", .how = "planted" },
        .{ .n = "#1 x #2", .how = "bred" },
        .{ .n = "F3", .how = "learned from kick.wav" },
        .{ .n = "F3 +mut", .how = "mutate 18%" },
        .{ .n = "this", .how = "edits: 3 genes" },
    };
    for (gens, 0..) |g, i| {
        const gy = lr.y + 40 + fi(i) * 52;
        if (i > 0) c.e.rect(rect(lr.x + 21, gy - 40, 2, 32), alpha(cyan, 90), 1, c.r);
        P.dot(c, lr.x + 22, gy, if (i == gens.len - 1) 8 else 6, if (i == gens.len - 1) cyan else alpha(cyan, 110));
        P.text(c, .micro, g.n, lr.x + 38, gy - 2, ink);
        P.text(c, .micro, g.how, lr.x + 38, gy + 11, dim);
    }
    // twist = Atonality
    labelNewAt(c, "twist = 2 + 3 x Atonality", x1 - 330, r.y + 34);
    P.textR(c, .micro, fmt(&nb, "{d:.1} turns at Atonality {d:.0}%", .{ h.turns, c.aton * 100 }), x1, r.y + 34, dim);
    // ---- below: branch side-chains (12 branches x 12 genes, the real offsets)
    const gy0 = hy + 160;
    const gr = rect(r.x + 20, gy0, r.w - 40, r.y + r.h - gy0 - 64);
    panel(c, gr, "BRANCHES  ·  how each of the 12 grows away from the seed (gene offsets), per note");
    const cell_w = 0.88 * (x1 - x0) / fi(G.n_dna);
    const row_h = @min(24, (gr.h - 40) / 12);
    for (0..G.n_branch) |b| {
        const by = gr.y + 30 + fi(b) * row_h;
        const dist = G.branchDist(c.grow, b);
        P.text(c, .micro, P.note_names[b], gr.x + 12, by + row_h - 5, branchHue(b));
        P.bar(c, rect(gr.x + 36, by + row_h / 2 - 2, 120, 4), dist, branchHue(b), hex("#1a2531"));
        const bd = c.branchDna(b);
        for (0..G.n_dna) |k| {
            const s = P.rungS(k, G.n_dna);
            const cx = x0 + (x1 - x0) * s;
            const d = bd[k] - c.dna[k];
            const col = if (d > 0) cyan else magenta;
            const w = std.math.clamp(@abs(d) * 3, 0, 1);
            c.e.rect(rect(cx - cell_w / 2 + 2, by + 1, cell_w - 4, row_h - 2), alpha(col, @intFromFloat(20 + 200 * w)), 3, c.r);
            if (c.locked(k)) c.e.rect(rect(cx - cell_w / 2 + 2, by + row_h / 2 - 0.5, cell_w - 4, 1), hex("#ff5c6a"), 0, c.r);
        }
    }
    // key map at the bottom: which branch each key plays (the real Branches mode)
    const kr = rect(x0, r.y + r.h - 54, x1 - x0, 34);
    P.text(c, .micro, fmt(&nb, "Branches: {s}  ·  C3 ... B5", .{@import("core").fx.branch_modes[@intFromEnum(c.mode)]}), r.x + 24, kr.y + 20, dim);
    P.keyMap(c, kr, 48, 36, &branchHue, if (c.mode == .off) .key else c.mode);
    // edit hints
    P.text(c, .micro, "drag a bead: edit the gene  ·  click the rung: lock  ·  drag across rungs: splice from the partner", x0, r.y + 66, dim);
    _ = P.newTag(c, x0 + c.e.measure(.micro, "drag a bead: edit the gene  ·  click the rung: lock  ·  drag across rungs: splice from the partner") + 6, r.y + 65, lime);
}

fn labelNewAt(c: *const Ctx, s: []const u8, x: f32, y: f32) void {
    P.labelNew(c, .micro, s, x, y, ink, lime);
}

// ------------------------------------------------------------------ 3 the gene network

fn network(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    title(c, "Gene network", "coupling ring (real) + modulation routes v2");
    const cx = r.x + r.w * 0.37;
    const cy = r.y + 56 + (r.h - 56) / 2;
    const R0 = @min(r.w * 0.2, (r.h - 56) / 2 - 96);
    // gene positions on the ring, bands grouped with gaps
    var pos: [G.n_dna][2]f32 = undefined;
    for (0..G.n_dna) |k| {
        const gap = fi(G.dna[k].band) * 0.28;
        const a = (fi(k) + gap) / (fi(G.n_dna) + 0.84) * std.math.tau;
        pos[k] = .{ cx + R0 * @sin(a), cy - R0 * @cos(a) };
    }
    // chords
    for (0..G.n_dna) |j| for (j + 1..G.n_dna) |k| {
        const w = c.coupling(j, k);
        if (@abs(w) < 0.18) continue;
        const col = if (w > 0) cyan else magenta;
        P.curve(c, pos[j], .{ cx, cy }, pos[k], 1 + 5 * @abs(w), alpha(col, @intFromFloat(40 + 180 * @abs(w))), );
    };
    // outer ring: the 12 branches, spokes to the gene each pushes most
    for (0..G.n_branch) |b| {
        const a = fi(b) / 12 * std.math.tau;
        const bx = cx + (R0 + 70) * @sin(a);
        const by = cy - (R0 + 70) * @cos(a);
        var best: usize = 0;
        for (0..G.n_dna) |k| if (@abs(c.dirs[b][k]) > @abs(c.dirs[b][best])) {
            best = k;
        };
        c.e.segment(bx, by, pos[best][0], pos[best][1], 1, alpha(branchHue(b), 90), c.r);
        P.dot(c, bx, by, 5 + 5 * G.branchDist(c.grow, b), branchHue(b));
        P.textC(c, .micro, P.note_names[b], bx, by - 12, branchHue(b));
    }
    for (0..G.n_dna) |k| {
        const lk = c.locked(k);
        P.dot(c, pos[k][0], pos[k][1], 15, hex("#0a1017"));
        prim.arc(c.e, pos[k][0], pos[k][1], 15, 0, std.math.tau * c.dna[k], geneCol(k), .{ .thickness = 3 }, c.r);
        if (lk) P.ring(c, pos[k][0], pos[k][1], 19, 1.5, hex("#ff5c6a"));
        P.textC(c, .micro, P.short[k], pos[k][0], pos[k][1] + 3.5, ink);
    }
    // stars (real): their targets
    const st = rect(r.x + 20, r.y + 60, 210, 150);
    panel(c, st, "SOURCES  (now)");
    for (0..S.n_stars) |s| {
        const star = G.Star.of(c.fx, s);
        const yy = st.y + 44 + fi(s) * 44;
        P.dot(c, st.x + 22, yy, 8, if (star.on) hex(if (s == 0) "#ffd84f" else "#4fe8ff") else faint);
        P.text(c, .micro, fmt(&nb, "Star {d}  {s}", .{ s + 1, @import("core").fx.star_shapes[@intFromEnum(star.shape)] }), st.x + 38, yy - 2, ink);
        P.text(c, .micro, fmt(&nb, "-> {s}   {d:.2} Hz", .{ @import("core").fx.star_targets[@intFromEnum(star.target)], star.rate }), st.x + 38, yy + 11, dim);
    }
    P.text(c, .micro, "chord width = how strongly two genes", st.x + 10, st.y + st.h - 22, dim);
    P.text(c, .micro, "move together when a branch grows", st.x + 10, st.y + st.h - 10, dim);
    // ---- right: route matrix v2
    const mr = rect(r.x + r.w * 0.66, r.y + 60, r.w * 0.34 - 20, r.h - 80);
    panel(c, mr, "");
    labelNewAt(c, "ROUTES v2  ·  any source to any gene", mr.x + 10, mr.y + 16);
    const srcs = [_][]const u8{ "Star 1", "Star 2", "Velocity", "Key", "Pressure", "Mod wheel", "Env follow", "Learned", "Per-note rnd", "Branch dist" };
    const cell = @min(22, (mr.w - 110) / 12);
    const gx0 = mr.x + 100;
    const gy0 = mr.y + 52;
    for (0..G.n_dna) |k| {
        const tx = gx0 + fi(k) * cell + cell / 2;
        P.textC(c, .micro, P.short[k], tx, gy0 - 8, geneCol(k));
    }
    for (srcs, 0..) |s, i| {
        const yy = gy0 + fi(i) * (cell + 4);
        P.text(c, .micro, s, mr.x + 12, yy + cell / 2 + 3.5, if (i < 2) ink else dim);
        for (0..G.n_dna) |k| {
            const cr = rect(gx0 + fi(k) * cell + 1, yy, cell - 2, cell);
            c.e.rect(cr, hex("#121c26"), 3, c.r);
            const h = P.hash(i * 131 + k * 7 + 3);
            const real = i < 2 and blk: {
                const star = G.Star.of(c.fx, i);
                break :blk star.on and ((star.target == .cutoff and k == 10) or (star.target == .fm and k == 7));
            };
            const on = real or (i >= 2 and P.unit(h) > 0.83);
            if (on) {
                const d = if (real) 0.8 else P.unit(P.hash(h)) * 2 - 1;
                const col = if (d > 0) cyan else magenta;
                P.dot(c, cr.x + cr.w / 2, cr.y + cr.h / 2, 2 + 6 * @abs(d), col);
            }
        }
    }
    var yy = gy0 + fi(srcs.len) * (cell + 4) + 18;
    const notes = [_][]const u8{
        "16 route slots per Specimen, fixed size: no allocation",
        "routes evaluated on the 16-sample control grid (as now)",
        "each route is a device param: automatable, undoable, saved",
        "Star targets grow from 3 (Cutoff, FM, Growth) to all 12 genes",
        "a route on a locked gene is greyed (locks win)",
    };
    for (notes) |n| {
        P.dot(c, mr.x + 16, yy - 4, 2, cyan);
        P.text(c, .micro, n, mr.x + 24, yy, dim);
        yy += 15;
    }
    yy += 10;
    P.text(c, .micro, "GAME LAYER", mr.x + 12, yy, dim);
    yy += 16;
    const game = [_][2][]const u8{
        .{ "Catalyst (a source)", "a mod source: star, velocity ..." },
        .{ "Bond (a chord)", "a route: source -> gene, depth" },
        .{ "Strain (ring)", "coupling: the 12 branch directions" },
        .{ "Clamp", "a gene lock" },
    };
    for (game) |g| {
        P.text(c, .micro, g[0], mr.x + 16, yy, ink);
        P.text(c, .micro, g[1], mr.x + 140, yy, dim);
        yy += 15;
    }
    // one route opened: Velocity -> FM Index
    yy += 16;
    const rd = rect(mr.x + 12, yy, mr.w - 24, @max(80, mr.y + mr.h - yy - 12));
    c.e.rect(rd, hex("#0a1017"), 5, c.r);
    P.text(c, .xs_medium, "Velocity  ->  FM Index", rd.x + 10, rd.y + 18, ink);
    P.textR(c, .micro, "depth +0.62  ·  curve 1.8  ·  per note", rd.x + rd.w - 10, rd.y + 18, dim);
    var ys: [64]f32 = undefined;
    for (&ys, 0..) |*q, i| q.* = 0.9 - 0.8 * std.math.pow(f32, fi(i) / 63, 1.8);
    const pr = rect(rd.x + 10, rd.y + 28, rd.w * 0.45, rd.h - 40);
    c.e.rect(pr, hex("#0d151e"), 3, c.r);
    prim.plot(c.e, pr.inset(4), &ys, cyan, .{ .mode = .fill, .fill = 0.15, .width = 2 }, c.r);
    P.text(c, .micro, "velocity", pr.x + 4, pr.y + pr.h - 4, dim);
    const ex = pr.x + pr.w + 16;
    const lines = [_][]const u8{ "depth, curve, smoothing (ms)", "per note or per voice", "range clamp (keeps the guardrail)", "Atonality scales pitch-like routes", "drag from a catalyst to a gene to add" };
    for (lines, 0..) |ln, i| {
        P.dot(c, ex, rd.y + 40 + fi(i) * 16 - 4, 2, cyan);
        P.text(c, .micro, ln, ex + 8, rd.y + 40 + fi(i) * 16, dim);
    }
}

// ------------------------------------------------------------------ 4 learn a sample

fn learn(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    title(c, "Learn a sample", "drop or record  ->  listen  ->  fit a genome  ->  grow a family  ->  compare and keep");
    labelNewAt(c, "the whole flow is new (the synth gains a learner)", r.x + r.w - 330, r.y + 34);
    const top = r.y + 56;
    const n: f32 = 5;
    const gap: f32 = 12;
    const sw = (r.w - 40 - gap * (n - 1)) / n;
    const sh: f32 = 260;
    const names = [_][]const u8{ "1  CAPTURE", "2  LISTEN", "3  FIT", "4  FAMILY", "5  KEEP" };
    for (0..5) |i| {
        const sr = rect(r.x + 20 + fi(i) * (sw + gap), top, sw, sh);
        panel(c, sr, names[i]);
        if (i < 4) {
            const ax = sr.x + sr.w + 1;
            c.e.segment(ax, top + sh / 2, ax + gap - 2, top + sh / 2, 2, cyan, c.r);
        }
    }
    // 1 capture
    var wv: [256]f32 = undefined;
    P.sampleWave(42, &wv);
    const c1 = rect(r.x + 32, top + 34, sw - 24, 110);
    c.e.rect(c1, hex("#0a1017"), 4, c.r);
    var ys: [256]f32 = undefined;
    for (&ys, wv) |*y, w| y.* = 0.5 - w * 0.45;
    prim.plot(c.e, c1, &ys, lime, .{ .width = 1, .glow = 2 }, c.r);
    P.text(c, .micro, "pluck_take3.wav  ·  1.2 s  ·  48 kHz", c1.x, c1.y + c1.h + 16, ink);
    chip(c, rect(c1.x, c1.y + c1.h + 28, 70, 22), "Drop", true, lime);
    chip(c, rect(c1.x + 76, c1.y + c1.h + 28, 70, 22), "Record", false, hex("#ff4f4f"));
    chip(c, rect(c1.x + 152, c1.y + c1.h + 28, @max(40, c1.w - 152), 22), "From clip", false, lime);
    P.text(c, .micro, "or drag any audio clip onto the orb", c1.x, c1.y + c1.h + 70, dim);
    // 2 listen: analysis readouts
    const x2 = r.x + 20 + sw + gap + 12;
    const reads = [_][2][]const u8{ .{ "pitch", "A3  220.4 Hz" }, .{ "attack", "6 ms" }, .{ "decay", "410 ms" }, .{ "brightness", "1.9 kHz" }, .{ "noisiness", "18 %" }, .{ "inharmonicity", "0.04" } };
    for (reads, 0..) |rd, i| {
        const yy = top + 44 + fi(i) * 18;
        P.text(c, .micro, rd[0], x2, yy, dim);
        P.textR(c, .micro, rd[1], x2 + sw - 24, yy, ink);
    }
    const fr = rect(x2, top + 160, sw - 24, 84);
    c.e.rect(fr, hex("#0a1017"), 4, c.r);
    for (0..16) |i| {
        const a = @exp(-fi(i) * 0.28) * (0.6 + 0.4 * P.unit(P.hash(i + 9)));
        const bw = (fr.w - 12) / 16;
        c.e.rect(rect(fr.x + 6 + fi(i) * bw, fr.y + fr.h - 6 - (fr.h - 22) * a, bw - 3, (fr.h - 22) * a), alpha(lime, 200), 1, c.r);
    }
    P.text(c, .micro, "harmonic fingerprint", fr.x + 6, fr.y + 12, dim);
    // 3 fit: error curve + genes settling
    const x3 = x2 + sw + gap;
    const er = rect(x3, top + 34, sw - 24, 90);
    c.e.rect(er, hex("#0a1017"), 4, c.r);
    var err: [64]f32 = undefined;
    for (&err, 0..) |*e, i| e.* = 0.12 + 0.8 * (1 - @exp(-fi(i) / 9)) + 0.03 * @sin(fi(i));
    prim.plot(c.e, er.inset(5), &err, cyan, .{ .mode = .fill, .fill = 0.12, .width = 1.6 }, c.r);
    P.text(c, .micro, "error falls  ->  match 91 %  ·  64 steps", er.x + 6, er.y + 12, ink);
    for (0..G.n_dna) |k| {
        const yy = top + 136 + fi(k) * 9.5;
        P.text(c, .micro, P.short[k], x3, yy + 6, geneCol(k));
        P.bar(c, rect(x3 + 30, yy, sw - 56, 5), c.dna[k], geneCol(k), hex("#1a2531"));
    }
    // 4 family: 2 x 4
    const x4 = x3 + sw + gap;
    const fw = (sw - 24 - 6) / 2;
    for (0..8) |i| {
        const fx_ = x4 + fi(i % 2) * (fw + 6);
        const fy = top + 32 + fi(i / 2) * 56;
        const d = P.familyDna(c, i);
        const fc = rect(fx_, fy, fw, 50);
        const pick = i == 2;
        c.e.rect(fc, if (pick) alpha(cyan, 36) else hex("#0a1017"), 4, c.r);
        if (pick) prim.shape(c.e, fc, cyan, .{ .corner = @splat(.round), .size = @splat(4), .stroke = 1.2 }, c.r);
        for (0..G.n_dna) |k| {
            const bw = (fw - 12) / 12;
            const hh = 28 * d[k];
            c.e.rect(rect(fc.x + 6 + fi(k) * bw, fc.y + 36 - hh, bw - 1.5, hh), alpha(geneCol(k), 200), 1, c.r);
        }
        P.text(c, .micro, fmt(&nb, "F{d}", .{i + 1}), fc.x + 6, fc.y + 47, ink);
        P.textR(c, .micro, fmt(&nb, "{d:.0}%", .{std.math.clamp(100 - P.distance(&d, &c.dna) * 160, 0, 100)}), fc.x + fw - 6, fc.y + 47, dim);
    }
    // 5 keep
    const x5 = x4 + sw + gap;
    const kr = rect(x5, top + 34, sw - 24, 90);
    c.e.rect(kr, hex("#0a1017"), 4, c.r);
    var w2: [256]f32 = undefined;
    for (&w2, wv, 0..) |*y, w, i| y.* = 0.5 - (w * 0.92 + 0.04 * @sin(fi(i) * 0.7)) * 0.45;
    prim.plot(c.e, kr, &ys, alpha(lime, 120), .{ .width = 1 }, c.r);
    prim.plot(c.e, kr, &w2, cyan, .{ .width = 1 }, c.r);
    P.text(c, .micro, "A sample  /  B F3", kr.x + 6, kr.y + 12, ink);
    const ks = [_][]const u8{ "Keep F3 in slot 3", "New Specimen track", "Replace this Specimen", "Make a Sampler zone too" };
    for (ks, 0..) |s, i| chip(c, rect(x5, top + 136 + fi(i) * 28, sw - 24, 22), s, i == 0, cyan);
    // ---- below: the family grown out, as a branching tree
    const tr = rect(r.x + 20, top + sh + 14, r.w - 40, r.y + r.h - top - sh - 34);
    panel(c, tr, "FAMILY TREE  ·  every child is a full genome; pick, vary again, lock what you like, compare any two");
    const root_x = tr.x + 80;
    const root_y = tr.y + tr.h / 2 + 6;
    prim.orb(c.e, root_x, root_y, 26, hex("#1f6b2a"), .{ .look = .alien, .level = 0.6, .glow = 6, .core = alpha(lime, 140) }, c.r);
    P.textC(c, .micro, "sample", root_x, root_y + 42, dim);
    for (0..8) |i| {
        const fy = tr.y + 34 + fi(i) * ((tr.h - 50) / 7);
        const fx_ = tr.x + 260;
        P.curve(c, .{ root_x + 26, root_y }, .{ root_x + 120, fy }, .{ fx_ - 14, fy }, 1.5, alpha(cyan, 120));
        const d = P.familyDna(c, i);
        P.dot(c, fx_, fy, 9, if (i == 2) cyan else alpha(cyan, 120));
        P.text(c, .micro, fmt(&nb, "F{d}", .{i + 1}), fx_ + 14, fy + 4, ink);
        // a gene strip
        for (0..G.n_dna) |k| c.e.rect(rect(fx_ + 40 + fi(k) * 9, fy - 4, 7, 8), alpha(geneCol(k), @intFromFloat(40 + 200 * d[k])), 1.5, c.r);
        if (i == 2) {
            // F3 varied again
            for (0..5) |j| {
                const gy = tr.y + 40 + fi(j) * ((tr.h - 60) / 4);
                const gx = tr.x + 560;
                P.curve(c, .{ fx_ + 150, fy }, .{ fx_ + 220, gy }, .{ gx - 10, gy }, 1.2, alpha(lime, 140));
                P.dot(c, gx, gy, 7, if (j == 1) lime else alpha(lime, 120));
                P.text(c, .micro, fmt(&nb, "F3.{d}", .{j + 1}), gx + 12, gy + 4, ink);
                const dd = P.familyDna(c, 10 + j);
                for (0..G.n_dna) |k| c.e.rect(rect(gx + 52 + fi(k) * 9, gy - 4, 7, 8), alpha(geneCol(k), @intFromFloat(40 + 200 * dd[k])), 1.5, c.r);
            }
        }
    }
    const notes = [_][]const u8{
        "Vary: 8 children around the pick (Atonality sets how far)",
        "Lock genes first: children keep them (the real locks)",
        "Compare: any two side by side, level-matched, A/B on one key",
        "Keep: to a snapshot slot, a new track, or replace (one undo step)",
        "the sample stays in the project as the family's root",
    };
    var ny = tr.y + 44;
    const nx = tr.x + tr.w - 420;
    for (notes) |s| {
        P.dot(c, nx, ny - 4, 2, cyan);
        P.text(c, .micro, s, nx + 8, ny, dim);
        ny += 18;
    }
    // compare + customise the pick
    const cr = rect(nx - 8, ny + 8, 420, tr.y + tr.h - ny - 20);
    c.e.rect(cr, hex("#0a1017"), 5, c.r);
    P.text(c, .xs_medium, "F3  vs  F3.2", cr.x + 10, cr.y + 18, ink);
    chip(c, rect(cr.x + cr.w - 110, cr.y + 6, 46, 18), "A", true, cyan);
    chip(c, rect(cr.x + cr.w - 58, cr.y + 6, 46, 18), "B", false, lime);
    const fa = P.familyDna(c, 2);
    const fb = P.familyDna(c, 11);
    const rowh = @min(17, (cr.h - 36) / 12);
    for (0..G.n_dna) |k| {
        const yy = cr.y + 30 + fi(k) * rowh;
        P.text(c, .micro, G.dna[k].name, cr.x + 10, yy + 8, geneCol(k));
        const bx = cr.x + 100;
        const bw = cr.w - 150;
        c.e.rect(rect(bx, yy + 2, bw, 6), hex("#1a2531"), 3, c.r);
        P.dot(c, bx + bw * fa[k], yy + 5, 4, cyan);
        P.dot(c, bx + bw * fb[k], yy + 5, 4, lime);
        c.e.segment(bx + bw * fa[k], yy + 5, bx + bw * fb[k], yy + 5, 1.5, alpha(ink, 90), c.r);
        lockGlyph(c, cr.x + cr.w - 30, yy, c.locked(k));
    }
}

// ------------------------------------------------------------------ 5 the orb journey

fn journey(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    title(c, "Orb journey", "the Specimen lives on its track as an orb; open it to work; results land back on the timeline");
    // a slice of the arrangement
    const ar = rect(r.x + 20, r.y + 56, r.w - 40, 250);
    panel(c, ar, "");
    const head_w: f32 = 170;
    const tracks = [_]struct { n: []const u8, col: Rgba }{ .{ .n = "Drums", .col = amber }, .{ .n = "Specimen", .col = cyan }, .{ .n = "Bass", .col = violet }, .{ .n = "F3 (harvest)", .col = lime } };
    const th = (ar.h - 30) / 4;
    for (0..16) |b| {
        const bx = ar.x + head_w + fi(b) * (ar.w - head_w - 10) / 16;
        c.e.rect(rect(bx, ar.y + 6, 1, ar.h - 12), hex("#16202b"), 0, c.r);
        if (b % 4 == 0) P.text(c, .micro, fmt(&nb, "{d}", .{b / 4 * 4 + 1}), bx + 3, ar.y + 18, dim);
    }
    for (tracks, 0..) |t, i| {
        const ty = ar.y + 24 + fi(i) * th;
        c.e.rect(rect(ar.x + 6, ty + 2, head_w - 12, th - 4), hex("#121b25"), 4, c.r);
        c.e.rect(rect(ar.x + 6, ty + 2, 3, th - 4), t.col, 1.5, c.r);
        P.text(c, .micro, t.n, ar.x + 16, ty + 16, ink);
        const lane_x = ar.x + head_w;
        const lane_w = ar.w - head_w - 10;
        switch (i) {
            0 => for (0..4) |q| clipBox(c, rect(lane_x + fi(q) * lane_w / 4 + 2, ty + 4, lane_w / 4 - 4, th - 8), t.col, "beat"),
            1 => {
                // the orb on the header, breathing, its helix inside
                orbFace(c, ar.x + head_w - 34, ty + th / 2, th / 2 - 4);
                clipBox(c, rect(lane_x + 2, ty + 4, lane_w * 0.5 - 4, th - 8), t.col, "Specimen notes");
                clipBox(c, rect(lane_x + lane_w * 0.5 + 2, ty + 4, lane_w * 0.5 - 4, th - 8), t.col, "Specimen notes");
                // small orbs on the clips: the genome state each clip plays
                P.dot(c, lane_x + lane_w * 0.5 - 14, ty + 14, 6, alpha(cyan, 200));
                P.dot(c, lane_x + lane_w - 14, ty + 14, 6, alpha(lime, 200));
            },
            2 => clipBox(c, rect(lane_x + 2, ty + 4, lane_w - 4, th - 8), t.col, "bass"),
            else => {
                audioBox(c, rect(lane_x + lane_w * 0.5 + 2, ty + 4, lane_w * 0.25 - 4, th - 8), t.col, "F3 render");
                P.text(c, .micro, "dropped from the workspace", lane_x + lane_w * 0.75 + 8, ty + 16, lime);
            },
        }
    }
    // storyboard: five frames
    const sy = ar.y + ar.h + 16;
    const fw = (r.w - 40 - 4 * 12) / 5;
    const fh = r.y + r.h - sy - 20;
    const frames = [_]struct { t: []const u8, fn_: []const u8, d: []const u8 }{
        .{ .t = "1  The orb breathes", .fn_ = "= playing state", .d = "size = level, ring = Grow All,\nhelix twist = Atonality,\nglints = notes on branches" },
        .{ .t = "2  Open it", .fn_ = "= Lab opens on this device", .d = "double-click the orb: the area\nbecomes the workspace; Esc\ngoes back (the same device)" },
        .{ .t = "3  Feed / grow / cross", .fn_ = "= Learn, Grow All, Breed", .d = "drop a sample on it, pull a\nbranch out, cross with a\nneighbour orb" },
        .{ .t = "4  Harvest", .fn_ = "= snapshot / render / new track", .d = "a ripe variation detaches as\na small orb (a snapshot slot)\nor a rendered clip" },
        .{ .t = "5  Back on the timeline", .fn_ = "= a clip or a slot recall", .d = "drop it on a lane: a MIDI clip\nthat recalls that slot, or the\nrendered audio" },
    };
    for (frames, 0..) |f, i| {
        const fr = rect(r.x + 20 + fi(i) * (fw + 12), sy, fw, fh);
        panel(c, fr, "");
        P.text(c, .xs_medium, f.t, fr.x + 10, fr.y + 18, ink);
        P.text(c, .micro, f.fn_, fr.x + 10, fr.y + 33, cyan);
        const ocx = fr.x + fr.w / 2;
        const ocy = fr.y + 44 + (fh - 120) / 2;
        const orr = @min(fw, fh - 120) * 0.3;
        switch (i) {
            0 => orbFace(c, ocx, ocy, orr),
            1 => {
                orbFace(c, ocx - orr * 0.9, ocy, orr * 0.55);
                c.e.segment(ocx - orr * 0.2, ocy, ocx + orr * 0.25, ocy, 2, cyan, c.r);
                const wr = rect(ocx + orr * 0.35, ocy - orr * 0.8, orr * 1.2, orr * 1.6);
                c.e.rect(wr, hex("#0a1017"), 4, c.r);
                prim.shape(c.e, wr, cyan, .{ .corner = @splat(.round), .size = @splat(4), .stroke = 1 }, c.r);
                for (0..3) |q| c.e.rect(rect(wr.x + 6, wr.y + 8 + fi(q) * 9, wr.w * (0.3 + 0.12 * fi(q)), 4), alpha(geneCol(q * 4), 160), 2, c.r);
                const mh: P.Helix = .{ .axis = .{ .line = .{ .x0 = wr.x + 8, .y0 = wr.y + wr.h * 0.62, .x1 = wr.x + wr.w - 8, .y1 = wr.y + wr.h * 0.62 } }, .amp = wr.h * 0.16, .turns = 2, .phase = 0.5 };
                P.strands(c, mh, .{ .col = .{ cyan, amber }, .w = 1.5, .n = 70 }, false);
                P.strands(c, mh, .{ .col = .{ cyan, amber }, .w = 1.5, .n = 70 }, true);
            },
            2 => {
                orbFace(c, ocx, ocy, orr * 0.8);
                for (0..5) |q| {
                    const a = fi(q) / 5 * std.math.tau + 0.3;
                    const ex = ocx + orr * 1.4 * @cos(a);
                    const ey = ocy + orr * 1.1 * @sin(a);
                    c.e.segment(ocx + orr * 0.8 * @cos(a), ocy + orr * 0.8 * @sin(a), ex, ey, 1.5, branchHue(q * 2), c.r);
                    P.dot(c, ex, ey, 4, branchHue(q * 2));
                }
            },
            3 => {
                orbFace(c, ocx - orr * 0.4, ocy, orr * 0.8);
                prim.orb(c.e, ocx + orr * 0.9, ocy + orr * 0.5, orr * 0.35, hex("#1f6b2a"), .{ .look = .alien, .level = 0.7, .glow = 5, .core = alpha(lime, 160) }, c.r);
            },
            else => {
                const lr = rect(fr.x + 12, ocy - 10, fr.w - 24, 22);
                c.e.rect(lr, hex("#121b25"), 3, c.r);
                clipBox(c, rect(lr.x + lr.w * 0.35, lr.y + 2, lr.w * 0.45, lr.h - 4), lime, "F3");
                prim.orb(c.e, lr.x + lr.w * 0.35 + 8, lr.y - 18, 9, hex("#1f6b2a"), .{ .look = .alien, .level = 0.7, .glow = 4 }, c.r);
                c.e.segment(lr.x + lr.w * 0.35 + 8, lr.y - 9, lr.x + lr.w * 0.35 + 8, lr.y + 1, 1.5, lime, c.r);
            },
        }
        var ly = fr.y + fh - 52;
        var it = std.mem.splitScalar(u8, f.d, '\n');
        while (it.next()) |line| {
            P.text(c, .micro, line, fr.x + 10, ly, dim);
            ly += 14;
        }
    }
}

fn audioBox(c: *const Ctx, r: Rect, col: Rgba, s: []const u8) void {
    c.e.rect(r, alpha(col, 50), 3, c.r);
    c.e.rect(rect(r.x, r.y, r.w, 12), alpha(col, 150), 3, c.r);
    P.text(c, .micro, s, r.x + 4, r.y + 9.5, hex("#04070a"));
    var wv: [160]f32 = undefined;
    P.sampleWave(7, &wv);
    var lo: [160]f32 = undefined;
    var hi: [160]f32 = undefined;
    for (wv, 0..) |w, i| {
        const env = @abs(w) + 0.1 * @abs(@sin(fi(i) * 0.9));
        lo[i] = 0.5 + env * 0.45;
        hi[i] = 0.5 - env * 0.45;
    }
    const wr = rect(r.x + 2, r.y + 14, r.w - 4, r.h - 16);
    prim.plot(c.e, wr, &hi, alpha(col, 230), .{ .width = 1 }, c.r);
    prim.plot(c.e, wr, &lo, alpha(col, 230), .{ .width = 1 }, c.r);
}

fn clipBox(c: *const Ctx, r: Rect, col: Rgba, s: []const u8) void {
    c.e.rect(r, alpha(col, 50), 3, c.r);
    c.e.rect(rect(r.x, r.y, r.w, 12), alpha(col, 150), 3, c.r);
    P.text(c, .micro, s, r.x + 4, r.y + 9.5, hex("#04070a"));
    var h = P.hash(@intFromFloat(@abs(r.x * 13 + r.y)));
    var x = r.x + 4;
    while (x < r.x + r.w - 8) : (x += 9) {
        h = P.hash(h);
        const ny = r.y + 16 + P.unit(h) * (r.h - 22);
        c.e.rect(rect(x, ny, 6, 2.5), alpha(col, 220), 1, c.r);
    }
}

/// The compact face: a glass orb with the helix inside, a Grow ring and an Atonality tick.
pub fn orbFace(c: *const Ctx, x: f32, y: f32, rad: f32) void {
    // breath halo (still in renders: two soft rings)
    P.ring(c, x, y, rad * 1.22, 1, alpha(cyan, 40));
    P.ring(c, x, y, rad * 1.1, 1.5, alpha(cyan, 80));
    prim.orb(c.e, x, y, rad, hex("#0b3d52"), .{ .look = .alien, .level = 0.5, .swell = 0.03, .glow = 6, .core = alpha(cyan, 120) }, c.r);
    const h: P.Helix = .{ .axis = .{ .line = .{ .x0 = x - rad * 0.72, .y0 = y, .x1 = x + rad * 0.72, .y1 = y } }, .amp = rad * 0.38, .turns = 1.5 + 2 * c.aton, .phase = 0.6, .taper = 0.2 };
    P.strands(c, h, .{ .col = .{ cyan, amber }, .w = @max(1, rad / 14), .back = 50, .n = 60 }, false);
    for (0..G.n_dna) |k| {
        const s = P.rungS(k, G.n_dna);
        const a = h.pt(s, 0);
        const b = h.pt(s, 1);
        c.e.segment(a.x, a.y, b.x, b.y, @max(0.8, rad / 22), alpha(geneCol(k), 170), c.r);
    }
    P.strands(c, h, .{ .col = .{ cyan, amber }, .w = @max(1, rad / 14), .back = 50, .n = 60 }, true);
    prim.arc(c.e, x, y, rad + 4, 0, std.math.tau * c.grow, lime, .{ .thickness = 2, .round_caps = true }, c.r);
    const a = c.aton * std.math.tau;
    c.e.segment(x + (rad + 1) * @sin(a), y - (rad + 1) * @cos(a), x + (rad + 8) * @sin(a), y - (rad + 8) * @cos(a), 2, magenta, c.r);
}
