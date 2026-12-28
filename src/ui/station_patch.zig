//! D195 the Synth Station's patch view: every module the sound uses as a box, the signal's way through
//! them as cables from left to right, and the modulation sources below with a cable to each control
//! they move.
//!
//! - The boxes are what the engine really runs: a box is there when its part is on, so adding or
//!   removing one is an ordinary edit (oscillator on, filter type, effect type) and undo works.
//! - Places follow from the signal's way, so a patch is always tidy and needs nothing saved.
//! - Drag a source's plug onto a control = cable; a cable's bead is its depth (drag) and removes it
//!   (double-click). Drag an oscillator's plug onto a filter = route it there. Drag an effect's title
//!   along the chain = reorder.
//! - Beside it (given room) the picked module's full section and the list of cables.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw_ = @import("draw.zig");
const vw = @import("view.zig");
const U = @import("station_ui.zig");

const V = vw.View;
const Rect = draw_.Rect;
const S = core.station;
const s_ = S.s;
const F = core.fx;
const Ctx = U.Ctx;
const Params = U.Params;

// ------------------------------------------------------------------ modules

/// Module numbers (the index of `.mod`, `.body`, `.mod_del` targets).
pub const noise = 3;
pub const ring = 4; // + 0..1
pub const filter = 6; // + 0..1
pub const shaper = 8;
pub const voice = 9;
pub const fx = 10; // + 0..15, places in `S.fx_order`
pub const env = 26; // + 0..1
pub const lfo = 28; // + 0..11
pub const macros = 40;
pub const plays = 41;
pub const out = 42;
pub const n_modules = 43;

const Group = enum { osc, filter, voice, insert, send, global, out, mod };

fn mixOf(m: usize) usize { // the module's place in the mixer block
    return s_.mix + 4 * @as(usize, switch (m) {
        0, 1, 2 => m,
        ring, ring + 1 => m - ring + 3,
        else => 5,
    });
}
fn on(p: *const Params, sc: usize, m: usize) bool {
    return switch (m) {
        0...5 => p[S.at(sc, mixOf(m) + 1)] < 0.5,
        filter => p[S.at(sc, s_.type1)] != 0,
        filter + 1 => p[S.at(sc, s_.type2)] != 0,
        shaper => p[S.at(sc, s_.shaper)] != 0,
        fx...fx + 15 => p[S.fxType(S.fx_order[m - fx])] != 0,
        else => true,
    };
}
/// The module parameter `i` belongs to, seen from scene `sc`; null = in the other scene.
pub fn moduleOf(sc: usize, i: usize) ?usize {
    if (i >= S.macro0 and i < S.macro0 + S.n_macros) return macros;
    if (i >= S.n_engine) return null;
    if (i >= 11 and i < 219) {
        const slot = (i - 11) / 13;
        return fx + (std.mem.indexOfScalar(u8, &S.fx_order, @intCast(slot)) orelse return null);
    }
    if (S.rows[i].scene == 0) return out;
    if (S.rows[i].scene != sc + 1) return null;
    const o = i - S.at(sc, 0);
    return switch (o) {
        s_.osc...s_.mode - 1 => (o - s_.osc) / 12,
        s_.noise_color => noise,
        s_.mix...s_.pre_gain - 1 => switch ((o - s_.mix) / 4) {
            0, 1, 2 => |k| k,
            3, 4 => |k| ring + k - 3,
            else => noise,
        },
        s_.shaper, s_.drive => shaper,
        s_.type1...s_.key1 => filter,
        s_.type2...s_.key2 => filter + 1,
        s_.amp...s_.fenv - 1 => env,
        s_.fenv...s_.lfo - 1 => env + 1,
        else => if (o >= s_.lfo) lfo + (o - s_.lfo) / S.lfo_len else voice,
    };
}
const lfo_names = [_][]const u8{ "LFO 1", "LFO 2", "LFO 3", "LFO 4", "LFO 5", "LFO 6", "Scene LFO 1", "Scene LFO 2", "Scene LFO 3", "Scene LFO 4", "Scene LFO 5", "Scene LFO 6" };
pub fn title(p: *const Params, m: usize) []const u8 {
    return switch (m) {
        0 => "Osc 1",
        1 => "Osc 2",
        2 => "Osc 3",
        noise => "Noise",
        ring => "Ring 1 x 2",
        ring + 1 => "Ring 2 x 3",
        filter => "Filter 1",
        filter + 1 => "Filter 2",
        shaper => "Shaper",
        voice => "Voice",
        fx...fx + 15 => blk: {
            const i = S.fxType(S.fx_order[m - fx]);
            break :blk S.rows[i].choices[@min(@as(usize, @intFromFloat(p[i])), S.rows[i].choices.len - 1)];
        },
        env => "Amp Env",
        env + 1 => "Filter Env",
        lfo...lfo + 11 => lfo_names[m - lfo],
        macros => "Macros",
        plays => "Playing",
        else => "Output",
    };
}
fn removable(m: usize) bool {
    return switch (m) {
        0...8, fx...fx + 15, lfo...lfo + 11 => true,
        else => false,
    };
}

/// The section that shows module `m` in full.
pub fn select(s: *U.State, m: usize) void {
    switch (m) {
        0, 1, 2 => {
            s.insp = .osc;
            s.osc = @intCast(m);
        },
        filter, filter + 1, shaper => {
            s.insp = .filter;
            s.flt = @intCast(m - filter);
        },
        fx...fx + 15 => {
            s.insp = .effects;
            s.slot = @intCast(m - fx);
        },
        env, env + 1 => {
            s.insp = .env;
            s.env = @intCast(m - env);
        },
        lfo...lfo + 11 => {
            s.insp = .lfo;
            s.lfo = @intCast(m - lfo);
        },
        macros => s.insp = .macro,
        plays => s.insp = .mod,
        out => s.insp = .out,
        else => s.insp = .voice,
    }
}
fn selected(s: *const U.State) ?usize {
    return switch (s.insp) {
        .osc => s.osc,
        .filter => filter + @as(usize, s.flt),
        .effects => fx + @as(usize, s.slot),
        .env => env + @as(usize, s.env),
        .lfo => lfo + @as(usize, s.lfo),
        .macro => macros,
        .mod => plays,
        .out => out,
        .voice => voice,
    };
}

// ------------------------------------------------------------------ state and geometry

pub const View = struct {
    pan: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 0, 0 },
    /// Height of the boxes' pictures: they take what a tall panel leaves.
    pic: f32 = 38,
    at: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    box: [n_modules]?Rect = @splat(null),
    /// The "+" places of the chains: insert, send, global.
    plus: [3]?Rect = @splat(null),
};

/// Where the drawn controls' cables end, and where the sources' plugs are.
pub const Spots = struct {
    p: [360]struct { i: u16, x: f32, y: f32 } = undefined,
    n: usize = 0,
    src: [S.sources.len]?[2]f32 = @splat(null),
    pub fn add(s: *Spots, i: usize, x: f32, y: f32) void {
        if (s.n == s.p.len) return;
        s.p[s.n] = .{ .i = @intCast(i), .x = x, .y = y };
        s.n += 1;
    }
    fn find(s: *const Spots, i: usize) ?[2]f32 {
        for (s.p[0..s.n]) |q| if (q.i == i) return .{ q.x, q.y };
        return null;
    }
};

const mw: f32 = 164;
const gap_x: f32 = 28;
const gap_y: f32 = 20;
const row_h: f32 = 50;

/// What a box holds: its lists, a picture, its main controls and every control with a cable.
const Body = struct {
    picks: U.List = .{},
    knobs: U.List = .{},
    pic: bool = false,
    cols: usize = 3,

    fn height(b: *const Body, m: usize, pic_h: f32) f32 {
        if (m == plays) return 24 + 5 * 17;
        if (m == macros) return 24 + 2 * 58;
        const rows: f32 = @floatFromInt((b.knobs.n + b.cols - 1) / b.cols);
        const lists: f32 = @floatFromInt(b.picks.n);
        return 24 + lists * 21 + (if (b.pic) pic_h + 5 else @as(f32, 0)) + rows * row_h + 2;
    }
};
fn has(l: *const U.List, i: usize) bool {
    return std.mem.indexOfScalar(u16, l.s(), @intCast(i)) != null;
}
fn bodyOf(p: *const Params, sc: usize, m: usize) Body {
    var b: Body = .{};
    const A = S.at(sc, 0);
    switch (m) {
        0, 1, 2 => {
            const ty = S.oscType(sc, m);
            b.picks.add(ty);
            b.pic = true;
            b.knobs.add(A + mixOf(m));
            for (0..7) |k| if (b.knobs.n < 3 and S.dynOf(p, S.oscParam(sc, m, k)).?.kind == .f) b.knobs.add(S.oscParam(sc, m, k));
        },
        noise => b.knobs.addAll(A, &.{ s_.mix + 20, s_.noise_color }),
        ring, ring + 1 => b.knobs.add(A + mixOf(m)),
        filter => {
            b.picks.addAll(A, &.{ s_.type1, s_.config });
            b.pic = true;
            b.knobs.addAll(A, &.{ s_.cutoff1, s_.res1, s_.env1 });
        },
        filter + 1 => {
            b.picks.add(A + s_.type2);
            if (p[A + s_.type1] == 0) b.picks.add(A + s_.config);
            b.pic = true;
            b.knobs.addAll(A, &.{ s_.cutoff2, s_.res2, s_.env2 });
        },
        shaper => {
            b.picks.add(A + s_.shaper);
            b.knobs.addAll(A, &.{ s_.drive, s_.feedback });
        },
        voice => {
            b.picks.add(A + s_.mode);
            b.knobs.addAll(A, &.{ s_.volume, s_.pan, s_.width, s_.pitch, s_.portamento });
        },
        fx...fx + 15 => {
            const slot = S.fx_order[m - fx];
            b.picks.add(S.fxType(slot));
            // two that say most about this effect, then its mix
            for ([_][]const u8{ "Decay Time", "Decay", "Drive", "Time", "Left", "Rate", "Depth", "Feedback", "Size", "Room Size", "Threshold", "Frequency", "Pitch", "" }) |nm| for (0..12) |k| {
                const i = S.fxParam(slot, k);
                const d = S.dynOf(p, i).?;
                if (b.knobs.n < 2 and d.kind == .f and (nm.len == 0 or std.mem.eql(u8, d.name, nm)) and !std.mem.eql(u8, d.name, "Mix") and !has(&b.knobs, i)) b.knobs.add(i);
            };
            for (0..12) |k| if (std.mem.eql(u8, S.dynOf(p, S.fxParam(slot, k)).?.name, "Mix")) b.knobs.add(S.fxParam(slot, k));
            if (m - fx >= 8 and m - fx < 12) b.knobs.add(A + s_.send + (m - fx - 8));
        },
        env, env + 1 => {
            b.pic = true;
            b.cols = 4;
            b.knobs.addAll(A + @as(usize, if (m == env) s_.amp else s_.fenv), &.{ 0, 2, 4, 5 });
        },
        lfo...lfo + 11 => {
            const q = S.lfoAt(sc, m - lfo, 0);
            b.picks.add(q);
            b.pic = true;
            b.knobs.addAll(q, &.{ 1, 3, 4 });
        },
        out => {
            b.pic = true;
            b.knobs.add(S.volume);
        },
        else => {},
    }
    for (0..S.n_routes) |k| if (S.routeOf(p, k)) |r| {
        if (moduleOf(sc, r.dst) == m and !has(&b.knobs, r.dst)) b.knobs.add(r.dst);
    };
    return b;
}

/// Does the scene use this source, or is it shown on request?
fn sourceShown(s: *const U.State, p: *const Params, sc: usize, m: usize) bool {
    return switch (m) {
        env => true,
        env + 1 => S.sourceUsed(p, S.src_filter, sc) or p[S.at(sc, s_.env1)] != 0 or p[S.at(sc, s_.env2)] != 0,
        lfo...lfo + 11 => S.sourceUsed(p, @intCast(S.src_lfo1 + m - lfo), sc) or s.shown >> @intCast(m - lfo) & 1 == 1,
        else => true,
    };
}

/// Filter 1, shaper and filter 2 one after the other (measured, `station_tests.zig`): then "Both" is
/// the same as "Filter 1", and in "Serial 3" filter 2 is only in the feedback.
fn serial(p: *const Params, sc: usize) bool {
    return p[S.at(sc, s_.config)] < 2.5;
}

fn place(s: *const U.State, p: *const Params, sc: usize, q: *View) void {
    q.box = @splat(null);
    q.plus = @splat(null);
    var x: f32 = 12;
    var bottom: f32 = 0;
    const cols = [_]Group{ .osc, .filter, .voice, .insert, .send, .global, .out };
    for (cols) |g| {
        var l: U.List = .{};
        switch (g) {
            .osc => for ([_]u16{ 0, 1, 2, ring, ring + 1, noise }) |m| if (on(p, sc, m)) l.add(m),
            .filter => for (if (serial(p, sc)) [_]u16{ filter, shaper, filter + 1 } else [_]u16{ filter, filter + 1, shaper }) |m| if (on(p, sc, m)) l.add(m),
            .voice => l.add(voice),
            .insert => for (0..4) |k| if (on(p, sc, fx + sc * 4 + k)) l.add(fx + sc * 4 + k),
            .send => for (8..12) |k| if (on(p, sc, fx + k)) l.add(fx + k),
            .global => for (12..16) |k| if (on(p, sc, fx + k)) l.add(fx + k),
            .out => l.add(out),
            .mod => {},
        }
        const nth: ?usize = switch (g) {
            .insert => 0,
            .send => 1,
            .global => 2,
            else => null,
        };
        if (l.n == 0 and nth == null) continue;
        const w: f32 = if (l.n == 0) 58 else mw;
        var y: f32 = 30;
        for (l.s()) |m| {
            const h = bodyOf(p, sc, m).height(m, q.pic);
            q.box[m] = .{ .x = x, .y = y, .w = w, .h = h };
            y += h + gap_y;
        }
        if (nth) |c| if (l.n < 4) {
            q.plus[c] = .{ .x = x, .y = y, .w = w, .h = 22 };
            y += 22 + gap_y;
        };
        bottom = @max(bottom, y);
        x += w + gap_x;
    }
    var width = x - gap_x + 12;
    // the sources, wrapped to the width there is
    const room = @max(width, q.at.w);
    var y = bottom + 34;
    x = 12;
    var rh: f32 = 0;
    for ([_]usize{ macros, plays, env, env + 1 } ++ ([_]usize{ 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39 })) |m| {
        if (!sourceShown(s, p, sc, m)) continue;
        const w: f32 = if (m == macros) 196 else mw;
        if (x + w > room - 12 and x > 12) {
            x = 12;
            y += rh + 34;
            rh = 0;
        }
        const h = bodyOf(p, sc, m).height(m, q.pic);
        q.box[m] = .{ .x = x, .y = y, .w = w, .h = h };
        rh = @max(rh, h);
        x += w + 18;
        width = @max(width, x);
    }
    q.size = .{ width, y + rh + 14 };
}

// ------------------------------------------------------------------ drawing

pub fn draw(c0: *const Ctx, r0: Rect) void {
    const s = c0.st();
    const p = c0.p;
    const sc: usize = s.scene;
    var r = r0;
    if (r.w >= 700 and r.h >= 300) {
        // the editor of the picked module, and the cables as a list
        const w = @round(r.w * s.arr.inspector);
        const x = r.x + r.w - w;
        const lh = std.math.clamp(r.h * 0.3, 90, 260);
        if (s.insp == .mod) U.drawSection(c0, .{ .x = x, .y = r.y, .w = w, .h = r.h }, .mod) else {
            U.drawSection(c0, .{ .x = x, .y = r.y, .w = w, .h = r.h - lh - 5 }, s.insp);
            U.drawSection(c0, .{ .x = x, .y = r.y + r.h - lh, .w = w, .h = lh }, .mod);
        }
        if (c0.host == 0) U.divider(c0, 8, .{ .x = x - 5, .y = r.y, .w = 5, .h = r.h });
        r.w -= w + 5;
        if (r.h > 460) {
            U.keyboard(c0, .{ .x = r.x, .y = r.y + r.h - 48, .w = r.w, .h = 48 });
            r.h -= 53;
        }
    }
    const q = &s.pv[c0.host];
    q.at = r;
    q.pic = 38;
    place(s, p, sc, q);
    // four pictures at most stand above each other: oscillators and the sources
    const spare = r.h - q.size[1];
    if (spare > 12) {
        q.pic = 38 + @min(64, @floor(spare / 4));
        place(s, p, sc, q);
    }
    for (0..2) |k| {
        const lim = @max(0, q.size[k] - (if (k == 0) r.w else r.h));
        q.pan[k] = std.math.clamp(q.pan[k], 0, lim);
    }
    var spots: Spots = .{};
    var c = c0.*;
    c.clip = c0.clip.intersect(r);
    c.spots = &spots;
    c.box(r, c.t.surface_inset, 5, .well);
    c.hit(.canvas, 0, r);
    const ox = r.x - q.pan[0];
    const oy = r.y - q.pan[1];
    // a quiet grid of dots to pan against
    var gy = oy + 14;
    while (gy < r.y + r.h) : (gy += 28) {
        if (gy < r.y) continue;
        var gx = ox + 14;
        while (gx < r.x + r.w) : (gx += 28) if (gx > r.x) c.e.rect(.{ .x = gx, .y = gy, .w = 1.5, .h = 1.5 }, tk.withAlpha(c.dim, 45), 0.75, c.clip);
    }
    for (&q.box) |*b| if (b.*) |*x| {
        x.x += ox;
        x.y += oy;
    };
    for (&q.plus) |*b| if (b.*) |*x| {
        x.x += ox;
        x.y += oy;
    };
    captions(&c, q, 0, 4);
    soundCables(&c, q, sc);
    for (q.box, 0..) |b, m| if (b) |x| module(&c, sc, m, x);
    for (q.plus, 0..) |b, g| if (b) |x| {
        const over = s.drag == .module and s.drag.module.moved and s.drag.module.m >= fx and s.drag.module.m < env;
        c.box(x, if (over) tk.mix(c.t.surface_raised, c.acc, 0.25) else c.t.surface_raised, 4, .chip);
        c.centered(if (x.w < 100) "+ Effect" else "+ Effect here", x, x.y + 14.5, c.dim);
        c.hit(.add, g, x);
    };
    modCables(&c, sc, &spots);
    captions(&c, q, 4, 5); // over the cables, which leave upward from there
    // adding: always at hand
    const b: Rect = .{ .x = r.x + r.w - 98, .y = r.y + r.h - 28, .w = 90, .h = 20 };
    c.spots = null;
    c.box(b, c.acc, 4, .chip);
    c.centered("+ Add module", b, b.y + 13.5, U.onColor(c.t, c.acc));
    c.hit(.add, 2, b);
}

fn captions(c: *const Ctx, q: *const View, from: usize, to: usize) void {
    const s = c.st();
    const heads = [_]struct { []const u8, []const usize }{
        .{ "Oscillators", &.{ 0, 1, 2, ring, ring + 1, noise } },
        .{ "Filters", &.{ filter, shaper, filter + 1 } },
        .{ "Voice", &.{voice} },
        .{ "Output", &.{out} },
        .{ "Modulation: drag a plug onto any control", &.{ macros, plays } },
    };
    for (heads[from..to], from..) |h, k| for (h[1]) |m| if (q.box[m]) |b| {
        if (k == 4) c.e.rect(.{ .x = b.x, .y = b.y - 27, .w = c.e.measure(.micro, h[0]) + 6, .h = 14 }, c.t.surface_inset, 0, c.clip);
        c.label(h[0], b.x + 2, b.y - (if (k == 4) @as(f32, 17) else 9), 260, c.dim);
        break;
    };
    if (from == 0) for ([_][]const u8{ if (s.scene == 0) "Inserts A" else "Inserts B", "Sends", "Global" }, 0..) |n, g| {
        const top = topOf(q, s.scene, g) orelse continue;
        c.label(n, top.x + 2, top.y - 9, 90, c.dim);
    };
}
/// The first box (or the "+") of chain `g`.
fn topOf(q: *const View, sc: usize, g: usize) ?Rect {
    const k0: usize = chainStart(sc, g);
    for (0..4) |k| if (q.box[fx + k0 + k]) |b| return b;
    return q.plus[g];
}
fn chainStart(sc: usize, g: usize) usize {
    return switch (g) {
        0 => sc * 4,
        1 => 8,
        else => 12,
    };
}

fn module(c: *const Ctx, sc: usize, m: usize, r: Rect) void {
    if (r.intersect(c.clip).w < 1 or r.intersect(c.clip).h < 1) {
        // out of sight: its cables still need their ends
        return spotsOnly(c, sc, m, r);
    }
    const s = c.st();
    const sel = selected(s) == m;
    c.box(r.inset(-1), if (sel) c.acc else c.t.line_grid_bar, 6, .panel);
    c.box(r, c.t.surface_panel, 5, .panel);
    U.hud.focus(c.v, c.e, c.t, c.host, 100 + @as(u32, @intCast(m)), r, c.clip);
    c.hit(.body, m, r);
    const dropping = switch (s.drag) {
        .module => |w| w.moved and w.m >= fx and w.m < env and m >= fx and m < env and w.m != m,
        .route => |w| w.moved and (m == filter or m == filter + 1),
        else => false,
    };
    const head: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = 20 };
    if (dropping) c.box(head, tk.mix(c.t.surface_panel, c.acc, 0.3), 5, .panel);
    c.e.text(.xs_medium, title(c.p, m), r.x + 9, r.y + 14, c.ink, c.clip.intersect(head));
    c.hit(.mod, m, head);
    if (removable(m)) {
        const x: Rect = .{ .x = r.x + r.w - 19, .y = r.y + 2, .w = 16, .h = 16 };
        c.label("×", x.x + 5, x.y + 11.5, 10, c.dim);
        c.hit(.mod_del, m, x);
    }
    if (m < 6) {
        // the way out: drag it onto a filter
        const j: Rect = .{ .x = r.x + r.w - 7, .y = r.y + 24, .w = 14, .h = 14 };
        plug(c, j.x + 7, j.y + 7, c.acc);
        c.hit(.jack, m, j);
    }
    const b = bodyOf(c.p, sc, m);
    var y = r.y + 23;
    const x = r.x + 7;
    const w = r.w - 14;
    switch (m) {
        macros => {
            for (0..S.n_macros) |k| {
                const cw = w / 4;
                const cx = x + cw * @as(f32, @floatFromInt(k % 4));
                const cy = y + 58 * @as(f32, @floatFromInt(k / 4));
                source(c, S.src_macro1 + k, cx + 7, cy + 5);
                var nb: [4]u8 = undefined;
                U.knob(c, .{ .x = cx, .y = cy + 2, .w = cw, .h = 52 }, S.macro0 + k, std.fmt.bufPrint(&nb, "M{d}", .{k + 1}) catch "");
            }
            return;
        },
        plays => {
            for (play_src, play_names, 0..) |src, n, k| {
                const cw = w / 2;
                const q: Rect = .{ .x = x + cw * @as(f32, @floatFromInt(k % 2)), .y = y + 17 * @as(f32, @floatFromInt(k / 2)), .w = cw - 3, .h = 15 };
                c.label(n, q.x + 15, q.y + 11, q.w - 15, c.ink);
                source(c, src, q.x + 6, q.y + 7.5);
            }
            return;
        },
        env, env + 1 => source(c, S.src_amp + m - env, r.x + r.w / 2, r.y),
        lfo...lfo + 11 => source(c, S.src_lfo1 + m - lfo, r.x + r.w / 2, r.y),
        else => {},
    }
    for (b.picks.s()) |i| {
        U.pick(c, .{ .x = x, .y = y, .w = w, .h = 18 }, i, "");
        y += 21;
    }
    if (b.pic) {
        const q: Rect = .{ .x = x, .y = y, .w = w, .h = s.pv[c.host].pic };
        picture(c, sc, m, q);
        y += q.h + 5;
    }
    const cw = w / @as(f32, @floatFromInt(b.cols));
    for (b.knobs.s(), 0..) |i, k| {
        const q: Rect = .{ .x = x + cw * @as(f32, @floatFromInt(k % b.cols)), .y = y + row_h * @as(f32, @floatFromInt(k / b.cols)), .w = cw, .h = row_h };
        control(c, q, i);
    }
}
fn control(c: *const Ctx, q: Rect, i: usize) void {
    if (S.choicesOf(c.p, i).len > 0) {
        c.spots.?.add(i, q.x + q.w / 2, q.y + 10);
        return U.pick(c, .{ .x = q.x + 1, .y = q.y + 16, .w = q.w - 2, .h = 18 }, i, U.short(c.p, i));
    }
    U.knob(c, q, i, U.short(c.p, i));
}
fn spotsOnly(c: *const Ctx, sc: usize, m: usize, r: Rect) void {
    const sp = c.spots.?;
    const b = bodyOf(c.p, sc, m);
    for (b.knobs.s()) |i| sp.add(i, r.x + r.w / 2, r.y + r.h / 2);
    switch (m) {
        macros => for (0..S.n_macros) |k| {
            sp.src[S.src_macro1 + k] = .{ r.x + r.w / 2, r.y };
        },
        plays => for (play_src) |x| {
            sp.src[x] = .{ r.x + r.w / 2, r.y };
        },
        env, env + 1 => sp.src[S.src_amp + m - env] = .{ r.x + r.w / 2, r.y },
        lfo...lfo + 11 => sp.src[S.src_lfo1 + m - lfo] = .{ r.x + r.w / 2, r.y },
        else => {},
    }
}
const play_src = [_]usize{ 1, 2, 6, 5, 4, 3, 32, 31, 30, 36 };
const play_names = [_][]const u8{ "Velocity", "Key", "Mod Wheel", "Pitch Bend", "Pressure", "Poly Press.", "Random", "Random ±", "Release Vel.", "Expression" };

/// The picture of the section, for one module: the sections' own state is borrowed for the moment.
fn picture(c: *const Ctx, sc: usize, m: usize, q: Rect) void {
    const s = c.st();
    const keep = .{ s.flt, s.lfo };
    defer {
        s.flt = keep[0];
        s.lfo = keep[1];
    }
    switch (m) {
        0, 1, 2 => U.oscDisplay(c, q, sc, m, @intFromFloat(c.p[S.oscType(sc, m)])),
        filter, filter + 1 => {
            s.flt = @intCast(m - filter);
            U.filterDisplay(c, q, sc);
        },
        env, env + 1 => U.envDisplay(c, q, S.at(sc, @as(usize, if (m == env) s_.amp else s_.fenv)), m - env),
        lfo...lfo + 11 => {
            s.lfo = @intCast(m - lfo);
            U.lfoDisplay(c, q, S.lfoAt(sc, m - lfo, 0));
        },
        else => {
            U.well(c, q);
            U.trace(c, q.inset(4), c.acc);
        },
    }
}

fn plug(c: *const Ctx, x: f32, y: f32, col: tk.Rgba) void {
    const sq = U.hud.on(c.t); // square plugs
    c.e.rect(.{ .x = x - 5, .y = y - 5, .w = 10, .h = 10 }, col, if (sq) 0 else 5, c.clip);
    c.e.rect(.{ .x = x - 2, .y = y - 2, .w = 4, .h = 4 }, c.t.surface_inset, if (sq) 0 else 2, c.clip);
}
fn source(c: *const Ctx, src: usize, x: f32, y: f32) void {
    c.spots.?.src[src] = .{ x, y };
    if (c.st().src == src) c.e.rect(.{ .x = x - 7, .y = y - 7, .w = 14, .h = 14 }, c.ink, if (U.hud.on(c.t)) 0 else 7, c.clip);
    plug(c, x, y, c.mod);
    c.hit(.src, src, .{ .x = x - 8, .y = y - 8, .w = 16, .h = 16 });
}

// ------------------------------------------------------------------ cables

const steps = 22;
fn bez(a: [2]f32, b: [2]f32, c: [2]f32, d: [2]f32, u: f32) [2]f32 {
    const v = 1 - u;
    const k = [4]f32{ v * v * v, 3 * v * v * u, 3 * v * u * u, u * u * u };
    return .{ k[0] * a[0] + k[1] * b[0] + k[2] * c[0] + k[3] * d[0], k[0] * a[1] + k[1] * b[1] + k[2] * c[1] + k[3] * d[1] };
}
fn curve(e: *draw_.Emitter, a: [2]f32, b: [2]f32, c: [2]f32, d: [2]f32, w: f32, col: tk.Rgba, clip: Rect) void {
    var last = a;
    for (1..steps + 1) |i| {
        const q = bez(a, b, c, d, @as(f32, @floatFromInt(i)) / steps);
        e.segment(last[0], last[1], q[0], q[1], w, col, clip);
        last = q;
    }
}
/// From a box's right side to another's left.
fn across(c: *const Ctx, a: [2]f32, b: [2]f32) void {
    if (U.hud.on(c.t)) {
        if (@abs(a[1] - b[1]) < 1) return c.e.segment(a[0], a[1], b[0], b[1], 2.5, c.acc, c.clip);
        const x = b[0] - 15; // one trunk just before the target
        return U.hud.path(c.e, &.{ a, .{ x, a[1] }, .{ x, b[1] }, b }, 2.5, c.acc, c.clip);
    }
    const k = std.math.clamp(@abs(b[0] - a[0]) * 0.5, 14, 90);
    curve(c.e, a, .{ a[0] + k, a[1] }, .{ b[0] - k, b[1] }, b, 2.5, c.acc, c.clip);
}
fn outOf(q: *const View, m: usize) ?[2]f32 {
    const b = q.box[m] orelse return null;
    return .{ b.x + b.w, b.y + 31 };
}
fn into(q: *const View, m: usize) ?[2]f32 {
    const b = q.box[m] orelse return null;
    return .{ b.x, b.y + 10 };
}
/// From one box down to the next in its column.
fn down(c: *const Ctx, q: *const View, m: usize, n: usize) void {
    const a = q.box[m] orelse return;
    const b = q.box[n] orelse return;
    if (b.x == a.x and b.y > a.y and b.y - a.y - a.h < gap_y + 1) {
        const x = a.x + a.w / 2;
        c.e.segment(x, a.y + a.h, x, b.y, 2.5, c.acc, c.clip);
    } else { // past a box between them: round the outside
        const p0 = [2]f32{ a.x + a.w, a.y + a.h - 12 };
        const p1 = [2]f32{ b.x + b.w, b.y + 10 };
        curve(c.e, p0, .{ p0[0] + 20, p0[1] }, .{ p1[0] + 20, p1[1] }, p1, 2.5, c.acc, c.clip);
    }
}

fn soundCables(c: *const Ctx, q: *const View, sc: usize) void {
    const p = c.p;
    const f1 = q.box[filter] != null;
    const f2 = q.box[filter + 1] != null;
    const sh = q.box[shaper] != null;
    const ser = serial(p, sc);
    const loop2 = p[S.at(sc, s_.config)] == 2;
    // the filter block: where a sound for filter k enters, what follows what
    const in1: usize = if (f1) filter else if (sh) shaper else if (ser and f2 and !loop2) filter + 1 else voice;
    const in2: usize = if (f2) filter + 1 else if (!ser and sh) shaper else voice;
    for (0..6) |m| {
        const a = outOf(q, m) orelse continue;
        const route = p[S.at(sc, mixOf(m) + 3)];
        const to1 = route < 1.5;
        const to2 = route > 1.5 or (route > 0.5 and !ser);
        if (to1) across(c, a, into(q, in1).?);
        if (to2 and !(to1 and in1 == in2)) across(c, a, into(q, in2).?);
        // both ways: each end can be taken off again
        if (to1 and to2 and in1 != in2) for ([_]usize{ in1, in2 }, 0..) |t, k| {
            const e = into(q, t).?;
            const b: Rect = .{ .x = e[0] - 15, .y = e[1] - 6 + 13 * @as(f32, @floatFromInt(m % 3)), .w = 12, .h = 12 };
            c.e.rect(b, c.acc, 6, c.clip);
            c.label("×", b.x + 3, b.y + 9.5, 10, U.onColor(c.t, c.acc));
            c.hit(.unroute, m * 2 + k, b);
        };
    }
    // oscillators modulating each other
    const fm: usize = @intFromFloat(p[S.at(sc, s_.fm_routing)]);
    const pairs: []const [2]usize = switch (fm) {
        1 => &.{.{ 1, 0 }},
        2 => &.{ .{ 2, 1 }, .{ 1, 0 } },
        3 => &.{ .{ 1, 0 }, .{ 2, 0 } },
        else => &.{},
    };
    for (pairs) |pr| {
        const a = q.box[pr[0]] orelse continue;
        const b = q.box[pr[1]] orelse continue;
        const y0 = a.y + 10;
        const y1 = b.y + b.h - 14;
        curve(c.e, .{ a.x, y0 }, .{ a.x - 12, y0 }, .{ b.x - 12, y1 }, .{ b.x, y1 }, 2, c.ink, c.clip);
        c.label("FM", b.x + 4, y1 + 9, 20, c.dim);
    }
    if (ser) {
        var last: ?usize = null;
        for ([_]usize{ filter, shaper, filter + 1 }) |m| if (q.box[m] != null) {
            if (last) |l| down(c, q, l, m);
            if (m == filter + 1 and loop2) {
                // back to the start, by the feedback control
                const a = q.box[m].?;
                const b = q.box[last orelse m].?;
                const top = if (f1) q.box[filter].? else b;
                curve(c.e, .{ a.x, a.y + 34 }, .{ a.x - 14, a.y + 34 }, .{ top.x - 14, top.y + 34 }, .{ top.x, top.y + 34 }, 1.6, c.dim, c.clip);
                c.label("feedback only", a.x + 62, a.y + 14, 90, c.dim);
                continue;
            }
            last = m;
        };
        if (last) |l| across(c, outOf(q, l).?, into(q, voice).?);
    } else {
        const next: usize = if (sh) shaper else voice;
        for ([_]usize{ filter, filter + 1 }) |m| if (q.box[m] != null) {
            if (sh) down(c, q, m, shaper) else across(c, outOf(q, m).?, into(q, next).?);
        };
        if (sh) across(c, outOf(q, shaper).?, into(q, voice).?);
    }
    // voice -> inserts -> global -> output, sends beside
    var end: usize = voice;
    end = chain(c, q, end, fx + chainStart(sc, 0));
    const pre = end;
    var g0: usize = out;
    for (0..4) |k| if (q.box[fx + 12 + k] != null) {
        g0 = fx + 12 + k;
        break;
    };
    for (8..12) |k| if (q.box[fx + k] != null) {
        across(c, outOf(q, pre).?, into(q, fx + k).?);
        across(c, outOf(q, fx + k).?, into(q, g0).?);
    };
    // past the send column: over the top, not through its boxes
    const a = outOf(q, pre).?;
    const b = into(q, g0).?;
    if (topOf(q, sc, 1)) |t| {
        const y = t.y - 22;
        if (U.hud.on(c.t)) {
            U.hud.path(c.e, &.{ a, .{ a[0] + 12, a[1] }, .{ a[0] + 12, y }, .{ b[0] - 14, y }, .{ b[0] - 14, b[1] }, b }, 2.5, c.acc, c.clip);
        } else {
        curve(c.e, a, .{ a[0] + 16, a[1] }, .{ a[0] + 4, y }, .{ @min(a[0] + 30, t.x), y }, 2.5, c.acc, c.clip);
        const x1 = b[0] - 30;
        c.e.segment(@min(a[0] + 30, t.x), y, x1, y, 2.5, c.acc, c.clip);
        curve(c.e, .{ x1, y }, .{ x1 + 24, y }, .{ b[0] - 20, b[1] }, b, 2.5, c.acc, c.clip);
        }
    } else across(c, a, b);
    if (g0 != out) {
        const last = chain(c, q, null, fx + 12);
        across(c, outOf(q, last).?, into(q, out).?);
    }
}
/// Cables along a chain of effects from `from`; returns its last box.
fn chain(c: *const Ctx, q: *const View, from: ?usize, first: usize) usize {
    var last = from;
    for (first..first + 4) |m| if (q.box[m] != null) {
        if (last) |l| if (l >= first and l < first + 4) down(c, q, l, m) else across(c, outOf(q, l).?, into(q, m).?);
        last = m;
    };
    return last.?;
}

fn modCables(c: *const Ctx, sc: usize, sp: *const Spots) void {
    const s = c.st();
    var elsewhere: usize = 0;
    for (0..S.n_routes) |k| {
        const r = S.routeOf(c.p, k) orelse continue;
        // the scene LFOs of scene B have a name of their own for targets outside it
        const own: usize = if (r.src_i >= 41) r.src_i - 41 + S.src_scene_lfo1 else r.src_i;
        const a = sp.src[own];
        const b = sp.find(r.dst);
        if (a == null or b == null or (r.src_i >= 41) != (sc == 1) and r.src_i >= 41) {
            elsewhere += 1;
            continue;
        }
        const lit = s.src == 0 or s.src == r.src_i;
        const col = tk.withAlpha(c.mod, if (s.src == 0) 190 else if (lit) 255 else 60);
        const a0 = a.?;
        const b0 = b.?;
        const pull = std.math.clamp(@abs(a0[1] - b0[1]) * 0.45, 26, 150);
        const c1 = [2]f32{ a0[0], a0[1] - pull };
        // in from the side it comes from, so the knob's name stays free
        const c2 = [2]f32{ b0[0] + 16, b0[1] + pull * 0.7 };
        const wd: f32 = if (lit and s.src != 0) 2.4 else 1.7;
        // square: up to a lane of its own above the sources, over, and up to the control
        const lane = a0[1] - @as(f32, if (own >= S.src_macro1 and own < S.src_macro1 + S.n_macros) 58 else 30) - 8 * @as(f32, @floatFromInt(k % 3));
        const square = U.hud.on(c.t);
        if (square) U.hud.path(c.e, &.{ a0, .{ a0[0], lane }, .{ b0[0] + 10, lane }, .{ b0[0] + 10, b0[1] }, b0 }, wd, col, c.clip) else curve(c.e, a0, c1, c2, b0, wd, col, c.clip);
        if (!lit) continue;
        // the bead: how deep, spread along the cable so neighbours do not cover each other
        const u = @as(f32, if (square) 0.6 else 0.3) + 0.07 * @as(f32, @floatFromInt(k % 5)); // square: past the caption
        const m = if (square) [2]f32{ a0[0] + (b0[0] + 10 - a0[0]) * u, lane } else bez(a0, c1, c2, b0, u);
        const w: f32 = 30;
        const q: Rect = .{ .x = m[0] - w / 2, .y = m[1] - 7, .w = w, .h = 14 };
        c.box(q, c.mod, 7, .chip);
        var nb: [16]u8 = undefined;
        c.centered(std.fmt.bufPrint(&nb, "{d:.0}", .{r.depth * 100}) catch "", q, q.y + 10.5, U.onColor(c.t, c.mod));
        c.hit(.wire, k, q);
    }
    if (elsewhere > 0) {
        var nb: [64]u8 = undefined;
        const at = s.pv[c.host].at;
        // on a plate of its own: in the low rack modules reach down here
        const q: Rect = .{ .x = at.x + 6, .y = at.y + at.h - 20, .w = 300, .h = 16 };
        c.box(q, c.t.surface_inset, 3, .chip);
        c.label(std.fmt.bufPrint(&nb, "{d} more cable{s} in the other scene or on a part that is off", .{ elsewhere, if (elsewhere == 1) "" else "s" }) catch "", at.x + 10, at.y + at.h - 7, 330, c.dim);
    }
}

pub fn emitRoute(v: *V, e: *draw_.Emitter, full: Rect, o: usize, from: [2]f32) void {
    _ = o;
    const b = v.pointer;
    const k = @max(20, @abs(b[0] - from[0]) * 0.5);
    curve(e, from, .{ from[0] + k, from[1] }, .{ b[0] - k, b[1] }, b, 3, v.tok.accent, full);
}
pub fn emitCarried(v: *V, e: *draw_.Emitter, full: Rect, m: usize) void {
    if (m < fx or m >= env) return;
    const p = U.paramsOf(v) orelse return;
    U.carried(v, e, full, title(p, m), target(v) != null);
}

// ------------------------------------------------------------------ edits

/// Write `want` over the current sound as one gesture.
fn apply(v: *V, cur: *const Params, want: *const Params, key: u64) void {
    var b: [S.n]S.Set = undefined;
    for (S.diff(cur, want, &b)) |x| U.set(v, x.i, x.v, key);
}

/// Two effect places change what they hold: type, values, sync, and the cables into them. Between
/// two sends the send levels go along.
fn exchange(p: *Params, a: usize, b: usize) void {
    const sa = S.fx_order[a];
    const sb = S.fx_order[b];
    for (0..13) |k| std.mem.swap(f32, &p[S.fxType(sa) + k], &p[S.fxType(sb) + k]);
    std.mem.swap(f32, &p[S.fxsync0 + sa], &p[S.fxsync0 + sb]);
    var pairs: [3][2]usize = undefined;
    var n: usize = 0;
    if (a >= 8 and a < 12 and b >= 8 and b < 12) {
        pairs[0] = .{ a - 8, b - 8 }; // the returns are the first four parameters
        pairs[1] = .{ S.at(0, s_.send + a - 8), S.at(0, s_.send + b - 8) };
        pairs[2] = .{ S.at(1, s_.send + a - 8), S.at(1, s_.send + b - 8) };
        n = 3;
        for (pairs) |q| std.mem.swap(f32, &p[q[0]], &p[q[1]]);
    }
    for (0..S.n_routes) |k| {
        const d = p[S.routeDst(k)];
        if (d < 1) continue;
        const i: usize = @as(usize, @intFromFloat(d)) - 1;
        var j = i;
        if (i >= S.fxType(sa) and i < S.fxType(sa) + 13) j = i - S.fxType(sa) + S.fxType(sb) else if (i >= S.fxType(sb) and i < S.fxType(sb) + 13) j = i - S.fxType(sb) + S.fxType(sa);
        for (pairs[0..n]) |q| {
            if (i == q[0]) j = q[1] else if (i == q[1]) j = q[0];
        }
        p[S.routeDst(k)] = @floatFromInt(j + 1);
    }
}
fn groupOf(k: usize) usize {
    return k / 4;
}
/// Carry the effect at place `a` to place `b`: along its own chain the others close up, into another
/// chain it changes places.
fn carry(p: *Params, a: usize, b: usize) void {
    if (groupOf(a) != groupOf(b)) return exchange(p, a, b);
    var k = a;
    while (k < b) : (k += 1) exchange(p, k, k + 1);
    while (k > b) : (k -= 1) exchange(p, k, k - 1);
}
fn freeSlot(p: *const Params, k0: usize) ?usize {
    for (k0..k0 + 4) |k| if (p[S.fxType(S.fx_order[k])] == 0) return k;
    return null;
}

/// Where a carried effect would land: another effect, or a chain's "+".
fn target(v: *const V) ?usize {
    const s = &v.station;
    const from = switch (s.drag) {
        .module => |w| @as(usize, w.m) -% fx,
        else => return null,
    };
    if (U.hitAt(v, .mod) orelse U.hitAt(v, .body)) |m| if (m >= fx and m < env) return if (m - fx == from) null else m - fx;
    if (U.hitAt(v, .add)) |g| {
        const k0 = chainStart(s.scene, g);
        const p = U.paramsOf(v) orelse return null;
        if (groupOf(from) == groupOf(k0)) { // to the end of its own chain
            var last = from;
            for (k0..k0 + 4) |k| if (p[S.fxType(S.fx_order[k])] != 0) {
                last = k;
            };
            return if (last == from) null else last;
        }
        return freeSlot(p, k0);
    }
    return null;
}

/// Does automation or a 3DAW modulator hold on to a parameter that moving `a` to `b` would shift?
fn held(p: *const core.Project, dev: core.Id, a: usize, b: usize) bool {
    const S2 = struct {
        fn in(i: usize, x: usize, y: usize) bool {
            const same = groupOf(x) == groupOf(y);
            for (0..S.n_fx) |k| {
                const moves = if (same) k >= @min(x, y) and k <= @max(x, y) else k == x or k == y;
                if (!moves) continue;
                const t = S.fxType(S.fx_order[k]);
                if (i >= t and i < t + 13 or i == S.fxsync0 + S.fx_order[k]) return true;
                if (same and k >= 8 and k < 12 and (i == k - 8 or i == S.at(0, s_.send + k - 8) or i == S.at(1, s_.send + k - 8))) return true;
            }
            return false;
        }
    };
    for (p.tracks.items) |*t| {
        for (t.auto_lanes.items) |*l| if (l.addr.owner == dev and S2.in(l.addr.param, a, b)) return true;
        for (t.routes.items) |*r| if (r.addr.owner == dev and S2.in(r.addr.param, a, b)) return true;
    }
    return false;
}

pub fn drop(v: *V, m: usize) void {
    if (m < fx or m >= env) return;
    const to = target(v) orelse return;
    const cur = U.paramsOf(v) orelse return;
    if (held(v.project.?, v.station.dev, m - fx, to)) {
        @import("areas_view.zig").say(v, "Not moved: automation or a modulator holds on to one of these effects", .{});
        return;
    }
    var want = cur.*;
    carry(&want, m - fx, to);
    apply(v, cur, &want, v.station.key);
    v.station.insp = .effects;
    v.station.slot = @intCast(to);
}

/// An oscillator's plug was let go: over a filter it is routed there too.
pub fn dropRoute(v: *V, o: usize) void {
    const m = U.hitAt(v, .body) orelse return;
    if (m != filter and m != filter + 1) return;
    const p = U.paramsOf(v) orelse return;
    const i = S.at(v.station.scene, mixOf(o) + 3);
    const want: f32 = if (m == filter) 0 else 2;
    if (p[i] == want) return;
    // side by side and the other one is on: play into both; else move
    U.set(v, i, if (p[i] != 1 and !serial(p, v.station.scene) and on(p, v.station.scene, if (m == filter) filter + 1 else filter)) 1 else want, v.station.key);
}

pub fn remove(v: *V, p: *const Params, m: usize, key: u64) void {
    const s = &v.station;
    const sc: usize = s.scene;
    switch (m) {
        0...5 => U.set(v, S.at(sc, mixOf(m) + 1), 1, key),
        filter => U.set(v, S.at(sc, s_.type1), 0, key),
        filter + 1 => U.set(v, S.at(sc, s_.type2), 0, key),
        shaper => U.set(v, S.at(sc, s_.shaper), 0, key),
        fx...fx + 15 => U.set(v, S.fxType(S.fx_order[m - fx]), 0, key),
        lfo...lfo + 11 => {
            s.shown &= ~(@as(u16, 1) << @intCast(m - lfo));
            // its cables go with it
            const id = S.src_lfo1 + m - lfo;
            for (0..S.n_routes) |k| if (S.routeOf(p, k)) |r| if (r.src.id == id) {
                const ds = S.rows[r.dst].scene;
                const theirs: usize = if (r.src.scene == 1 or ds == 2) 1 else 0;
                if (theirs != sc) continue;
                U.set(v, S.routeSrc(k), 0, key);
                U.set(v, S.routeDst(k), 0, key);
                U.set(v, S.routeDepth(k), 0, key);
            };
        },
        else => {},
    }
}

// ------------------------------------------------------------------ the "Add" list

const parts = [_][]const u8{ "Oscillator", "Noise", "Ring 1 x 2", "Ring 2 x 3", "Filter", "Shaper", "LFO", "Scene LFO" };
const fx_base = 32;
pub fn addName(i: usize) []const u8 {
    if (i < parts.len) return parts[i];
    const names = S.rows[S.fxType(0)].choices;
    return if (i >= fx_base and i - fx_base < names.len) names[i - fx_base] else "";
}
fn canAdd(s: *const U.State, p: *const Params, i: usize) bool {
    const sc: usize = s.scene;
    return switch (i) {
        0 => !on(p, sc, 0) or !on(p, sc, 1) or !on(p, sc, 2),
        1 => !on(p, sc, noise),
        2 => !on(p, sc, ring),
        3 => !on(p, sc, ring + 1),
        4 => !on(p, sc, filter) or !on(p, sc, filter + 1),
        5 => !on(p, sc, shaper),
        6, 7 => for (0..6) |k| {
            if (!sourceShown(s, p, sc, lfo + (i - 6) * 6 + k)) break true;
        } else false,
        else => freeSlot(p, chainStart(sc, s.add_to)) != null,
    };
}

pub fn addList(c: *const Ctx) void {
    const s = c.st();
    const rh: f32 = 17;
    var n_fx: usize = 0;
    for (1..S.fx_types.len) |k| n_fx += @intFromBool(S.fxAvailable(k));
    const cols: usize = if (c.full.h < 260) 4 else 2;
    const rows = (n_fx + cols - 1) / cols;
    const cw: f32 = 92;
    const w = 100 + cw * @as(f32, @floatFromInt(cols)) + 12;
    const box = U.place(c, w, @max(rh * @as(f32, @floatFromInt(rows)) + 46, 24 + rh * parts.len));
    U.sheet(c, box);
    c.label("Parts", box.x + 11, box.y + 15, 80, c.dim);
    for (0..parts.len) |i| addRow(c, i, .{ .x = box.x + 4, .y = box.y + 20 + rh * @as(f32, @floatFromInt(i)), .w = 92, .h = rh - 1 });
    const x0 = box.x + 104;
    c.label("Effect", x0 + 7, box.y + 15, 40, c.dim);
    for ([_][]const u8{ "Insert", "Send", "Global" }, 0..) |n, g| c.chip(.{ .x = x0 + 46 + 46 * @as(f32, @floatFromInt(g)), .y = box.y + 4, .w = 44, .h = 16 }, n, s.add_to == g, .add_to, g);
    var at: usize = 0;
    for (1..S.fx_types.len) |k| {
        if (!S.fxAvailable(k)) continue;
        addRow(c, fx_base + k, .{ .x = x0 + cw * @as(f32, @floatFromInt(at / rows)), .y = box.y + 24 + rh * @as(f32, @floatFromInt(at % rows)), .w = cw - 3, .h = rh - 1 });
        at += 1;
    }
    if (!canAdd(s, c.p, fx_base + 1)) c.label("This chain is full: four effects", x0 + 7, box.y + box.h - 7, 180, c.t.state_warn);
}
fn addRow(c: *const Ctx, i: usize, q: Rect) void {
    if (canAdd(c.st(), c.p, i)) return U.listRow(c, q, addName(i), false, .add_row, i);
    c.label(addName(i), q.x + 7, q.y + q.h / 2 + 3.5, q.w - 9, tk.withAlpha(c.dim, 130));
}

pub fn add(v: *V, p: *const Params, i: usize, key: u64) void {
    const s = &v.station;
    const sc: usize = s.scene;
    if (!canAdd(s, p, i)) return;
    const m: usize = switch (i) {
        0 => for (0..3) |k| {
            if (!on(p, sc, k)) break k;
        } else return,
        1 => noise,
        2 => ring,
        3 => ring + 1,
        4 => if (!on(p, sc, filter)) filter else filter + 1,
        5 => shaper,
        6, 7 => for (0..6) |k| {
            if (!sourceShown(s, p, sc, lfo + (i - 6) * 6 + k)) break lfo + (i - 6) * 6 + k;
        } else return,
        else => fx + freeSlot(p, chainStart(sc, s.add_to)).?,
    };
    switch (m) {
        0...5 => U.set(v, S.at(sc, mixOf(m) + 1), 0, key),
        filter => U.set(v, S.at(sc, s_.type1), 2, key), // a 24 dB low-pass
        filter + 1 => U.set(v, S.at(sc, s_.type2), 2, key),
        shaper => U.set(v, S.at(sc, s_.shaper), 1, key),
        lfo...lfo + 11 => s.shown |= @as(u16, 1) << @intCast(m - lfo),
        else => {
            U.set(v, S.fxType(S.fx_order[m - fx]), @floatFromInt(i - fx_base), key);
            // a send nothing is sent to would be silent
            if (m - fx >= 8 and m - fx < 12) {
                const l = S.at(sc, s_.send + (m - fx - 8));
                if (p[l] <= 0.001) U.set(v, l, 0.7, key);
            }
        },
    }
    select(s, m);
}

// ------------------------------------------------------------------ tests

test "patch view: every engine parameter of a scene has a module, and cables follow a moved effect" {
    for (0..S.n_engine) |i| {
        const sc = @max(1, S.rows[i].scene) - 1;
        const m = moduleOf(sc, i) orelse return error.NoModule;
        try std.testing.expect(m < n_modules);
    }
    var p = F.defaults(.station);
    // A inserts: delay, chorus, EQ; a cable into the chorus
    for ([_]f32{ 1, 9, 6 }, 0..) |t, k| {
        const i = S.fxType(S.fx_order[k]);
        const was = p[i];
        p[i] = t;
        S.edited(&p, i, was);
    }
    const chorus = S.fxParam(S.fx_order[1], 0);
    p[chorus] = 0.77;
    p[S.routeSrc(0)] = 17;
    p[S.routeDst(0)] = @floatFromInt(chorus + 1);
    p[S.routeDepth(0)] = 0.3;
    const before = p;
    carry(&p, 1, 0);
    try std.testing.expectEqual(@as(f32, 9), p[S.fxType(S.fx_order[0])]);
    try std.testing.expectEqual(@as(f32, 1), p[S.fxType(S.fx_order[1])]);
    try std.testing.expectEqual(@as(f32, 0.77), p[S.fxParam(S.fx_order[0], 0)]);
    try std.testing.expectEqual(@as(f32, @floatFromInt(S.fxParam(S.fx_order[0], 0) + 1)), p[S.routeDst(0)]);
    // delay, chorus, EQ -> first to last closes the gap; and the same way back
    carry(&p, 0, 1);
    try std.testing.expectEqualSlices(f32, &before, &p);
    carry(&p, 0, 2);
    try std.testing.expectEqual(@as(f32, 9), p[S.fxType(S.fx_order[0])]);
    try std.testing.expectEqual(@as(f32, 6), p[S.fxType(S.fx_order[1])]);
    try std.testing.expectEqual(@as(f32, 1), p[S.fxType(S.fx_order[2])]);
}
