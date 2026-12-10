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
pub const flow = @import("magic/flow.zig");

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

/// D110 sound pipeline (magic/flow.zig): source tile + track, output tile + track, vials, and
/// the caches the per-frame sync keeps (trace, emissions, arrivals, ball positions).
pub const Pipe = struct {
    src: ?[2]i32 = null,
    out: ?[2]i32 = null,
    src_track: core.Id = 0,
    out_track: core.Id = 0,
    /// Pattern steps (sixteenths) waiting to be written into the pattern clip (null = written;
    /// after that the clip on the timeline is the truth).
    pattern: ?[64]u8 = null,
    pattern_len: u8 = 0,
    pattern_key: u8 = 48,
    vials: [flow.max_vials]flow.Vial = undefined,
    n_vials: u8 = 0,
    speed: f32 = 1,
    snap: f32 = 0,
    /// Instrument for a new output track (the stub patch until the cauldron panel lands).
    inst: core.project.DeviceKind = .specimen,
    /// Click / live notes waiting for the live clip to exist (tick, key).
    live: [32][2]i64 = undefined,
    n_live: u8 = 0,
    /// Caches (rebuilt when the map or the config changes).
    trace: flow.Trace = .{},
    trace_key: u64 = 0,
    em: std.ArrayList(flow.Emission) = .empty,
    arr: std.ArrayList(core.project.NewNote) = .empty,
    /// Structural edits wait for the project to move (or a few frames) before repeating.
    wait_rev: u64 = std.math.maxInt(u64),
    wait_frames: u8 = 0,
    synced: bool = false,
    /// D110 "stop returns to start": where play began (Live's start marker); a stop locates back.
    play_from: core.Tick = 0,
    was_playing: bool = false,
    /// Edits may be issued (inside the frame's update only: requests made from an MCP call
    /// between frames would be dropped when the next frame starts).
    live_edits: bool = false,
    /// Vial EQ devices to remove (vial taken away or changed kind).
    drop: [flow.max_vials]core.Id = undefined,
    n_drop: u8 = 0,
    balls: [64]flow.Ball = undefined,
    n_balls: usize = 0,

    pub fn cfg(pp: *const Pipe) ?flow.Config {
        return .{ .src = pp.src orelse return null, .out = pp.out orelse return null, .speed = pp.speed, .snap = pp.snap, .vials = pp.vials[0..pp.n_vials] };
    }
};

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
    /// D110: false = balls are a pure function of song time (the pipeline); true = the old
    /// free-running simulation (kept for A/B tests only).
    free_mode: bool = false,
    pipe: Pipe = .{},

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.pipe.trace.deinit(gpa);
        s.pipe.em.deinit(gpa);
        s.pipe.arr.deinit(gpa);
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
        drawPipeOnDiagonal(v, e, g, d, area);
        if (s.free_mode) drawBallsOnDiagonal(v, e, g, d, area) else drawFlowBallsOnDiagonal(v, e, g, d, area);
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

/// Per frame: keep the pipeline in step with the project (D110) and place the balls at the song
/// time; in the old free-running mode, tick them with the animation clock instead.
pub fn tick(v: *View) void {
    if (v.magic.map == null) return;
    sync(v, true);
    if (!v.magic.free_mode) return;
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

// ------------------------------------------------------------------ D110 sound pipeline

const P = core.project;
const name_src = "3MAGIC Source";
const name_out = "3MAGIC Out";
const name_pattern = "3MAGIC pattern";
const name_live = "3MAGIC live";
const name_arr = "3MAGIC arrivals";
const tpq = core.time.ticks_per_quarter;
/// Coalesce key for regenerated arrivals: one undo step per burst of regeneration.
const coalesce_arr: u64 = 0x3a61c_0110;

fn trackNamed(p: *const core.Project, name: []const u8) ?*const core.Track {
    for (p.tracks.items) |*t| if (std.mem.eql(u8, t.name.slice(), name)) return t;
    return null;
}

fn trackById(p: *const core.Project, id: core.Id) ?*const core.Track {
    const i = p.trackIndex(id) orelse return null;
    return &p.tracks.items[i];
}

fn clipNamed(t: *const core.Track, name: []const u8) ?*const P.MidiClip {
    for (t.midi_clips.items) |*c| if (c.lane == P.none and std.mem.eql(u8, c.name.slice(), name)) return c;
    return null;
}

/// The trace depends on the built (non-ghost) map and the pipeline config.
fn traceKey(m: *const tm.Map, c: flow.Config) u64 {
    var h = std.hash.Wyhash.init(0x110);
    var y: i32 = 0;
    while (y < map_h) : (y += 1) {
        var x: i32 = 0;
        while (x < map_w) : (x += 1) for (m.run(x, y)) |e| if (!e.isGhost()) h.update(std.mem.asBytes(&e));
    }
    h.update(std.mem.asBytes(&c.src));
    h.update(std.mem.asBytes(&c.out));
    h.update(std.mem.asBytes(&c.speed));
    h.update(std.mem.asBytes(&c.snap));
    for (c.vials) |vl| {
        h.update(std.mem.asBytes(&vl.x));
        h.update(std.mem.asBytes(&vl.y));
    }
    return h.final();
}

/// May the sync issue structural edits this frame? (Waits until the project moved since the
/// last ones, or 20 frames.)
fn ready(pp: *Pipe, p: *const core.Project) bool {
    if (!pp.live_edits) return false;
    if (pp.wait_rev == std.math.maxInt(u64) or p.revision != pp.wait_rev) return true;
    pp.wait_frames +|= 1;
    return pp.wait_frames > 20;
}

fn sent(pp: *Pipe, p: *const core.Project) void {
    pp.wait_rev = p.revision;
    pp.wait_frames = 0;
}

/// Per frame (and after every `magic` op): make the project match the pipeline. Creates the
/// source / output tracks and their clips once, writes a pending pattern, adds click / live
/// notes, keeps the vials' filter devices in step, and rewrites the arrivals clip when the
/// notes the balls deliver changed (a timeline edit of the source clip, a new route, a vial…).
/// Then places the balls at the song time.
pub fn sync(v: *View, edits: bool) void {
    const s = &v.magic;
    const pp = &s.pipe;
    pp.live_edits = edits;
    pp.n_balls = 0;
    const m = &(s.map orelse return);
    const p = v.project orelse return;
    const c = pp.cfg() orelse return;
    // stop returns to where play began, so every ball goes back to the start too
    if (!edits) {} else if (v.status.playing) {
        pp.was_playing = true;
    } else {
        if (pp.was_playing) v.req(.{ .transport = .{ .locate = pp.play_from } }) else pp.play_from = v.status.playhead;
        pp.was_playing = false;
    }
    if (edits) {
        for (pp.drop[0..pp.n_drop]) |d| v.edit(.{ .remove_device = .{ .device = d } }, 0);
        pp.n_drop = 0;
    }
    // tracks: adopt by name, else create (once)
    if (pp.src_track == 0) if (trackNamed(p, name_src)) |t| {
        pp.src_track = t.id;
    };
    if (pp.out_track == 0) if (trackNamed(p, name_out)) |t| {
        pp.out_track = t.id;
    };
    const st = trackById(p, pp.src_track) orelse {
        pp.src_track = 0;
        if (ready(pp, p)) {
            v.edit(.{ .add_track = .{ .name = core.Name.from(name_src), .kind = .midi, .color = 0x62c96a } }, 0);
            sent(pp, p);
        }
        return;
    };
    const ot = trackById(p, pp.out_track) orelse {
        pp.out_track = 0;
        if (ready(pp, p)) {
            v.edit(.{ .add_track = .{ .name = core.Name.from(name_out), .kind = .midi, .color = 0xffae48 } }, 0);
            sent(pp, p);
        }
        return;
    };
    if (P.instrumentIndex(ot) == null and ready(pp, p)) {
        v.edit(.{ .set_instrument = .{ .track = ot.id, .kind = pp.inst } }, 0);
        sent(pp, p);
    }
    // the pattern clip (4 bars, a 1-bar loop) and the pattern written into it once
    if (pp.pattern) |*pat| {
        if (clipNamed(st, name_pattern)) |pc| {
            if (ready(pp, p)) {
                var buf: [64]P.NewNote = undefined;
                const n = flow.patternNotes(pat[0..pp.pattern_len], pp.pattern_key, &buf);
                var ids: [256]core.Id = undefined;
                var k: usize = 0;
                const key = if (pc.link != P.none) pc.link else pc.id;
                for (st.notes.items) |nt| if (nt.clip == key and k < ids.len) {
                    ids[k] = nt.id;
                    k += 1;
                };
                if (k > 0) v.edit(.{ .remove_notes = .{ .notes = v.batch.allocator().dupe(core.Id, ids[0..k]) catch return } }, 0);
                if (n > 0) v.edit(.{ .add_notes = .{ .clip = pc.id, .notes = v.batch.allocator().dupe(P.NewNote, buf[0..n]) catch return } }, 0);
                const bar = 4 * tpq;
                const lap: i64 = @divTrunc(@as(i64, pp.pattern_len) + 15, 16) * bar;
                v.edit(.{ .set_clip_loop = .{ .clip = pc.id, .on = true, .start = 0, .end = @max(bar, lap) } }, 0);
                pp.pattern = null;
                sent(pp, p);
                return;
            }
        } else if (ready(pp, p)) {
            v.edit(.{ .add_midi_clip = .{ .track = st.id, .start = 0, .length = 16 * tpq, .name = core.Name.from(name_pattern), .color = 0x62c96a } }, 0);
            sent(pp, p);
            return;
        }
    }
    // click / live notes: into the live clip at their song time
    if (pp.n_live > 0) {
        if (clipNamed(st, name_live)) |lc| {
            if (ready(pp, p)) {
                for (pp.live[0..pp.n_live]) |ln| v.edit(.{ .add_note = .{ .clip = lc.id, .tick = ln[0] - lc.start + lc.offset, .length = @divExact(tpq, 4), .key = @intCast(ln[1]), .velocity = 0.9 } }, 0);
                pp.n_live = 0;
                sent(pp, p);
            }
        } else if (ready(pp, p)) {
            v.edit(.{ .add_midi_clip = .{ .track = st.id, .start = 0, .length = 256 * tpq, .name = core.Name.from(name_live), .color = 0x3fb6e8 } }, 0);
            sent(pp, p);
            return;
        }
    }
    if (clipNamed(st, name_live)) |lc| if (lc.loop.on and ready(pp, p)) {
        v.edit(.{ .set_clip_loop = .{ .clip = lc.id, .on = false, .start = 0, .end = lc.length } }, 0);
        sent(pp, p);
    };
    // the trace (cached on the map + config)
    const tk_ = traceKey(m, c);
    if (tk_ != pp.trace_key or pp.trace.samples.items.len == 0) {
        pp.trace.deinit(v.gpa);
        pp.trace = flow.trace(v.gpa, m, c) catch .{};
        pp.trace_key = tk_;
    }
    flow.emissions(v.gpa, p, st.id, 0, &pp.em) catch return;
    flow.arrivals(v.gpa, pp.em.items, &pp.trace, c, &pp.arr) catch return;
    // vials with a filter: an EQ (one high-cut band) on the output track, bypassed when the
    // balls do not pass the vial
    for (pp.vials[0..pp.n_vials], 0..) |*vl, i| if (vl.kind == .filter) {
        var dev: ?*const core.Device = null;
        for (ot.devices.items) |*d| if (d.id == vl.device) {
            dev = d;
        };
        if (dev == null) {
            vl.device = 0;
            // adopt the newest EQ no other vial owns
            var j = ot.devices.items.len;
            while (j > 0) {
                j -= 1;
                const d = &ot.devices.items[j];
                if (d.kind != .eq) continue;
                var owned = false;
                for (pp.vials[0..pp.n_vials]) |o| owned = owned or o.device == d.id;
                if (!owned) {
                    vl.device = d.id;
                    dev = d;
                    break;
                }
            }
        }
        const d = dev orelse {
            if (ready(pp, p)) {
                v.edit(.{ .add_device = .{ .track = ot.id, .kind = .eq } }, 0);
                sent(pp, p);
            }
            return;
        };
        const want = core.EqBand{ .on = true, .kind = .high_cut, .freq_hz = std.math.clamp(vl.value, 20, 20_000), .slope_db = 24 };
        const b0 = d.eq[0];
        if (edits and (!b0.on or b0.kind != .high_cut or b0.freq_hz != want.freq_hz or b0.slope_db != want.slope_db)) v.edit(.{ .set_eq_band = .{ .device = d.id, .band = 0, .value = want } }, 0);
        const by = !pp.trace.passes(i) or pp.trace.arrive == null;
        if (edits and d.bypass != by) v.edit(.{ .set_device_bypass = .{ .device = d.id, .on = by } }, 0);
    };
    // the arrivals clip on the output track: rewritten when its notes differ
    const want_hash = flow.notesHash(pp.arr.items);
    const ac = clipNamed(ot, name_arr) orelse {
        pp.synced = false;
        if (ready(pp, p)) {
            v.edit(.{ .add_midi_clip = .{ .track = ot.id, .start = 0, .length = 64 * tpq, .name = core.Name.from(name_arr), .color = 0xffae48 } }, 0);
            sent(pp, p);
        }
        placeBalls(v);
        return;
    };
    var have: std.ArrayList(P.NewNote) = .empty;
    defer have.deinit(v.gpa);
    var ids: std.ArrayList(core.Id) = .empty;
    defer ids.deinit(v.gpa);
    const akey = if (ac.link != P.none) ac.link else ac.id;
    for (ot.notes.items) |nt| if (nt.clip == akey) {
        have.append(v.gpa, .{ .tick = ac.start + nt.tick - ac.offset, .length = nt.length, .key = nt.key, .velocity = nt.velocity }) catch {};
        ids.append(v.gpa, nt.id) catch {};
    };
    var end: core.Tick = 4 * tpq;
    for (pp.arr.items) |nt| end = @max(end, nt.tick + nt.length);
    const len = @divTrunc(end + 4 * tpq - 1, 4 * tpq) * 4 * tpq;
    pp.synced = flow.notesHash(have.items) == want_hash and ac.start == 0 and !ac.loop.on and ac.length >= len;
    if (!pp.synced and ready(pp, p)) {
        if (ac.start != 0 or ac.length < len or ac.offset != 0) v.edit(.{ .trim_midi_clip = .{ .clip = ac.id, .start = 0, .length = @max(len, ac.length), .offset = 0 } }, coalesce_arr);
        if (ac.loop.on) v.edit(.{ .set_clip_loop = .{ .clip = ac.id, .on = false, .start = 0, .end = @max(len, ac.length) } }, coalesce_arr);
        if (ids.items.len > 0) v.edit(.{ .remove_notes = .{ .notes = v.batch.allocator().dupe(core.Id, ids.items) catch return } }, coalesce_arr);
        if (pp.arr.items.len > 0) v.edit(.{ .add_notes = .{ .clip = ac.id, .notes = v.batch.allocator().dupe(P.NewNote, pp.arr.items) catch return } }, coalesce_arr);
        sent(pp, p);
    }
    placeBalls(v);
}

/// Balls at the song time (the playhead): a pure function of it.
fn placeBalls(v: *View) void {
    const pp = &v.magic.pipe;
    const c = pp.cfg() orelse return;
    pp.n_balls = flow.ballsAt(pp.em.items, &pp.trace, c, v.status.playhead, &pp.balls);
}

const ramp7 = [_][]const u8{ "#e8463c", "#f28a2e", "#f2cf3f", "#62c96a", "#3fb6e8", "#8270f0", "#d870e8" };

fn viewPos(s: *const State, mx: f32, my: f32) [2]f32 {
    return .{ if (s.rot == 0) mx else @as(f32, map_w) - mx, if (s.rot == 0) my else @as(f32, map_h) - my };
}

fn drawFlowBallsOnDiagonal(v: *View, e: *draw.Emitter, g: Geo, d: i32, clip: Rect) void {
    const s = &v.magic;
    for (s.pipe.balls[0..s.pipe.n_balls]) |b| {
        const f = viewPos(s, b.x, b.y);
        if (@as(i32, @intFromFloat(@floor(f[0] + f[1] - 0.5))) != d) continue;
        const z = b.z + 2;
        const px = g.ox + (f[0] - f[1]) * g.hw;
        const py = g.oy + (f[0] + f[1]) * g.hw * 0.5 - z * g.unit;
        const r = @round(g.hw * 0.2 / g.ap) * g.ap;
        // hue = pitch class through the colour wheel
        prim.orb(e, @round(px / g.ap) * g.ap, @round((py - r) / g.ap) * g.ap, r, hex(ramp7[(b.key % 12) * 7 / 12]), .{ .look = .flat, .level = 0.7 }, clip);
        prim.shape(e, .{ .x = @round(px / g.ap) * g.ap - r * 0.5, .y = @round((py - r) / g.ap) * g.ap - r * 0.6, .w = g.ap, .h = g.ap }, hex("#f0faf5"), .{}, clip);
    }
}

/// The source (green emitter), output (amber basin) and vials (small flasks) on their tiles.
fn drawPipeOnDiagonal(v: *View, e: *draw.Emitter, g: Geo, d: i32, clip: Rect) void {
    const s = &v.magic;
    const m = &(s.map orelse return);
    const pp = &s.pipe;
    const Mark = struct { t: [2]i32, body: []const u8, light: []const u8, k: f32, h: f32 };
    var marks: [2 + flow.max_vials]Mark = undefined;
    var n: usize = 0;
    if (pp.src) |t| {
        marks[n] = .{ .t = t, .body = "#2e5a34", .light = "#62c96a", .k = 0.42, .h = 3 };
        n += 1;
    }
    if (pp.out) |t| {
        marks[n] = .{ .t = t, .body = "#6a4a2a", .light = "#ffae48", .k = 0.5, .h = 2 };
        n += 1;
    }
    for (pp.vials[0..pp.n_vials]) |vl| {
        marks[n] = .{ .t = .{ vl.x, vl.y }, .body = "#33505a", .light = if (vl.kind == .filter) "#3fb6e8" else "#d870e8", .k = 0.26, .h = 6 };
        n += 1;
    }
    for (marks[0..n]) |mk| {
        const vt = toView(s, mk.t[0], mk.t[1]);
        if (vt[0] + vt[1] != d or !m.inBounds(mk.t[0], mk.t[1])) continue;
        const z: f32 = if (m.linkAt(.channel, mk.t[0], mk.t[1])) |ch| @floatFromInt(ch.clear) else @floatFromInt(groundAt(m, mk.t[0], mk.t[1]));
        const top0 = proj(g, vt[0], vt[1], z + mk.h);
        const hw = @round(g.hw * mk.k / g.ap) * g.ap;
        const top = [2]f32{ top0[0], @round((top0[1] + g.hw * 0.5 - hw * 0.5) / g.ap) * g.ap };
        iso(e, g, top, hw, mk.h * g.unit, 3, 0, hex(mk.body), rgb24(mk.light), 0, clip);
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
    } else if (eq(u8, op, "magic_source")) {
        // D110 pattern source on the channel tile x,y; name = pattern steps (sixteenths, x = hit,
        // X = accent; empty keeps the clip as it is), n = MIDI key (default 48)
        st.pipe.src = .{ args.x, args.y };
        if (args.name.len > 0) {
            var pat: [64]u8 = @splat('.');
            const k = @min(args.name.len, 64);
            @memcpy(pat[0..k], args.name[0..k]);
            st.pipe.pattern = pat;
            st.pipe.pattern_len = @intCast(k);
        }
        if (args.n > 0) st.pipe.pattern_key = @intFromFloat(std.math.clamp(args.n, 0, 127));
    } else if (eq(u8, op, "magic_output")) {
        // D110 output on the channel tile x,y = a real track (name = specimen | drums | sampler:
        // the stub patch for a new output track until the cauldron panel lands)
        st.pipe.out = .{ args.x, args.y };
        if (std.meta.stringToEnum(core.project.DeviceKind, args.name)) |k| if (core.project.isInstrumentKind(k)) {
            st.pipe.inst = k;
        };
    } else if (eq(u8, op, "magic_vial")) {
        // D110 vial on the channel tile x,y: name = filter (n = cutoff Hz) | pitch (n = semitones)
        // | off (remove the vial there)
        var i: usize = 0;
        while (i < st.pipe.n_vials) : (i += 1) if (st.pipe.vials[i].x == args.x and st.pipe.vials[i].y == args.y) break;
        if (eq(u8, args.name, "off")) {
            if (i < st.pipe.n_vials) {
                dropDevice(&st.pipe, st.pipe.vials[i].device);
                std.mem.copyForwards(flow.Vial, st.pipe.vials[i .. st.pipe.n_vials - 1], st.pipe.vials[i + 1 .. st.pipe.n_vials]);
                st.pipe.n_vials -= 1;
            }
        } else {
            const kind: flow.VialKind = if (eq(u8, args.name, "pitch")) .pitch else .filter;
            if (i == st.pipe.n_vials) {
                if (i == flow.max_vials) return error.TooManyVials;
                st.pipe.n_vials += 1;
                st.pipe.vials[i] = .{ .x = args.x, .y = args.y, .kind = kind, .value = 0 };
            }
            const vl = &st.pipe.vials[i];
            if (vl.kind != kind) {
                dropDevice(&st.pipe, vl.device);
                vl.device = 0;
            }
            vl.kind = kind;
            vl.value = if (kind == .filter) (if (args.n > 0) args.n else 800) else args.n;
        }
    } else if (eq(u8, op, "magic_flow")) {
        // flow speed (n, 1 = cruise) and travel snap (name = off | beat | half | bar)
        if (args.n > 0) st.pipe.speed = std.math.clamp(args.n, 0.1, 8);
        if (eq(u8, args.name, "off")) st.pipe.snap = 0 else if (eq(u8, args.name, "beat")) st.pipe.snap = 1 else if (eq(u8, args.name, "half")) st.pipe.snap = 0.5 else if (eq(u8, args.name, "bar")) st.pipe.snap = 4;
    } else if (eq(u8, op, "magic_click")) {
        // drop one ball now (a note at the playhead into the live clip); n = key (default the
        // pattern key)
        if (st.pipe.n_live < st.pipe.live.len) {
            st.pipe.live[st.pipe.n_live] = .{ v.status.playhead, if (args.n > 0) @intFromFloat(std.math.clamp(args.n, 0, 127)) else st.pipe.pattern_key };
            st.pipe.n_live += 1;
        }
    } else if (eq(u8, op, "magic_mode")) {
        // name = free: the old free-running balls (A/B only); locked (default): song time
        st.free_mode = eq(u8, args.name, "free");
        for (&st.balls) |*b| b.alive = false;
        st.spawn_acc = 0;
    } else if (eq(u8, op, "magic_balls")) {
        // ball positions at song time n (beats); handled in writeState
    } else if (eq(u8, op, "magic_step")) {
        st.step_pending += if (args.n > 0) args.n else 1;
    } else if (!eq(u8, op, "magic_state")) return error.UnknownOp;
    sync(v, false);
    if (eq(u8, op, "magic_balls")) return writeBalls(v, @intFromFloat(@round(@as(f64, args.n) * @as(f64, @floatFromInt(tpq)))), s);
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
    if (!st.free_mode) balls = @intCast(st.pipe.n_balls);
    try s.objectField("balls");
    try s.write(balls);
    try s.objectField("mode");
    try s.write(if (st.free_mode) "free" else "locked");
    if (st.free_mode) {
        // the old simulation's positions (A/B: compare against the song-time ones)
        try s.objectField("ball_positions");
        try s.beginArray();
        for (st.balls) |b| if (b.alive) {
            const l = b.r.local(m);
            try s.write([3]f32{ @as(f32, @floatFromInt(b.r.x)) + l.u, @as(f32, @floatFromInt(b.r.y)) + l.v, l.z });
        };
        try s.endArray();
    }
    try s.objectField("playhead");
    try s.write(v.status.playhead);
    try writePipe(v, s);
    try s.endObject();
}

fn writePipe(v: *View, s: *std.json.Stringify) !void {
    const pp = &v.magic.pipe;
    try s.objectField("pipeline");
    try s.beginObject();
    try s.objectField("source");
    try s.write(pp.src);
    try s.objectField("output");
    try s.write(pp.out);
    try s.objectField("source_track");
    try s.write(pp.src_track);
    try s.objectField("output_track");
    try s.write(pp.out_track);
    try s.objectField("speed");
    try s.write(pp.speed);
    try s.objectField("snap_beats");
    try s.write(pp.snap);
    const c = pp.cfg();
    try s.objectField("travel_beats");
    try s.write(if (c) |cc| pp.trace.travel(cc) else null);
    try s.objectField("travel_raw_beats");
    try s.write(pp.trace.arrive);
    try s.objectField("transpose");
    try s.write(if (c) |cc| pp.trace.transpose(cc) else 0);
    try s.objectField("vials");
    try s.beginArray();
    for (pp.vials[0..pp.n_vials], 0..) |vl, i| {
        try s.beginObject();
        try s.objectField("x");
        try s.write(vl.x);
        try s.objectField("y");
        try s.write(vl.y);
        try s.objectField("kind");
        try s.write(@tagName(vl.kind));
        try s.objectField("value");
        try s.write(vl.value);
        try s.objectField("device");
        try s.write(vl.device);
        try s.objectField("passed");
        try s.write(pp.trace.passes(i));
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("emissions");
    try s.write(pp.em.items.len);
    try s.objectField("arrivals");
    try s.write(pp.arr.items.len);
    try s.objectField("first_arrivals");
    try s.beginArray();
    for (pp.arr.items[0..@min(8, pp.arr.items.len)]) |nt| try s.write([2]i64{ nt.tick, nt.key });
    try s.endArray();
    try s.objectField("synced");
    try s.write(pp.synced);
    try s.objectField("ball_positions");
    try writeBallList(pp.balls[0..pp.n_balls], s);
    try s.endObject();
}

fn writeBallList(bs: []const flow.Ball, s: *std.json.Stringify) !void {
    try s.beginArray();
    for (bs) |b| {
        try s.beginObject();
        try s.objectField("x");
        try s.write(b.x);
        try s.objectField("y");
        try s.write(b.y);
        try s.objectField("z");
        try s.write(b.z);
        try s.objectField("key");
        try s.write(b.key);
        try s.objectField("emit");
        try s.write(b.emit);
        try s.endObject();
    }
    try s.endArray();
}

fn dropDevice(pp: *Pipe, d: core.Id) void {
    if (d == 0 or pp.n_drop == pp.drop.len) return;
    pp.drop[pp.n_drop] = d;
    pp.n_drop += 1;
}

/// `magic balls`: where every ball is at song time `t` (ticks), without moving the playhead.
fn writeBalls(v: *View, t: core.Tick, s: *std.json.Stringify) !void {
    const pp = &v.magic.pipe;
    var buf: [64]flow.Ball = undefined;
    const n = if (pp.cfg()) |c| flow.ballsAt(pp.em.items, &pp.trace, c, t, &buf) else 0;
    try s.beginObject();
    try s.objectField("tick");
    try s.write(t);
    try s.objectField("balls");
    try writeBallList(buf[0..n], s);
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
        while (x < map_w) : (x += 1) {
            // stacked pieces (a raised channel over a ground one): the first of a kind keeps
            // `magic.tile.x.y.kind`, the next ones get `.2`, `.3` … so every piece has its own id
            var seen: [8]u8 = @splat(0);
            for (m.run(x, y)) |e| {
                if (e.kind == .surface or e.isGhost()) continue;
                const ki = @min(@intFromEnum(e.kind), seen.len - 1);
                seen[ki] +|= 1;
                const vt = toView(s, x, y);
                const top = proj(g, vt[0], vt[1], @floatFromInt(e.base));
                const rr = Rect{ .x = top[0] - g.hw * 0.5, .y = top[1] + g.hw * 0.25, .w = g.hw, .h = g.hw * 0.5 };
                const id = if (seen[ki] == 1) try F(&idb, "magic.tile.{d}.{d}.{s}", .{ x, y, @tagName(e.kind) }) else try F(&idb, "magic.tile.{d}.{d}.{s}.{d}", .{ x, y, @tagName(e.kind), seen[ki] });
                try put(w, first, filter, .{ .id = id, .parent = "magic.map", .role = "button", .name = @tagName(e.kind), .rect = rr, .visible = true, .value = try F(&vb, "{{\"x\":{d},\"y\":{d},\"z\":{d},\"edges\":{d}}}", .{ x, y, e.base, e.edges & 0xF }), .actions = "[\"click\"]" });
            }
        }
    }
}
