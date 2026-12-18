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
pub const patch = @import("magic/patch.zig");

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

/// D110 sound pipeline (magic/flow.zig), step 2: several sources and outputs on one map. Each
/// source is a real MIDI track (pattern clip + live clip) on a channel tile; each output is a
/// real track with its own instrument on a channel tile. A source's ball plays at the first
/// output it reaches. Vials are shared by every ball that passes them.
pub const max_sources = 6;
pub const max_outputs = 6;
/// The step editor: one bar of sixteenths.
pub const n_steps = 16;
const none8: u8 = 0xff;

pub const Live = struct { tick: core.Tick, key: u8, vel: f32 };

pub const Source = struct {
    tile: [2]i32 = .{ 0, 0 },
    track: core.Id = 0,
    /// Step velocities (0 = off, sixteenths) waiting to be written into the pattern clip (null =
    /// written; after that the clip on the timeline is the truth).
    pattern: ?[64]u8 = null,
    pattern_len: u8 = 0,
    key: u8 = 48,
    /// Ball colour (a patch's colour for a source made from the cauldron).
    color: u32 = 0x62c96a,
    /// Click / MIDI-key notes waiting for the live clip.
    live: [32]Live = undefined,
    n_live: u8 = 0,
    /// The first bar of the pattern clip as steps (read every frame; the step editor's state).
    steps: [n_steps]u8 = @splat(0),
    has_pattern: bool = false,
    trace: flow.Trace = .{},
    trace_key: u64 = 0,
    em: std.ArrayList(flow.Emission) = .empty,
};

pub const Output = struct {
    tile: [2]i32 = .{ 0, 0 },
    track: core.Id = 0,
    /// Instrument of a new output track, unless a patch says otherwise.
    inst: core.project.DeviceKind = .specimen,
    /// Cauldron patch this output plays (index in `Pipe.patches`, none8 = the stub instrument).
    patch: u8 = none8,
    /// Instrument device a preset was requested for (once per device).
    preset_dev: core.Id = 0,
    /// Vial EQs (filter vials) and patch FX devices on this track.
    eq: [flow.max_vials]core.Id = @splat(0),
    fx: [8]core.Id = @splat(0),
    arr: std.ArrayList(core.project.NewNote) = .empty,
    synced: bool = false,
    /// Sources whose balls arrive here (bits), and the vials any of them passes (bits).
    feeds: u32 = 0,
    passed: u32 = 0,
};

pub const Pipe = struct {
    srcs: [max_sources]Source = @splat(.{}),
    n_src: u8 = 0,
    outs: [max_outputs]Output = @splat(.{}),
    n_out: u8 = 0,
    out_tiles: [max_outputs][2]i32 = undefined,
    /// Selected source: the step editor shows it, MIDI keys play into it (its track is armed).
    sel: u8 = 0,
    /// The source track last armed for the selection (re-armed only when the selection moves).
    armed_for: core.Id = 0,
    vials: [flow.max_vials]flow.Vial = undefined,
    n_vials: u8 = 0,
    speed: f32 = 1,
    snap: f32 = 0,
    /// Structural edits wait for the project to move (or 20 frames) before repeating.
    wait_rev: u64 = std.math.maxInt(u64),
    wait_frames: u8 = 0,
    /// Every output's arrivals clip matches its balls.
    synced: bool = false,
    /// D110 "stop returns to start": where play began (Live's start marker); a stop locates back.
    /// Off = pause: stop leaves the playhead (and every ball) where it is.
    return_to_start: bool = true,
    play_from: core.Tick = 0,
    was_playing: bool = false,
    /// A transport request from the grid / MCP, issued on the next frame.
    transport: ?T.Transport = null,
    /// Edits may be issued (inside the frame's update only: requests made from an MCP call
    /// between frames would be dropped when the next frame starts).
    live_edits: bool = false,
    /// Devices to remove (vial taken away or changed kind, patch FX gone).
    drop: [16]core.Id = undefined,
    n_drop: u8 = 0,
    /// MIDI keys to play as if from a hardware keyboard (MCP tests): key, velocity 1..127.
    keys: [16][2]u8 = undefined,
    n_keys: u8 = 0,
    /// The 3MAGIC Reverb return (reverb vials send to it) and its reverb.
    rev_track: core.Id = 0,
    /// Cauldron (D110 (1)): patches (ZON contract, magic/patch.zig) in an arena, the ingredients
    /// in the cauldron now and the patch they brew (the stub panel).
    arena: ?std.heap.ArenaAllocator = null,
    patches: [8]patch.Patch = undefined,
    n_patches: u8 = 0,
    cauldron: [16]u8 = undefined,
    n_cauldron: u8 = 0,
    brewed: u8 = none8,
    balls: [256]flow.Ball = undefined,
    n_balls: usize = 0,

    pub fn cfg(pp: *const Pipe, i: usize) flow.Config {
        return .{ .src = pp.srcs[i].tile, .outs = pp.out_tiles[0..pp.n_out], .speed = pp.speed, .snap = pp.snap, .vials = pp.vials[0..pp.n_vials] };
    }

    pub fn deinit(pp: *Pipe, gpa: std.mem.Allocator) void {
        for (&pp.srcs) |*s| {
            s.trace.deinit(gpa);
            s.em.deinit(gpa);
        }
        for (&pp.outs) |*o| o.arr.deinit(gpa);
        if (pp.arena) |*a| a.deinit();
        pp.arena = null;
    }

    pub fn srcAt(pp: *const Pipe, t: [2]i32) ?usize {
        for (pp.srcs[0..pp.n_src], 0..) |s, i| if (s.tile[0] == t[0] and s.tile[1] == t[1]) return i;
        return null;
    }

    pub fn outAt(pp: *const Pipe, t: [2]i32) ?usize {
        for (pp.outs[0..pp.n_out], 0..) |o, i| if (o.tile[0] == t[0] and o.tile[1] == t[1]) return i;
        return null;
    }

    fn refreshTiles(pp: *Pipe) void {
        for (pp.outs[0..pp.n_out], 0..) |o, i| pp.out_tiles[i] = o.tile;
        for (pp.srcs[0..pp.n_src]) |*s| s.trace_key = 0;
    }
};

/// D149: why the Lab chip did not open the Lab (kept while the selection stays `sel`).
pub const LabHint = struct { sel: ?core.Id, none: bool };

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
    /// The step editor's pads (for the velocity lane drag).
    steps_rect: Rect = .{},
    panel_rect: Rect = .{},
    /// D149: the Lab chip on the toolbar (opens the Specimen Lab in this area), the area it was
    /// last drawn in, and its hint: shown while the selection is still the one it was given for.
    lab_rect: Rect = .{},
    hint_rect: Rect = .{},
    area: u16 = 0,
    lab_hint: ?LabHint = null,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.pipe.deinit(gpa);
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
    const s = &v.magic;
    s.area = i;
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
    // D149: the Specimen Lab, same editor as the Alien Studio's (⌘⌥Y swaps back)
    s.lab_rect = .{ .x = fr.x + fr.w + 4, .y = bar.y, .w = 44, .h = 22 };
    v.button(e, s.lab_rect, "Lab", false, hex(lab_hue), r);
    v.node(.{ .magic_tool = 102 }, s.lab_rect, r);
    var tx = s.lab_rect.x + s.lab_rect.w + 12;
    s.hint_rect = .{};
    if (labHint(v)) |txt| {
        const hw = @round(e.measure(.micro, txt)) + 14;
        s.hint_rect = .{ .x = tx, .y = bar.y + 2, .w = hw, .h = 18 };
        prim.shape(e, s.hint_rect, tk.withAlpha(hex("#101018"), 220), .{ .corner = @splat(.round), .size = @splat(5) }, r);
        prim.shape(e, .{ .x = s.hint_rect.x, .y = s.hint_rect.y + 4, .w = 2, .h = 10 }, hex(lab_hue), .{}, r);
        e.text(.micro, txt, s.hint_rect.x + 8, s.hint_rect.y + 12.5, hex("#9ff0e8"), r);
        tx += hw + 10;
    }
    var sb2: [200]u8 = undefined;
    const st = std.fmt.bufPrint(&sb2, "{s}  ·  height +{d} · Shift drag/wheel or PgUp/PgDn height · R rotate · [ ] flip · Ctrl height-lock · Lift = pump on a climb", .{ if (s.last_status == .ok) "" else @tagName(s.last_status), s.zoff }) catch "";
    e.text(.micro, st, tx, bar.y + 15, if (s.last_status == .ok) v.tok.text_dim else hex("#e8463c"), r);

    const ph = panelH(s);
    const area = Rect{ .x = r.x, .y = r.y + 34, .w = r.w, .h = @max(0, r.h - 34 - ph) };
    s.rect = area;
    const g = geo(v, area);
    v.node(.{ .magic_map = 0 }, area, area);
    s.panel_rect = if (ph > 0) Rect{ .x = r.x + 6, .y = area.y + area.h, .w = r.w - 12, .h = ph - 6 } else .{};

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
    if (ph > 0) drawPanel(v, e, s.panel_rect);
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
    s.lab_hint = null;
    switch (target) {
        .magic_tool => |k| {
            if (k < tools.len) s.tool = tools[k] else if (k == 100) s.module = @intCast((s.module + 1) % module_types.len) else if (k == 101) flip(v) else if (k == 102) openLab(v, s.area) else if (k >= 110) panelDown(v, k, x, y, mods);
        },
        .magic_map => {
            const m = ensureMap(v);
            const h = pick(v, x, y) orelse return;
            _ = m.clearGhosts(0, 0, map_w - 1, map_h - 1);
            // D110 step 2: a click on a source tile drops a ball (and selects that source); the
            // routing tools still drag out of it (a click without a drag drops the ball on up)
            if (s.pipe.srcAt(.{ h.x, h.y })) |si| switch (s.tool) {
                .waterway, .cable, .erase => {},
                else => {
                    selectSource(v, si);
                    clickSource(v, si, null, 0.9);
                    return;
                },
            };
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
    if (b.x == a[0] and b.y == a[1]) if (s.pipe.srcAt(a)) |si| {
        selectSource(v, si);
        clickSource(v, si, null, 0.9);
        s.lock_z = null;
        s.shift_y = null;
        return;
    };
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

const lab_hue = "#2fe6d6";

/// D149: open the Specimen Lab for the selected Specimen in area `i` (the 3MAGIC area): the
/// Lab is the same editor as in the Alien Studio (one `View.lab`, edits through the same
/// commands), so its state, undo steps and History names are shared. The selected device wins;
/// with none selected, the Specimen on the selected track (else the project's first). A
/// selected device that is not a Specimen, or no Specimen at all, gives a hint instead.
pub fn openLab(v: *View, i: u16) void {
    const s = &v.magic;
    const p = v.project orelse return;
    const lab = @import("lab_ui.zig");
    if (v.sel_device) |d| if (p.findDevice(d)) |loc| {
        if (p.tracks.items[loc.track].devices.items[loc.device].kind != .specimen) {
            s.lab_hint = .{ .sel = d, .none = false };
            return;
        }
    };
    const sp = lab.specimenOf(v, p) orelse {
        s.lab_hint = .{ .sel = v.sel_device, .none = true };
        return;
    };
    v.sel_device = sp.dev.id;
    s.lab_hint = null;
    const av = @import("areas_view.zig");
    const t = av.tree(v);
    if (i >= t.n_nodes or !t.nodes[i].live or !t.isArea(i)) return;
    // the area's view switch (⌘⌥Y in the 3MAGIC preset) goes there and back; elsewhere the
    // area simply shows the Lab (its chip picks another editor)
    const has_alt = for (t.nodes[i].alts()) |a| {
        if (a == .specimen_lab) break true;
    } else false;
    if (has_alt) {
        var n: usize = 0;
        while (t.nodes[i].editor != .specimen_lab and n < 4) : (n += 1) _ = av.apply(v, i, .swap) catch return;
    } else _ = av.apply(v, i, .{ .set_editor = .specimen_lab }) catch {};
}

/// The Lab chip's hint while its selection stands (null: none).
pub fn labHint(v: *const View) ?[]const u8 {
    const h = v.magic.lab_hint orelse return null;
    if (h.sel != v.sel_device) return null;
    return if (h.none) "No Specimen yet: add one to a MIDI track to open the Lab" else "Not a Specimen: select a Specimen device to open the Lab";
}

pub fn flip(v: *View) void {
    v.magic.rot = if (v.magic.rot == 0) 2 else 0;
}

/// D108 keys while the pointer is over a 3MAGIC area.
/// A 3MAGIC area is on screen (its last-drawn rect stays behind after a workspace switch).
fn shown(v: *const View) bool {
    const t = @import("areas_view.zig").tree(v);
    for (t.nodes[0..t.n_nodes]) |*n| if (n.live and n.kind == .area and n.editor == .magic) return true;
    return false;
}

pub fn keyDown(v: *View, key: T.Key, mods: T.Mods) bool {
    const s = &v.magic;
    if (s.map == null or !s.rect.contains(v.pointer[0], v.pointer[1])) return false;
    // plain keys only, and only while 3MAGIC is shown (click-through test 2026-12-18: after a
    // visit to 3MAGIC, ⇧⌘R over the arrangement was eaten as R = rotate)
    if (mods.cmd or mods.ctrl or mods.alt or !shown(v)) return false;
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
const name_pattern = "3MAGIC pattern";
const name_live = "3MAGIC live";
const name_arr = "3MAGIC arrivals";
const name_rev = "3MAGIC Reverb";
const tpq = core.time.ticks_per_quarter;
/// Coalesce keys: one undo step per burst of regenerated arrivals / patch parameters.
const coalesce_arr: u64 = 0x3a61c_0110;
const coalesce_patch: u64 = 0x3a61c_0111;

/// "3MAGIC Source", "3MAGIC Source 2", … (the first keeps the step-1 name, so old projects adopt).
fn srcName(i: usize, buf: []u8) []const u8 {
    return if (i == 0) "3MAGIC Source" else std.fmt.bufPrint(buf, "3MAGIC Source {d}", .{i + 1}) catch "3MAGIC Source";
}

fn outName(i: usize, buf: []u8) []const u8 {
    return if (i == 0) "3MAGIC Out" else std.fmt.bufPrint(buf, "3MAGIC Out {d}", .{i + 1}) catch "3MAGIC Out";
}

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

fn deviceOn(t: *const core.Track, id: core.Id) ?*const core.Device {
    if (id == 0) return null;
    for (t.devices.items) |*d| if (d.id == id) return d;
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
    for (c.outs) |o| h.update(std.mem.asBytes(&o));
    h.update(std.mem.asBytes(&c.speed));
    h.update(std.mem.asBytes(&c.snap));
    for (c.vials) |vl| {
        h.update(std.mem.asBytes(&vl.x));
        h.update(std.mem.asBytes(&vl.y));
    }
    return h.final();
}

/// May the sync issue structural edits now? (Once per project revision: after an edit it waits
/// until the project moved, or 20 frames.)
fn ready(pp: *Pipe, p: *const core.Project) bool {
    if (!pp.live_edits) return false;
    return pp.wait_rev == std.math.maxInt(u64) or p.revision != pp.wait_rev or pp.wait_frames > 20;
}

fn sent(pp: *Pipe, p: *const core.Project) void {
    pp.wait_rev = p.revision;
    pp.wait_frames = 0;
}

fn dropDevice(pp: *Pipe, d: core.Id) void {
    if (d == 0 or pp.n_drop == pp.drop.len) return;
    pp.drop[pp.n_drop] = d;
    pp.n_drop += 1;
}

pub fn patchOf(pp: *const Pipe, i: u8) ?*const patch.Patch {
    return if (i < pp.n_patches) &pp.patches[i] else null;
}

/// Per frame (and after every `magic` op, without edits): make the project match the map.
/// Creates the source / output tracks and their clips, writes pending patterns and click / live
/// notes, applies the outputs' patches, keeps the vial devices (EQs, the reverb send) in step,
/// and rewrites each output's arrivals clip when the notes its balls deliver changed (a timeline
/// edit, a new route, a vial…). Then places the balls at the song time.
pub fn sync(v: *View, edits: bool) void {
    const s = &v.magic;
    const pp = &s.pipe;
    pp.live_edits = edits;
    pp.n_balls = 0;
    const m = &(s.map orelse return);
    const p = v.project orelse return;
    if (pp.n_src == 0 and pp.n_out == 0) return;
    if (edits and pp.wait_rev == p.revision) pp.wait_frames +|= 1;
    // stop returns to where play began (unless the grid is in pause mode), and the balls too
    if (edits) {
        if (v.status.playing) {
            pp.was_playing = true;
        } else {
            if (pp.was_playing and pp.return_to_start) v.req(.{ .transport = .{ .locate = pp.play_from } }) else if (!pp.was_playing) pp.play_from = v.status.playhead;
            pp.was_playing = false;
        }
        if (pp.transport) |t| {
            v.req(.{ .transport = t });
            pp.transport = null;
        }
        for (pp.drop[0..pp.n_drop]) |d| v.edit(.{ .remove_device = .{ .device = d } }, 0);
        pp.n_drop = 0;
        // MIDI keys as if from a hardware keyboard (the engine's live input path)
        for (pp.keys[0..pp.n_keys]) |k| {
            v.req(.{ .audition = .{ .track = 0, .key = k[0], .velocity = @as(f32, @floatFromInt(k[1])) / 127, .on = true } });
            v.req(.{ .audition = .{ .track = 0, .key = k[0], .on = false } });
        }
        pp.n_keys = 0;
        // live notes played into an armed source track: a ball each, at the key press
        for (v.status.live_notes) |ln| for (pp.srcs[0..pp.n_src]) |*src| if (src.track == ln.track and src.n_live < src.live.len) {
            src.live[src.n_live] = .{ .tick = ln.tick, .key = ln.key, .vel = ln.velocity };
            src.n_live += 1;
        };
    }
    // ---- sources: track, pattern clip, live clip
    var all_src = true;
    for (pp.srcs[0..pp.n_src], 0..) |*src, i| {
        if (!syncSource(v, p, pp, src, i)) all_src = false;
    }
    // the selected source is armed (MIDI keys play into it)
    if (edits and pp.sel < pp.n_src) if (trackById(p, pp.srcs[pp.sel].track)) |t| if (pp.armed_for != t.id) {
        if (!t.arm) v.edit(.{ .set_track_arm = .{ .track = t.id, .on = true } }, 0);
        pp.armed_for = t.id;
    };
    // ---- traces and emissions
    for (pp.srcs[0..pp.n_src], 0..) |*src, i| {
        const c = pp.cfg(i);
        const k = traceKey(m, c);
        if (k != src.trace_key or src.trace.samples.items.len == 0) {
            src.trace.deinit(v.gpa);
            src.trace = flow.trace(v.gpa, m, c) catch .{};
            src.trace_key = k;
        }
        if (trackById(p, src.track)) |t| {
            flow.emissions(v.gpa, p, t.id, 0, &src.em) catch {};
        } else src.em.clearRetainingCapacity();
    }
    // ---- outputs
    var all_synced = all_src;
    for (pp.outs[0..pp.n_out], 0..) |*o, oi| {
        o.feeds = 0;
        o.passed = 0;
        o.arr.clearRetainingCapacity();
        for (pp.srcs[0..pp.n_src], 0..) |*src, i| {
            if (src.trace.arrive == null or src.trace.out_idx != oi) continue;
            o.feeds |= @as(u32, 1) << @intCast(i);
            o.passed |= src.trace.passed;
            flow.appendArrivals(v.gpa, src.em.items, &src.trace, pp.cfg(i), &o.arr) catch {};
        }
        flow.sortNotes(o.arr.items);
        if (!syncOutput(v, p, pp, o, oi)) all_synced = false;
    }
    syncReverb(v, p, pp);
    pp.synced = all_synced;
    placeBalls(v);
}

/// One source: its track, the pattern clip (a pending pattern written into it), the live clip
/// (pending click / key notes added), and the step grid read back from the pattern clip.
/// False while something is still being created.
fn syncSource(v: *View, p: *const core.Project, pp: *Pipe, src: *Source, i: usize) bool {
    var nb: [32]u8 = undefined;
    const nm = srcName(i, &nb);
    if (src.track != 0 and trackById(p, src.track) == null) src.track = 0;
    if (src.track == 0) if (trackNamed(p, nm)) |t| {
        src.track = t.id;
    };
    const st = trackById(p, src.track) orelse {
        if (ready(pp, p)) {
            v.edit(.{ .add_track = .{ .name = core.Name.from(nm), .kind = .midi, .color = src.color } }, 0);
            sent(pp, p);
        }
        return false;
    };
    const pc = clipNamed(st, name_pattern);
    src.has_pattern = pc != null;
    if (pc) |c| {
        const key = if (c.link != P.none) c.link else c.id;
        flow.clipSteps(st.notes.items, key, c.offset, &src.steps);
    } else src.steps = @splat(0);
    if (src.pattern) |*pat| {
        const c = pc orelse {
            if (ready(pp, p)) {
                v.edit(.{ .add_midi_clip = .{ .track = st.id, .start = 0, .length = 16 * tpq, .name = core.Name.from(name_pattern), .color = src.color } }, 0);
                sent(pp, p);
            }
            return false;
        };
        if (!ready(pp, p)) return false;
        var buf: [64]P.NewNote = undefined;
        const n = flow.stepNotes(pat[0..src.pattern_len], src.key, &buf);
        var ids: [256]core.Id = undefined;
        var k: usize = 0;
        const key = if (c.link != P.none) c.link else c.id;
        for (st.notes.items) |nt| if (nt.clip == key and k < ids.len) {
            ids[k] = nt.id;
            k += 1;
        };
        // one bar per 16 steps; the clip loops it
        const bar = 4 * tpq;
        const lap: i64 = @divTrunc(@as(i64, src.pattern_len) + 15, 16) * bar;
        if (k > 0) v.edit(.{ .remove_notes = .{ .notes = v.batch.allocator().dupe(core.Id, ids[0..k]) catch return false } }, 0);
        if (n > 0) v.edit(.{ .add_notes = .{ .clip = c.id, .notes = v.batch.allocator().dupe(P.NewNote, buf[0..n]) catch return false } }, 0);
        if (!c.loop.on or c.loop.start != 0 or c.loop.end != @max(bar, lap)) v.edit(.{ .set_clip_loop = .{ .clip = c.id, .on = true, .start = 0, .end = @max(bar, lap) } }, 0);
        src.pattern = null;
        sent(pp, p);
        return false;
    }
    if (src.n_live > 0) {
        const lc = clipNamed(st, name_live) orelse {
            if (ready(pp, p)) {
                v.edit(.{ .add_midi_clip = .{ .track = st.id, .start = 0, .length = 256 * tpq, .name = core.Name.from(name_live), .color = 0x3fb6e8 } }, 0);
                sent(pp, p);
            }
            return false;
        };
        if (!ready(pp, p)) return false;
        for (src.live[0..src.n_live]) |ln| v.edit(.{ .add_note = .{ .clip = lc.id, .tick = ln.tick - lc.start + lc.offset, .length = @divExact(tpq, 4), .key = ln.key, .velocity = ln.vel } }, 0);
        src.n_live = 0;
        sent(pp, p);
        return false;
    }
    if (clipNamed(st, name_live)) |lc| if (lc.loop.on and ready(pp, p)) {
        v.edit(.{ .set_clip_loop = .{ .clip = lc.id, .on = false, .start = 0, .end = lc.length } }, 0);
        sent(pp, p);
    };
    return true;
}

/// One output: its track and instrument (or the patch's), the patch's preset, params and FX, the
/// filter vials' EQs, and the arrivals clip. False while not in step.
fn syncOutput(v: *View, p: *const core.Project, pp: *Pipe, o: *Output, oi: usize) bool {
    const edits = pp.live_edits;
    var nb: [32]u8 = undefined;
    const nm = outName(oi, &nb);
    if (o.track != 0 and trackById(p, o.track) == null) o.track = 0;
    if (o.track == 0) if (trackNamed(p, nm)) |t| {
        o.track = t.id;
    };
    const pt = patchOf(pp, o.patch);
    const ot = trackById(p, o.track) orelse {
        if (ready(pp, p)) {
            v.edit(.{ .add_track = .{ .name = core.Name.from(nm), .kind = .midi, .color = if (pt) |x| x.color else 0xffae48 } }, 0);
            sent(pp, p);
        }
        return false;
    };
    // instrument: the patch's kind, else the output's stub
    const want_kind: P.DeviceKind = if (pt) |x| patch.instrumentKind(x.instrument.kind) orelse o.inst else o.inst;
    const ii = P.instrumentIndex(ot);
    if (ii == null or ot.devices.items[ii.?].kind != want_kind) {
        if (ready(pp, p)) {
            v.edit(.{ .set_instrument = .{ .track = ot.id, .kind = want_kind } }, 0);
            sent(pp, p);
        }
        return false;
    }
    const inst = &ot.devices.items[ii.?];
    var in_step = true;
    // preset (a drum kit): once per instrument device
    const preset: []const u8 = if (pt) |x| x.instrument.preset else if (want_kind == .drums) "Alien Kit" else "";
    if (preset.len > 0 and o.preset_dev != inst.id) {
        if (edits) {
            v.req(.{ .inst_preset = .{ .device = inst.id, .name = v.batch.allocator().dupe(u8, preset) catch return false } });
            o.preset_dev = inst.id;
        }
        return false;
    }
    if (pt) |x| {
        // instrument params by spec name (after the preset)
        const fk = P.fxKind(inst.kind).?;
        for (x.instrument.params) |pr| if (patch.paramIndex(fk, pr.name)) |pi| {
            const sp = core.fx.specs(fk)[pi];
            const val = std.math.clamp(pr.value, sp.min, sp.max);
            if (@abs(inst.fx[pi] - val) > 1e-4) {
                in_step = false;
                if (edits) v.edit(.{ .set_fx_param = .{ .device = inst.id, .param = pi, .value = val } }, coalesce_patch);
            }
        };
        // FX chain: one device per patch FX, adopted or added, then its params
        for (x.fx, 0..) |fx, j| {
            if (j >= o.fx.len) break;
            const k = patch.fxKind(fx.kind) orelse continue;
            var d = deviceOn(ot, o.fx[j]);
            if (d != null and d.?.kind != k) {
                dropDevice(pp, o.fx[j]);
                o.fx[j] = 0;
                d = null;
            }
            if (d == null) {
                o.fx[j] = 0;
                for (ot.devices.items) |*dd| if (dd.kind == k and !dd.instrument and !ownedBy(o, dd.id)) {
                    o.fx[j] = dd.id;
                    d = dd;
                    break;
                };
            }
            const dev = d orelse {
                if (ready(pp, p)) {
                    v.edit(.{ .add_device = .{ .track = ot.id, .kind = k } }, 0);
                    sent(pp, p);
                }
                return false;
            };
            const fk2 = P.fxKind(k).?;
            for (fx.params) |pr| if (patch.paramIndex(fk2, pr.name)) |pi| {
                const sp = core.fx.specs(fk2)[pi];
                const val = std.math.clamp(pr.value, sp.min, sp.max);
                if (@abs(dev.fx[pi] - val) > 1e-4) {
                    in_step = false;
                    if (edits) v.edit(.{ .set_fx_param = .{ .device = dev.id, .param = pi, .value = val } }, coalesce_patch);
                }
            };
            if (dev.bypass != fx.bypass and edits) v.edit(.{ .set_device_bypass = .{ .device = dev.id, .on = fx.bypass } }, 0);
        }
        for (o.fx[@min(x.fx.len, o.fx.len)..]) |*id| if (id.* != 0) {
            dropDevice(pp, id.*);
            id.* = 0;
        };
    } else for (&o.fx) |*id| if (id.* != 0) {
        dropDevice(pp, id.*);
        id.* = 0;
    };
    // filter vials: an EQ high-cut on this output, created once a ball through the vial arrives
    // here, bypassed while none does
    for (pp.vials[0..pp.n_vials], 0..) |vl, vi| {
        if (vl.kind != .filter) {
            if (o.eq[vi] != 0) {
                dropDevice(pp, o.eq[vi]);
                o.eq[vi] = 0;
            }
            continue;
        }
        const through = o.passed & (@as(u32, 1) << @intCast(vi)) != 0;
        var d = deviceOn(ot, o.eq[vi]);
        if (d == null) {
            o.eq[vi] = 0;
            if (!through) continue;
            for (ot.devices.items) |*dd| if (dd.kind == .eq and !ownedBy(o, dd.id)) {
                o.eq[vi] = dd.id;
                d = dd;
                break;
            };
        }
        const dev = d orelse {
            if (ready(pp, p)) {
                v.edit(.{ .add_device = .{ .track = ot.id, .kind = .eq } }, 0);
                sent(pp, p);
            }
            return false;
        };
        const want = core.EqBand{ .on = true, .kind = .high_cut, .freq_hz = std.math.clamp(vl.value, 20, 20_000), .slope_db = 24 };
        const b0 = dev.eq[0];
        if (edits and (!b0.on or b0.kind != .high_cut or b0.freq_hz != want.freq_hz or b0.slope_db != want.slope_db)) v.edit(.{ .set_eq_band = .{ .device = dev.id, .band = 0, .value = want } }, 0);
        if (edits and dev.bypass != !through) v.edit(.{ .set_device_bypass = .{ .device = dev.id, .on = !through } }, 0);
    }
    for (o.eq[pp.n_vials..]) |*id| if (id.* != 0) {
        dropDevice(pp, id.*);
        id.* = 0;
    };
    // the arrivals clip: rewritten when its notes differ
    const ac = clipNamed(ot, name_arr) orelse {
        o.synced = false;
        if (ready(pp, p)) {
            v.edit(.{ .add_midi_clip = .{ .track = ot.id, .start = 0, .length = 64 * tpq, .name = core.Name.from(name_arr), .color = 0xffae48 } }, 0);
            sent(pp, p);
        }
        return false;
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
    for (o.arr.items) |nt| end = @max(end, nt.tick + nt.length);
    const len = @divTrunc(end + 4 * tpq - 1, 4 * tpq) * 4 * tpq;
    o.synced = flow.notesHash(have.items) == flow.notesHash(o.arr.items) and ac.start == 0 and !ac.loop.on and ac.length >= len;
    if (!o.synced and ready(pp, p)) {
        if (ac.start != 0 or ac.length < len or ac.offset != 0) v.edit(.{ .trim_midi_clip = .{ .clip = ac.id, .start = 0, .length = @max(len, ac.length), .offset = 0 } }, coalesce_arr);
        if (ac.loop.on) v.edit(.{ .set_clip_loop = .{ .clip = ac.id, .on = false, .start = 0, .end = @max(len, ac.length) } }, coalesce_arr);
        if (ids.items.len > 0) v.edit(.{ .remove_notes = .{ .notes = v.batch.allocator().dupe(core.Id, ids.items) catch return false } }, coalesce_arr);
        if (o.arr.items.len > 0) v.edit(.{ .add_notes = .{ .clip = ac.id, .notes = v.batch.allocator().dupe(P.NewNote, o.arr.items) catch return false } }, coalesce_arr);
        sent(pp, p);
    }
    return o.synced and in_step;
}

fn ownedBy(o: *const Output, id: core.Id) bool {
    for (o.eq) |e| if (e == id) return true;
    for (o.fx) |e| if (e == id) return true;
    return false;
}

/// Reverb vials: one shared return (3MAGIC Reverb, a reverb at 100 % wet); each output whose
/// balls pass a reverb vial sends to it at the vial's level, the others do not send.
fn syncReverb(v: *View, p: *const core.Project, pp: *Pipe) void {
    var any = false;
    for (pp.vials[0..pp.n_vials]) |vl| any = any or vl.kind == .reverb;
    if (pp.rev_track != 0 and trackById(p, pp.rev_track) == null) pp.rev_track = 0;
    if (pp.rev_track == 0) if (trackNamed(p, name_rev)) |t| {
        pp.rev_track = t.id;
    };
    if (!any and pp.rev_track == 0) return;
    const rt = trackById(p, pp.rev_track) orelse {
        if (ready(pp, p)) {
            v.edit(.{ .add_track = .{ .name = core.Name.from(name_rev), .kind = .audio, .color = 0x9ff0f0 } }, 0);
            sent(pp, p);
        }
        return;
    };
    if (rt.role != .ret) {
        if (ready(pp, p)) {
            v.edit(.{ .set_track_role = .{ .track = rt.id, .role = .ret } }, 0);
            sent(pp, p);
        }
        return;
    }
    var rev: ?*const core.Device = null;
    for (rt.devices.items) |*d| if (d.kind == .reverb) {
        rev = d;
        break;
    };
    const rd = rev orelse {
        if (ready(pp, p)) {
            v.edit(.{ .add_device = .{ .track = rt.id, .kind = .reverb } }, 0);
            sent(pp, p);
        }
        return;
    };
    if (pp.live_edits and rd.fx[core.fx.reverb.mix] != 1) v.edit(.{ .set_fx_param = .{ .device = rd.id, .param = core.fx.reverb.mix, .value = 1 } }, 0);
    for (pp.outs[0..pp.n_out]) |*o| {
        const ot = trackById(p, o.track) orelse continue;
        var want: ?f32 = null;
        for (pp.vials[0..pp.n_vials], 0..) |vl, vi| if (vl.kind == .reverb and o.passed & (@as(u32, 1) << @intCast(vi)) != 0) {
            const db = if (vl.value != 0) std.math.clamp(vl.value, -60, 6) else -6;
            want = if (want) |w| @max(w, db) else db;
        };
        var have: ?f32 = null;
        for (ot.sends) |sd| if (sd.target == rt.id) {
            have = sd.gain_db;
        };
        if (!pp.live_edits) continue;
        if (want) |w| {
            if (have == null or @abs(have.? - w) > 1e-3) v.edit(.{ .set_send = .{ .track = ot.id, .target = rt.id, .db = w } }, 0);
        } else if (have != null) v.edit(.{ .remove_send = .{ .track = ot.id, .target = rt.id } }, 0);
    }
}

/// Balls at the song time (the playhead): a pure function of it.
fn placeBalls(v: *View) void {
    const pp = &v.magic.pipe;
    pp.n_balls = 0;
    for (pp.srcs[0..pp.n_src], 0..) |*src, i| {
        const n = flow.ballsAt(src.em.items, &src.trace, pp.cfg(i), v.status.playhead, pp.balls[pp.n_balls..]);
        for (pp.balls[pp.n_balls..][0..n]) |*b| b.src = @intCast(i);
        pp.n_balls += n;
    }
}

const ramp7 = [_][]const u8{ "#e8463c", "#f28a2e", "#f2cf3f", "#62c96a", "#3fb6e8", "#8270f0", "#d870e8" };

fn viewPos(s: *const State, mx: f32, my: f32) [2]f32 {
    return .{ if (s.rot == 0) mx else @as(f32, map_w) - mx, if (s.rot == 0) my else @as(f32, map_h) - my };
}

fn drawFlowBallsOnDiagonal(v: *View, e: *draw.Emitter, g: Geo, d: i32, clip: Rect) void {
    const s = &v.magic;
    for (s.pipe.balls[0..s.pipe.n_balls]) |b| {
        // chord tones ride side by side across the channel
        const side: f32 = @as(f32, @floatFromInt(b.idx)) * 0.16;
        const f = viewPos(s, b.x + side * 0.5, b.y - side * 0.5);
        if (@as(i32, @intFromFloat(@floor(f[0] + f[1] - 0.5))) != d) continue;
        const z = b.z + 2 + @as(f32, @floatFromInt(b.idx)) * 1.2;
        const px = g.ox + (f[0] - f[1]) * g.hw;
        const py = g.oy + (f[0] + f[1]) * g.hw * 0.5 - z * g.unit;
        // size follows velocity
        const r = @max(g.ap, @round(g.hw * (0.1 + 0.12 * b.vel) / g.ap) * g.ap);
        // hue = pitch class through the colour wheel
        prim.orb(e, @round(px / g.ap) * g.ap, @round((py - r) / g.ap) * g.ap, r, hex(ramp7[(b.key % 12) * 7 / 12]), .{ .look = .flat, .level = 0.7 }, clip);
        prim.shape(e, .{ .x = @round(px / g.ap) * g.ap - r * 0.5, .y = @round((py - r) / g.ap) * g.ap - r * 0.6, .w = g.ap, .h = g.ap }, hex("#f0faf5"), .{}, clip);
    }
}

pub fn vialColor(k: flow.VialKind) []const u8 {
    return switch (k) {
        .filter => "#3fb6e8",
        .pitch => "#d870e8",
        .velocity => "#f2cf3f",
        .delay => "#8270f0",
        .chord => "#f28a2e",
        .arp => "#62c96a",
        .reverb => "#9ff0f0",
    };
}

/// Sources (green emitters, the selected one taller), outputs (amber basins) and vials (small
/// flasks, coloured by kind) on their tiles.
fn drawPipeOnDiagonal(v: *View, e: *draw.Emitter, g: Geo, d: i32, clip: Rect) void {
    const s = &v.magic;
    const m = &(s.map orelse return);
    const pp = &s.pipe;
    const Mark = struct { t: [2]i32, body: []const u8, light: f32, k: f32, h: f32 };
    var marks: [max_sources + max_outputs + flow.max_vials]Mark = undefined;
    var n: usize = 0;
    for (pp.srcs[0..pp.n_src], 0..) |src, i| {
        const c = src.color;
        marks[n] = .{ .t = src.tile, .body = "#2e5a34", .light = @floatFromInt(c & 0xffffff), .k = 0.42, .h = if (i == pp.sel) 5 else 3 };
        n += 1;
    }
    for (pp.outs[0..pp.n_out]) |o| {
        marks[n] = .{ .t = o.tile, .body = "#6a4a2a", .light = rgb24(if (o.patch != none8) "#ff7a48" else "#ffae48"), .k = 0.5, .h = 2 };
        n += 1;
    }
    for (pp.vials[0..pp.n_vials]) |vl| {
        marks[n] = .{ .t = .{ vl.x, vl.y }, .body = "#33505a", .light = rgb24(vialColor(vl.kind)), .k = 0.26, .h = 6 };
        n += 1;
    }
    for (marks[0..n]) |mk| {
        const vt = toView(s, mk.t[0], mk.t[1]);
        if (vt[0] + vt[1] != d or !m.inBounds(mk.t[0], mk.t[1])) continue;
        const z: f32 = if (m.linkAt(.channel, mk.t[0], mk.t[1])) |ch| @floatFromInt(ch.clear) else @floatFromInt(groundAt(m, mk.t[0], mk.t[1]));
        const top0 = proj(g, vt[0], vt[1], z + mk.h);
        const hw = @round(g.hw * mk.k / g.ap) * g.ap;
        const top = [2]f32{ top0[0], @round((top0[1] + g.hw * 0.5 - hw * 0.5) / g.ap) * g.ap };
        iso(e, g, top, hw, mk.h * g.unit, 3, 0, hex(mk.body), mk.light, 0, clip);
    }
}

// ------------------------------------------------------------------ grid programming (D110 step 2)

/// Drop one ball from source `i` now: a note at the playhead into its live clip.
pub fn clickSource(v: *View, i: usize, key: ?u8, vel: f32) void {
    const pp = &v.magic.pipe;
    if (i >= pp.n_src) return;
    const src = &pp.srcs[i];
    if (src.n_live == src.live.len) return;
    src.live[src.n_live] = .{ .tick = v.status.playhead, .key = key orelse src.key, .vel = vel };
    src.n_live += 1;
}

/// The step editor's current steps for source `i` (a pending edit wins over the clip).
pub fn stepsOf(pp: *const Pipe, i: usize) [n_steps]u8 {
    const src = &pp.srcs[i];
    if (src.pattern) |pat| return pat[0..n_steps].*;
    return src.steps;
}

/// Set step `k` of source `i` to velocity `vel` (0 = off): the pattern clip is rewritten on the
/// next frame (one bar, looping), so the timeline shows it at once.
pub fn setStep(v: *View, i: usize, k: usize, vel: u8) void {
    const pp = &v.magic.pipe;
    if (i >= pp.n_src or k >= n_steps) return;
    var st = stepsOf(pp, i);
    st[k] = @min(vel, 127);
    var pat: [64]u8 = @splat(0);
    @memcpy(pat[0..n_steps], &st);
    pp.srcs[i].pattern = pat;
    pp.srcs[i].pattern_len = n_steps;
}

pub fn selectSource(v: *View, i: usize) void {
    const pp = &v.magic.pipe;
    if (i < pp.n_src) pp.sel = @intCast(i);
}

/// Height of the step editor strip under the map (0 without sources).
pub fn panelH(s: *const State) f32 {
    return if (s.pipe.n_src > 0) 74 else 0;
}

/// The step editor strip: source chips (select = arm), transport (Play, Stop, To start / Pause),
/// 16 step pads (click toggles; Shift = accent) over a velocity lane (click / drag sets it).
fn drawPanel(v: *View, e: *draw.Emitter, r: Rect) void {
    const s = &v.magic;
    const pp = &s.pipe;
    prim.shape(e, r, tk.withAlpha(hex("#101018"), 220), .{ .corner = @splat(.round), .size = @splat(6) }, r);
    var x = r.x + 8;
    const y0 = r.y + 8;
    for (pp.srcs[0..pp.n_src], 0..) |src, i| {
        var lb: [24]u8 = undefined;
        const txt = std.fmt.bufPrint(&lb, "S{d}", .{i + 1}) catch "S";
        const br = Rect{ .x = x, .y = y0, .w = 30, .h = 22 };
        v.button(e, br, txt, i == pp.sel, hex24(src.color), r);
        v.node(.{ .magic_tool = @intCast(240 + i) }, br, r);
        x += 34;
    }
    x += 6;
    const tb = [_]struct { k: u8, l: []const u8, on: bool }{
        .{ .k = 110, .l = "Play", .on = v.status.playing },
        .{ .k = 111, .l = "Stop", .on = false },
        .{ .k = 112, .l = if (pp.return_to_start) "To start" else "Pause", .on = !pp.return_to_start },
    };
    for (tb) |b| {
        const w: f32 = if (b.k == 112) 58 else 36;
        const br = Rect{ .x = x, .y = y0, .w = w, .h = 22 };
        v.button(e, br, b.l, b.on, hex("#3fb6e8"), r);
        v.node(.{ .magic_tool = b.k }, br, r);
        x += w + 4;
    }
    x += 8;
    if (pp.sel >= pp.n_src) return;
    const st = stepsOf(pp, pp.sel);
    const avail = r.x + r.w - 8 - x;
    const cw = @max(14, @floor((avail - 60) / n_steps));
    s.steps_rect = .{ .x = x, .y = y0, .w = cw * n_steps, .h = r.h - 16 };
    const play_step: ?usize = blk: {
        const t = v.status.playhead;
        if (t < 0) break :blk null;
        break :blk @intCast(@mod(@divTrunc(t, @divExact(tpq, 4)), n_steps));
    };
    for (0..n_steps) |k| {
        const cx = x + @as(f32, @floatFromInt(k)) * cw;
        const on = st[k] > 0;
        const beat = k % 4 == 0;
        const pad = Rect{ .x = cx + 1, .y = y0, .w = cw - 2, .h = 22 };
        const c = pp.srcs[pp.sel].color;
        const col: Rgba = if (on) hex24(c) else if (beat) hex("#2a2f40") else hex("#1d2130");
        prim.shape(e, pad, col, .{ .corner = @splat(.round), .size = @splat(3) }, r);
        if (play_step == k and v.status.playing) prim.shape(e, .{ .x = pad.x, .y = pad.y + pad.h - 3, .w = pad.w, .h = 3 }, hex("#f0faf5"), .{}, r);
        v.node(.{ .magic_tool = @intCast(200 + k) }, pad, r);
        // velocity lane
        const lane = Rect{ .x = cx + 1, .y = y0 + 26, .w = cw - 2, .h = r.h - 42 };
        prim.shape(e, lane, hex("#161a26"), .{}, r);
        if (on) {
            const hh = lane.h * @as(f32, @floatFromInt(st[k])) / 127;
            prim.shape(e, .{ .x = lane.x + 2, .y = lane.y + lane.h - hh, .w = lane.w - 4, .h = hh }, tk.withAlpha(hex24(c), 200), .{}, r);
        }
        v.node(.{ .magic_tool = @intCast(220 + k) }, lane, r);
    }
    var kb: [32]u8 = undefined;
    const kt = std.fmt.bufPrint(&kb, "key {d}", .{pp.srcs[pp.sel].key}) catch "";
    e.text(.micro, kt, x + cw * n_steps + 8, y0 + 15, v.tok.text_dim, r);
}

fn hex24(c: u32) Rgba {
    return tk.fromRgb24(c);
}

/// Velocity lane: the step under x gets the velocity at y (top = 127).
fn velAt(s: *const State, x: f32, y: f32) ?struct { k: usize, vel: u8 } {
    const r = s.steps_rect;
    if (r.w <= 0 or x < r.x or x >= r.x + r.w) return null;
    const cw = r.w / n_steps;
    const k: usize = @intFromFloat(@floor((x - r.x) / cw));
    const top = r.y + 26;
    const h = r.h - 26;
    // the top tenth of the lane is full velocity (an accent is easy to hit)
    const f = std.math.clamp((top + h - y) / @max(1, h * 0.9), 0.05, 1);
    return .{ .k = @min(k, n_steps - 1), .vel = @intFromFloat(@round(f * 127)) };
}

/// Toolbar / panel codes ≥ 110 (see `drawPanel`).
fn panelDown(v: *View, k: u8, x: f32, y: f32, mods: T.Mods) void {
    const pp = &v.magic.pipe;
    switch (k) {
        110 => pp.transport = .play,
        111 => pp.transport = .stop,
        112 => pp.return_to_start = !pp.return_to_start,
        200...215 => if (pp.sel < pp.n_src) {
            const st = stepsOf(pp, pp.sel);
            const i = k - 200;
            setStep(v, pp.sel, i, if (st[i] > 0) 0 else if (mods.shift) 127 else 102);
        },
        220...235 => if (pp.sel < pp.n_src) {
            if (velAt(&v.magic, x, y)) |h| setStep(v, pp.sel, h.k, h.vel);
            v.drag = .magic_vel;
        },
        240...245 => selectSource(v, k - 240),
        else => {},
    }
}

/// Velocity lane drag: paint velocities across the steps (only steps that are on).
pub fn velDrag(v: *View, x: f32, y: f32) void {
    const pp = &v.magic.pipe;
    if (pp.sel >= pp.n_src) return;
    const h = velAt(&v.magic, x, y) orelse return;
    if (stepsOf(pp, pp.sel)[h.k] > 0) setStep(v, pp.sel, h.k, h.vel);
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
        // D110 pattern source on the channel tile x,y (a new source, or the one there): name =
        // pattern steps (sixteenths, x = hit, X = accent, 1-9 = velocity tenths; empty keeps the
        // clip as it is; off removes the source), n = MIDI key (default 48)
        if (eq(u8, args.name, "off")) {
            if (st.pipe.srcAt(.{ args.x, args.y })) |i| removeSource(v, i);
        } else {
            const i = addSource(v, .{ args.x, args.y }) orelse return error.TooManySources;
            const src = &st.pipe.srcs[i];
            if (args.n > 0) src.key = @intFromFloat(std.math.clamp(args.n, 0, 127));
            if (args.name.len > 0) {
                var pat: [64]u8 = @splat(0);
                src.pattern_len = @intCast(flow.stepsFromText(args.name, &pat));
                src.pattern = pat;
            }
            st.pipe.sel = @intCast(i);
        }
    } else if (eq(u8, op, "magic_output")) {
        // D110 output on the channel tile x,y = a real track (name = specimen | drums | sampler:
        // its instrument unless a patch sets one; off removes the output)
        if (eq(u8, args.name, "off")) {
            if (st.pipe.outAt(.{ args.x, args.y })) |i| removeOutput(v, i);
        } else {
            const i = addOutput(v, .{ args.x, args.y }) orelse return error.TooManyOutputs;
            if (std.meta.stringToEnum(core.project.DeviceKind, args.name)) |k| if (core.project.isInstrumentKind(k)) {
                st.pipe.outs[i].inst = k;
            };
        }
    } else if (eq(u8, op, "magic_vial")) {
        // vial on the channel tile x,y: name = filter (n Hz) | pitch (n st) | velocity (n dB) |
        // delay (n = interval beats, z = repeats) | chord (n = 0 major … 5 sus4) | arp (n = notes
        // per beat, z = steps) | reverb (n = send dB) | off
        try setVial(v, args.x, args.y, args.name, args.n, if (args.z >= 0) @floatFromInt(args.z) else 0);
    } else if (eq(u8, op, "magic_flow")) {
        // flow speed (n, 1 = cruise) and travel snap (name = off | beat | half | bar)
        if (args.n > 0) st.pipe.speed = std.math.clamp(args.n, 0.1, 8);
        if (eq(u8, args.name, "off")) st.pipe.snap = 0 else if (eq(u8, args.name, "beat")) st.pipe.snap = 1 else if (eq(u8, args.name, "half")) st.pipe.snap = 0.5 else if (eq(u8, args.name, "bar")) st.pipe.snap = 4;
    } else if (eq(u8, op, "magic_click")) {
        // drop one ball now from the selected source (or the source on x,y): a note at the
        // playhead into its live clip; n = key (default the source's key)
        const i = st.pipe.srcAt(.{ args.x, args.y }) orelse st.pipe.sel;
        clickSource(v, i, if (args.n > 0) @intFromFloat(std.math.clamp(args.n, 0, 127)) else null, 0.9);
    } else if (eq(u8, op, "magic_select")) {
        // select (and arm) the source on x,y: the step editor shows it, MIDI keys play into it
        if (st.pipe.srcAt(.{ args.x, args.y })) |i| selectSource(v, i) else return error.NoSource;
    } else if (eq(u8, op, "magic_steps")) {
        // the step editor's path: x = step 0..15, n = velocity 0..127 (0 = off) on the selected
        // source; name = all steps as text instead
        if (st.pipe.sel >= st.pipe.n_src) return error.NoSource;
        if (args.name.len > 0) {
            var pat: [64]u8 = @splat(0);
            _ = flow.stepsFromText(args.name, pat[0..n_steps]);
            st.pipe.srcs[st.pipe.sel].pattern = pat;
            st.pipe.srcs[st.pipe.sel].pattern_len = n_steps;
        } else setStep(v, st.pipe.sel, @intCast(std.math.clamp(args.x, 0, n_steps - 1)), @intFromFloat(std.math.clamp(args.n, 0, 127)));
    } else if (eq(u8, op, "magic_key")) {
        // play MIDI key n (z = velocity 1..127, default 100) as if from a hardware keyboard: the
        // armed source drops a ball at the key press
        if (st.pipe.n_keys < st.pipe.keys.len) {
            st.pipe.keys[st.pipe.n_keys] = .{ @intFromFloat(std.math.clamp(args.n, 0, 127)), if (args.z > 0) @intCast(@min(args.z, 127)) else 100 };
            st.pipe.n_keys += 1;
        }
    } else if (eq(u8, op, "magic_transport")) {
        // name = play | stop | start (stop returns to where play began) | pause (stop stays)
        if (eq(u8, args.name, "play")) st.pipe.transport = .play else if (eq(u8, args.name, "stop")) st.pipe.transport = .stop else if (eq(u8, args.name, "start")) st.pipe.return_to_start = true else if (eq(u8, args.name, "pause")) st.pipe.return_to_start = false;
    } else if (eq(u8, op, "magic_cauldron")) {
        // the stub panel: name = an ingredient (in it goes; the patch is brewed again) | clear
        if (eq(u8, args.name, "clear")) {
            st.pipe.n_cauldron = 0;
            st.pipe.brewed = none8;
        } else if (args.name.len > 0) {
            const k = for (patch.ingredients, 0..) |g, i| {
                if (eq(u8, g.id, args.name)) break i;
            } else return error.UnknownIngredient;
            if (st.pipe.n_cauldron == st.pipe.cauldron.len) return error.CauldronFull;
            st.pipe.cauldron[st.pipe.n_cauldron] = @intCast(k);
            st.pipe.n_cauldron += 1;
            try brewCauldron(v);
        }
    } else if (eq(u8, op, "magic_patch")) {
        // the panel's file: name = path of a ZON patch to load as the current patch, or
        // save:<path> to write the current patch there
        if (std.mem.startsWith(u8, args.name, "save:")) {
            try savePatch(v, args.name[5..]);
        } else try loadPatch(v, args.name);
    } else if (eq(u8, op, "magic_make_ball")) {
        // "Make ball": the current patch becomes a ball type = a new source on x,y whose output
        // on x2,y2 plays the patch (name = pattern steps for it)
        const pi = st.pipe.brewed;
        if (pi == none8) return error.NoPatch;
        try makeBall(v, pi, .{ args.x, args.y }, .{ args.x2, args.y2 }, args.name);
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

pub fn addSource(v: *View, t: [2]i32) ?usize {
    const pp = &v.magic.pipe;
    if (pp.srcAt(t)) |i| return i;
    if (pp.n_src == max_sources) return null;
    const i = pp.n_src;
    pp.srcs[i] = .{ .tile = t };
    pp.n_src += 1;
    return i;
}

pub fn removeSource(v: *View, i: usize) void {
    const pp = &v.magic.pipe;
    if (i >= pp.n_src) return;
    pp.srcs[i].trace.deinit(v.gpa);
    pp.srcs[i].em.deinit(v.gpa);
    std.mem.copyForwards(Source, pp.srcs[i .. pp.n_src - 1], pp.srcs[i + 1 .. pp.n_src]);
    pp.n_src -= 1;
    pp.srcs[pp.n_src] = .{};
    if (pp.sel >= pp.n_src) pp.sel = if (pp.n_src > 0) pp.n_src - 1 else 0;
}

pub fn addOutput(v: *View, t: [2]i32) ?usize {
    const pp = &v.magic.pipe;
    if (pp.outAt(t)) |i| return i;
    if (pp.n_out == max_outputs) return null;
    const i = pp.n_out;
    pp.outs[i] = .{ .tile = t };
    pp.n_out += 1;
    pp.refreshTiles();
    return i;
}

pub fn removeOutput(v: *View, i: usize) void {
    const pp = &v.magic.pipe;
    if (i >= pp.n_out) return;
    for (pp.outs[i].eq) |d| dropDevice(pp, d);
    pp.outs[i].arr.deinit(v.gpa);
    std.mem.copyForwards(Output, pp.outs[i .. pp.n_out - 1], pp.outs[i + 1 .. pp.n_out]);
    pp.n_out -= 1;
    pp.outs[pp.n_out] = .{};
    pp.refreshTiles();
}

pub fn setVial(v: *View, x: i32, y: i32, kind_name: []const u8, value: f32, p2: f32) !void {
    const pp = &v.magic.pipe;
    var i: usize = 0;
    while (i < pp.n_vials) : (i += 1) if (pp.vials[i].x == x and pp.vials[i].y == y) break;
    if (std.mem.eql(u8, kind_name, "off")) {
        if (i < pp.n_vials) {
            for (pp.outs[0..pp.n_out]) |*o| {
                dropDevice(pp, o.eq[i]);
                std.mem.copyForwards(core.Id, o.eq[i .. pp.n_vials - 1], o.eq[i + 1 .. pp.n_vials]);
                o.eq[pp.n_vials - 1] = 0;
            }
            std.mem.copyForwards(flow.Vial, pp.vials[i .. pp.n_vials - 1], pp.vials[i + 1 .. pp.n_vials]);
            pp.n_vials -= 1;
        }
        return;
    }
    const kind = std.meta.stringToEnum(flow.VialKind, kind_name) orelse .filter;
    if (i == pp.n_vials) {
        if (i == flow.max_vials) return error.TooManyVials;
        pp.n_vials += 1;
        pp.vials[i] = .{ .x = x, .y = y, .kind = kind, .value = 0 };
    }
    const vl = &pp.vials[i];
    vl.kind = kind;
    vl.p2 = p2;
    vl.value = switch (kind) {
        .filter => if (value > 0) value else 800,
        .reverb => if (value != 0) value else -6,
        else => value,
    };
}

fn arena(v: *View) std.mem.Allocator {
    const pp = &v.magic.pipe;
    if (pp.arena == null) pp.arena = std.heap.ArenaAllocator.init(v.gpa);
    return pp.arena.?.allocator();
}

/// Keep a patch; the cauldron's slot is reused while brewing (patches made into balls stay).
fn storePatch(v: *View, p_: patch.Patch, reuse: u8) !u8 {
    const pp = &v.magic.pipe;
    var used = false;
    for (pp.outs[0..pp.n_out]) |o| used = used or o.patch == reuse;
    if (reuse != none8 and !used) {
        pp.patches[reuse] = p_;
        return reuse;
    }
    if (pp.n_patches == pp.patches.len) return error.TooManyPatches;
    pp.patches[pp.n_patches] = p_;
    pp.n_patches += 1;
    return pp.n_patches - 1;
}

fn brewCauldron(v: *View) !void {
    const pp = &v.magic.pipe;
    var ids: [16][]const u8 = undefined;
    for (pp.cauldron[0..pp.n_cauldron], 0..) |k, i| ids[i] = patch.ingredients[k].id;
    var nb: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&nb);
    for (ids[0..pp.n_cauldron], 0..) |id, i| w.print("{s}{s}", .{ if (i > 0) " " else "", id }) catch break;
    const pt = try patch.brew(arena(v), w.buffered(), ids[0..pp.n_cauldron]);
    pp.brewed = try storePatch(v, pt, pp.brewed);
}

fn loadPatch(v: *View, path: []const u8) !void {
    const pp = &v.magic.pipe;
    const a = arena(v);
    const io = std.Io.Threaded.global_single_threaded.io();
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    const pt = try patch.parse(a, src);
    pp.brewed = try storePatch(v, pt, pp.brewed);
}

fn savePatch(v: *View, path: []const u8) !void {
    const pp = &v.magic.pipe;
    const pt = patchOf(pp, pp.brewed) orelse return error.NoPatch;
    var buf: std.Io.Writer.Allocating = .init(v.gpa);
    defer buf.deinit();
    try patch.write(pt.*, &buf.writer);
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.written() });
}

/// Make ball: the patch becomes a source (its colour and key) and an output playing it.
pub fn makeBall(v: *View, pi: u8, src_t: [2]i32, out_t: [2]i32, steps: []const u8) !void {
    const pp = &v.magic.pipe;
    const pt = patchOf(pp, pi) orelse return error.NoPatch;
    const si = addSource(v, src_t) orelse return error.TooManySources;
    const oi = addOutput(v, out_t) orelse return error.TooManyOutputs;
    const src = &pp.srcs[si];
    src.color = pt.color;
    src.key = pt.key;
    if (steps.len > 0) {
        var pat: [64]u8 = @splat(0);
        src.pattern_len = @intCast(flow.stepsFromText(steps, &pat));
        src.pattern = pat;
    }
    pp.outs[oi].patch = pi;
    pp.sel = @intCast(si);
    // the cauldron starts a fresh brew; this patch now belongs to the ball
    pp.brewed = none8;
    pp.n_cauldron = 0;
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
    // step-1 compatible fields (the first source / output)
    try s.objectField("source");
    try s.write(if (pp.n_src > 0) pp.srcs[0].tile else null);
    try s.objectField("output");
    try s.write(if (pp.n_out > 0) pp.outs[0].tile else null);
    try s.objectField("source_track");
    try s.write(if (pp.n_src > 0) pp.srcs[0].track else 0);
    try s.objectField("output_track");
    try s.write(if (pp.n_out > 0) pp.outs[0].track else 0);
    try s.objectField("speed");
    try s.write(pp.speed);
    try s.objectField("snap_beats");
    try s.write(pp.snap);
    try s.objectField("return_to_start");
    try s.write(pp.return_to_start);
    try s.objectField("selected");
    try s.write(pp.sel);
    if (pp.n_src > 0) {
        const tr = &pp.srcs[0].trace;
        try s.objectField("travel_beats");
        try s.write(tr.travel(pp.cfg(0)));
        try s.objectField("travel_raw_beats");
        try s.write(tr.arrive);
        try s.objectField("transpose");
        try s.write(tr.transpose(pp.cfg(0)));
    }
    try s.objectField("sources");
    try s.beginArray();
    for (pp.srcs[0..pp.n_src], 0..) |src, i| {
        const c = pp.cfg(i);
        try s.beginObject();
        try s.objectField("tile");
        try s.write(src.tile);
        try s.objectField("track");
        try s.write(src.track);
        try s.objectField("key");
        try s.write(src.key);
        try s.objectField("color");
        try s.write(src.color);
        try s.objectField("steps");
        try s.beginArray();
        for (stepsOf(pp, i)) |x| try s.write(@as(u32, x));
        try s.endArray();
        try s.objectField("pending");
        try s.write(src.pattern != null or src.n_live > 0);
        try s.objectField("emissions");
        try s.write(src.em.items.len);
        try s.objectField("travel_beats");
        try s.write(src.trace.travel(c));
        try s.objectField("reaches");
        try s.write(if (src.trace.arrive != null) @as(?u8, src.trace.out_idx) else null);
        try s.objectField("vials_passed");
        try s.beginArray();
        for (src.trace.order[0..src.trace.n_order]) |vi| try s.write(vi);
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("outputs");
    try s.beginArray();
    var n_arr: usize = 0;
    for (pp.outs[0..pp.n_out]) |o| {
        n_arr += o.arr.items.len;
        try s.beginObject();
        try s.objectField("tile");
        try s.write(o.tile);
        try s.objectField("track");
        try s.write(o.track);
        try s.objectField("instrument");
        const pt = patchOf(pp, o.patch);
        try s.write(if (pt) |x| x.instrument.kind else @tagName(o.inst));
        try s.objectField("patch");
        try s.write(if (pt) |x| x.name else null);
        try s.objectField("feeds");
        try s.write(o.feeds);
        try s.objectField("arrivals");
        try s.write(o.arr.items.len);
        try s.objectField("arrivals_hash");
        var hb: [20]u8 = undefined;
        try s.write(std.fmt.bufPrint(&hb, "{x}", .{flow.notesHash(o.arr.items)}) catch "");
        try s.objectField("first_arrivals");
        try s.beginArray();
        for (o.arr.items[0..@min(12, o.arr.items.len)]) |nt| try s.write([3]i64{ nt.tick, nt.key, @intFromFloat(@round(nt.velocity * 127)) });
        try s.endArray();
        try s.objectField("synced");
        try s.write(o.synced);
        try s.objectField("eq");
        try s.write(o.eq[0..pp.n_vials]);
        try s.objectField("fx");
        try s.write(o.fx);
        try s.endObject();
    }
    try s.endArray();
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
        try s.objectField("p2");
        try s.write(vl.p2);
        // step-1 field: the filter's EQ on the first output that has one
        try s.objectField("device");
        var dev: core.Id = 0;
        for (pp.outs[0..pp.n_out]) |o| if (dev == 0) {
            dev = o.eq[i];
        };
        try s.write(dev);
        try s.objectField("passed");
        var any = false;
        for (pp.srcs[0..pp.n_src]) |src| any = any or src.trace.passes(i);
        try s.write(any);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("reverb_return");
    try s.write(pp.rev_track);
    var n_em: usize = 0;
    for (pp.srcs[0..pp.n_src]) |src| n_em += src.em.items.len;
    try s.objectField("emissions");
    try s.write(n_em);
    try s.objectField("arrivals");
    try s.write(n_arr);
    try s.objectField("first_arrivals");
    try s.beginArray();
    if (pp.n_out > 0) for (pp.outs[0].arr.items[0..@min(8, pp.outs[0].arr.items.len)]) |nt| try s.write([2]i64{ nt.tick, nt.key });
    try s.endArray();
    try s.objectField("synced");
    try s.write(pp.synced);
    try s.objectField("cauldron");
    try s.beginObject();
    try s.objectField("ingredients");
    try s.beginArray();
    for (pp.cauldron[0..pp.n_cauldron]) |k| try s.write(patch.ingredients[k].id);
    try s.endArray();
    try s.objectField("patch");
    if (patchOf(pp, pp.brewed)) |pt| {
        var buf: std.Io.Writer.Allocating = .init(v.gpa);
        defer buf.deinit();
        try patch.write(pt.*, &buf.writer);
        try s.write(buf.written());
    } else try s.write(null);
    try s.objectField("patches");
    try s.write(pp.n_patches);
    try s.endObject();
    try s.objectField("ball_positions");
    try writeBallList(pp.balls[0..@min(pp.n_balls, 64)], s);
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
        try s.objectField("vel");
        try s.write(b.vel);
        try s.objectField("src");
        try s.write(b.src);
        try s.endObject();
    }
    try s.endArray();
}

/// `magic balls`: where every ball is at song time `t` (ticks), without moving the playhead.
fn writeBalls(v: *View, t: core.Tick, s: *std.json.Stringify) !void {
    const pp = &v.magic.pipe;
    var buf: [256]flow.Ball = undefined;
    var n: usize = 0;
    for (pp.srcs[0..pp.n_src], 0..) |*src, i| {
        const k = flow.ballsAt(src.em.items, &src.trace, pp.cfg(i), t, buf[n..]);
        for (buf[n..][0..k]) |*b| b.src = @intCast(i);
        n += k;
    }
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
    const area = Rect{ .x = r.x, .y = r.y + 34, .w = r.w, .h = @max(0, r.h - 34 - panelH(s)) };
    try put(w, first, filter, .{ .id = "magic.map", .parent = area_id, .role = "grid", .name = "3MAGIC map", .rect = area, .visible = true, .value = try F(&vb, "{{\"tool\":\"{s}\",\"flipped\":{},\"rotation\":{d},\"status\":\"{s}\"}}", .{ @tagName(s.tool), s.rot != 0, s.dir, @tagName(s.last_status) }), .actions = "[\"click\",\"drag\"]" });
    var bx = r.x + 8;
    for (tools, 0..) |t, k| {
        const bw: f32 = @as(f32, @floatFromInt(t.label().len)) * 6 + 20;
        try put(w, first, filter, .{ .id = try F(&idb, "magic.tool.{s}", .{@tagName(t)}), .parent = "magic.map", .role = "button", .name = t.label(), .rect = .{ .x = bx, .y = r.y + 6, .w = bw, .h = 22 }, .visible = true, .extra = if (s.tool == t) ",\"checked\":true" else "", .actions = "[\"click\"]" });
        bx += bw + 4;
        _ = k;
    }
    // D149: the Lab chip and its hint
    if (s.lab_rect.w > 0) try put(w, first, filter, .{ .id = "magic.lab", .parent = "magic.map", .role = "button", .name = "Specimen Lab", .rect = s.lab_rect, .visible = true, .actions = "[\"click\"]" });
    if (labHint(v)) |txt| try put(w, first, filter, .{ .id = "magic.lab_hint", .parent = "magic.map", .role = "status", .name = txt, .rect = s.hint_rect, .visible = true });
    // the step editor (D110 step 2): source chips, transport, 16 pads, velocity lane
    const pr = s.panel_rect;
    if (pr.w > 0 and s.pipe.n_src > 0) {
        try put(w, first, filter, .{ .id = "magic.panel", .parent = area_id, .role = "group", .name = "Step editor", .rect = pr, .visible = true });
        var x0 = pr.x + 8;
        const y0 = pr.y + 8;
        for (0..s.pipe.n_src) |i| {
            try put(w, first, filter, .{ .id = try F(&idb, "magic.src.{d}", .{i}), .parent = "magic.panel", .role = "button", .name = "source", .rect = .{ .x = x0, .y = y0, .w = 30, .h = 22 }, .visible = true, .extra = if (s.pipe.sel == i) ",\"checked\":true" else "", .actions = "[\"click\"]" });
            x0 += 34;
        }
        x0 += 6;
        const names = [_][]const u8{ "magic.play", "magic.stop", "magic.return" };
        for (names, 0..) |nm, k| {
            const bw: f32 = if (k == 2) 58 else 36;
            try put(w, first, filter, .{ .id = nm, .parent = "magic.panel", .role = "button", .name = nm[6..], .rect = .{ .x = x0, .y = y0, .w = bw, .h = 22 }, .visible = true, .extra = if (k == 2 and !s.pipe.return_to_start) ",\"checked\":true" else "", .actions = "[\"click\"]" });
            x0 += bw + 4;
        }
        const sr = s.steps_rect;
        if (sr.w > 0 and s.pipe.sel < s.pipe.n_src) {
            const cw = sr.w / n_steps;
            const stp = stepsOf(&s.pipe, s.pipe.sel);
            for (0..n_steps) |k| {
                const cx = sr.x + @as(f32, @floatFromInt(k)) * cw;
                try put(w, first, filter, .{ .id = try F(&idb, "magic.step.{d}", .{k}), .parent = "magic.panel", .role = "button", .name = "step", .rect = .{ .x = cx + 1, .y = sr.y, .w = cw - 2, .h = 22 }, .visible = true, .value = try F(&vb, "{d}", .{stp[k]}), .extra = if (stp[k] > 0) ",\"checked\":true" else "", .actions = "[\"click\"]" });
                try put(w, first, filter, .{ .id = try F(&idb, "magic.vel.{d}", .{k}), .parent = "magic.panel", .role = "slider", .name = "velocity", .rect = .{ .x = cx + 1, .y = sr.y + 26, .w = cw - 2, .h = sr.h - 26 }, .visible = true, .value = try F(&vb, "{d}", .{stp[k]}), .actions = "[\"click\",\"drag\"]" });
            }
        }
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
