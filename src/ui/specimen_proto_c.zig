//! Direction C, Athanor: the Specimen as a slow furnace on a technoalchemist's bench. Warm
//! obsidian, copper and brass, chamfered plates, 7-segment readouts and ember light; genes are
//! vials on a shelf, the helix is a ring around the crucible, the network is a sigil of pipes and
//! valves, learning is a transmutation. Every story step names its real synth function.
//! See specimen_proto.zig.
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

const obsidian = hex("#0d0a09");
const plate = hex("#1b1512");
const plate2 = hex("#241b16");
const copper = hex("#d08a4a");
const brass = hex("#e0b860");
const ember = hex("#ff6a3d");
const verdigris = hex("#4fc9a8");
const amethyst = hex("#a77bff");
const ink = hex("#f3e6d3");
const dim = hex("#a8907a");
const faint = hex("#5a463a");
const seal = hex("#c8323c");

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
fn branchHue(b: usize) Rgba {
    return tk.mix(brass, ember, fi(b % 6) / 6 + if (b >= 6) @as(f32, 0.0) else 0.0);
}

pub fn screen(c: *const Ctx, k: usize) void {
    P.gradient(c, c.r, hex("#17100d"), obsidian, 20);
    // ember glow from below
    prim.shape(c.e, rect(c.r.x + c.r.w * 0.2, c.r.y + c.r.h - 4, c.r.w * 0.6, 4), alpha(ember, 60), .{ .corner = @splat(.round), .size = @splat(2), .glow = 120 }, c.r);
    switch (k) {
        0 => genome(c),
        1 => helix(c),
        2 => network(c),
        3 => learn(c),
        else => journey(c),
    }
}

fn plateR(c: *const Ctx, r: Rect, ttl: []const u8) void {
    const st: prim.ShapeStyle = .{ .corner = @splat(.chamfer), .size = @splat(10) };
    var sh = st;
    sh.glow = 10;
    sh.material = .shadow;
    prim.shape(c.e, r, alpha(hex("#000000"), 150), sh, c.r);
    var g = st;
    g.material = .gradient;
    g.mat = 0.35;
    prim.shape(c.e, r, plate, g, c.r);
    var s = st;
    s.stroke = 1.2;
    prim.shape(c.e, r, alpha(copper, 110), s, c.r);
    for ([_][2]f32{ .{ r.x + 10, r.y + 10 }, .{ r.x + r.w - 10, r.y + 10 }, .{ r.x + 10, r.y + r.h - 10 }, .{ r.x + r.w - 10, r.y + r.h - 10 } }) |q| prim.screw(c.e, q[0], q[1], 6, hex("#3b2c22"), hex("#120d0a"), c.r);
    if (ttl.len > 0) {
        P.text(c, .micro, ttl, r.x + 22, r.y + 20, brass);
        c.e.rect(rect(r.x + 22, r.y + 26, r.w - 44, 1), alpha(copper, 70), 0, c.r);
    }
}
fn heading(c: *const Ctx, s: []const u8, sub: []const u8) void {
    P.text(c, .xl, s, c.r.x + 24, c.r.y + 36, brass);
    P.text(c, .sm, sub, c.r.x + 26 + c.e.measure(.xl, s) + 14, c.r.y + 35, dim);
}
fn lever(c: *const Ctx, r: Rect, s: []const u8, on: bool, col: Rgba) void {
    const st: prim.ShapeStyle = .{ .corner = @splat(.chamfer), .size = @splat(5), .material = .gradient, .mat = 0.5 };
    prim.shape(c.e, r, if (on) alpha(col, 200) else plate2, st, c.r);
    var s2 = st;
    s2.stroke = 1;
    s2.material = .flat;
    prim.shape(c.e, r, alpha(col, if (on) 255 else 120), s2, c.r);
    P.textC(c, .micro, s, r.x + r.w / 2, r.y + r.h / 2 + 3.5, if (on) obsidian else ink);
}
fn readout(c: *const Ctx, x: f32, y: f32, h: f32, s: []const u8, col: Rgba) f32 {
    var b: [24]u8 = undefined;
    return prim.seg7(c.e, x, y, h, digits(s, &b), col, .{ .off = alpha(col, 22), .glow = 3, .slant = 0.08 }, c.r);
}
/// Only what a 7-segment display can show (digits, '.', '-').
fn digits(s: []const u8, b: []u8) []const u8 {
    var n: usize = 0;
    for (s) |ch| {
        if (n >= b.len) break;
        if ((ch >= '0' and ch <= '9') or ch == '.' or ch == '-') {
            b[n] = ch;
            n += 1;
        } else if (ch == ':') break;
    }
    return b[0..n];
}

/// A vial (glass tube, rounded bottom) filled to `lv` with `col`; `sealed` = a wax seal (lock).
fn vial(c: *const Ctx, x: f32, y: f32, w: f32, h: f32, lv: f32, col: Rgba, sealed: bool) void {
    const body = rect(x - w / 2, y, w, h);
    // liquid
    const lh = (h - 6) * std.math.clamp(lv, 0, 1);
    prim.shape(c.e, rect(body.x + 3, body.y + h - 3 - lh, w - 6, lh), alpha(col, 210), .{ .corner = .{ .square, .square, .round, .round }, .size = .{ 0, 0, w / 2 - 3, w / 2 - 3 }, .glow = 6, .material = .gradient, .mat = 0.6 }, c.r);
    c.e.rect(rect(body.x + 3, body.y + h - 3 - lh, w - 6, 2), alpha(hex("#ffffff"), 90), 1, c.r);
    // glass
    prim.shape(c.e, body, alpha(hex("#fff4e0"), 40), .{ .corner = .{ .square, .square, .round, .round }, .size = .{ 0, 0, w / 2, w / 2 }, .material = .glass, .mat = 0.7 }, c.r);
    prim.shape(c.e, body, alpha(hex("#fff4e0"), 120), .{ .corner = .{ .square, .square, .round, .round }, .size = .{ 0, 0, w / 2, w / 2 }, .stroke = 1 }, c.r);
    // brass collar
    c.e.rect(rect(body.x - 3, body.y - 6, w + 6, 8), brass, 2, c.r);
    if (sealed) {
        P.dot(c, x, body.y - 9, 8, seal);
        P.dot(c, x - 2, body.y - 11, 2.5, alpha(hex("#ffffff"), 90));
    }
}

// ------------------------------------------------------------------ 1 genome: the shelf

fn genome(c: *const Ctx) void {
    const r = c.r;
    var nb: [64]u8 = undefined;
    heading(c, "Formula", fmt(&nb, "Specimen {d}  ·  twelve reagents on three shelves", .{c.seed_a}));
    const top = r.y + 58;
    // left: the crucible and its dials
    const L = rect(r.x + 24, top, 300, r.h - 80);
    plateR(c, L, "THE CRUCIBLE");
    const ccx = L.x + L.w / 2;
    const ccy = L.y + 140;
    for (0..3) |i| P.ring(c, ccx, ccy, 92 + fi(i) * 8, 1, alpha(copper, 60 - @as(u8, @intCast(i)) * 15));
    prim.arc(c.e, ccx, ccy, 96, 0, std.math.tau * c.grow, brass, .{ .thickness = 4, .round_caps = true, .glow = 4 }, c.r);
    prim.arc(c.e, ccx, ccy, 86, 0, std.math.tau, alpha(faint, 200), .{ .thickness = 1, .tick_step = std.math.tau / 48.0, .tick_w = 1 }, c.r);
    prim.orb(c.e, ccx, ccy, 68, hex("#6b2a12"), .{ .look = .alien, .level = 0.55, .glow = 14, .core = alpha(ember, 200), .bubbles = 0.5, .swell = 0.02 }, c.r);
    _ = readout(c, ccx - 44, ccy + 104, 26, fmt(&nb, "{d:0>4}", .{c.seed_a}), ember);
    P.textC(c, .micro, fmt(&nb, "partner {d}", .{c.seed_b}), ccx, ccy + 146, dim);
    const dials = [_]struct { n: []const u8, f: []const u8, v: f32, col: Rgba }{
        .{ .n = "HEAT", .f = "Atonality", .v = c.aton, .col = ember },
        .{ .n = "TIME", .f = "Grow All", .v = c.grow, .col = brass },
        .{ .n = "CHAOS", .f = "Mutate", .v = c.mutate, .col = amethyst },
        .{ .n = "BLEND", .f = "Morph", .v = c.morph, .col = verdigris },
    };
    for (dials, 0..) |d, i| {
        const dx = L.x + 46 + fi(i % 2) * 140;
        const dy = L.y + 360 + fi(i / 2) * 96;
        P.dot(c, dx + 24, dy, 26, plate2);
        P.ring(c, dx + 24, dy, 26, 1, alpha(copper, 120));
        prim.arc(c.e, dx + 24, dy, 32, prim.dial_a0, prim.dial_a1, alpha(faint, 200), .{ .thickness = 2, .tick_step = 0.3, .tick_w = 1 }, c.r);
        prim.arc(c.e, dx + 24, dy, 32, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * d.v, d.col, .{ .thickness = 3, .round_caps = true, .glow = 3 }, c.r);
        const a = prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * d.v;
        c.e.segment(dx + 24, dy, dx + 24 + 20 * @sin(a), dy - 20 * @cos(a), 2.5, ink, c.r);
        P.textC(c, .xs_medium, d.n, dx + 24, dy + 48, ink);
        P.textC(c, .micro, d.f, dx + 24, dy + 61, dim);
    }
    // slots: six sealed jars
    const sy = L.y + L.h - 70;
    P.text(c, .micro, "SEALED JARS (snapshots)", L.x + 22, sy - 4, brass);
    for (0..6) |i| {
        const used = c.dev.slots[i].used or i < 2;
        vial(c, L.x + 40 + fi(i) * 44, sy + 12, 22, 36, if (used) 0.7 else 0, if (used) branchHue(i * 2) else faint, used);
    }
    // middle: three shelves of vials
    const mx = L.x + L.w + 18;
    const mw = r.x + r.w - 24 - 320 - 18 - mx;
    var by = top;
    const avail = r.h - 80;
    for (0..3) |b| {
        const hh = avail * (if (b == 2) @as(f32, 0.3) else 0.35) - 10;
        shelf(c, rect(mx, by, mw, hh), b);
        by += hh + 14;
    }
    // right: the recipe card
    const R = rect(r.x + r.w - 24 - 320, top, 320, r.h - 80);
    plateR(c, R, "THE RECIPE  (what it plays, now)");
    var yy = R.y + 48;
    const wr = rect(R.x + 18, yy, R.w - 36, 80);
    c.e.rect(wr, hex("#0f0b09"), 4, c.r);
    var cyc: [128]f32 = undefined;
    P.cycle(c, c.fx[S.wave], &cyc);
    for (&cyc) |*v| v.* = 0.5 - v.* * 0.42;
    prim.plot(c.e, wr, &cyc, ember, .{ .width = 2, .glow = 5 }, c.r);
    yy += 92;
    const hr = rect(R.x + 18, yy, R.w - 36, 70);
    c.e.rect(hr, hex("#0f0b09"), 4, c.r);
    const hm = P.harmonics(&c.genome, c.fx[S.wave]);
    for (hm, 0..) |a, i| {
        const cw = (hr.w - 12) / 16;
        prim.ledBar(c.e, rect(hr.x + 6 + fi(i) * cw, hr.y + 6, cw - 3, hr.h - 12), std.math.sqrt(a), brass, .{ .cell = 3, .gap = 1.5, .off = alpha(faint, 120), .glow = 2 }, c.r, null);
    }
    yy += 84;
    // the formula, written out
    P.text(c, .micro, "FORMULA", R.x + 18, yy, brass);
    yy += 16;
    for (0..G.n_dna) |k| {
        P.text(c, .micro, G.dna[k].name, R.x + 22, yy, if (c.locked(k)) seal else ink);
        P.textR(c, .micro, P.geneText(c, k, c.dna[k], &nb), R.x + R.w - 70, yy, geneCol(k));
        const e = c.edit(k);
        if (e != 0) P.textR(c, .micro, fmt(&nb, "{s}{d:.2}", .{ if (e > 0) "+" else "", e }), R.x + R.w - 22, yy, dim);
        yy += 15;
    }
    yy += 10;
    const acts = [_][]const u8{ "Breed", "Transmute", "Distill", "Cast" };
    const aw = (R.w - 36 - 3 * 6) / 4;
    for (acts, 0..) |a, i| lever(c, rect(R.x + 18 + fi(i) * (aw + 6), yy, aw, 24), a, i == 0, ember);
    P.text(c, .micro, "Transmute = Mutate  ·  Distill = Learn  ·  Cast = Render", R.x + 18, yy + 42, dim);
    yy += 72;
    P.text(c, .micro, "FURNACE LOG (lineage)", R.x + 18, yy, brass);
    _ = P.newTag(c, R.x + 150, yy, brass);
    const log = [_][2][]const u8{ .{ "I", "seed 1 kindled" }, .{ "II", "bred with 2" }, .{ "III", "distilled from pluck_take3" }, .{ "IV", "chaos 14%, heat 31%" }, .{ "V", "tempered: 3 genes, 2 seals" } };
    for (log, 0..) |l, i| {
        const ly = yy + 18 + fi(i) * 16;
        if (ly > R.y + R.h - 16) break;
        P.text(c, .micro, l[0], R.x + 22, ly, ember);
        P.text(c, .micro, l[1], R.x + 52, ly, if (i == log.len - 1) ink else dim);
    }
}

fn shelf(c: *const Ctx, r: Rect, b: usize) void {
    var nb: [32]u8 = undefined;
    plateR(c, r, G.bands[b]);
    var n: usize = 0;
    for (G.dna) |gn| {
        if (gn.band == b) n += 1;
    }
    // the shelf board
    const board_y = r.y + r.h - 40;
    prim.shape(c.e, rect(r.x + 14, board_y, r.w - 28, 10), copper, .{ .corner = @splat(.chamfer), .size = @splat(3), .material = .gradient, .mat = 0.7 }, c.r);
    const pw = (r.w - 28) / fi(n);
    const vh = r.h - 40 - 60;
    var i: usize = 0;
    for (G.dna, 0..) |gn, k| if (gn.band == b) {
        const x = r.x + 14 + pw * (fi(i) + 0.5);
        const col = geneCol(k);
        const w: f32 = @min(46, pw * 0.36);
        // branch span as faint graduations on the glass
        const sp = P.branchSpan(c, k);
        const top = board_y - vh;
        c.e.rect(rect(x + w / 2 + 4, top + 6 + (vh - 12) * (1 - sp[1]), 3, (vh - 12) * (sp[1] - sp[0]) + 2), alpha(col, 150), 1.5, c.r);
        // seed mark
        c.e.rect(rect(x - w / 2 - 8, top + 3 + (vh - 6) * (1 - c.base[k]), 6, 1.5), ink, 0, c.r);
        vial(c, x, top, w, vh, c.dna[k], col, c.locked(k));
        // mutation: embers rising in the vial
        const dm = c.dna[k] - c.premut[k];
        if (@abs(dm) > 0.004) for (0..5) |q| {
            P.dot(c, x - w / 4 + fi(q % 3) * w / 4, top + vh * (1 - c.dna[k]) - 6 - fi(q) * 7, 1.6, ember);
        };
        // edit: an etched notch
        if (c.edit(k) != 0) {
            const ey = top + 3 + (vh - 6) * (1 - c.dna[k]);
            c.e.segment(x - w / 2 - 12, ey, x - w / 2 - 2, ey, 2, brass, c.r);
        }
        P.textC(c, .micro, gn.name, x, board_y + 24, ink);
        var db: [24]u8 = undefined;
        const ds = digits(P.geneText(c, k, c.dna[k], &nb), &db);
        _ = readout(c, x - prim.seg7Width(ds, 13, .{}) / 2, top - 30, 13, ds, col);
        i += 1;
    };
}

// ------------------------------------------------------------------ 2 helix: the ring

fn helix(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    heading(c, "The ring", "the helix closes around the crucible; branches are the twelve notes of the dial");
    const cx = r.x + r.w * 0.47;
    const cy = r.y + 46 + (r.h - 46) / 2;
    const R0 = @min(((r.h - 46) / 2 - 96) / 1.16, r.w * 0.22);
    // lineage: older generations as fainter inner rings
    const gens = [_][]const u8{ "1", "1 x 2", "F3", "F3 + chaos" };
    for (gens, 0..) |g, i| {
        const rr = R0 * (0.28 + 0.12 * fi(i));
        const gh: P.Helix = .{ .axis = .{ .ring = .{ .cx = cx, .cy = cy, .r = rr, .a0 = 0, .a1 = std.math.tau } }, .amp = 6, .turns = 6 + fi(i) * 2, .phase = fi(i), .taper = 0 };
        P.strands(c, gh, .{ .col = .{ alpha(copper, 90), alpha(brass, 90) }, .w = 1.2, .back = 20, .front = 90, .n = 200 }, false);
        P.strands(c, gh, .{ .col = .{ alpha(copper, 90), alpha(brass, 90) }, .w = 1.2, .back = 20, .front = 90, .n = 200 }, true);
        P.text(c, .micro, g, cx + rr + 4, cy - 2, dim);
    }
    P.text(c, .micro, "ancestry", cx - 18, cy - R0 * 0.28 + 30, brass);
    _ = P.newTag(c, cx - 18, cy - R0 * 0.28 + 44, brass);
    prim.orb(c.e, cx, cy, R0 * 0.2, hex("#6b2a12"), .{ .look = .alien, .level = 0.5, .glow = 12, .core = alpha(ember, 200), .bubbles = 0.4 }, c.r);
    // the helix itself
    const h: P.Helix = .{ .axis = .{ .ring = .{ .cx = cx, .cy = cy, .r = R0, .a0 = 0, .a1 = std.math.tau } }, .amp = R0 * 0.16, .turns = 6 + 6 * c.aton, .phase = 0.4, .taper = 0 };
    P.strands(c, h, .{ .col = .{ copper, verdigris }, .w = 4, .back = 70, .n = 360 }, false);
    for (0..G.n_dna) |k| {
        const s = (fi(k) + 0.5) / 12;
        const a = h.pt(s, 0);
        const b = h.pt(s, 1);
        const col = geneCol(k);
        c.e.segment(a.x, a.y, b.x, b.y, 4, alpha(col, 110), c.r);
        const t = c.dna[k];
        c.e.segment(a.x, a.y, a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, 4, col, c.r);
        P.dot(c, a.x, a.y, 5, col);
        if (c.locked(k)) {
            P.dot(c, (a.x + b.x) / 2, (a.y + b.y) / 2, 9, seal);
            P.dot(c, (a.x + b.x) / 2 - 2, (a.y + b.y) / 2 - 2, 2.5, alpha(hex("#ffffff"), 90));
        }
        const dm = c.dna[k] - c.premut[k];
        if (@abs(dm) > 0.004) for (0..4) |q| {
            const ang = fi(q) * 1.6 + fi(k);
            c.e.segment(b.x + 7 * @cos(ang), b.y + 7 * @sin(ang), b.x + 16 * @cos(ang), b.y + 16 * @sin(ang), 1.5, ember, c.r);
        };
        // label outside the ring
        const ang = s * std.math.tau;
        const lx = cx + (R0 + R0 * 0.16 + 26) * @sin(ang);
        const ly = cy - (R0 + R0 * 0.16 + 26) * @cos(ang);
        P.textC(c, .micro, P.short[k], lx, ly, col);
        P.textC(c, .micro, P.geneText(c, k, c.dna[k], &nb), lx, ly + 12, dim);
    }
    P.strands(c, h, .{ .col = .{ copper, verdigris }, .w = 4, .back = 70, .n = 360, .glow = true }, true);
    // the dial of branches: 12 notes outside
    const RB = R0 * 1.16 + 62;
    prim.arc(c.e, cx, cy, RB + 22, 0, std.math.tau, alpha(copper, 120), .{ .thickness = 1, .tick_step = std.math.tau / 60.0, .tick_w = 1 }, c.r);
    for (0..G.n_branch) |b| {
        const a = fi(b) / 12.0 * std.math.tau;
        const dist = G.branchDist(c.grow, b);
        const bx = cx + RB * @sin(a);
        const by = cy - RB * @cos(a);
        // the branch as a short ray, its length = growth
        c.e.segment(cx + (RB - 18) * @sin(a), cy - (RB - 18) * @cos(a), cx + (RB - 18 - 40 * dist) * @sin(a), cy - (RB - 18 - 40 * dist) * @cos(a), 3, alpha(branchHue(b), 200), c.r);
        const plays = blk: {
            var out: [4]u8 = undefined;
            const n = G.pickBranches(if (c.mode == .off) .key else c.mode, @intCast(60 + b), 0.8, &out);
            break :blk n > 0 and out[0] == b;
        };
        P.dot(c, bx, by, 14, plate2);
        P.ring(c, bx, by, 14, 1.5, if (plays) brass else faint);
        P.textC(c, .xs_medium, P.note_names[b], bx, by + 4, ink);
    }
    // right: legend
    const R = rect(r.x + r.w - 344, r.y + 70, 320, 380);
    plateR(c, R, "READING THE RING");
    const rows = [_]struct { a: []const u8, b: []const u8, new: bool }{
        .{ .a = "rung fill", .b = "the gene's value (drag)", .new = false },
        .{ .a = "red wax", .b = "a lock (click the rung)", .new = false },
        .{ .a = "embers", .b = "what Mutate moved", .new = false },
        .{ .a = "turns", .b = "6 + 6 x Atonality", .new = true },
        .{ .a = "note dial", .b = "12 branches, ray = growth", .new = false },
        .{ .a = "inner rings", .b = "ancestors (click to step back)", .new = true },
        .{ .a = "turn the ring", .b = "rotate: audition C...B", .new = true },
        .{ .a = "graft", .b = "drag a rung from a jar", .new = true },
    };
    for (rows, 0..) |row, i| {
        const yy = R.y + 52 + fi(i) * 30;
        P.text(c, .micro, row.a, R.x + 22, yy, ink);
        P.text(c, .micro, row.b, R.x + 120, yy, dim);
        if (row.new) _ = P.newTag(c, R.x + R.w - 52, yy, brass);
    }
    var tb: [64]u8 = undefined;
    P.text(c, .micro, fmt(&tb, "{d:.1} turns  ·  heat {d:.0}%  ·  Branches: {s}", .{ h.turns, c.aton * 100, core.fx.branch_modes[@intFromEnum(c.mode)] }), R.x + 22, R.y + R.h - 22, brass);
    // left: seg7 strip of the genes
    const L = rect(r.x + 24, r.y + 70, 230, r.h - 90);
    plateR(c, L, "GAUGES");
    for (0..G.n_dna) |k| {
        const yy = L.y + 44 + fi(k) * ((L.h - 60) / 12);
        P.text(c, .micro, G.dna[k].name, L.x + 22, yy + 12, geneCol(k));
        prim.ledBar(c.e, rect(L.x + 108, yy + 4, L.w - 130, 10), c.dna[k], geneCol(k), .{ .cell = 4, .gap = 1.5, .off = alpha(faint, 120), .vertical = false, .glow = 2 }, c.r, null);
    }
}

// ------------------------------------------------------------------ 3 network: the sigil of pipes

fn network(c: *const Ctx) void {
    const r = c.r;
    heading(c, "The circuit", "reagents feed the twelve genes through valves; the sigil inside is their coupling");
    _ = P.newTag(c, r.x + r.w - 70, r.y + 34, brass);
    const cx = r.x + r.w * 0.5;
    const cy = r.y + 46 + (r.h - 46) / 2;
    const R0 = @min(r.h * 0.34, r.w * 0.22);
    var pos: [G.n_dna][2]f32 = undefined;
    for (0..G.n_dna) |k| {
        const a = fi(k) / 12.0 * std.math.tau;
        pos[k] = .{ cx + R0 * @sin(a), cy - R0 * @cos(a) };
    }
    // the sigil: straight coupling lines
    for (0..G.n_dna) |j| for (j + 1..G.n_dna) |k| {
        const w = c.coupling(j, k);
        if (@abs(w) < 0.2) continue;
        c.e.segment(pos[j][0], pos[j][1], pos[k][0], pos[k][1], 0.8 + 3.5 * @abs(w), alpha(if (w > 0) brass else amethyst, @intFromFloat(50 + 170 * @abs(w))), c.r);
    };
    P.ring(c, cx, cy, R0, 1, alpha(copper, 90));
    P.ring(c, cx, cy, R0 * 0.5, 1, alpha(copper, 60));
    // reagents: sources on two benches (left / right), piped to genes through valves
    const srcs = [_]struct { n: []const u8, f: []const u8, col: Rgba, left: bool }{
        .{ .n = "Star I", .f = "Star 1 (now)", .col = brass, .left = true },
        .{ .n = "Star II", .f = "Star 2 (now)", .col = verdigris, .left = true },
        .{ .n = "Force", .f = "Velocity", .col = ember, .left = true },
        .{ .n = "Pitch", .f = "Key", .col = amethyst, .left = true },
        .{ .n = "Press", .f = "Pressure", .col = copper, .left = false },
        .{ .n = "Echo", .f = "Env follower", .col = hex("#ff9a7a"), .left = false },
        .{ .n = "Memory", .f = "Learned contour", .col = hex("#7fe0c8"), .left = false },
        .{ .n = "Dice", .f = "Per-note random", .col = hex("#d6c3ff"), .left = false },
    };
    var sp: [srcs.len][2]f32 = undefined;
    var nl: usize = 0;
    var nr: usize = 0;
    for (srcs, 0..) |s, i| {
        const idx = if (s.left) nl else nr;
        const x = if (s.left) r.x + 150 else r.x + r.w - 150;
        const y = r.y + 110 + fi(idx) * ((r.h - 160) / 4);
        sp[i] = .{ x, y };
        if (s.left) nl += 1 else nr += 1;
        vial(c, x, y - 34, 26, 56, 0.6, s.col, false);
        P.textC(c, .xs_medium, s.n, x, y + 40, ink);
        P.textC(c, .micro, s.f, x, y + 54, dim);
    }
    const routes = [_]struct { s: usize, g: usize, d: f32 }{ .{ .s = 0, .g = 10, .d = 0.8 }, .{ .s = 1, .g = 7, .d = 0.7 }, .{ .s = 2, .g = 7, .d = 0.6 }, .{ .s = 2, .g = 1, .d = -0.3 }, .{ .s = 3, .g = 5, .d = 0.4 }, .{ .s = 4, .g = 11, .d = 0.55 }, .{ .s = 5, .g = 8, .d = 0.45 }, .{ .s = 6, .g = 0, .d = 0.5 }, .{ .s = 7, .g = 3, .d = 0.3 } };
    for (routes) |rt| {
        const a = sp[rt.s];
        const b = pos[rt.g];
        const col = srcs[rt.s].col;
        // a pipe with one elbow
        const ex = if (srcs[rt.s].left) a[0] + 60 else a[0] - 60;
        c.e.segment(a[0] + (if (srcs[rt.s].left) @as(f32, 16) else -16), a[1], ex, a[1], 5, alpha(copper, 200), c.r);
        c.e.segment(ex, a[1], b[0], b[1], 5, alpha(copper, 150), c.r);
        c.e.segment(ex, a[1], b[0], b[1], 2, alpha(col, 230), c.r);
        // the valve: its wheel = the depth
        const vx = (ex + b[0]) / 2;
        const vy = (a[1] + b[1]) / 2;
        P.dot(c, vx, vy, 9, plate2);
        prim.arc(c.e, vx, vy, 9, 0, std.math.tau * @abs(rt.d), if (rt.d > 0) brass else amethyst, .{ .thickness = 3 }, c.r);
    }
    for (0..G.n_dna) |k| {
        P.dot(c, pos[k][0], pos[k][1], 22, plate2);
        prim.arc(c.e, pos[k][0], pos[k][1], 22, 0, std.math.tau * c.dna[k], geneCol(k), .{ .thickness = 4, .glow = 4 }, c.r);
        if (c.locked(k)) P.dot(c, pos[k][0] + 16, pos[k][1] - 16, 6, seal);
        P.textC(c, .micro, P.short[k], pos[k][0], pos[k][1] + 4, ink);
    }
    // the 12 branch directions: a faint compass behind
    for (0..G.n_branch) |b| {
        const a = fi(b) / 12.0 * std.math.tau + std.math.tau / 24.0;
        P.textC(c, .micro, P.note_names[b], cx + (R0 * 0.5 - 14) * @sin(a), cy - (R0 * 0.5 - 14) * @cos(a) + 3, alpha(brass, 160));
    }
    prim.orb(c.e, cx, cy, R0 * 0.18, hex("#6b2a12"), .{ .look = .alien, .level = 0.5, .glow = 10, .core = alpha(ember, 180) }, c.r);
    // the rules, bottom centre
    const notes = [_][]const u8{
        "8 reagents, 16 valves: fixed slots, no allocation, the 16-sample control grid",
        "a valve = a route (source -> gene, depth, curve); each one a device param",
        "the sigil = the real coupling of the 12 branch directions; wax seals block valves",
    };
    for (notes, 0..) |n, i| P.textC(c, .micro, n, cx, r.y + r.h - 50 + fi(i) * 14, dim);
}

// ------------------------------------------------------------------ 4 learn: transmutation

fn learn(c: *const Ctx) void {
    const r = c.r;
    var nb: [80]u8 = undefined;
    heading(c, "Transmutation", "pour in a sample  ->  dissolve  ->  distil a genome  ->  multiply  ->  weigh  ->  seal");
    _ = P.newTag(c, r.x + r.w - 70, r.y + 34, brass);
    const top = r.y + 64;
    const h = r.h - 84;
    // 1 the flask (sample)
    const A = rect(r.x + 24, top, 290, h);
    plateR(c, A, "I  POUR IN  (drop / record / a clip)");
    const wr = rect(A.x + 20, A.y + 40, A.w - 40, 110);
    c.e.rect(wr, hex("#0f0b09"), 4, c.r);
    var wv: [256]f32 = undefined;
    P.sampleWave(42, &wv);
    var ys: [256]f32 = undefined;
    for (&ys, wv) |*y, w| y.* = 0.5 - w * 0.45;
    prim.plot(c.e, wr, &ys, ember, .{ .width = 1.2, .glow = 4 }, c.r);
    _ = readout(c, A.x + 22, wr.y + wr.h + 14, 20, "220.4", brass);
    P.text(c, .micro, "Hz  A3", A.x + 120, wr.y + wr.h + 30, dim);
    const reads = [_][2][]const u8{ .{ "attack", "6 ms" }, .{ "decay", "410 ms" }, .{ "brightness", "1.9 kHz" }, .{ "noise", "18 %" }, .{ "inharmonic", "0.04" } };
    for (reads, 0..) |rd, i| {
        const yy = wr.y + wr.h + 64 + fi(i) * 18;
        P.text(c, .micro, rd[0], A.x + 22, yy, dim);
        P.textR(c, .micro, rd[1], A.x + A.w - 22, yy, ink);
    }
    // the flask itself
    const fy = A.y + A.h - 170;
    prim.orb(c.e, A.x + A.w / 2, fy + 70, 58, hex("#7a2f12"), .{ .look = .alien, .level = 0.6, .glow = 8, .core = alpha(ember, 180), .bubbles = 0.7 }, c.r);
    c.e.rect(rect(A.x + A.w / 2 - 12, fy - 10, 24, 30), alpha(hex("#fff4e0"), 50), 3, c.r);
    c.e.rect(rect(A.x + A.w / 2 - 16, fy - 16, 32, 8), brass, 2, c.r);
    lever(c, rect(A.x + 22, A.y + A.h - 40, 76, 24), "Drop", true, ember);
    lever(c, rect(A.x + 104, A.y + A.h - 40, 76, 24), "Record", false, seal);
    lever(c, rect(A.x + 186, A.y + A.h - 40, 82, 24), "Clip", false, brass);
    // 2 the column (distil)
    const B = rect(A.x + A.w + 16, top, 250, h);
    plateR(c, B, "II  DISTIL  (fit a genome)");
    const col_x = B.x + 60;
    const col_top = B.y + 50;
    const col_h = B.h - 90;
    prim.shape(c.e, rect(col_x - 18, col_top, 36, col_h), alpha(hex("#fff4e0"), 40), .{ .corner = @splat(.round), .size = @splat(18), .material = .glass, .mat = 0.8 }, c.r);
    for (0..G.n_dna) |k| {
        const yy = col_top + 14 + fi(k) * ((col_h - 28) / 11);
        c.e.rect(rect(col_x - 22, yy, 44, 2), copper, 1, c.r);
        P.dot(c, col_x, yy - 6, 4, alpha(geneCol(k), 200));
        P.text(c, .micro, G.dna[k].name, col_x + 34, yy + 1, ink);
        prim.ledBar(c.e, rect(col_x + 34, yy + 4, B.w - 120, 5), c.dna[k], geneCol(k), .{ .cell = 3, .gap = 1, .off = alpha(faint, 120), .vertical = false }, c.r, null);
    }
    _ = readout(c, B.x + 22, B.y + B.h - 34, 18, "91", verdigris);
    P.text(c, .micro, "% match  ·  64 passes", B.x + 70, B.y + B.h - 22, dim);
    // 3 the rack (multiply = the family)
    const Cr = rect(B.x + B.w + 16, top, r.x + r.w - 24 - 340 - 16 - (B.x + B.w + 16), h);
    plateR(c, Cr, "III  MULTIPLY  (grow variations; each vial a full genome)");
    for (0..2) |row| {
        const ry = Cr.y + 60 + fi(row) * (Cr.h - 80) / 2;
        prim.shape(c.e, rect(Cr.x + 18, ry + 30 + (Cr.h - 80) / 2 - 110 + 4, Cr.w - 36, 8), copper, .{ .corner = @splat(.chamfer), .size = @splat(3), .material = .gradient, .mat = 0.6 }, c.r);
        for (0..4) |q| {
            const i = row * 4 + q;
            const d = P.familyDna(c, i);
            const vx = Cr.x + 18 + (Cr.w - 36) * (fi(q) + 0.5) / 4;
            const vh = (Cr.h - 80) / 2 - 110;
            const pick = i == 2;
            // a vial with gene strata (12 thin layers)
            vial(c, vx, ry + 30, 46, vh, 0, ember, false);
            for (0..G.n_dna) |k| {
                const lh = (vh - 10) / 12;
                const ly = ry + 30 + vh - 4 - fi(k + 1) * lh;
                c.e.rect(rect(vx - 20 + (1 - d[k]) * 10, ly, 40 - (1 - d[k]) * 20, lh - 1), alpha(geneCol(k), @intFromFloat(60 + 190 * d[k])), 2, c.r);
            }
            if (pick) prim.shape(c.e, rect(vx - 34, ry + 14, 68, vh + 32), alpha(brass, 220), .{ .corner = @splat(.chamfer), .size = @splat(8), .stroke = 1.5, .glow = 6 }, c.r);
            P.textC(c, .xs_medium, fmt(&nb, "F{d}", .{i + 1}), vx, ry + vh + 62, if (pick) brass else ink);
            P.textC(c, .micro, fmt(&nb, "{d:.0}% kin", .{std.math.clamp(100 - P.distance(&d, &c.dna) * 160, 0, 100)}), vx, ry + vh + 76, dim);
        }
    }
    // 4 the balance and the seal
    const D = rect(r.x + r.w - 24 - 340, top, 340, h);
    plateR(c, D, "IV  WEIGH  &  V  SEAL");
    const bx = D.x + D.w / 2;
    const by = D.y + 110;
    c.e.segment(bx, by + 60, bx, by - 20, 4, brass, c.r);
    c.e.segment(bx - 110, by - 8, bx + 110, by - 22, 4, brass, c.r);
    c.e.rect(rect(bx - 40, by + 60, 80, 8), copper, 2, c.r);
    for ([_]f32{ -1, 1 }) |sd| {
        const px = bx + sd * 110;
        const py = by - 15 - sd * 7;
        c.e.segment(px, py, px - 22, py + 40, 1.2, brass, c.r);
        c.e.segment(px, py, px + 22, py + 40, 1.2, brass, c.r);
        prim.arc(c.e, px, py + 40, 26, std.math.pi / 2.0, 3 * std.math.pi / 2.0, brass, .{ .thickness = 2 }, c.r);
    }
    prim.orb(c.e, bx - 110, by + 30, 16, hex("#7a2f12"), .{ .look = .alien, .level = 0.6, .core = alpha(ember, 160) }, c.r);
    prim.orb(c.e, bx + 110, by + 16, 16, hex("#2f6a5a"), .{ .look = .alien, .level = 0.6, .core = alpha(verdigris, 160) }, c.r);
    P.textC(c, .micro, "sample", bx - 110, by + 76, ink);
    P.textC(c, .micro, "F3", bx + 110, by + 62, ink);
    lever(c, rect(D.x + 22, by + 96, (D.w - 50) / 2, 24), "Hear A", true, ember);
    lever(c, rect(D.x + 28 + (D.w - 50) / 2, by + 96, (D.w - 50) / 2, 24), "Hear B", false, verdigris);
    var yy = by + 150;
    P.text(c, .micro, "ADJUST F3 BEFORE SEALING", D.x + 22, yy, brass);
    const f3 = P.familyDna(c, 2);
    for (0..G.n_dna) |k| {
        yy += 17;
        P.text(c, .micro, G.dna[k].name, D.x + 22, yy, if (c.locked(k)) seal else ink);
        prim.ledBar(c.e, rect(D.x + 118, yy - 8, D.w - 170, 8), f3[k], geneCol(k), .{ .cell = 4, .gap = 1.5, .off = alpha(faint, 120), .vertical = false }, c.r, null);
        if (c.locked(k)) P.dot(c, D.x + D.w - 34, yy - 4, 5, seal) else P.ring(c, D.x + D.w - 34, yy - 4, 5, 1, faint);
    }
    yy += 26;
    const keeps = [_][]const u8{ "Seal into jar 3 (slot)", "Cast to a new track", "Replace the Specimen" };
    for (keeps, 0..) |kp, i| lever(c, rect(D.x + 22, yy + fi(i) * 30, D.w - 44, 24), kp, i == 0, brass);
}

// ------------------------------------------------------------------ 5 the journey

fn journey(c: *const Ctx) void {
    const r = c.r;
    heading(c, "The journey", "the orb keeps its fire on the track; open it to work the bench; what you make is cast back onto the timeline");
    // timeline strip
    const ar = rect(r.x + 24, r.y + 62, r.w - 48, 250);
    plateR(c, ar, "");
    const head_w: f32 = 200;
    const names = [_][]const u8{ "Drums", "Specimen", "Bass", "Cast" };
    const cols = [_]Rgba{ brass, ember, amethyst, verdigris };
    const th = (ar.h - 30) / 4;
    for (0..4) |i| {
        const ty = ar.y + 16 + fi(i) * th;
        prim.shape(c.e, rect(ar.x + 16, ty + 3, head_w - 24, th - 6), plate2, .{ .corner = @splat(.chamfer), .size = @splat(5) }, c.r);
        c.e.rect(rect(ar.x + 16, ty + 3, 3, th - 6), cols[i], 1, c.r);
        P.text(c, .xs_medium, names[i], ar.x + 28, ty + th / 2 + 4, ink);
        const lx = ar.x + head_w;
        const lw = ar.w - head_w - 20;
        switch (i) {
            0 => for (0..4) |q| clip(c, rect(lx + fi(q) * lw / 4 + 3, ty + 4, lw / 4 - 6, th - 8), cols[i]),
            1 => {
                orbFace(c, ar.x + head_w - 40, ty + th / 2, th / 2 - 5);
                clip(c, rect(lx + 3, ty + 4, lw * 0.7 - 6, th - 8), cols[i]);
            },
            2 => clip(c, rect(lx + 3, ty + 4, lw - 6, th - 8), cols[i]),
            else => {
                clip(c, rect(lx + lw * 0.7 + 3, ty + 4, lw * 0.3 - 6, th - 8), cols[i]);
                P.dot(c, lx + lw * 0.7 + 12, ty + 12, 6, seal);
            },
        }
    }
    // the process: seven stations, each a real function
    const st = [_]struct { t: []const u8, f: []const u8, d: []const u8 }{
        .{ .t = "Kindle", .f = "open the Lab", .d = "double-click the orb" },
        .{ .t = "Pour", .f = "Learn: drop a sample", .d = "or record, or a clip" },
        .{ .t = "Distil", .f = "fit the genome", .d = "match %, 12 genes" },
        .{ .t = "Multiply", .f = "Grow All / Breed", .d = "a rack of variations" },
        .{ .t = "Temper", .f = "edit genes, locks", .d = "heat = Atonality" },
        .{ .t = "Seal", .f = "store a snapshot slot", .d = "one undo step" },
        .{ .t = "Cast", .f = "render or a slot clip", .d = "onto the timeline" },
    };
    const sy = ar.y + ar.h + 30;
    const sh = r.y + r.h - sy - 20;
    const sw = (r.w - 48 - 6 * 14) / 7;
    for (st, 0..) |s, i| {
        const sr = rect(r.x + 24 + fi(i) * (sw + 14), sy, sw, sh);
        plateR(c, sr, "");
        var db: [4]u8 = undefined;
        _ = readout(c, sr.x + 18, sr.y + 20, 22, fmt(&db, "{d}", .{i + 1}), ember);
        P.text(c, .xs_medium, s.t, sr.x + 46, sr.y + 34, brass);
        const ocx = sr.x + sr.w / 2;
        const ocy = sr.y + sh * 0.45;
        const orr = @min(sw * 0.32, sh * 0.2);
        switch (i) {
            0 => {
                orbFace(c, ocx, ocy, orr);
                prim.shape(c.e, rect(ocx - orr, ocy + orr + 10, orr * 2, 6), alpha(ember, 200), .{ .corner = @splat(.round), .size = @splat(3), .glow = 12 }, c.r);
            },
            1 => {
                prim.orb(c.e, ocx, ocy + 10, orr, hex("#7a2f12"), .{ .look = .alien, .level = 0.4, .core = alpha(ember, 160), .bubbles = 0.6 }, c.r);
                var w: [64]f32 = undefined;
                P.sampleWave(3, &w);
                for (&w) |*q| q.* = 0.5 - q.* * 0.4;
                prim.plot(c.e, rect(ocx - orr, ocy - orr * 1.6, orr * 2, orr * 0.8), &w, ember, .{ .width = 1.2 }, c.r);
            },
            2 => {
                prim.shape(c.e, rect(ocx - 10, ocy - orr * 1.2, 20, orr * 2.4), alpha(hex("#fff4e0"), 40), .{ .corner = @splat(.round), .size = @splat(10), .material = .glass, .mat = 0.8 }, c.r);
                for (0..6) |q| c.e.rect(rect(ocx - 14, ocy - orr * 1.1 + fi(q) * orr * 0.42, 28, 2), copper, 1, c.r);
            },
            3 => for (0..4) |q| vial(c, ocx - orr * 1.2 + fi(q) * orr * 0.8, ocy - orr * 0.8, 14, orr * 1.6, 0.3 + 0.15 * fi(q), branchHue(q * 3), false),
            4 => {
                orbFace(c, ocx, ocy, orr * 0.9);
                prim.arc(c.e, ocx, ocy, orr * 1.3, prim.dial_a0, prim.dial_a0 + (prim.dial_a1 - prim.dial_a0) * c.aton, ember, .{ .thickness = 3, .glow = 3 }, c.r);
            },
            5 => vial(c, ocx, ocy - orr, 30, orr * 2, 0.7, verdigris, true),
            else => {
                const lr = rect(sr.x + 14, ocy - 10, sr.w - 28, 24);
                c.e.rect(lr, plate2, 3, c.r);
                clip(c, rect(lr.x + lr.w * 0.3, lr.y + 2, lr.w * 0.6, lr.h - 4), verdigris);
                c.e.segment(lr.x + lr.w * 0.6, lr.y - 40, lr.x + lr.w * 0.6, lr.y - 4, 2, verdigris, c.r);
                P.dot(c, lr.x + lr.w * 0.6, lr.y - 44, 7, seal);
            },
        }
        P.text(c, .micro, s.f, sr.x + 14, sr.y + sh - 34, ink);
        P.text(c, .micro, s.d, sr.x + 14, sr.y + sh - 18, dim);
        if (i < st.len - 1) c.e.segment(sr.x + sr.w + 2, sr.y + sh * 0.45, sr.x + sr.w + 12, sr.y + sh * 0.45, 2, ember, c.r);
    }
}

fn clip(c: *const Ctx, r: Rect, col: Rgba) void {
    prim.shape(c.e, r, alpha(col, 60), .{ .corner = @splat(.chamfer), .size = @splat(4) }, c.r);
    c.e.rect(rect(r.x, r.y, r.w, 3), alpha(col, 200), 1, c.r);
    var h = P.hash(@intFromFloat(@abs(r.x * 5 + r.y)));
    var x = r.x + 6;
    while (x < r.x + r.w - 8) : (x += 9) {
        h = P.hash(h);
        c.e.rect(rect(x, r.y + 8 + P.unit(h) * (r.h - 14), 6, 2.5), alpha(col, 230), 1, c.r);
    }
}

fn orbFace(c: *const Ctx, x: f32, y: f32, rad: f32) void {
    prim.arc(c.e, x, y, rad + 6, 0, std.math.tau, alpha(copper, 160), .{ .thickness = 2, .tick_step = std.math.tau / 24.0, .tick_w = 1.5 }, c.r);
    prim.orb(c.e, x, y, rad, hex("#5a2410"), .{ .look = .alien, .level = 0.5, .glow = 8, .core = alpha(ember, 170), .swell = 0.03 }, c.r);
    const h: P.Helix = .{ .axis = .{ .ring = .{ .cx = x, .cy = y, .r = rad * 0.6, .a0 = 0, .a1 = std.math.tau } }, .amp = rad * 0.14, .turns = 5 + 5 * c.aton, .phase = 0.4, .taper = 0 };
    P.strands(c, h, .{ .col = .{ copper, verdigris }, .w = @max(1, rad / 16), .back = 60, .n = 120 }, false);
    P.strands(c, h, .{ .col = .{ copper, verdigris }, .w = @max(1, rad / 16), .back = 60, .n = 120 }, true);
    prim.arc(c.e, x, y, rad + 2, 0, std.math.tau * c.grow, brass, .{ .thickness = 2, .round_caps = true }, c.r);
}
