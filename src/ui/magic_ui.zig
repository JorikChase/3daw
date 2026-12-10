//! 3MAGIC grid workspace (D107, D108), first in-app version.
//!
//! The R23 tile map (`magic/tilemap.zig`) drawn as isometric pixel-art prisms (`Kind.iso`, one
//! instance per element, procedural placeholder art in the 3magic-pixel style until Blender
//! plates / hand-made sprites exist), emitted back to front one diagonal at a time (no sort).
//! Tools: module, waterway (channel), cable, dam, raise, lower, erase; ghost preview under the
//! pointer; drag to route a waterway or cable tile by tile; click a channel edge to toggle a
//! dam; fixed view + flip (D108). Essence balls flow along linked channels and stop at dams.
//! Keys (D108): R rotate, [ ] flip, Shift = raise/lower on the land tools, Ctrl/⌘ = height lock
//! (route at the start tile's height). The map is view state for now (not in the project).
//! Track building: every waterway / cable piece has its own height. Shift + vertical drag,
//! Shift + wheel or PgUp/PgDn raise or lower the route end (the ghost shows the height and its
//! shadow); the route inserts gentle / steep slopes between the start and end heights; raised
//! pieces stand on automatic pillars (cables on poles) and can cross over lower things; the Lift
//! tool puts a pump on a climb, without which the balls roll back down.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const T = @import("types.zig");
const vw = @import("view.zig");
const anim = @import("anim.zig");
pub const tm = @import("magic/tilemap.zig");

const View = vw.View;
const Rect = draw.Rect;
const Rgba = tk.Rgba;
const hex = tk.parseHex;

pub const Tool = enum(u8) {
    module,
    waterway,
    cable,
    dam,
    lift,
    raise,
    lower,
    erase,
    pub fn label(t: Tool) []const u8 {
        return switch (t) {
            .module => "Module",
            .waterway => "Waterway",
            .cable => "Cable",
            .dam => "Dam",
            .lift => "Lift",
            .raise => "Raise",
            .lower => "Lower",
            .erase => "Erase",
        };
    }
};
pub const tools = [_]Tool{ .module, .waterway, .cable, .dam, .lift, .raise, .lower, .erase };

/// Module types (placeholder colours = categories until the registry, module.zon, lands).
pub const ModuleType = struct { name: []const u8, body: []const u8, light: []const u8, height: u8 };
pub const module_types = [_]ModuleType{
    .{ .name = "cauldron", .body = "#6a4a2a", .light = "#ffae48", .height = 6 },
    .{ .name = "mortar", .body = "#5a5a6a", .light = "#d870e8", .height = 4 },
    .{ .name = "heat sink", .body = "#7e3d21", .light = "#e5661a", .height = 5 },
    .{ .name = "filter", .body = "#2b4f5a", .light = "#3fb6e8", .height = 4 },
    .{ .name = "vial", .body = "#33505a", .light = "#62c96a", .height = 8 },
};

pub const map_w = 20;
pub const map_h = 16;
const ground: u8 = 2;

pub const Ball = struct { r: tm.Roll = undefined, hue: u8 = 0, alive: bool = false, ttl: f32 = 0 };

/// Highest height offset the route end can be raised by (units).
pub const max_zoff: u8 = 40;

pub const State = struct {
    map: ?tm.Map = null,
    tool: Tool = .waterway,
    module: u8 = 0,
    dir: u2 = 0,
    /// View rotation: 0 or 2 (fixed view + flip, D108).
    rot: u2 = 0,
    hover: ?[2]i32 = null,
    hover_uv: [2]f32 = .{ 0.5, 0.5 },
    /// Routing drag (waterway / cable): start tile; the path follows the pointer.
    drag_from: ?[2]i32 = null,
    lock_z: ?u8 = null,
    /// Track building: height of the route end above its ground (units, even), the start
    /// height and offset captured on press, the Shift-drag anchor, and the ghost's end height.
    zoff: u8 = 0,
    za: u8 = 0,
    zoff_press: u8 = 0,
    shift_y: ?f32 = null,
    ghost_z: ?u8 = null,
    last_status: tm.Status = .ok,
    balls: [16]Ball = @splat(.{}),
    spawn_acc: f32 = 0,
    seed: u32 = 0x3a61c,
    /// Last drawn map rect (points), for keys and MCP picking.
    rect: Rect = .{},
    /// MCP preview: a virtual pointer tile (ghost) and, for routes, a virtual drag start.
    mcp_hover: ?[2]i32 = null,
    mcp_from: ?[2]i32 = null,
    /// For headless tests / MCP: advance the balls this many seconds on the next frame.
    step_pending: f32 = 0,

    pub fn deinit(s: *State) void {
        if (s.map) |*m| m.deinit();
        s.map = null;
    }
};

fn ensureMap(v: *View) *tm.Map {
    const s = &v.magic;
    if (s.map == null) {
        s.map = tm.Map.init(v.gpa, map_w, map_h, map_w * map_h * 6, ground) catch return undefined;
        seedDemo(&s.map.?);
    }
    return &s.map.?;
}

/// A small starting layout: a terrace, a waterway loop with a dam, two modules and a cable,
/// so the workspace opens with something to play with (and screenshots show every element).
fn seedDemo(m: *tm.Map) void {
    _ = m.raiseLand(2, 2, 7, 6, true, .execute);
    var x: i32 = 4;
    while (x <= 14) : (x += 1) _ = m.placeLink(.channel, x, 9, groundAt(m, x, 9), null, false, .execute);
    var y: i32 = 9;
    while (y <= 13) : (y += 1) _ = m.placeLink(.channel, 14, y, groundAt(m, 14, y), null, false, .execute);
    x = 14;
    while (x >= 8) : (x -= 1) _ = m.placeLink(.channel, x, 13, groundAt(m, x, 13), null, false, .execute);
    _ = m.placeDam(10, 13, groundAt(m, 10, 13), 3, .execute);
    _ = m.placeModule(9, 6, groundAt(m, 9, 6), module_types[0].height, 0xF, 0, 0, .execute);
    _ = m.placeModule(12, 5, groundAt(m, 12, 5), module_types[2].height, 0xF, 0, 2, .execute);
    x = 10;
    while (x <= 11) : (x += 1) _ = m.placeLink(.cable, x, 6, groundAt(m, x, 6), null, false, .execute);
    _ = m.placeModule(4, 4, groundAt(m, 4, 4), module_types[4].height, 0xF, 0, 4, .execute);
    // an aqueduct: a pumped climb onto pillars, over the loop twice, then down the far side
    const hi = ground + 2 * tm.step;
    _ = m.route(.channel, .{ 12, 6 }, .{ 12, 12 }, ground, hi, .execute);
    _ = m.route(.channel, .{ 12, 12 }, .{ 17, 12 }, hi, ground, .execute);
    _ = m.setLift(12, 7, ground, true);
    _ = m.setLift(12, 8, ground + tm.step, true);
    m.clearDirty();
}

fn groundAt(m: *const tm.Map, x: i32, y: i32) u8 {
    return m.surface(x, y).base;
}

// ------------------------------------------------------------------ projection

pub const Geo = struct {
    ox: f32,
    oy: f32,
    /// Art pixel in points, tile half width, one height unit (points).
    ap: f32,
    hw: f32,
    unit: f32,
};

/// Map centred in `r`, every length a whole number of art pixels (snapped to the pixel grid).
pub fn geo(v: *const View, r: Rect) Geo {
    const ap: f32 = 3.0 / @max(v.scale, 1); // 3 physical px per art pixel
    const fit_w = r.w / @as(f32, map_w + map_h);
    const fit_h = r.h / (@as(f32, map_w + map_h) * 0.5 + 6);
    const art = @max(6, @floor(@min(fit_w, fit_h) / ap)); // half width in art px
    const hw = art * ap;
    const total_h = @as(f32, map_w + map_h) * hw * 0.5;
    const ox = r.x + r.w / 2 - @as(f32, map_w - map_h) * hw * 0.5;
    const oy = r.y + (r.h - total_h) / 2 + hw * 0.5;
    return .{ .ox = @round(ox / ap) * ap, .oy = @round(oy / ap) * ap, .ap = ap, .hw = hw, .unit = @round(hw / 4 / ap) * ap };
}

/// Top corner of view tile (rx, ry) at height z (points).
fn proj(g: Geo, rx: i32, ry: i32, z: f32) [2]f32 {
    return .{ g.ox + @as(f32, @floatFromInt(rx - ry)) * g.hw, g.oy + @as(f32, @floatFromInt(rx + ry)) * g.hw * 0.5 - z * g.unit };
}

fn toView(s: *const State, x: i32, y: i32) [2]i32 {
    return if (s.rot == 0) .{ x, y } else .{ map_w - 1 - x, map_h - 1 - y };
}

fn rotMask(mask: u8, rot: u2) u8 {
    const m4 = mask & 0xF;
    const r: u3 = @intCast(rot);
    return ((m4 << r) | (m4 >> (4 - r))) & 0xF;
}

fn rgb24(c: []const u8) f32 {
    const x = hex(c);
    return @floatFromInt(((x & 0xff) << 16) | (((x >> 8) & 0xff) << 8) | ((x >> 16) & 0xff));
}

fn iso(e: *draw.Emitter, g: Geo, top: [2]f32, hw: f32, side: f32, shape: u32, mask: u8, body: Rgba, acc: f32, flags: u32, clip: Rect) void {
    const r = Rect{ .x = top[0] - hw, .y = top[1], .w = 2 * hw, .h = hw + side };
    e.push(.{
        .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s },
        .uv = .{ hw * e.s, side * e.s, g.ap * e.s, @floatFromInt(mask & 0xF) },
        .clip = e.px(clip),
        .color = body,
        .kind = @intFromEnum(draw.Kind.iso) | (shape << 8) | flags,
        .radius = 0,
        .extra = acc,
    });
}

// ------------------------------------------------------------------ drawing

pub fn draw_(v: *View, e: *draw.Emitter, i: u16, r: Rect) void {
    _ = i;
    const s = &v.magic;
    const m = ensureMap(v);
    // toolbar
    const bar = Rect{ .x = r.x + 8, .y = r.y + 6, .w = r.w - 16, .h = 24 };
    var bx = bar.x;
    for (tools, 0..) |t, k| {
        const w: f32 = @round(e.measure(.micro, t.label())) + 20;
        const br = Rect{ .x = bx, .y = bar.y, .w = w, .h = 22 };
        v.button(e, br, t.label(), s.tool == t, hex("#62c96a"), r);
        v.node(.{ .magic_tool = @intCast(k) }, br, r);
        bx += w + 4;
    }
    bx += 10;
    const mt = module_types[s.module];
    var mb: [48]u8 = undefined;
    const ml = std.fmt.bufPrint(&mb, "{s} ▾", .{mt.name}) catch mt.name;
    const mr = Rect{ .x = bx, .y = bar.y, .w = @round(e.measure(.micro, ml)) + 20, .h = 22 };
    v.button(e, mr, ml, false, hex("#ffae48"), r);
    v.node(.{ .magic_tool = 100 }, mr, r);
    bx += mr.w + 4;
    const fr = Rect{ .x = bx, .y = bar.y, .w = 70, .h = 22 };
    v.button(e, fr, if (s.rot == 0) "Flip [ ]" else "Flipped", s.rot != 0, hex("#3fb6e8"), r);
    v.node(.{ .magic_tool = 101 }, fr, r);
    var sb2: [200]u8 = undefined;
    const st = std.fmt.bufPrint(&sb2, "{s}  ·  height +{d} · Shift drag/wheel or PgUp/PgDn height · R rotate · [ ] flip · Ctrl height-lock · Lift = pump on a climb", .{ if (s.last_status == .ok) "" else @tagName(s.last_status), s.zoff }) catch "";
    e.text(.micro, st, fr.x + fr.w + 12, bar.y + 15, if (s.last_status == .ok) v.tok.text_dim else hex("#e8463c"), r);

    const area = Rect{ .x = r.x, .y = r.y + 34, .w = r.w, .h = @max(0, r.h - 34) };
    s.rect = area;
    const g = geo(v, area);
    v.node(.{ .magic_map = 0 }, area, area);

    // ghosts follow the pointer (rebuilt each frame)
    updateGhosts(v, m, g, area);

    // back to front, one diagonal at a time (view coordinates)
    const W: i32 = map_w;
    const H: i32 = map_h;
    var d: i32 = 0;
    while (d < W + H - 1) : (d += 1) {
        var rx: i32 = @max(0, d - (H - 1));
        while (rx <= @min(d, W - 1)) : (rx += 1) {
            const ry = d - rx;
            const t = tm.unrotate(rx, ry, s.rot, W, H);
            const f0 = m.first[@as(usize, @intCast(t[1])) * map_w + @as(usize, @intCast(t[0]))];
            for (m.run(t[0], t[1]), 0..) |el, k| {
                if (el.kind == .channel or el.kind == .cable) {
                    if (m.pillarAt(t[0], t[1], f0 + @as(u32, @intCast(k)))) |p| {
                        drawSupport(e, g, rx, ry, p[0], p[1], el.kind == .cable, if (el.isGhost()) 1 << 12 else 0, area);
                    }
                    if (el.isGhost() and el.base > groundAt(m, t[0], t[1])) {
                        // shadow on the ground under a raised ghost
                        const gz: f32 = @floatFromInt(groundAt(m, t[0], t[1]));
                        iso(e, g, proj(g, rx, ry, gz), g.hw, 0, 0, 0, tk.withAlpha(hex("#000000"), 90), 0, 0, area);
                    }
                }
                emitElement(v, e, g, rx, ry, el, area);
            }
        }
        drawBallsOnDiagonal(v, e, g, d, area);
    }
    // the route end's height as a number next to the ghost
    if (s.hover) |hv| if (s.ghost_z) |gz| if (s.tool == .waterway or s.tool == .cable) {
        const vt = toView(s, hv[0], hv[1]);
        const p = proj(g, vt[0], vt[1], @floatFromInt(gz));
        var lb: [24]u8 = undefined;
        const gr = groundAt(m, hv[0], hv[1]);
        const txt = std.fmt.bufPrint(&lb, "z {d}{s}", .{ gz, if (gz > gr) " ▲" else "" }) catch "";
        const tw = e.measure(.micro, txt) + 10;
        const lr = Rect{ .x = p[0] + g.hw * 0.6, .y = p[1] - 18, .w = tw, .h = 16 };
        prim.shape(e, lr, tk.withAlpha(hex("#101018"), 210), .{ .corner = @splat(.round), .size = @splat(4) }, area);
        e.text(.micro, txt, lr.x + 5, lr.y + 11.5, if (s.last_status == .ok) hex("#9ff0c0") else hex("#e8463c"), area);
    };
}

const Ramp = struct { bits: u32, rise: f32 };

/// Shader bits for a sloped piece: uphill edge in view orientation, ramp flag, lift flag.
fn rampBits(s: *const State, el: tm.Element, g: Geo) Ramp {
    _ = g;
    const r = tm.rise(el);
    if (r == 0) return .{ .bits = 0, .rise = 0 };
    const vd: u32 = (@as(u32, el.dir & 3) + s.rot) & 3;
    const lift: u32 = if (tm.isLift(el)) 1 << 19 else 0;
    return .{ .bits = (vd << 16) | (1 << 18) | lift, .rise = @floatFromInt(r) };
}

fn isoR(e: *draw.Emitter, g: Geo, top: [2]f32, hw: f32, side: f32, shape: u32, mask: u8, body: Rgba, acc: f32, flags: u32, rise_pt: f32, clip: Rect) void {
    const r = Rect{ .x = top[0] - hw, .y = top[1], .w = 2 * hw, .h = hw + side + rise_pt };
    e.push(.{
        .rect = .{ r.x * e.s, r.y * e.s, r.w * e.s, r.h * e.s },
        .uv = .{ hw * e.s, side * e.s, g.ap * e.s, @floatFromInt(mask & 0xF) },
        .clip = e.px(clip),
        .color = body,
        .kind = @intFromEnum(draw.Kind.iso) | (shape << 8) | flags,
        .radius = rise_pt * e.s,
        .extra = acc,
    });
}

/// A thin stacked pillar (waterways) or pole (cables) from `lo` up to `hi`, centred in the tile.
fn drawSupport(e: *draw.Emitter, g: Geo, rx: i32, ry: i32, lo: u8, hi: u8, cable: bool, ghost: u32, clip: Rect) void {
    const c = proj(g, rx, ry, @floatFromInt(hi));
    const k: f32 = if (cable) 0.07 else 0.16;
    const hw = @max(g.ap, @round(g.hw * k / g.ap) * g.ap);
    const cy = c[1] + g.hw * 0.5 - hw * 0.5;
    const side = @as(f32, @floatFromInt(hi - lo)) * g.unit;
    if (cable) {
        iso(e, g, .{ c[0], @round(cy / g.ap) * g.ap }, hw, side, 0, 0, hex("#6b4a2e"), 0, ghost, clip);
    } else {
        iso(e, g, .{ c[0], @round(cy / g.ap) * g.ap }, hw, side, 4, 0, hex("#4f4a66"), 0, ghost, clip);
    }
}

fn emitElement(v: *View, e: *draw.Emitter, g: Geo, rx: i32, ry: i32, el: tm.Element, clip: Rect) void {
    const s = &v.magic;
    const ghost: u32 = if (el.isGhost()) 1 << 12 else 0;
    const bad: u32 = if (el.isGhost() and s.last_status != .ok) 1 << 13 else 0;
    const base: f32 = @floatFromInt(el.base);
    switch (el.kind) {
        .surface => {
            const top = proj(g, rx, ry, base);
            const moss: u32 = if (@mod(rx * 7 + ry * 3, 5) == 0) 1 << 14 else 0;
            const body = if (el.base > ground) hex("#4a5270") else hex("#3a4058");
            iso(e, g, top, g.hw, base * g.unit, 0, 0, body, 0, moss, clip);
        },
        .channel => {
            const rp = rampBits(s, el, g);
            const top = proj(g, rx, ry, base + 1 + rp.rise);
            isoR(e, g, top, g.hw, g.unit, 1, rotMask(el.edges, s.rot), hex("#565d78"), rgb24("#2b7472"), ghost | bad | rp.bits, rp.rise * g.unit, clip);
        },
        .cable => {
            const rp = rampBits(s, el, g);
            const top = proj(g, rx, ry, base + 0.5 + rp.rise);
            isoR(e, g, top, g.hw, 0, 2, rotMask(el.edges, s.rot), hex("#000000"), rgb24("#c98a4a"), ghost | bad | rp.bits, rp.rise * g.unit, clip);
        },
        .module => {
            const mt = module_types[@min(el.id, module_types.len - 1)];
            const k: f32 = 0.7;
            const top0 = proj(g, rx, ry, @floatFromInt(el.clear));
            const top = [2]f32{ top0[0], top0[1] + g.hw * (1 - k) * 0.5 };
            const hw = @round(g.hw * k / g.ap) * g.ap;
            iso(e, g, .{ top[0], @round(top[1] / g.ap) * g.ap }, hw, @as(f32, @floatFromInt(el.clear - el.base)) * g.unit, 3, 0, hex(mt.body), rgb24(mt.light), ghost | bad, clip);
            // a warm light pool from the module's stripe (additive glow, D101 emissive idea)
            if (!el.isGhost()) {
                const c = proj(g, rx, ry, base);
                prim.shape(e, .{ .x = c[0] - g.hw * 0.9, .y = c[1] + g.hw * 0.1, .w = g.hw * 1.8, .h = g.hw * 0.8 }, tk.withAlpha(hex(mt.light), 22), .{ .corner = @splat(.round), .size = @splat(g.hw * 0.4), .glow = 8 }, clip);
            }
        },
        .dam => {
            const vd: u2 = @intCast((@as(u8, el.dir & 3) + s.rot) & 3);
            const off: [2]f32 = switch (vd) { // toward the edge's midpoint, in view tile units
                0 => .{ 0.5, 0.08 },
                1 => .{ 0.92, 0.5 },
                2 => .{ 0.5, 0.92 },
                3 => .{ 0.08, 0.5 },
            };
            const cx = g.ox + ((@as(f32, @floatFromInt(rx)) + off[0]) - (@as(f32, @floatFromInt(ry)) + off[1])) * g.hw;
            const cy = g.oy + ((@as(f32, @floatFromInt(rx)) + off[0]) + (@as(f32, @floatFromInt(ry)) + off[1])) * g.hw * 0.5 - (base + 5) * g.unit;
            const hw = @round(g.hw * 0.32 / g.ap) * g.ap;
            iso(e, g, .{ @round(cx / g.ap) * g.ap, @round((cy - hw * 0.5) / g.ap) * g.ap }, hw, 4 * g.unit, 4, 0, hex("#5f3c22"), 0, ghost | bad, clip);
        },
        else => {},
    }
}

// ------------------------------------------------------------------ picking

/// The tile whose top face is under (px, py), front to back; also the position inside it (u, v).
pub fn pick(v: *View, px: f32, py: f32) ?struct { x: i32, y: i32, u: f32, w: f32 } {
    const s = &v.magic;
    const m = &(s.map orelse return null);
    const g = geo(v, s.rect);
    const W: i32 = map_w;
    const H: i32 = map_h;
    var d: i32 = W + H - 2;
    while (d >= 0) : (d -= 1) {
        var rx: i32 = @min(d, W - 1);
        while (rx >= @max(0, d - (H - 1))) : (rx -= 1) {
            const ry = d - rx;
            const t = tm.unrotate(rx, ry, s.rot, W, H);
            const z: f32 = @floatFromInt(m.surface(t[0], t[1]).base);
            const top = proj(g, rx, ry, z);
            const sx = px - top[0];
            const sy = py - top[1];
            const uu = (sy / (g.hw * 0.5) + sx / g.hw) * 0.5;
            const vv = (sy / (g.hw * 0.5) - sx / g.hw) * 0.5;
            if (uu >= 0 and uu < 1 and vv >= 0 and vv < 1) {
                // back to map-tile orientation for (u, v)
                const mu = if (s.rot == 0) uu else 1 - uu;
                const mv = if (s.rot == 0) vv else 1 - vv;
                return .{ .x = t[0], .y = t[1], .u = mu, .w = mv };
            }
        }
    }
    return null;
}

// ------------------------------------------------------------------ tools

fn updateGhosts(v: *View, m: *tm.Map, g: Geo, area: Rect) void {
    _ = g;
    const s = &v.magic;
    _ = m.clearGhosts(0, 0, map_w - 1, map_h - 1);
    s.hover = null;
    s.ghost_z = null;
    const H = struct { x: i32, y: i32, u: f32, w: f32 };
    var h: H = undefined;
    if (area.contains(v.pointer[0], v.pointer[1])) {
        const p = pick(v, v.pointer[0], v.pointer[1]) orelse return;
        h = .{ .x = p.x, .y = p.y, .u = p.u, .w = p.w };
    } else if (s.mcp_hover) |mh| {
        h = .{ .x = mh[0], .y = mh[1], .u = 0.5, .w = 0.02 };
    } else return;
    const drag_from = s.drag_from orelse s.mcp_from;
    s.hover = .{ h.x, h.y };
    s.hover_uv = .{ h.u, h.w };
    switch (s.tool) {
        .module => {
            const mt = module_types[s.module];
            s.last_status = m.placeModule(h.x, h.y, groundAt(m, h.x, h.y), mt.height, 0xF, s.dir, s.module, .ghost).status;
        },
        .waterway, .cable => {
            const kind: tm.Kind = if (s.tool == .waterway) .channel else .cable;
            if (drag_from) |a| {
                const za = if (s.drag_from != null) s.za else startZ(s, m, kind, a);
                const zb = endZ(s, m, .{ h.x, h.y }, za);
                s.ghost_z = zb;
                s.last_status = m.route(kind, a, .{ h.x, h.y }, za, zb, .ghost);
            } else {
                const z = groundAt(m, h.x, h.y) +| s.zoff;
                s.ghost_z = z;
                s.last_status = m.placePiece(kind, h.x, h.y, z, .{}, .ghost).status;
            }
        },
        .dam, .lift => {
            if (topLink(m, h.x, h.y)) |ch| {
                s.last_status = if (s.tool == .lift) .ok else m.placeDam(h.x, h.y, ch.base, edgeOf(h.u, h.w), .ghost).status;
            } else s.last_status = .not_found;
        },
        else => s.last_status = .ok,
    }
}

/// The tile edge nearest to (u, v) inside a tile: 0 n, 1 e, 2 s, 3 w.
pub fn edgeOf(u: f32, w: f32) u2 {
    const dn = w;
    const de = 1 - u;
    const ds = 1 - w;
    const dw = u;
    const mn = @min(@min(dn, de), @min(ds, dw));
    return if (mn == dn) 0 else if (mn == de) 1 else if (mn == ds) 2 else 3;
}

/// Route a waterway or cable from `a` to `b`: an L-shaped path (x first, then y), from the
/// start's ground height to the end's (or flat at the start's height when height-locked), with
/// slopes inserted between them (`tm.Map.route`).
pub fn route(m: *tm.Map, kind: tm.Kind, a: [2]i32, b: [2]i32, lock: ?u8, mode: tm.Mode) tm.Status {
    const za = lock orelse groundAt(m, a[0], a[1]);
    return m.route(kind, a, b, za, lock orelse groundAt(m, b[0], b[1]), mode);
}

/// The top-most channel (else cable) on a tile: what the dam / lift tools act on.
fn topLink(m: *const tm.Map, x: i32, y: i32) ?tm.Element {
    if (!m.inBounds(x, y)) return null;
    var best: ?tm.Element = null;
    for (m.run(x, y)) |e| if (e.kind == .channel and !e.isGhost()) {
        best = e;
    };
    return best;
}

/// Route start height: continue an existing piece of this kind on the start tile (its edge
/// height toward the route), else the ground plus the height offset.
fn startZ(s: *const State, m: *const tm.Map, kind: tm.Kind, a: [2]i32) u8 {
    var z: ?u8 = null;
    for (m.run(a[0], a[1])) |e| if (e.kind == kind and !e.isGhost() and e.dir & tm.DirBits.sloped == 0) {
        z = e.base;
    };
    return z orelse groundAt(m, a[0], a[1]) +| s.zoff;
}

/// Route end height: the end's ground plus the offset, or (height lock) the start's height
/// plus whatever was added since the press.
fn endZ(s: *const State, m: *const tm.Map, b: [2]i32, za: u8) u8 {
    if (s.lock_z != null) return za +| (s.zoff -| s.zoff_press);
    return groundAt(m, b[0], b[1]) +| s.zoff;
}

fn bumpHeight(s: *State, up: bool) void {
    s.zoff = if (up) @min(max_zoff, s.zoff + tm.step) else s.zoff -| tm.step;
}

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32, mods: T.Mods) void {
    const s = &v.magic;
    switch (target) {
        .magic_tool => |k| {
            if (k < tools.len) s.tool = tools[k] else if (k == 100) s.module = @intCast((s.module + 1) % module_types.len) else if (k == 101) flip(v);
        },
        .magic_map => {
            const m = ensureMap(v);
            const h = pick(v, x, y) orelse return;
            _ = m.clearGhosts(0, 0, map_w - 1, map_h - 1);
            switch (s.tool) {
                .module => {
                    const mt = module_types[s.module];
                    s.last_status = m.placeModule(h.x, h.y, groundAt(m, h.x, h.y), mt.height, 0xF, s.dir, s.module, .execute).status;
                },
                .waterway, .cable => {
                    const kind: tm.Kind = if (s.tool == .waterway) .channel else .cable;
                    s.za = startZ(s, m, kind, .{ h.x, h.y });
                    s.zoff_press = s.zoff;
                    s.shift_y = if (mods.shift) y else null;
                    s.drag_from = .{ h.x, h.y };
                    s.lock_z = if (mods.ctrl or mods.cmd) s.za else null;
                    v.drag = .magic_route;
                },
                .dam => toggleDam(v, h.x, h.y, edgeOf(h.u, h.w)),
                .lift => toggleLift(v, h.x, h.y),
                .raise, .lower => {
                    const up = (s.tool == .raise) != mods.shift;
                    s.last_status = m.raiseLand(h.x, h.y, h.x, h.y, up, .execute).status;
                },
                .erase => _ = m.removeTop(h.x, h.y),
            }
        },
        else => {},
    }
}

pub fn pointerUp(v: *View, x: f32, y: f32) void {
    const s = &v.magic;
    const a = s.drag_from orelse return;
    s.drag_from = null;
    const m = ensureMap(v);
    _ = m.clearGhosts(0, 0, map_w - 1, map_h - 1);
    const b = pick(v, x, y) orelse return;
    const kind: tm.Kind = if (s.tool == .waterway) .channel else .cable;
    s.last_status = m.route(kind, a, .{ b.x, b.y }, s.za, endZ(s, m, .{ b.x, b.y }, s.za), .execute);
    s.lock_z = null;
    s.shift_y = null;
}

/// Route drag: with Shift held, vertical motion raises (up) or lowers (down) the route end,
/// one step per art-height of a step.
pub fn pointerDrag(v: *View, x: f32, y: f32, mods: T.Mods) void {
    _ = x;
    const s = &v.magic;
    if (s.drag_from == null) return;
    if (!mods.shift) {
        s.shift_y = null;
        return;
    }
    const y0 = s.shift_y orelse {
        s.shift_y = y;
        s.zoff_press = s.zoff;
        return;
    };
    const g = geo(v, s.rect);
    const steps = @as(i32, @intFromFloat(@round((y0 - y) / @max(1, g.unit * tm.step))));
    const z = std.math.clamp(@as(i32, s.zoff_press) + steps * tm.step, 0, max_zoff);
    s.zoff = @intCast(z);
}

/// Shift + wheel (or any wheel while routing) over the map raises / lowers the route end.
pub fn scrolled(v: *View, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    const s = &v.magic;
    if (s.map == null or !s.rect.contains(x, y)) return false;
    if (!mods.shift and s.drag_from == null) return false;
    if (s.tool != .waterway and s.tool != .cable) return false;
    const d = if (dy != 0) dy else dx;
    if (d == 0) return true;
    bumpHeight(s, d > 0);
    return true;
}

pub fn toggleLift(v: *View, x: i32, y: i32) void {
    const s = &v.magic;
    const m = ensureMap(v);
    const ch = topLink(m, x, y) orelse {
        s.last_status = .not_found;
        return;
    };
    _ = m.setLift(x, y, ch.base, !tm.isLift(ch));
    s.last_status = .ok;
}

pub fn toggleDam(v: *View, x: i32, y: i32, d: u2) void {
    const s = &v.magic;
    const m = ensureMap(v);
    const ch = topLink(m, x, y) orelse {
        s.last_status = .not_found;
        return;
    };
    if (m.removeDam(x, y, ch.base, d)) {
        s.last_status = .ok;
        return;
    }
    s.last_status = m.placeDam(x, y, ch.base, d, .execute).status;
}

pub fn flip(v: *View) void {
    v.magic.rot = if (v.magic.rot == 0) 2 else 0;
}

/// D108 keys while the pointer is over a 3MAGIC area.
pub fn keyDown(v: *View, key: T.Key, mods: T.Mods) bool {
    const s = &v.magic;
    if (s.map == null or !s.rect.contains(v.pointer[0], v.pointer[1])) return false;
    _ = mods;
    switch (key) {
        .r => s.dir +%= 1,
        .bracket_left, .bracket_right => flip(v),
        .page_up => bumpHeight(s, true),
        .page_down => bumpHeight(s, false),
        .escape => {
            s.drag_from = null;
            return true;
        },
        else => return false,
    }
    return true;
}

// ------------------------------------------------------------------ essence balls

/// Advance the balls along linked channels (`tm.Roll`): faster downhill, slower uphill, carried
/// up by lifts, rolled back from climbs without one, held at dams, gone at open ends. Balls that
/// came to rest fade out after a few seconds.
pub fn stepBalls(v: *View, dt: f32) void {
    const s = &v.magic;
    const m = &(s.map orelse return);
    // spawn at a channel end (a tile with one link): the source
    s.spawn_acc += dt;
    if (s.spawn_acc > 0.9) {
        s.spawn_acc = 0;
        if (findSource(m)) |src| if (tm.Roll.spawn(m, src[0], src[1])) |r| for (&s.balls) |*b| if (!b.alive) {
            s.seed = s.seed *% 1103515245 +% 12345;
            b.* = .{ .r = r, .hue = @intCast((s.seed >> 16) % 7), .alive = true, .ttl = 4 };
            break;
        };
    }
    for (&s.balls) |*b| if (b.alive) {
        b.r.advance(m, dt);
        switch (b.r.state) {
            .gone => b.alive = false,
            .stopped => {
                b.ttl -= dt;
                if (b.ttl <= 0) b.alive = false;
            },
            else => {},
        }
    };
}

fn findSource(m: *const tm.Map) ?[2]i32 {
    var y: i32 = 0;
    while (y < map_h) : (y += 1) {
        var x: i32 = 0;
        while (x < map_w) : (x += 1) if (m.linkAt(.channel, x, y)) |ch| {
            if (@popCount(ch.edges & 0xF) == 1) return .{ x, y };
        };
    }
    return null;
}

fn drawBallsOnDiagonal(v: *View, e: *draw.Emitter, g: Geo, d: i32, clip: Rect) void {
    const s = &v.magic;
    const m = &(s.map orelse return);
    const ramp = [_][]const u8{ "#e8463c", "#f28a2e", "#f2cf3f", "#62c96a", "#3fb6e8", "#8270f0", "#d870e8" };
    for (s.balls) |b| if (b.alive) {
        const l = b.r.local(m);
        // map-local position -> view coordinates (the flip mirrors both axes)
        const mx = @as(f32, @floatFromInt(b.r.x)) + l.u;
        const my = @as(f32, @floatFromInt(b.r.y)) + l.v;
        const fx = if (s.rot == 0) mx else @as(f32, map_w) - mx;
        const fy = if (s.rot == 0) my else @as(f32, map_h) - my;
        if (@as(i32, @intFromFloat(@floor(fx + fy - 0.5))) != d) continue;
        const z = l.z + 2;
        const px = g.ox + (fx - fy) * g.hw;
        const py = g.oy + (fx + fy) * g.hw * 0.5 - z * g.unit;
        const r = @round(g.hw * 0.2 / g.ap) * g.ap;
        const a: f32 = if (b.r.state == .stopped) std.math.clamp(b.ttl / 2, 0.25, 1) else 1;
        prim.orb(e, @round(px / g.ap) * g.ap, @round((py - r) / g.ap) * g.ap, r, tk.withAlpha(hex(ramp[b.hue % 7]), @intFromFloat(a * 255)), .{ .look = .flat, .level = 0.7 }, clip);
        prim.shape(e, .{ .x = @round(px / g.ap) * g.ap - r * 0.5, .y = @round((py - r) / g.ap) * g.ap - r * 0.6, .w = g.ap, .h = g.ap }, hex("#f0faf5"), .{}, clip);
    };
}

/// Per frame: tick the balls with the animation clock (frozen headless; MCP can step).
pub fn tick(v: *View) void {
    if (v.magic.map == null) return;
    var dt = v.anim.dt;
    if (v.magic.step_pending > 0) {
        dt += v.magic.step_pending;
        v.magic.step_pending = 0;
    }
    var left = dt;
    while (left > 0) {
        const st = @min(left, 0.05);
        stepBalls(v, st);
        left -= st;
    }
}

// ------------------------------------------------------------------ MCP (D13)

/// `magic_*` operations (through the area tool plumbing): state, tool, place, route, dam, land,
/// erase, flip, rotate, step. Coordinates are map tiles. Writes a JSON result.
pub fn mcp(v: *View, op: []const u8, args: struct { name: []const u8 = "", x: i32 = 0, y: i32 = 0, x2: i32 = 0, y2: i32 = 0, n: f32 = 0, z: i32 = -1, z2: i32 = -1 }, s: *std.json.Stringify) !void {
    const st = &v.magic;
    const m = ensureMap(v);
    const eq = std.mem.eql;
    if (eq(u8, op, "magic_tool")) {
        if (std.meta.stringToEnum(Tool, args.name)) |t| {
            st.tool = t;
        } else for (module_types, 0..) |mt, k| {
            if (eq(u8, mt.name, args.name)) st.module = @intCast(k);
        }
    } else if (eq(u8, op, "magic_place")) {
        const mt = module_types[st.module];
        st.last_status = m.placeModule(args.x, args.y, groundAt(m, args.x, args.y), mt.height, 0xF, st.dir, st.module, .execute).status;
    } else if (eq(u8, op, "magic_route")) {
        // z / z2: piece base heights at the start / end (default: the ground; z2 defaults to z)
        const kind: tm.Kind = if (eq(u8, args.name, "cable")) .cable else .channel;
        const za: u8 = if (args.z >= 0) @intCast(@min(args.z, 250)) else groundAt(m, args.x, args.y);
        const zb: u8 = if (args.z2 >= 0) @intCast(@min(args.z2, 250)) else if (args.z >= 0) za else groundAt(m, args.x2, args.y2);
        st.last_status = m.route(kind, .{ args.x, args.y }, .{ args.x2, args.y2 }, za, zb, .execute);
    } else if (eq(u8, op, "magic_lift")) {
        // lift (pump) on the channel at x,y (z picks one of stacked pieces); name = off removes it
        const ch = if (args.z >= 0) (if (m.linkIndex(.channel, args.x, args.y, @intCast(@min(args.z, 250)))) |i| m.elems[i] else null) else topLink(m, args.x, args.y);
        st.last_status = if (ch) |c| (if (m.setLift(args.x, args.y, c.base, !eq(u8, args.name, "off"))) .ok else .not_found) else .not_found;
    } else if (eq(u8, op, "magic_height")) {
        // the route end's height offset over the ground (what Shift-drag / PgUp / PgDn change)
        st.zoff = @intCast(std.math.clamp(@as(i32, @intFromFloat(args.n)), 0, max_zoff) & ~@as(i32, 1));
    } else if (eq(u8, op, "magic_dam")) {
        const d: u2 = if (eq(u8, args.name, "e")) 1 else if (eq(u8, args.name, "s")) 2 else if (eq(u8, args.name, "w")) 3 else 0;
        toggleDam(v, args.x, args.y, d);
    } else if (eq(u8, op, "magic_land")) {
        st.last_status = m.raiseLand(args.x, args.y, if (args.x2 > 0) args.x2 else args.x, if (args.y2 > 0) args.y2 else args.y, !eq(u8, args.name, "lower"), .execute).status;
    } else if (eq(u8, op, "magic_erase")) {
        _ = m.removeTop(args.x, args.y);
    } else if (eq(u8, op, "magic_flip")) {
        flip(v);
    } else if (eq(u8, op, "magic_rotate")) {
        st.dir +%= 1;
    } else if (eq(u8, op, "magic_preview")) {
        // ghost of the current tool at x,y; with x2,y2 a ghost route from x,y to x2,y2; name = clear
        if (eq(u8, args.name, "clear")) {
            st.mcp_hover = null;
            st.mcp_from = null;
        } else if (args.x2 > 0 or args.y2 > 0) {
            st.mcp_from = .{ args.x, args.y };
            st.mcp_hover = .{ args.x2, args.y2 };
        } else {
            st.mcp_from = null;
            st.mcp_hover = .{ args.x, args.y };
        }
    } else if (eq(u8, op, "magic_step")) {
        st.step_pending += if (args.n > 0) args.n else 1;
    } else if (!eq(u8, op, "magic_state")) return error.UnknownOp;
    try writeState(v, s);
}

pub fn writeState(v: *View, s: *std.json.Stringify) !void {
    const st = &v.magic;
    const m = &(st.map orelse return);
    try s.beginObject();
    try s.objectField("tool");
    try s.write(@tagName(st.tool));
    try s.objectField("module");
    try s.write(module_types[st.module].name);
    try s.objectField("rotation");
    try s.write(st.dir);
    try s.objectField("flipped");
    try s.write(st.rot != 0);
    try s.objectField("status");
    try s.write(@tagName(st.last_status));
    try s.objectField("size");
    try s.write([2]i32{ map_w, map_h });
    try s.objectField("height_offset");
    try s.write(st.zoff);
    var raised: u32 = 0;
    var slopes: u32 = 0;
    var lifts: u32 = 0;
    {
        var yy: i32 = 0;
        while (yy < map_h) : (yy += 1) {
            var xx: i32 = 0;
            while (xx < map_w) : (xx += 1) {
                const f0 = m.first[@as(usize, @intCast(yy)) * map_w + @as(usize, @intCast(xx))];
                for (m.run(xx, yy), 0..) |e, k| if (!e.isGhost() and (e.kind == .channel or e.kind == .cable)) {
                    raised += @intFromBool(m.pillarAt(xx, yy, f0 + @as(u32, @intCast(k))) != null);
                    slopes += @intFromBool(tm.rise(e) != 0);
                    lifts += @intFromBool(tm.isLift(e));
                };
            }
        }
    }
    try s.objectField("pillared");
    try s.write(raised);
    try s.objectField("slopes");
    try s.write(slopes);
    try s.objectField("lifts");
    try s.write(lifts);
    var counts: [7]u32 = @splat(0);
    var y: i32 = 0;
    while (y < map_h) : (y += 1) {
        var x: i32 = 0;
        while (x < map_w) : (x += 1) for (m.run(x, y)) |e| if (!e.isGhost()) {
            counts[@intFromEnum(e.kind)] += 1;
        };
    }
    try s.objectField("elements");
    try s.beginObject();
    inline for (.{ "channel", "dam", "cable", "module" }) |k| {
        try s.objectField(k);
        try s.write(counts[@intFromEnum(@field(tm.Kind, k))]);
    }
    try s.endObject();
    var balls: u32 = 0;
    for (st.balls) |b| balls += @intFromBool(b.alive);
    try s.objectField("balls");
    try s.write(balls);
    try s.endObject();
}

// ------------------------------------------------------------------ tests

test "3MAGIC: route lays an L path that auto-joins; dams stop balls; flip mirrors picking" {
    var m = try tm.Map.init(std.testing.allocator, map_w, map_h, map_w * map_h * 6, ground);
    defer m.deinit();
    try std.testing.expectEqual(tm.Status.ok, route(&m, .channel, .{ 2, 2 }, .{ 6, 4 }, null, .execute));
    // 5 tiles along x then 2 along y = 7 links; the corner joins east (from x) and south
    var n: u32 = 0;
    var y: i32 = 0;
    while (y < map_h) : (y += 1) {
        var x: i32 = 0;
        while (x < map_w) : (x += 1) n += @intFromBool(m.linkAt(.channel, x, y) != null);
    }
    try std.testing.expectEqual(@as(u32, 7), n);
    const corner = m.linkAt(.channel, 6, 2).?;
    try std.testing.expect(corner.edges & 0b1000 != 0 and corner.edges & 0b0100 != 0); // w + s
    // a dam on the corner's south edge cuts the flow there
    try std.testing.expect(m.placeDam(6, 2, corner.base, 2, .execute).ok());
    try std.testing.expect(m.removeDam(6, 2, corner.base, 2));
    // eraser removes the top element and unlinks
    try std.testing.expectEqual(tm.Kind.channel, m.removeTop(6, 2).?);
    try std.testing.expect(m.linkAt(.channel, 5, 2).?.edges & 0b0010 == 0);
    try std.testing.expectEqual(@as(u2, 0), edgeOf(0.5, 0.05));
    try std.testing.expectEqual(@as(u2, 1), edgeOf(0.95, 0.5));
    try std.testing.expectEqual(@as(u8, 0b0100), rotMask(0b0001, 2));
}

/// MCP tree: the map, each tool key, and every built element as `magic.tile.<x>.<y>.<kind>`.
pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, area_id: []const u8, r: Rect) !void {
    const put = View.put;
    const F = std.fmt.bufPrint;
    var idb: [64]u8 = undefined;
    var vb: [160]u8 = undefined;
    const s = &v.magic;
    const area = Rect{ .x = r.x, .y = r.y + 34, .w = r.w, .h = @max(0, r.h - 34) };
    try put(w, first, filter, .{ .id = "magic.map", .parent = area_id, .role = "grid", .name = "3MAGIC map", .rect = area, .visible = true, .value = try F(&vb, "{{\"tool\":\"{s}\",\"flipped\":{},\"rotation\":{d},\"status\":\"{s}\"}}", .{ @tagName(s.tool), s.rot != 0, s.dir, @tagName(s.last_status) }), .actions = "[\"click\",\"drag\"]" });
    var bx = r.x + 8;
    for (tools, 0..) |t, k| {
        const bw: f32 = @as(f32, @floatFromInt(t.label().len)) * 6 + 20;
        try put(w, first, filter, .{ .id = try F(&idb, "magic.tool.{s}", .{@tagName(t)}), .parent = "magic.map", .role = "button", .name = t.label(), .rect = .{ .x = bx, .y = r.y + 6, .w = bw, .h = 22 }, .visible = true, .extra = if (s.tool == t) ",\"checked\":true" else "", .actions = "[\"click\"]" });
        bx += bw + 4;
        _ = k;
    }
    const m = &(s.map orelse return);
    const g = geo(v, area);
    var y: i32 = 0;
    while (y < map_h) : (y += 1) {
        var x: i32 = 0;
        while (x < map_w) : (x += 1) for (m.run(x, y)) |e| {
            if (e.kind == .surface or e.isGhost()) continue;
            const vt = toView(s, x, y);
            const top = proj(g, vt[0], vt[1], @floatFromInt(e.base));
            const rr = Rect{ .x = top[0] - g.hw * 0.5, .y = top[1] + g.hw * 0.25, .w = g.hw, .h = g.hw * 0.5 };
            try put(w, first, filter, .{ .id = try F(&idb, "magic.tile.{d}.{d}.{s}", .{ x, y, @tagName(e.kind) }), .parent = "magic.map", .role = "button", .name = @tagName(e.kind), .rect = rr, .visible = true, .value = try F(&vb, "{{\"x\":{d},\"y\":{d},\"z\":{d},\"edges\":{d}}}", .{ x, y, e.base, e.edges & 0xF }), .actions = "[\"click\"]" });
        };
    }
}
