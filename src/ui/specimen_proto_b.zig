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
        4 => journey(c),
        else => P.rackScreen(c, .{ .panel = &rackPanel, .cabinet = alpha(hex("#bfefff"), 90), .socket = alpha(deep, 200), .ink = ink, .dim = dim, .on_cab = ink, .on_cab_dim = dim, .accent = lime, .variant = .ring }),
    }
}

fn glass(c: *const Ctx, r: Rect, rad: f32) void {
    prim.shape(c.e, r, alpha(hex("#000000"), 70), .{ .corner = @splat(.round), .size = @splat(rad), .glow = 10, .material = .shadow }, c.r);
    prim.shape(c.e, r, alpha(hex("#bfefff"), 70), .{ .corner = @splat(.round), .size = @splat(rad), .material = .glass, .mat = 0.9 }, c.r);
}
fn rackPanel(c: *const Ctx, r: Rect, ttl: []const u8) void {
    glass(c, r, 20);
    P.text(c, .xs_medium, ttl, r.x + 16, r.y + 24, ink);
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

// ------------------------------------------------------------------ 1 genome: the seed vault (reworked, D164)

fn genome(c: *const Ctx) void {
    const r = c.r;
    var nb: [160]u8 = undefined;
    const pl = &c.v.lab.play;
    heading(c, "Seed vault", fmt(&nb, "Specimen #{d}  ·  twelve genes as living orbs  ·  click an orb to read it, its cap to lock it", .{c.seed_a}));
    const top = r.y + 58;
    // ---- left: the specimen orb in its cradle, its 12 branches orbiting, the weather below
    const L = rect(r.x + 24, top, 360, r.h - 80);
    glass(c, L, 26);
    const ocx = L.x + L.w / 2;
    // proportional to the height (D164 round 2: works at a normal panel size)
    const orr = std.math.clamp((L.h - 330) * 0.42, 52, 96);
    const ocy = L.y + orr + 70;
    orbit(c, ocx, ocy, orr * 1.56, orr * 0.48, false);
    prim.shape(c.e, rect(ocx - 70, ocy + orr, 140, 22), alpha(hex("#ffffff"), 120), .{ .corner = @splat(.round), .size = @splat(11), .material = .gel, .mat = 1 }, c.r);
    P.orb3d(c, ocx, ocy, orr, .{ .col = hex("#21b3a8"), .level = 0.45 + 0.4 * c.grow, .core = alpha(lime, 120), .bubbles = 0.5, .sa = hex("#c4ff4a"), .sb = hex("#5fd4ff") });
    orbit(c, ocx, ocy, orr * 1.56, orr * 0.48, true);
    P.textC(c, .sm, fmt(&nb, "#{d}  x  #{d}", .{ c.seed_a, c.seed_b }), ocx, ocy + orr + 44, ink);
    P.textC(c, .micro, "12 branches orbit it; their size = how far each has grown", ocx, ocy + orr + 60, dim);
    const weather = [_]struct { n: []const u8, f: []const u8, v: f32, col: Rgba }{
        .{ .n = "Climate", .f = "Atonality", .v = c.aton, .col = coral },
        .{ .n = "Sunlight", .f = "Grow All", .v = c.grow, .col = sun },
        .{ .n = "Pollen", .f = "Mutate", .v = c.mutate, .col = violet },
        .{ .n = "Graft", .f = "Morph A>B", .v = c.morph, .col = sky },
    };
    var y = ocy + orr + 78;
    for (weather) |w| {
        P.text(c, .xs_medium, w.n, L.x + 22, y + 10, ink);
        P.text(c, .micro, w.f, L.x + 22, y + 23, dim);
        const tr = rect(L.x + 112, y + 4, L.w - 176, 16);
        prim.shape(c.e, tr, alpha(deep, 180), .{ .corner = @splat(.round), .size = @splat(8) }, c.r);
        prim.shape(c.e, rect(tr.x, tr.y, @max(16, tr.w * w.v), tr.h), w.col, .{ .corner = @splat(.round), .size = @splat(8), .material = .gel, .mat = 1 }, c.r);
        P.textR(c, .micro, fmt(&nb, "{d:.0}%", .{w.v * 100}), L.x + L.w - 20, y + 16, ink);
        y += 32;
    }
    y += 4;
    P.text(c, .micro, "SEED TRAY (snapshot slots)", L.x + 22, y + 8, dim);
    y += 24;
    for (0..6) |i| {
        const used = c.dev.slots[i].used or i < 2;
        const sx = L.x + 46 + fi(i) * 54;
        if (used) P.orb3d(c, sx, y + 14, 17, .{ .col = branchHue(i * 2), .level = 0.6, .helix = false, .bubbles = 0.2 }) else {
            prim.shape(c.e, rect(sx - 17, y - 3, 34, 34), alpha(hex("#ffffff"), 40), .{ .corner = @splat(.round), .size = @splat(17), .material = .bubble, .mat = 0.8 }, c.r);
        }
    }
    // ---- middle: three glass trays, one orb per gene
    const mx = L.x + L.w + 18;
    const rw: f32 = 320;
    const mw = r.x + r.w - 24 - rw - 18 - mx;
    var by = top;
    const avail = r.h - 80;
    for (0..3) |b| {
        const hh = avail * (if (b == 2) @as(f32, 0.28) else 0.36) - 10;
        tray(c, rect(mx, by, mw, hh), b);
        by += hh + 14;
    }
    // ---- right: the picked gene
    const R = rect(r.x + r.w - 24 - rw, top, rw, r.h - 80);
    glass(c, R, 26);
    const k = pl.gene;
    P.orb3d(c, R.x + 58, R.y + 62, 36, .{ .col = geneCol(k), .level = 0.1 + 0.85 * c.dna[k], .helix = false, .bubbles = 0.3 });
    P.text(c, .xl, G.dna[k].name, R.x + 108, R.y + 56, ink);
    P.text(c, .sm, P.geneText(c, k, c.dna[k], &nb), R.x + 108, R.y + 78, geneCol(k));
    var yy = R.y + 120;
    const pr = rect(R.x + 18, yy, R.w - 36, 84);
    well(c, pr, 14);
    var ys: [64]f32 = undefined;
    switch (k) {
        0, 1 => P.envelope(c, &ys),
        10, 11 => P.filterCurve(c, &ys),
        else => for (&ys, 0..) |*q, i| {
            q.* = 0.5 - 0.38 * @sin(fi(i) / 63 * std.math.tau * (1 + 3 * c.dna[k]));
        },
    }
    prim.plot(c.e, pr.inset(10), &ys, geneCol(k), .{ .mode = .fill, .fill = 0.25, .width = 2.4, .glow = 4 }, c.r);
    yy += 100;
    // seed / partner / branches / now on one gel rail
    const rl = rect(R.x + 22, yy, R.w - 44, 12);
    prim.shape(c.e, rl, alpha(deep, 180), .{ .corner = @splat(.round), .size = @splat(6) }, c.r);
    const sp = P.branchSpan(c, k);
    prim.shape(c.e, rect(rl.x + rl.w * sp[0], rl.y, @max(12, rl.w * (sp[1] - sp[0])), rl.h), alpha(geneCol(k), 150), .{ .corner = @splat(.round), .size = @splat(6), .material = .gel, .mat = 0.8 }, c.r);
    c.e.rect(rect(rl.x + rl.w * c.base[k] - 1, rl.y - 4, 2, rl.h + 8), ink, 1, c.r);
    c.e.rect(rect(rl.x + rl.w * c.partner[k] - 1, rl.y - 3, 2, rl.h + 6), sun, 1, c.r);
    P.orb3d(c, rl.x + rl.w * c.dna[k], rl.y + 6, 9, .{ .col = geneCol(k), .level = 0.6, .helix = false, .shadow = false, .bubbles = 0 });
    yy += 30;
    P.text(c, .micro, "white = seed  ·  gold = partner  ·  band = branches  ·  orb = now", R.x + 22, yy, dim);
    yy += 30;
    P.text(c, .xs_medium, "grows with", R.x + 22, yy, ink);
    for (P.topCoupled(c, k), 0..) |j, i| {
        const w = c.coupling(k, j);
        const gx = R.x + 56 + fi(i) * 92;
        P.orb3d(c, gx, yy + 34, 13 + 7 * @abs(w), .{ .col = geneCol(j), .level = c.dna[j], .helix = false, .bubbles = 0.1 });
        P.textC(c, .micro, P.short[j], gx, yy + 66, ink);
        P.textC(c, .micro, fmt(&nb, "{d:.2}", .{w}), gx, yy + 79, if (w > 0) lime else coral);
    }
    yy += 104;
    P.text(c, .xs_medium, "on each branch", R.x + 22, yy, ink);
    for (0..12) |b| {
        const d = c.branchDna(b);
        const bx = R.x + 30 + fi(b) * ((R.w - 60) / 11);
        c.e.rect(rect(bx - 1, yy + 12, 2, 40), alpha(ink, 50), 1, c.r);
        P.dot(c, bx, yy + 52 - 40 * d[k], 4.5, branchHue(b));
    }
}

/// The 12 branches as small orbs on a tilted orbit around (x, y): back half first, front after.
fn orbit(c: *const Ctx, x: f32, y: f32, rx: f32, ry: f32, front: bool) void {
    if (!front) {
        var prev: [2]f32 = .{ x + rx, y };
        for (1..73) |i| {
            const a = fi(i) / 72 * std.math.tau;
            const q = [2]f32{ x + rx * @cos(a), y + ry * @sin(a) };
            c.e.segment(prev[0], prev[1], q[0], q[1], 1.2, alpha(hex("#ffffff"), if (@sin(a) > 0) 120 else 50), c.r);
            prev = q;
        }
    }
    for (0..G.n_branch) |b| {
        const a = fi(b) / 12.0 * std.math.tau + 0.3;
        const z = @sin(a);
        if ((z > 0) != front) continue;
        const bx = x + rx * @cos(a);
        const by = y + ry * z;
        const sc = 0.7 + 0.3 * (z + 1) / 2;
        const rad = (6 + 9 * G.branchDist(c.grow, b)) * sc;
        P.orb3d(c, bx, by, rad, .{ .col = branchHue(b), .level = 0.6, .helix = false, .bubbles = 0, .shadow = false });
        if (c.v.lab.play.note == b) P.ring(c, bx, by, rad + 4, 1.5, lime);
        P.textC(c, .micro, P.note_names[b], bx, by - rad - 4, alpha(ink, if (front) 255 else 150));
        P.hot(c, P.Id.note0 + @as(u8, @intCast(b)), rect(bx - rad - 3, by - rad - 3, 2 * rad + 6, 2 * rad + 6));
    }
}

fn tray(c: *const Ctx, r: Rect, b: usize) void {
    var nb: [32]u8 = undefined;
    const pl = &c.v.lab.play;
    glass(c, r, 22);
    P.text(c, .xs_medium, G.bands[b], r.x + 20, r.y + 24, ink);
    var n: usize = 0;
    for (G.dna) |gn| {
        if (gn.band == b) n += 1;
    }
    const pw = (r.w - 24) / fi(n);
    const rad = @min(pw * 0.26, (r.h - 90) * 0.42);
    var i: usize = 0;
    for (G.dna, 0..) |gn, k| if (gn.band == b) {
        const x = r.x + 12 + pw * (fi(i) + 0.5);
        const y = r.y + 38 + rad + 6;
        // the gel cup it sits in
        prim.shape(c.e, rect(x - rad * 0.9, y + rad * 0.72, rad * 1.8, rad * 0.5), alpha(hex("#ffffff"), 110), .{ .corner = @splat(.round), .size = @splat(rad * 0.25), .material = .gel, .mat = 1 }, c.r);
        if (pl.gene == k) prim.shape(c.e, rect(x - rad - 8, y - rad - 8, 2 * rad + 16, 2 * rad + 16), alpha(lime, 90), .{ .corner = @splat(.round), .size = @splat(rad + 8), .glow = 10, .stroke = 2 }, c.r);
        const dm = c.dna[k] - c.premut[k];
        P.orb3d(c, x, y, rad, .{ .col = geneCol(k), .level = 0.08 + 0.86 * c.dna[k], .helix = false, .bubbles = if (@abs(dm) > 0.004) 0.7 else 0.15, .shadow = false, .core = if (c.edit(k) != 0) alpha(hex("#ffffff"), 90) else null });
        P.hot(c, P.Id.vial0 + @as(u8, @intCast(k)), rect(x - rad, y - rad, 2 * rad, 2 * rad));
        // the lock: a frosted cap over the orb
        const cap = rect(x + rad * 0.45, y - rad - 6, 22, 22);
        if (P.sealedK(c, k)) {
            prim.shape(c.e, rect(x - rad - 4, y - rad - 4, 2 * rad + 8, 2 * rad + 8), alpha(hex("#ffffff"), 60), .{ .corner = @splat(.round), .size = @splat(rad + 4), .material = .glass, .mat = 1 }, c.r);
            prim.shape(c.e, cap, hex("#ffffff"), .{ .corner = @splat(.round), .size = @splat(11), .material = .gel, .mat = 1 }, c.r);
        } else prim.shape(c.e, cap, alpha(hex("#ffffff"), 70), .{ .corner = @splat(.round), .size = @splat(11), .material = .bubble, .mat = 1 }, c.r);
        c.e.rect(rect(cap.x + 7, cap.y + 10, 8, 6), if (P.sealedK(c, k)) deep else alpha(ink, 180), 1.5, c.r);
        prim.arc(c.e, cap.x + 11, cap.y + 10, 3, -std.math.pi / 2.0, std.math.pi / 2.0, if (P.sealedK(c, k)) deep else alpha(ink, 180), .{ .thickness = 1.3 }, c.r);
        P.hot(c, P.Id.seal0 + @as(u8, @intCast(k)), cap);
        P.textC(c, .xs_medium, gn.name, x, y + rad + 34, ink);
        P.textC(c, .micro, P.geneText(c, k, c.dna[k], &nb), x, y + rad + 48, geneCol(k));
        // a slim gel rail: seed tick, partner tick, now
        const rl = rect(x - pw * 0.36, y + rad + 56, pw * 0.72, 6);
        if (rl.y + 10 < r.y + r.h) {
            prim.shape(c.e, rl, alpha(deep, 160), .{ .corner = @splat(.round), .size = @splat(3) }, c.r);
            prim.shape(c.e, rect(rl.x, rl.y, @max(6, rl.w * c.dna[k]), rl.h), geneCol(k), .{ .corner = @splat(.round), .size = @splat(3), .material = .gel, .mat = 1 }, c.r);
            c.e.rect(rect(rl.x + rl.w * c.base[k] - 0.75, rl.y - 3, 1.5, rl.h + 6), ink, 0, c.r);
            c.e.rect(rect(rl.x + rl.w * c.partner[k] - 0.75, rl.y - 3, 1.5, rl.h + 6), sun, 0, c.r);
        }
        i += 1;
    };
}

// ------------------------------------------------------------------ 2 helix: the glass tower (reworked, D164)

/// A glossy glass tube strand: back half or front half of both strands of `h`.
fn tubes(c: *const Ctx, h: P.Helix, cols: [2]Rgba, w: f32, front: bool) void {
    const n: usize = 260;
    for (0..2) |wi| {
        const which: u1 = @intCast(wi);
        var prev = h.pt(0, which);
        for (1..n + 1) |i| {
            const q = h.pt(fi(i) / fi(n), which);
            const z = (prev.z + q.z) / 2;
            if ((z >= 0) == front) {
                const k = (z + 1) / 2;
                const ww = w * (0.6 + 0.4 * k);
                const base = tk.mix(cols[wi], hex("#04202a"), (1 - k) * 0.55);
                c.e.segment(prev.x, prev.y, q.x, q.y, ww, alpha(tk.mix(base, hex("#000000"), 0.35), 255), c.r);
                c.e.segment(prev.x, prev.y, q.x, q.y, ww * 0.72, base, c.r);
                c.e.segment(prev.x - ww * 0.18, prev.y - ww * 0.12, q.x - ww * 0.18, q.y - ww * 0.12, ww * 0.22, alpha(hex("#ffffff"), @intFromFloat(70 + 150 * k)), c.r);
            }
            prev = q;
        }
    }
}

fn helix(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    const pl = &c.v.lab.play;
    heading(c, "The glass helix", "a living double helix in glass tubes; genes ride the rungs, the twelve branches orbit it  ·  click a rung or a branch");
    const cx = r.x + r.w * 0.44;
    const top = r.y + 90;
    const bot = r.y + r.h - 110;
    const h: P.Helix = .{ .axis = .{ .line = .{ .x0 = cx, .y0 = bot, .x1 = cx, .y1 = top } }, .amp = 74, .turns = 2 + 3 * c.aton, .phase = 0.3, .taper = 0.1 };
    // the pedestal: a gel dais with the specimen orb sunk into it
    prim.shape(c.e, rect(cx - 170, bot + 22, 340, 40), alpha(hex("#ffffff"), 130), .{ .corner = @splat(.round), .size = @splat(20), .material = .gel, .mat = 1, .glow = 12 }, c.r);
    // the branch orbit around the middle of the tower: back half behind the helix
    const oy = (top + bot) / 2;
    orbit(c, cx, oy, 250, 60, false);
    tubes(c, h, .{ hex("#2fd6a0"), hex("#5fd4ff") }, 13, false);
    for (0..G.n_dna) |k| {
        const s = P.rungS(k, G.n_dna);
        const a = h.pt(s, 0);
        const b = h.pt(s, 1);
        const col = geneCol(k);
        // the rung: a thin glass rod
        c.e.segment(a.x, a.y, b.x, b.y, 5, alpha(hex("#ffffff"), 90), c.r);
        c.e.segment(a.x, a.y, a.x + (b.x - a.x) * c.dna[k], a.y + (b.y - a.y) * c.dna[k], 3.5, col, c.r);
        // the gene orb on strand A, the partner's bead on strand B
        const z = (a.z + 1) / 2;
        P.orb3d(c, a.x, a.y, 9 + 6 * z, .{ .col = col, .level = 0.1 + 0.85 * c.dna[k], .helix = false, .bubbles = 0, .shadow = false });
        P.orb3d(c, b.x, b.y, 5 + 3 * (b.z + 1) / 2, .{ .col = sun, .level = 0.1 + 0.85 * c.partner[k], .helix = false, .bubbles = 0, .shadow = false });
        const mx = (a.x + b.x) / 2;
        const my = (a.y + b.y) / 2;
        if (P.sealedK(c, k)) prim.shape(c.e, rect(mx - 14, my - 14, 28, 28), alpha(hex("#ffffff"), 110), .{ .corner = @splat(.round), .size = @splat(14), .material = .glass, .mat = 1, .stroke = 2.5 }, c.r);
        if (pl.gene == k) P.ring(c, mx, my, 22, 2, lime);
        const dm = c.dna[k] - c.premut[k];
        if (@abs(dm) > 0.004) for (0..5) |q| {
            const ang = fi(q) * 1.25 + fi(k);
            prim.shape(c.e, rect(a.x + 18 * @cos(ang) - 2.5, a.y + 18 * @sin(ang) - 2.5, 5, 5), alpha(violet, 220), .{ .corner = @splat(.round), .size = @splat(2.5), .material = .bubble, .mat = 1 }, c.r);
        };
        P.hot(c, P.Id.vial0 + @as(u8, @intCast(k)), rect(@min(a.x, b.x) - 10, my - 12, @abs(a.x - b.x) + 20, 24));
        // the label, always on the outer side
        const lx = cx + 110;
        P.text(c, .micro, G.dna[k].name, lx, my - 1, if (pl.gene == k) lime else col);
        P.text(c, .micro, P.geneText(c, k, c.dna[k], &nb), lx + 84, my - 1, ink);
        c.e.segment(@max(a.x, b.x) + 8, my, lx - 6, my - 4, 0.8, alpha(ink, 70), c.r);
    }
    tubes(c, h, .{ hex("#2fd6a0"), hex("#5fd4ff") }, 13, true);
    orbit(c, cx, oy, 250, 60, true);
    P.orb3d(c, cx, bot + 20, 40, .{ .col = hex("#21b3a8"), .level = 0.5 + 0.3 * c.grow, .core = alpha(lime, 120), .sa = hex("#c4ff4a"), .sb = hex("#5fd4ff") });
    P.orb3d(c, cx, top - 14, 16, .{ .col = lime, .level = 0.7, .helix = false, .bubbles = 0.4 });
    P.textC(c, .micro, "the growing tip", cx, top - 36, dim);
    // lineage: a chain of ancestor orbs on a glass stem, bottom left
    const anc = [_][]const u8{ "#1", "#1 x #2", "F3 learned", "F3 + pollen", "now" };
    for (anc, 0..) |a, i| {
        const ax = r.x + 70 + fi(i) * 62;
        const ay = r.y + r.h - 70 - @sin(fi(i) / 4 * std.math.pi) * 26;
        if (i > 0) {
            const px = r.x + 70 + fi(i - 1) * 62;
            const py = r.y + r.h - 70 - @sin(fi(i - 1) / 4 * std.math.pi) * 26;
            c.e.segment(px, py, ax, ay, 4, alpha(hex("#ffffff"), 110), c.r);
        }
        P.orb3d(c, ax, ay, if (i == anc.len - 1) 16 else 11, .{ .col = if (i == anc.len - 1) hex("#21b3a8") else hex("#7fb8c8"), .level = 0.55, .helix = false, .bubbles = 0, .shadow = false });
        P.textC(c, .micro, a, ax, ay + 28, ink);
    }
    P.text(c, .micro, "ANCESTORS (click to step back)", r.x + 40, r.y + r.h - 124, dim);
    _ = P.newTag(c, r.x + 236, r.y + r.h - 124, lime);
    // right: the picked branch and how to read the tower
    const R = rect(r.x + r.w - 330, r.y + 70, 306, r.h - 90);
    glass(c, R, 22);
    const b = pl.note;
    P.orb3d(c, R.x + 44, R.y + 46, 22, .{ .col = branchHue(b), .level = 0.6, .helix = false });
    P.text(c, .xl, fmt(&nb, "Branch {s}", .{P.note_names[b]}), R.x + 78, R.y + 44, ink);
    P.text(c, .micro, fmt(&nb, "grown {d:.0}%  ·  Branches: {s}", .{ G.branchDist(c.grow, b) * 100, core.fx.branch_modes[@intFromEnum(c.mode)] }), R.x + 78, R.y + 60, dim);
    const bd = c.branchDna(b);
    var yy = R.y + 90;
    for (0..G.n_dna) |k| {
        P.text(c, .micro, G.dna[k].name, R.x + 18, yy + 8, ink);
        const tr = rect(R.x + 112, yy, R.w - 132, 10);
        prim.shape(c.e, tr, alpha(deep, 170), .{ .corner = @splat(.round), .size = @splat(5) }, c.r);
        prim.shape(c.e, rect(tr.x, tr.y, @max(10, tr.w * bd[k]), tr.h), geneCol(k), .{ .corner = @splat(.round), .size = @splat(5), .material = .gel, .mat = 1 }, c.r);
        c.e.rect(rect(tr.x + tr.w * c.dna[k] - 0.75, tr.y - 3, 1.5, tr.h + 6), ink, 0, c.r);
        yy += 19;
    }
    yy += 16;
    const rows = [_][2][]const u8{
        .{ "gene orb", "its value (fill); drag it" },
        .{ "gold bead", "the partner's value" },
        .{ "frosted ring", "a lock (click the rung)" },
        .{ "violet bubbles", "what Mutate moved" },
        .{ "twist", "Atonality: 2 + 3 x a turns" },
        .{ "orbiting orbs", "the 12 branches (size = growth)" },
    };
    for (rows) |row| {
        P.text(c, .micro, row[0], R.x + 18, yy, ink);
        P.text(c, .micro, row[1], R.x + 118, yy, dim);
        yy += 17;
    }
}

// ------------------------------------------------------------------ 3 network: roots and weather

/// Greenhouse weather -> the prototype's source index.
const src_map = [_]u8{ 0, 1, 2, 4, 3, 5, 6 };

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
        .{ .n = "Breeze", .f = "Mod wheel", .col = violet, .real = false },
        .{ .n = "Seeds", .f = "Note dice", .col = lime, .real = false },
    };
    const sy = r.y + 120;
    var sx: [srcs.len]f32 = undefined;
    for (srcs, 0..) |s, i| {
        sx[i] = r.x + 120 + fi(i) * (r.w - 560) / fi(srcs.len - 1);
        P.orb3d(c, sx[i], sy, 22, .{ .col = s.col, .level = 0.7, .helix = false, .bubbles = 0.2 });
        if (c.v.lab.play.src == src_map[i]) P.ring(c, sx[i], sy, 30, 2, lime);
        P.hot(c, P.Id.src0 + src_map[i], rect(sx[i] - 28, sy - 28, 56, 90));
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
    var routes: [64]struct { s: usize, g: usize, d: f32 } = undefined;
    var n_rt: usize = 0;
    for (src_map, 0..) |ps, i| for (0..G.n_dna) |g| if ((c.v.lab.play.routes[ps] >> @intCast(g)) & 1 != 0 and n_rt < routes.len) {
        routes[n_rt] = .{ .s = i, .g = g, .d = if (c.v.lab.play.src == ps) 0.9 else 0.4 };
        n_rt += 1;
    };
    for (routes[0..n_rt]) |rt| {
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
        P.orb3d(c, pos[k][0], pos[k][1], 20, .{ .col = geneCol(k), .level = 0.08 + 0.86 * c.dna[k], .helix = false, .bubbles = 0.1, .shadow = false });
        P.hot(c, P.Id.route0 + @as(u8, @intCast(@as(usize, c.v.lab.play.src) * 12 + k)), rect(pos[k][0] - 22, pos[k][1] - 22, 44, 44));
        if (P.sealedK(c, k)) {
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
    const knobs = [_][]const u8{ "Depth", "Curve (later)", "Smooth (later)", "Range (later)" };
    for (knobs, 0..) |kn, i| {
        const kx = R.x + 46 + fi(i) * 70;
        const ky = R.y + 206;
        const kv = P.knobValue(c, i);
        prim.orb(c.e, kx, ky, 20, hex("#d6f6ff"), .{ .look = .aero, .level = kv }, c.r);
        prim.arc(c.e, kx, ky, 26, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * kv, if (i == 0) hex("#7fc8ff") else alpha(ink, 60), .{ .thickness = 3, .round_caps = true }, c.r);
        P.textC(c, .micro, kn, kx, ky + 42, ink);
        if (i == 0) P.depthKnob(c, kx, ky, 26, ink);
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
    P.text(c, .micro, P.learnedName(c), L.x + 18, wr.y + wr.h + 18, dim);
    gel(c, rect(L.x + 16, wr.y + wr.h + 30, 92, 26), if (c.v.lab.play.poured) "Tasted" else "Drop", c.v.lab.play.poured, lime);
    P.hot(c, P.Id.sample, rect(L.x + 16, wr.y + wr.h + 30, 92, 26));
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
        const pick = i == c.v.lab.play.pick;
        P.hot(c, P.Id.bottle0 + @as(u8, @intCast(i)), rect(fx_ - 34, fy - 34, 68, 68));
        const strata = [_]prim.Stratum{ .{ .color = alpha(leaf, 220), .frac = 0.15 + 0.3 * d[0] }, .{ .color = alpha(sun, 210), .frac = 0.15 + 0.3 * d[7] }, .{ .color = alpha(sky, 210), .frac = 0.1 + 0.3 * d[10] } };
        if (pick) P.ring(c, fx_, fy, 44, 3, lime);
        _ = strata;
        P.orb3d(c, fx_, fy, 32, .{ .col = branchHue(i * 5 % 12), .level = 0.35 + 0.55 * d[1], .core = alpha(geneCol(7), @intFromFloat(60 + 160 * d[7])), .helix = pick });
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
        if (P.sealedK(c, k)) P.ring(c, R.x + R.w - 28, yy2 + 7, 6, 1.5, lock_c) else P.ring(c, R.x + R.w - 28, yy2 + 7, 6, 1, alpha(ink, 70));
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
                P.text(c, .micro, "or into the rack (6)", lx + lw * 0.84, ty + th / 2 + 4, deep);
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
    P.stepButtons(c, r.x + r.w - 212, r.y + 22, lime, deep);
    P.floatButtons(c, r.x + r.w - 430, r.y + 22, coral, deep);
    if (c.v.lab.play.step >= 3) {
        // the fruit floated onto the Specimen's MIDI clip, and (step 5) onto the harvest lane
        const lx = ar.x + head_w;
        const lw = ar.w - head_w - 14;
        P.orb3d(c, lx + 30, ar.y + 12 + th * 1.5, 13, .{ .col = coral, .level = 0.6, .helix = false });
        P.text(c, .micro, "F3 floated onto this clip", lx + 50, ar.y + 12 + th * 1.5 + 4, deep);
        if (c.v.lab.play.step >= 4) P.orb3d(c, lx + lw * 0.62 + 14, ar.y + 12 + th * 3.5, 13, .{ .col = coral, .level = 0.6, .helix = false });
    }
    for (steps, 0..) |s, i| {
        const sr = rect(s.x, s.y - 18, 340, 50);
        glass(c, sr, 16);
        if (@min(c.v.lab.play.step, 4) == i) prim.shape(c.e, sr, lime, .{ .corner = @splat(.round), .size = @splat(16), .stroke = 2, .glow = 8 }, c.r);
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
    P.ring(c, x, y, rad * 1.28, 1, alpha(hex("#ffffff"), 60));
    P.ring(c, x, y, rad * 1.14, 1.5, alpha(hex("#ffffff"), 100));
    P.orb3d(c, x, y, rad, .{ .col = hex("#21b3a8"), .level = 0.5 + 0.3 * c.grow, .core = alpha(lime, 120), .bubbles = 0.5, .sa = hex("#c4ff4a"), .sb = hex("#5fd4ff") });
    prim.arc(c.e, x, y, rad + 5, 0, std.math.tau * c.grow, sun, .{ .thickness = 3, .round_caps = true }, c.r);
}
