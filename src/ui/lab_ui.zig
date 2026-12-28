//! D142 Specimen Lab: the workstation for the native Specimen synth (src/dsp/inst.zig), in the
//! Alien Studio (D65/D78) and on any area (D27). Clean-room (D6): the ideas of a grown synth, no
//! code or names from any product.
//!
//!   * the ring   the seed in the middle, its 12 branches around it (how far out = how grown;
//!                click one to hear it), the two star generators and their dashed range rings
//!                (drag a star to move it, drag the R handle on its ring to resize the ring)
//!   * the panel  Branches mode, Atonality (the guardrail), Grow All, the stars; the DNA in three
//!                bands (click a band to open its genes: progressive disclosure; L pins a gene);
//!                six snapshot slots (click: store when empty, recall when full; ⇧-click:
//!                store over; ×: clear); Breed, Export / Import (.specimen.json), REC (records
//!                on the Specimen's track with the transport, like any recording) and Render
//!                (the normal render dialog)
//!
//! Every change is an edit of the device (params, slots), so it is an R27 undo step (one per
//! drag or click; Breed and Import are one step each), saved with the project and played the
//! same by the engine, renders and the CLAP build (D125/D128). Animation (the branches breathe,
//! the stars pulse with their signal) only runs where the look allows motion (D65).
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const vw = @import("view.zig");
const lk = @import("look.zig");
const proto = @import("specimen_proto.zig");

const View = vw.View;
const Rect = draw.Rect;
const Rgba = tk.Rgba;
const Id = core.Id;
const G = core.genome;
const S = core.fx.specimen;
const hex = tk.parseHex;

pub const Hit = enum(u8) { star, ring, branch, band, gene, lock, macro, mode, slot, slot_clear, act, star_on, add, proto };
pub fn code(h: Hit, i: usize) u16 {
    return (@as(u16, @intFromEnum(h)) << 8) | @as(u16, @intCast(i));
}
/// D193: the parameter behind a macro or gene slider.
pub fn paramOf(v: *const View, c: u16) ?u32 {
    _ = v;
    const i: usize = c & 0xff;
    return switch (hitOf(c)) {
        .macro => if (i < macro_param.len) @intCast(macro_param[i]) else null,
        .gene => if (i < G.n_dna) @intCast(S.dna0 + i) else null,
        else => null,
    };
}
fn hitOf(c: u16) Hit {
    return @enumFromInt(@as(u8, @intCast(c >> 8)));
}

pub const acts = [_][]const u8{ "Breed", "Export", "Import", "REC", "Render" };
pub const macros = [_][]const u8{ "Atonality", "Grow All" };
const macro_param = [_]usize{ S.atonality, S.branch_grow };

pub const Layout = struct {
    body: Rect = .{},
    stage: Rect = .{},
    cx: f32 = 0,
    cy: f32 = 0,
    /// Points per world unit on the ring.
    scale: f32 = 1,
    panel: Rect = .{},
    modes: [core.fx.branch_modes.len]Rect = @splat(.{}),
    macros: [macros.len]Rect = @splat(.{}),
    star_on: [S.n_stars]Rect = @splat(.{}),
    bands: [G.bands.len]Rect = @splat(.{}),
    genes: [G.n_dna]Rect = @splat(.{}),
    locks: [G.n_dna]Rect = @splat(.{}),
    slots: [core.project.n_slots]Rect = @splat(.{}),
    clears: [core.project.n_slots]Rect = @splat(.{}),
    acts: [acts.len]Rect = @splat(.{}),
    msg_y: f32 = 0,
};

pub const State = struct {
    /// The open DNA band (null = all folded).
    open_band: ?u8 = 0,
    /// The press being dragged (a `code`) and its undo key.
    drag: ?u16 = null,
    key: u64 = 0,
    serial: u32 = 0,
    /// Branch audition held (released on pointer up).
    held: ?struct { track: Id, key: u8 } = null,
    /// Layout and device of the last Lab drawn (pointer mapping).
    L: Layout = .{},
    dev: Id = 0,
    track: Id = 0,
    msg: [80]u8 = undefined,
    msg_len: u8 = 0,
    /// D158 phase 1 design study (specimen_proto.zig): 0 = off; set from `TDAW_SPECIMEN_PROTO`.
    proto: u8 = 0,
    proto_env: bool = false,
    /// The prototype's own clickable state (D164).
    play: proto.Play = .{},
    /// D177 J5: the undo key of a MIDI track just added for a Specimen (0 = none), and how many
    /// tracks there were before it.
    pending_add: u64 = 0,
    pending_tracks: u32 = 0,
    /// D164 round 2: the look last used (a `proto` code, screen 0; 0 = Classic) and the Athanor
    /// journey (1 one scene, 2 the shop counter), saved per user with the workspace prefs.
    pref: u8 = 0,
    pref_jalt: u8 = 1,
    /// The Lab's area is shown full size (Large).
    large: bool = false,
    /// D165 "float onto MIDI": a new MIDI track whose Specimen carries the bottle (a snapshot
    /// slot, else the sound as it is) and plays the Specimen's first clip. Built over a few frames
    /// (track, instrument, params + clip, notes) under one undo key.
    fl_stage: u8 = 0,
    fl_key: u64 = 0,
    fl_src_dev: Id = 0,
    fl_slot: ?u8 = null,
    fl_track: Id = 0,
    fl_tracks: u32 = 0,
    fl_clip: ?struct { id: Id, start: core.Tick, length: core.Tick } = null,
    fl_notes: [512]core.project.NewNote = undefined,
    fl_count: u16 = 0,
    /// The route depth dial being dragged: its slot and where the drag started.
    depth_slot: u8 = 0,
    depth_y0: f32 = 0,
    depth_v0: f32 = 0,
};

/// The look names a user's prefs keep (`State.pref`).
pub const pref_names = [_][]const u8{ "classic", "observatory", "greenhouse", "athanor" };
pub fn prefName(v: *const View) []const u8 {
    return pref_names[if (v.lab.pref == 0) 0 else proto.lookOf(v.lab.pref) + 1];
}
pub fn setPrefName(v: *View, name: []const u8, journey: []const u8) void {
    for (pref_names, 0..) |n, k| if (std.mem.eql(u8, n, name)) {
        v.lab.pref = if (k == 0) 0 else proto.encode(k - 1, 0);
    };
    v.lab.pref_jalt = if (std.mem.eql(u8, journey, "counter")) 2 else 1;
}
fn remember(v: *View) void {
    v.lab.pref = if (v.lab.proto == 0) 0 else proto.encode(proto.lookOf(v.lab.proto), 0);
    if (v.lab.play.jalt != 0) v.lab.pref_jalt = v.lab.play.jalt;
}

/// The area showing the Lab in the current workspace, if any.
pub fn labArea(v: *const View) ?u16 {
    const av = @import("areas_view.zig");
    const t = av.tree(v);
    for (t.nodes[0..t.n_nodes], 0..) |n, i| if (n.live and t.isArea(@intCast(i)) and n.editor == .specimen_lab) return @intCast(i);
    return null;
}
/// Show the Lab: the focused area becomes it when no area shows it yet.
fn ensureVisible(v: *View) ?u16 {
    if (labArea(v)) |i| return i;
    const av = @import("areas_view.zig");
    const t = av.tree(v);
    var pick: ?u16 = if (t.focus < t.n_nodes and t.nodes[t.focus].live and t.isArea(t.focus)) t.focus else null;
    if (pick == null) {
        // the largest area that is not a bar
        var best: f32 = 0;
        var s: @import("area_tree.zig").Solution = .{};
        av.solve(v, &s);
        for (t.nodes[0..t.n_nodes], 0..) |n, i| {
            if (!n.live or !t.isArea(@intCast(i))) continue;
            switch (n.editor) {
                .control_bar, .status_bar, .time_ruler, .edit_tools, .cmdline => continue,
                else => {},
            }
            if (!s.shown[i]) continue;
            const rr = s.rect[i];
            if (rr.w * rr.h > best) {
                best = rr.w * rr.h;
                pick = @intCast(i);
            }
        }
    }
    const i = pick orelse return null;
    _ = av.apply(v, i, .{ .set_editor = .specimen_lab }) catch return null;
    return i;
}

/// D164 round 2: open a look from anywhere (header, ⇧Space palette, right-click, ⌘⌥⇧Y).
/// `n`: 0 Classic, 1 Observatory, 2 Greenhouse, 3 Athanor, 4 Athanor journey one scene,
/// 5 Athanor journey shop counter, 6 cycle Classic -> Observatory -> Greenhouse -> Athanor.
pub fn setLook(v: *View, n: u8) void {
    _ = ensureVisible(v);
    v.lab.proto_env = true;
    const cur = v.lab.proto;
    switch (n) {
        0 => v.lab.proto = 0,
        1...3 => v.lab.proto = proto.encode(n - 1, if (cur == 0) 0 else proto.screenOf(cur)),
        4, 5 => {
            v.lab.proto = proto.encode(2, 4);
            v.lab.play.jalt = n - 3;
        },
        else => v.lab.proto = if (cur == 0) proto.encode(0, 0) else if (proto.lookOf(cur) == 2) 0 else proto.encode(proto.lookOf(cur) + 1, proto.screenOf(cur)),
    }
    remember(v);
}
/// D165: float a bottle onto MIDI (see `State.fl_stage`). `slot` = the bottle's snapshot slot.
pub fn startFloat(v: *View, slot: ?u8, key_in: u64) void {
    if (v.lab.fl_stage != 0) return;
    const p = v.project orelse return;
    const loc = p.findDevice(v.lab.dev) orelse return;
    const src_tr = &p.tracks.items[loc.track];
    v.lab.fl_src_dev = v.lab.dev;
    v.lab.fl_slot = slot;
    v.lab.fl_clip = if (src_tr.midi_clips.items.len > 0) .{ .id = src_tr.midi_clips.items[0].id, .start = src_tr.midi_clips.items[0].start, .length = src_tr.midi_clips.items[0].length } else null;
    v.lab.fl_count +%= 1;
    const key = if (key_in != 0) key_in else nextKey(v);
    v.lab.fl_key = key;
    var nb: [24]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "Bottle {d}", .{if (slot) |sl| sl + 1 else v.lab.fl_count}) catch "Bottle";
    v.edit(.{ .add_track = .{ .name = core.Name.from(name), .color = 0x3fa58c, .kind = .midi } }, key);
    v.lab.fl_tracks = @intCast(p.tracks.items.len);
    v.lab.fl_stage = 1;
}
fn advanceFloat(v: *View, p: *const core.Project) void {
    const key = v.lab.fl_key;
    switch (v.lab.fl_stage) {
        1 => if (p.tracks.items.len > v.lab.fl_tracks) {
            var newest: ?*const core.Track = null;
            for (p.tracks.items) |*tr| if (tr.kind == .midi and (newest == null or tr.id > newest.?.id)) {
                newest = tr;
            };
            const tr = newest orelse {
                v.lab.fl_stage = 0;
                return;
            };
            v.lab.fl_track = tr.id;
            v.edit(.{ .set_instrument = .{ .track = tr.id, .kind = .specimen } }, key);
            v.lab.fl_stage = 2;
        },
        2 => {
            const ti = p.trackIndex(v.lab.fl_track) orelse {
                v.lab.fl_stage = 0;
                return;
            };
            const tr = &p.tracks.items[ti];
            var nd: ?*const core.Device = null;
            for (tr.devices.items) |*d| if (d.kind == .specimen) {
                nd = d;
            };
            const d = nd orelse return; // not there yet
            const sloc = p.findDevice(v.lab.fl_src_dev) orelse {
                v.lab.fl_stage = 0;
                return;
            };
            const src = &p.tracks.items[sloc.track].devices.items[sloc.device];
            const want: []const f32 = if (v.lab.fl_slot) |sl| (if (src.slots[sl].used) &src.slots[sl].fx else &src.fx) else &src.fx;
            for (0..core.fx.specs(.specimen).len) |k| if (d.fx[k] != want[k]) {
                v.edit(.{ .set_fx_param = .{ .device = d.id, .param = @intCast(k), .value = want[k] } }, key);
            };
            if (v.lab.fl_clip) |cl| {
                v.edit(.{ .add_midi_clip = .{ .track = tr.id, .start = cl.start, .length = cl.length, .name = core.Name.from("floated") } }, key);
                v.lab.fl_stage = 3;
            } else {
                v.req(.{ .label_step = .{ .key = key, .label = "float_onto_midi" } });
                v.lab.fl_stage = 0;
            }
        },
        3 => {
            const ti = p.trackIndex(v.lab.fl_track) orelse {
                v.lab.fl_stage = 0;
                return;
            };
            const tr = &p.tracks.items[ti];
            if (tr.midi_clips.items.len == 0) return; // not there yet
            const sloc = p.findDevice(v.lab.fl_src_dev) orelse {
                v.lab.fl_stage = 0;
                return;
            };
            const src_tr = &p.tracks.items[sloc.track];
            var n: usize = 0;
            if (v.lab.fl_clip) |cl| for (src_tr.notes.items) |nt| if (nt.clip == cl.id and n < v.lab.fl_notes.len) {
                v.lab.fl_notes[n] = .{ .tick = nt.tick, .length = nt.length, .key = nt.key, .velocity = nt.velocity };
                n += 1;
            };
            if (n > 0) v.edit(.{ .add_notes = .{ .clip = tr.midi_clips.items[0].id, .notes = v.lab.fl_notes[0..n] } }, key);
            v.req(.{ .label_step = .{ .key = key, .label = "float_onto_midi" } });
            v.lab.fl_stage = 0;
        },
        else => {},
    }
}

/// Large: the Lab's area full size, and back.
pub fn toggleLarge(v: *View) void {
    const i = ensureVisible(v) orelse return;
    _ = @import("areas_view.zig").apply(v, i, .maximize) catch {};
}

fn protoCode(k: u8) u16 {
    return code(.proto, k);
}

fn say(v: *View, comptime f: []const u8, a: anytype) void {
    const s = std.fmt.bufPrint(&v.lab.msg, f, a) catch v.lab.msg[0..0];
    v.lab.msg_len = @intCast(s.len);
}

/// The Specimen the Lab edits: the selected device if it is one, else the first on the selected
/// track, else the first in the project.
pub fn specimenOf(v: *const View, p: *const core.Project) ?struct { dev: *const core.Device, track: Id } {
    if (v.sel_device) |d| if (p.findDevice(d)) |loc| {
        const dv = &p.tracks.items[loc.track].devices.items[loc.device];
        if (dv.kind == .specimen) return .{ .dev = dv, .track = p.tracks.items[loc.track].id };
    };
    if (v.sel_track) |tid| if (p.trackIndex(tid)) |ti| {
        for (p.tracks.items[ti].devices.items) |*d| if (d.kind == .specimen) return .{ .dev = d, .track = tid };
    };
    for (p.tracks.items) |*tr| for (tr.devices.items) |*d| if (d.kind == .specimen) return .{ .dev = d, .track = tr.id };
    return null;
}

pub fn layout(r: Rect) Layout {
    var L: Layout = .{ .body = r };
    const side = @max(80, @min(r.h - 8, r.w * 0.5));
    L.stage = .{ .x = r.x + 4, .y = r.y + 4, .w = side, .h = side };
    L.cx = L.stage.x + side / 2;
    L.cy = L.stage.y + side / 2;
    L.scale = side / 2 / 2.6;
    const px = L.stage.x + side + 10;
    L.panel = .{ .x = px, .y = r.y + 4, .w = @max(120, r.x + r.w - px - 6), .h = r.h - 8 };
    const pw = L.panel.w;
    var y = L.panel.y;
    const row: f32 = 22;
    const gap: f32 = 4;
    // Branches mode chips
    const mw = (pw - gap * @as(f32, @floatFromInt(L.modes.len - 1))) / @as(f32, @floatFromInt(L.modes.len));
    for (&L.modes, 0..) |*m, k| m.* = .{ .x = px + @as(f32, @floatFromInt(k)) * (mw + gap), .y = y, .w = mw, .h = row - 2 };
    y += row + 2;
    // macros: label column + slider
    for (&L.macros) |*m| {
        m.* = .{ .x = px + 70, .y = y + 5, .w = pw - 70, .h = 12 };
        y += row;
    }
    // star toggles
    const sw = (pw - gap) / 2;
    for (&L.star_on, 0..) |*s, k| s.* = .{ .x = px + @as(f32, @floatFromInt(k)) * (sw + gap), .y = y, .w = sw, .h = row - 2 };
    y += row + 4;
    return L;
}

/// The rest of the layout depends on which band is open.
fn layoutBands(L: *Layout, open: ?u8) void {
    const px = L.panel.x;
    const pw = L.panel.w;
    var y = L.star_on[0].y + 26;
    for (&L.bands, 0..) |*b, bi| {
        b.* = .{ .x = px, .y = y, .w = pw, .h = 18 };
        y += 20;
        if (open != null and open.? == bi) {
            for (G.dna, 0..) |gn, k| if (gn.band == bi) {
                L.locks[k] = .{ .x = px + 2, .y = y + 1, .w = 14, .h = 14 };
                L.genes[k] = .{ .x = px + 96, .y = y + 3, .w = pw - 100, .h = 10 };
                y += 17;
            };
        }
    }
    y += 4;
    const n_sl: f32 = @floatFromInt(L.slots.len);
    const slw = (pw - 4 * (n_sl - 1)) / n_sl;
    for (&L.slots, &L.clears, 0..) |*s, *c, k| {
        s.* = .{ .x = px + @as(f32, @floatFromInt(k)) * (slw + 4), .y = y + 8, .w = slw, .h = 20 };
        c.* = .{ .x = s.x + s.w - 11, .y = y, .w = 11, .h = 10 };
    }
    y += 32;
    const n_a: f32 = @floatFromInt(L.acts.len);
    const aw = (pw - 4 * (n_a - 1)) / n_a;
    for (&L.acts, 0..) |*a, k| a.* = .{ .x = px + @as(f32, @floatFromInt(k)) * (aw + 4), .y = y, .w = aw, .h = 22 };
    L.msg_y = y + 36;
}

fn toScreen(L: *const Layout, w: [2]f32) [2]f32 {
    return .{ L.cx + w[0] * L.scale, L.cy - w[1] * L.scale };
}
fn toWorld(L: *const Layout, x: f32, y: f32) [2]f32 {
    return .{ (x - L.cx) / L.scale, (L.cy - y) / L.scale };
}

fn branchHue(b: usize) Rgba {
    const hs = [_][]const u8{ "#2fe6d6", "#4fb8ff", "#8a6bff", "#ff4fd8", "#ff6b7a", "#ffb23a", "#b4ff39", "#86e05a", "#2fe6d6", "#4fb8ff", "#8a6bff", "#ff4fd8" };
    return hex(hs[b % hs.len]);
}
const star_hue = [_][]const u8{ "#ffd84f", "#4fe8ff" };
pub const ring_handle: f32 = 12;

/// The R handle on star `k`'s ring: east of the star, on the ring.
pub fn ringHandle(L: *const Layout, s: G.Star) Rect {
    const c = toScreen(L, s.pos);
    const hx = c[0] + s.range * L.scale;
    return .{ .x = hx - ring_handle / 2, .y = c[1] - ring_handle / 2, .w = ring_handle, .h = ring_handle };
}
pub fn starRect(L: *const Layout, s: G.Star) Rect {
    const c = toScreen(L, s.pos);
    return .{ .x = c[0] - 9, .y = c[1] - 9, .w = 18, .h = 18 };
}
pub fn branchRect(L: *const Layout, b: usize, grow: f32) Rect {
    const c = toScreen(L, G.branchPos(b, G.branchDist(grow, b)));
    return .{ .x = c[0] - 10, .y = c[1] - 10, .w = 20, .h = 20 };
}

fn dashedCircle(e: *draw.Emitter, cx: f32, cy: f32, rad: f32, w: f32, col: Rgba, clip: Rect, phase: f32) void {
    const n: usize = @intFromFloat(std.math.clamp(rad * 0.6, 12, 96));
    const nf: f32 = @floatFromInt(n);
    for (0..n) |k| {
        if (k % 2 == 1) continue;
        const a0 = (@as(f32, @floatFromInt(k)) + phase) / nf * std.math.tau;
        const a1 = (@as(f32, @floatFromInt(k + 1)) + phase) / nf * std.math.tau;
        e.segment(cx + rad * @cos(a0), cy + rad * @sin(a0), cx + rad * @cos(a1), cy + rad * @sin(a1), w, col, clip);
    }
}

fn slider(e: *draw.Emitter, r: Rect, v: f32, centred: bool, col: Rgba, track: Rgba, clip: Rect) void {
    e.rect(r, track, r.h / 2, clip);
    if (centred) {
        const mid = r.x + r.w / 2;
        const x = r.x + (v + 1) / 2 * r.w;
        e.rect(.{ .x = @min(mid, x), .y = r.y + 1, .w = @max(1, @abs(x - mid)), .h = r.h - 2 }, col, (r.h - 2) / 2, clip);
        e.rect(.{ .x = mid - 0.5, .y = r.y - 2, .w = 1, .h = r.h + 4 }, tk.withAlpha(col, 160), 0, clip);
    } else e.rect(.{ .x = r.x + 1, .y = r.y + 1, .w = @max(0, (r.w - 2) * std.math.clamp(v, 0, 1)), .h = r.h - 2 }, col, (r.h - 2) / 2, clip);
}

fn btn(v: *View, e: *draw.Emitter, r: Rect, label: []const u8, on: bool, col: Rgba, clip: Rect, target: vw.Target) void {
    @import("aero_ui.zig").gelKey(v, e, r, label, on, col, clip);
    v.node(target, r, clip);
}

pub fn draw_(v: *View, e: *draw.Emitter, p: *const core.Project, r_full: Rect) void {
    const r_in = r_full;
    const r: Rect = .{ .x = r_in.x, .y = r_in.y + proto.strip_h, .w = r_in.w, .h = @max(0, r_in.h - proto.strip_h) };
    const t = &v.tok;
    const l = &t.look;
    const ink = t.text_primary;
    const dim = t.text_secondary;
    const motion = v.anim.springs(l.aero.motion);
    const life: f32 = if (motion) v.anim.t else 0;
    var L = layout(r);
    layoutBands(&L, v.lab.open_band);
    v.lab.L = L;
    if (v.lab.fl_stage != 0) advanceFloat(v, p);
    if (v.lab.pending_add != 0) {
        // the track added last frame gets its Specimen (same undo step) and the selection
        if (p.tracks.items.len > v.lab.pending_tracks) {
            // the new track is the MIDI track with the highest id (it may sit before Main)
            var newest: ?*const core.Track = null;
            for (p.tracks.items) |*tr| if (tr.kind == .midi and (newest == null or tr.id > newest.?.id)) {
                newest = tr;
            };
            if (newest) |tr| {
                v.edit(.{ .set_instrument = .{ .track = tr.id, .kind = .specimen } }, v.lab.pending_add);
                v.sel_track = tr.id;
            }
            v.lab.pending_add = 0;
        }
    }
    const sp = specimenOf(v, p) orelse {
        v.lab.dev = 0;
        e.text(.sm, "Specimen Lab: no Specimen in the project yet.", r.x + 12, r.y + 24, ink, r);
        const b: Rect = .{ .x = r.x + 12, .y = r.y + 36, .w = 190, .h = 24 };
        btn(v, e, b, "Add a Specimen to this track", false, hex("#2fe6d6"), r, .{ .lab = code(.add, 0) });
        return;
    };
    const d = sp.dev;
    v.lab.dev = d.id;
    v.lab.track = sp.track;
    if (!v.lab.proto_env) {
        // the look last used (saved per user), unless a test asks for one
        v.lab.proto_env = true;
        const env = proto.fromEnv();
        v.lab.proto = if (env != 0) env else v.lab.pref;
        v.lab.play.jalt = v.lab.pref_jalt;
    }
    if (labArea(v)) |ai| v.lab.large = @import("areas_view.zig").tree(v).maximized == ai;
    if (v.lab.proto != 0) return proto.draw_(v, e, p, d, r_in, &protoCode);
    v.lab.play.live = @splat(false);
    proto.switcher(v, e, r_in, 0, &protoCode);
    const fx = &d.fx;
    // ---- the ring
    const st = L.stage;
    if (l.aeroOn()) {
        prim.orb(e, L.cx, L.cy, st.w / 2 - 2, hex("#06507f"), .{ .look = .aero, .level = 0.2, .time = life, .swell = 0.01 }, r);
    } else e.rect(st, l.display_well, st.w / 2, r);
    const grow = fx[S.branch_grow];
    const mode: G.BranchMode = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(fx[S.branch_mode]), 0, 4))));
    dashedCircle(e, L.cx, L.cy, 0.56 * L.scale, 1, tk.withAlpha(hex("#ffffff"), 70), st, 0);
    dashedCircle(e, L.cx, L.cy, 1.92 * L.scale, 1, tk.withAlpha(hex("#ffffff"), 70), st, 0);
    // bonds seed → branch
    for (0..G.n_branch) |b| {
        const c = toScreen(&L, G.branchPos(b, G.branchDist(grow, b)));
        e.segment(L.cx, L.cy, c[0], c[1], 1.5, tk.withAlpha(branchHue(b), if (mode == .off) 50 else 150), st);
    }
    // stars and their range rings
    var stars: [S.n_stars]G.Star = undefined;
    var outs: [S.n_stars]f32 = @splat(0);
    const song_s: f64 = @as(f64, @floatFromInt(v.status.playhead)) / @as(f64, @floatFromInt(core.time.ticks_per_quarter)) * 60.0 / @max(1, p.tempo_bpm);
    for (0..S.n_stars) |k| {
        const s = G.Star.of(fx, k);
        stars[k] = s;
        const c = toScreen(&L, s.pos);
        const col = hex(star_hue[k]);
        const out = if (s.on and v.status.playing) s.out(k, song_s) else 0;
        dashedCircle(e, c[0], c[1], s.range * L.scale, if (s.on) 1.5 else 1, tk.withAlpha(col, if (s.on) 190 else 80), st, life * 0.8);
        outs[k] = out;
    }
    // branches
    for (0..G.n_branch) |b| {
        const dist = G.branchDist(grow, b);
        const c = toScreen(&L, G.branchPos(b, dist));
        const reach = blk: {
            var m: f32 = 0;
            for (stars) |s| if (s.on) {
                m = @max(m, s.reach(G.branchPos(b, dist)));
            };
            break :blk m;
        };
        const rad = 7 + 4 * dist + (if (motion) @sin(life * 1.7 + @as(f32, @floatFromInt(b))) * 0.8 else 0);
        prim.orb(e, c[0], c[1], rad, branchHue(b), .{ .look = if (l.aeroOn()) l.aero.orb else .flat, .level = 0.25 + 0.6 * dist, .time = life + @as(f32, @floatFromInt(b)), .glow = if (reach > 0) 5 else 0 }, st);
        if (mode == .off) e.rect(.{ .x = c[0] - rad, .y = c[1] - rad, .w = 2 * rad, .h = 2 * rad }, tk.withAlpha(hex("#000000"), 80), rad, st);
        const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
        e.text(.micro, names[b], c[0] - 4, c[1] + rad + 9, tk.withAlpha(hex("#ffffff"), 200), st);
        v.node(.{ .lab = code(.branch, b) }, .{ .x = c[0] - 10, .y = c[1] - 10, .w = 20, .h = 20 }, st);
    }
    // the seed
    prim.orb(e, L.cx, L.cy, 14, hex("#c9f75f"), .{ .look = if (l.aeroOn()) l.aero.orb else .flat, .level = 0.6, .time = life }, st);
    var sb: [24]u8 = undefined;
    e.text(.micro, std.fmt.bufPrint(&sb, "#{d}", .{@as(u32, @intFromFloat(fx[S.seed_a]))}) catch "", L.cx - 12, L.cy + 28, ink, st);
    // star bodies and ring handles last: they win the press over branches
    for (stars, 0..) |s, k| {
        const c = toScreen(&L, s.pos);
        prim.orb(e, c[0], c[1], 9 + 3 * outs[k], hex(star_hue[k]), .{ .look = if (l.aeroOn()) l.aero.orb else .flat, .level = 0.3 + 0.6 * outs[k], .time = life, .glow = if (s.on) 6 else 0 }, st);
        if (!s.on) e.rect(.{ .x = c[0] - 9, .y = c[1] - 0.75, .w = 18, .h = 1.5 }, tk.withAlpha(hex("#000000"), 140), 0, st);
        v.node(.{ .lab = code(.star, k) }, starRect(&L, s), st);
        const hr = ringHandle(&L, s);
        e.rect(hr, tk.withAlpha(hex(star_hue[k]), if (s.on) 230 else 120), 3, st);
        var rb: [12]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&rb, "R{d:.2}", .{s.range}) catch "", hr.x + 14, hr.y + 10, tk.withAlpha(hex("#ffffff"), 200), st);
        v.node(.{ .lab = code(.ring, k) }, hr, st);
    }
    // ---- the panel
    const pc = L.panel;
    const acc = hex("#2fe6d6");
    const track_col = tk.withAlpha(ink, 40);
    for (L.modes, 0..) |m, k| btn(v, e, m, core.fx.branch_modes[k], @intFromEnum(mode) == k, acc, pc, .{ .lab = code(.mode, k) });
    for (L.macros, 0..) |m, k| {
        e.text(.micro, macros[k], pc.x, m.y + 9, ink, pc);
        slider(e, m, fx[macro_param[k]], false, if (k == 0) hex("#ff4fd8") else hex("#86e05a"), track_col, pc);
        v.node(.{ .lab = code(.macro, k) }, .{ .x = m.x, .y = m.y - 4, .w = m.w, .h = m.h + 8 }, pc);
    }
    for (L.star_on, 0..) |s, k| {
        var nb: [24]u8 = undefined;
        const shape = core.fx.star_shapes[@intFromEnum(stars[k].shape)];
        const tgt = core.fx.star_targets[@intFromEnum(stars[k].target)];
        btn(v, e, s, std.fmt.bufPrint(&nb, "Star {d}: {s} > {s}", .{ k + 1, shape, tgt }) catch "", stars[k].on, hex(star_hue[k]), pc, .{ .lab = code(.star_on, k) });
    }
    const locks = G.locksOf(fx);
    for (L.bands, 0..) |b, bi| {
        const open = v.lab.open_band != null and v.lab.open_band.? == bi;
        e.rect(b, tk.withAlpha(ink, if (open) 36 else 18), 4, pc);
        var hb: [40]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&hb, "{s} {s}", .{ if (open) "v" else ">", G.bands[bi] }) catch "", b.x + 6, b.y + 12, ink, pc);
        // the band's edits at a glance (folded)
        var n_edit: usize = 0;
        for (G.dna, 0..) |gn, k| if (gn.band == bi and fx[S.dna0 + k] != 0) {
            n_edit += 1;
        };
        if (n_edit > 0) {
            var cb: [16]u8 = undefined;
            const s = std.fmt.bufPrint(&cb, "{d} edited", .{n_edit}) catch "";
            e.text(.micro, s, b.x + b.w - e.measure(.micro, s) - 6, b.y + 12, dim, pc);
        }
        v.node(.{ .lab = code(.band, bi) }, b, pc);
        if (!open) continue;
        for (G.dna, 0..) |gn, k| if (gn.band == bi) {
            const lr = L.locks[k];
            const on = G.locked(locks, k);
            e.rect(lr, if (on) hex("#ff5c6a") else tk.withAlpha(ink, 30), 3, pc);
            e.text(.micro, "L", lr.x + 4, lr.y + 11, if (on) hex("#ffffff") else dim, pc);
            v.node(.{ .lab = code(.lock, k) }, lr, pc);
            e.text(.micro, gn.name, lr.x + 20, lr.y + 11, ink, pc);
            const gr = L.genes[k];
            slider(e, gr, fx[S.dna0 + k], true, branchHue(k), track_col, pc);
            v.node(.{ .lab = code(.gene, k) }, .{ .x = gr.x, .y = gr.y - 3, .w = gr.w, .h = gr.h + 6 }, pc);
        };
    }
    for (L.slots, L.clears, 0..) |s, c, k| {
        var nb: [4]u8 = undefined;
        const used = d.slots[k].used;
        btn(v, e, s, std.fmt.bufPrint(&nb, "{d}", .{k + 1}) catch "", used, hex("#ffb23a"), pc, .{ .lab = code(.slot, k) });
        if (used) {
            e.text(.micro, "x", c.x + 3, c.y + 8, dim, pc);
            v.node(.{ .lab = code(.slot_clear, k) }, c, pc);
        }
    }
    for (L.acts, 0..) |a, k| {
        const on = k == 3 and v.status.recording;
        btn(v, e, a, acts[k], on, if (k == 3) hex("#ff4f4f") else acc, pc, .{ .lab = code(.act, k) });
    }
    if (v.lab.msg_len > 0) e.text(.micro, v.lab.msg[0..v.lab.msg_len], pc.x, L.msg_y, dim, pc);
}

// ------------------------------------------------------------------ input

fn nextKey(v: *View) u64 {
    v.lab.serial +%= 1;
    // odd (0 = no coalescing), and distinct for every press
    return (@as(u64, 0x1AB0_D142) << 32) | (@as(u64, v.lab.serial) << 1) | 1;
}

fn set(v: *View, param: usize, value: f32, key: u64) void {
    v.edit(.{ .set_fx_param = .{ .device = v.lab.dev, .param = @intCast(param), .value = value } }, key);
}

fn device(v: *const View) ?*const core.Device {
    const p = v.project orelse return null;
    const loc = p.findDevice(v.lab.dev) orelse return null;
    return &p.tracks.items[loc.track].devices.items[loc.device];
}

/// The key and velocity that play branch `b` in the current Branches mode.
pub fn auditionOf(mode: G.BranchMode, b: u8) struct { key: u8, vel: f32 } {
    const rank: u8 = @intCast(std.mem.indexOfScalar(u8, &G.by_growth, b).?);
    return switch (mode) {
        .key => .{ .key = 60 + b, .vel = 0.8 },
        .velocity => .{ .key = 60, .vel = (@as(f32, @floatFromInt(rank)) + 0.5) / G.n_branch },
        .key_range => .{ .key = 24 + rank * 7 + 3, .vel = 0.8 },
        .off, .layered => .{ .key = 60, .vel = 0.8 },
    };
}

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32, mods: @import("types.zig").Mods) void {
    const c = target.lab;
    const i: usize = c & 0xff;
    const h = hitOf(c);
    if (h == .proto) {
        const key = nextKey(v);
        v.lab.key = key;
        if (i == proto.Id.large) return toggleLarge(v);
        if (i == proto.Id.float or i == proto.Id.serve) {
            // serving first bottles the brew (proto.press), then floats it
            v.lab.proto = proto.press(v, v.lab.proto, @intCast(i), device(v), key);
            startFloat(v, v.lab.play.last_slot, key);
            return;
        }
        if (i == proto.Id.depth) {
            // drag the selected route's depth (one undo step per drag)
            const d = device(v) orelse return;
            const slot = proto.selectedRoute(&d.fx, &v.lab.play) orelse return;
            v.lab.depth_slot = @intCast(slot);
            v.lab.depth_y0 = y;
            v.lab.depth_v0 = G.routeOf(&d.fx, slot).depth;
            v.lab.drag = c;
            v.drag = .lab_drag;
            return;
        }
        v.lab.proto = proto.press(v, v.lab.proto, @intCast(i), device(v), key);
        remember(v);
        // a note medallion / branch row plays its branch while held (as the classic Lab's branches)
        if (i >= proto.Id.note0 and i < proto.Id.note0 + 12) if (device(v)) |d| {
            const mode: G.BranchMode = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(d.fx[S.branch_mode]), 0, 4))));
            const a = auditionOf(if (mode == .off) .key else mode, @intCast(i - proto.Id.note0));
            v.req(.{ .audition = .{ .track = v.lab.track, .key = a.key, .velocity = a.vel, .on = true } });
            v.lab.held = .{ .track = v.lab.track, .key = a.key };
            v.lab.drag = c;
            v.drag = .lab_drag;
        };
        return;
    }
    if (h == .add) {
        const midi_sel = if (v.sel_track) |tid| blk: {
            const p = v.project orelse break :blk false;
            const ti = p.trackIndex(tid) orelse break :blk false;
            break :blk p.tracks.items[ti].kind == .midi;
        } else false;
        if (midi_sel) {
            v.edit(.{ .set_instrument = .{ .track = v.sel_track.?, .kind = .specimen } }, 0);
        } else {
            // D177 J5: no MIDI track selected: make one and put the Specimen on it (one undo step;
            // the instrument lands on the next frame, under the same key)
            const key = nextKey(v);
            v.edit(.{ .add_track = .{ .name = core.Name.from("Specimen"), .color = 0xb5642e, .kind = .midi } }, key);
            v.lab.pending_add = key;
            v.lab.pending_tracks = if (v.project) |p| @intCast(p.tracks.items.len) else 0;
        }
        return;
    }
    const d = device(v) orelse return;
    const fx = &d.fx;
    const key = nextKey(v);
    v.lab.key = key;
    switch (h) {
        .star, .ring, .macro, .gene => {
            v.lab.drag = c;
            v.drag = .lab_drag;
            pointerDrag(v, x, y);
        },
        .branch => {
            const mode: G.BranchMode = @enumFromInt(@as(u8, @intFromFloat(std.math.clamp(@round(fx[S.branch_mode]), 0, 4))));
            const a = auditionOf(mode, @intCast(i));
            v.req(.{ .audition = .{ .track = v.lab.track, .key = a.key, .velocity = a.vel, .on = true } });
            v.lab.held = .{ .track = v.lab.track, .key = a.key };
            v.lab.drag = c;
            v.drag = .lab_drag;
        },
        .band => v.lab.open_band = if (v.lab.open_band != null and v.lab.open_band.? == i) null else @intCast(i),
        .lock => set(v, S.locks, @floatFromInt(G.locksOf(fx) ^ (@as(u32, 1) << @intCast(i))), key),
        .mode => set(v, S.branch_mode, @floatFromInt(i), key),
        .star_on => set(v, S.star(i, S.star_on), if (fx[S.star(i, S.star_on)] >= 0.5) 0 else 1, key),
        .slot => {
            const op: @FieldType(core.project.inst_cmd.SpecimenSlotCmd, "op") = if (d.slots[i].used and !mods.shift) .recall else .store;
            v.edit(.{ .specimen_slot = .{ .device = d.id, .slot = @intCast(i), .op = op } }, key);
            say(v, "Slot {d}: {s}", .{ i + 1, if (op == .recall) "recalled" else "stored" });
        },
        .slot_clear => {
            v.edit(.{ .specimen_slot = .{ .device = d.id, .slot = @intCast(i), .op = .clear } }, key);
            say(v, "Slot {d} cleared", .{i + 1});
        },
        .act => switch (i) {
            0 => breed(v, d, key),
            1 => v.req(.{ .specimen_file = .{ .device = d.id, .op = .save } }),
            2 => v.req(.{ .specimen_file = .{ .device = d.id, .op = .open } }),
            3 => {
                if (!v.status.recording) {
                    v.edit(.{ .set_track_arm = .{ .track = v.lab.track, .on = true } }, key);
                    v.req(.{ .transport = .record });
                    say(v, "Recording the Specimen's track: play, then REC again to stop", .{});
                } else {
                    v.req(.{ .transport = .stop });
                    say(v, "Recording stopped: Render makes a WAV of it", .{});
                }
            },
            4 => v.req(.{ .render_dialog = .load }),
            else => {},
        },
        .add, .proto => {},
    }
}

pub fn pointerDrag(v: *View, x: f32, y: f32) void {
    const c = v.lab.drag orelse return;
    const i: usize = c & 0xff;
    const L = &v.lab.L;
    const key = v.lab.key;
    if (hitOf(c) == .proto and i == proto.Id.depth) {
        // 120 pt of travel = the whole range; the depth never reaches 0 by dragging (that
        // would switch the route off: remove it from the grid instead)
        var nv = std.math.clamp(v.lab.depth_v0 + (v.lab.depth_y0 - y) / 120, -1, 1);
        if (@abs(nv) < 0.01) nv = if (v.lab.depth_v0 >= 0) 0.01 else -0.01;
        set(v, S.route(v.lab.depth_slot, S.route_depth), nv, key);
        return;
    }
    switch (hitOf(c)) {
        .star => {
            const w = toWorld(L, x, y);
            var ang = std.math.atan2(w[1], w[0]) * 180 / std.math.pi;
            if (ang < 0) ang += 360;
            set(v, S.star(i, S.star_angle), ang, key);
            set(v, S.star(i, S.star_dist), std.math.clamp(@sqrt(w[0] * w[0] + w[1] * w[1]), 0, 3.2), key);
        },
        .ring => {
            const d = device(v) orelse return;
            const s = G.Star.of(&d.fx, i);
            const w = toWorld(L, x, y);
            const dx = w[0] - s.pos[0];
            const dy = w[1] - s.pos[1];
            set(v, S.star(i, S.star_range), std.math.clamp(@sqrt(dx * dx + dy * dy), 0.35, 3.2), key);
        },
        .macro => {
            const r = L.macros[i];
            set(v, macro_param[i], std.math.clamp((x - r.x) / r.w, 0, 1), key);
        },
        .gene => {
            const r = L.genes[i];
            set(v, S.dna0 + i, std.math.clamp((x - r.x) / r.w * 2 - 1, -1, 1), key);
        },
        else => {},
    }
}

pub fn pointerUp(v: *View) void {
    if (v.lab.held) |h| v.req(.{ .audition = .{ .track = h.track, .key = h.key, .on = false } });
    v.lab.held = null;
    v.lab.drag = null;
}

/// Breed: the sounding Specimen (A) × Seed B's specimen. Per band one parent (or both mixed),
/// jittered by Atonality, locked genes kept; the child becomes the Specimen (DNA edits over
/// Seed A, Morph and Mutate back to 0) and a fresh partner is drawn into Seed B. Deterministic:
/// the same Specimen always breeds the same child. One undo step.
pub fn breedParams(fx: *const [core.fx.max_params]f32) [core.fx.max_params]f32 {
    var o = fx.*;
    const a = G.toDna(&G.genomeOf(fx, 0));
    const sb: u32 = @intFromFloat(@round(fx[S.seed_b]));
    const b = G.toDna(&G.Genome.fromSeed(sb));
    var hsh: u64 = 0xcbf29ce484222325;
    for (fx[0..core.fx.common_params]) |x| hsh = (hsh ^ @as(u32, @bitCast(x))) *% 0x100000001b3;
    const child = G.breed(&a, &b, G.locksOf(fx), fx[S.atonality], hsh);
    const sa: u32 = @intFromFloat(@round(fx[S.seed_a]));
    const base = G.toDna(&G.Genome.fromSeed(sa));
    o[S.morph] = 0;
    o[S.mutate] = 0;
    for (0..G.n_dna) |k| o[S.dna0 + k] = std.math.clamp(child[k] - base[k], -1, 1);
    var nb: u32 = @intCast(G.seedHash(hsh) % 9999 + 1);
    if (nb == sa) nb = nb % 9999 + 1;
    o[S.seed_b] = @floatFromInt(nb);
    return o;
}

fn breed(v: *View, d: *const core.Device, key: u64) void {
    const o = breedParams(&d.fx);
    for (0..core.fx.specs(.specimen).len) |k| if (o[k] != d.fx[k]) set(v, k, o[k], key);
    v.req(.{ .label_step = .{ .key = key, .label = "breed_specimen" } });
    say(v, "Bred a child of #{d} and #{d}", .{ @as(u32, @intFromFloat(d.fx[S.seed_a])), @as(u32, @intFromFloat(d.fx[S.seed_b])) });
}

// ------------------------------------------------------------------ MCP tree (D13)

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, area_id: []const u8, r_full: Rect) !void {
    // the classic Lab sits below the look switcher (D164 round 2)
    const r: Rect = .{ .x = r_full.x, .y = r_full.y + proto.strip_h, .w = r_full.w, .h = @max(0, r_full.h - proto.strip_h) };
    const put = View.put;
    const F = std.fmt.bufPrint;
    var idb: [48]u8 = undefined;
    var vb: [768]u8 = undefined;
    var L = layout(r);
    layoutBands(&L, v.lab.open_band);
    const p = v.project orelse return;
    const sp = specimenOf(v, p) orelse {
        try put(w, first, filter, .{ .id = "lab", .parent = area_id, .role = "group", .name = "Specimen Lab", .rect = r, .visible = true, .value = "{\"device\":0}" });
        return put(w, first, filter, .{ .id = "lab.add", .parent = "lab", .role = "button", .name = "Add a Specimen", .rect = .{ .x = r.x + 12, .y = r.y + 36, .w = 190, .h = 24 }, .visible = true, .actions = "[\"click\"]" });
    };
    if (v.lab.proto != 0) {
        const pr: [16]u8 = if (v.lab.play.page == 1) v.lab.play.rack2 else if (v.lab.play.page == 0) v.lab.play.rack else @splat(0);
        var rbuf: [80]u8 = undefined;
        var rn: usize = 0;
        for (pr, 0..) |x, i| {
            const part = std.fmt.bufPrint(rbuf[rn..], "{s}{d}", .{ if (i == 0) "" else ",", x }) catch break;
            rn += part.len;
        }
        const rack_s = rbuf[0..rn];
        try put(w, first, filter, .{ .id = "lab", .parent = area_id, .role = "group", .name = "Specimen design study", .rect = r, .visible = true, .value = try F(&vb, "{{\"device\":{d},\"proto\":{d},\"gene\":{d},\"seals\":{d},\"src\":{d},\"route_gene\":{d},\"routes_src\":{d},\"brew_steps\":{d},\"poured\":{},\"grind\":{d},\"bottles\":{d},\"pick\":{d},\"rack\":[{s}],\"page\":{d},\"mute\":{d},\"solo\":{d},\"choke_sel\":{d},\"span_sel\":{d},\"jalt\":{d},\"rack_sel\":{d},\"step\":{d},\"note\":{d},\"match\":{d:.3},\"served\":{d},\"large\":{},\"pref\":\"{s}\"}}", .{ sp.dev.id, v.lab.proto, v.lab.play.gene, v.lab.play.seals, v.lab.play.src, v.lab.play.route_gene, v.lab.play.routes[v.lab.play.src], v.lab.play.n_path, v.lab.play.poured, v.lab.play.grind, v.lab.play.bottles, v.lab.play.pick, rack_s, v.lab.play.page, v.lab.play.mute, v.lab.play.solo, v.lab.play.choke[v.lab.play.rack_sel], v.lab.play.span[v.lab.play.rack_sel], v.lab.play.jalt, v.lab.play.rack_sel, v.lab.play.step, v.lab.play.note, proto.orderMatch(sp.dev, v.lab.play.order), v.lab.play.served, v.lab.large, prefName(v) }) });
        const pl = &v.lab.play;
        for (0..256) |k| if (pl.live[k]) try put(w, first, filter, .{ .id = try F(&idb, "lab.proto.{d}", .{k}), .parent = "lab", .role = "button", .name = proto.nodeName(@intCast(k)), .rect = pl.nodes[k], .visible = true, .actions = "[\"click\"]" });
        return;
    }
    const fx = &sp.dev.fx;
    var used: u8 = 0;
    for (sp.dev.slots, 0..) |s, k| if (s.used) {
        used |= @as(u8, 1) << @intCast(k);
    };
    try put(w, first, filter, .{ .id = "lab", .parent = area_id, .role = "group", .name = "Specimen Lab", .rect = r, .visible = true, .value = try F(&vb, "{{\"device\":{d},\"track\":{d},\"seed_a\":{d},\"seed_b\":{d},\"atonality\":{d:.3},\"grow_all\":{d:.3},\"branches\":\"{s}\",\"locks\":{d},\"slots_used\":{d},\"open_band\":{d},\"recording\":{}}}", .{ sp.dev.id, sp.track, fx[S.seed_a], fx[S.seed_b], fx[S.atonality], fx[S.branch_grow], core.fx.branch_modes[@intFromFloat(std.math.clamp(@round(fx[S.branch_mode]), 0, 4))], G.locksOf(fx), used, if (v.lab.open_band) |b| @as(i32, b) else -1, v.status.recording }) });
    for (0..S.n_stars) |k| {
        const s = G.Star.of(fx, k);
        const sr = starRect(&L, s);
        try put(w, first, filter, .{ .id = try F(&idb, "lab.star.{d}", .{k}), .parent = "lab", .role = "slider", .name = "Star", .rect = sr, .visible = true, .value = try F(&vb, "{{\"on\":{},\"angle\":{d:.1},\"distance\":{d:.3},\"range\":{d:.3},\"signal\":\"{s}\",\"target\":\"{s}\"}}", .{ s.on, fx[S.star(k, S.star_angle)], fx[S.star(k, S.star_dist)], s.range, @tagName(s.shape), @tagName(s.target) }), .actions = "[\"drag\"]" });
        try put(w, first, filter, .{ .id = try F(&idb, "lab.ring.{d}", .{k}), .parent = "lab", .role = "slider", .name = "Range ring", .rect = ringHandle(&L, s), .visible = true, .value = try F(&vb, "{{\"range\":{d:.3}}}", .{s.range}), .actions = "[\"drag\"]" });
        try put(w, first, filter, .{ .id = try F(&idb, "lab.star_on.{d}", .{k}), .parent = "lab", .role = "button", .name = "Star on/off", .rect = L.star_on[k], .visible = true, .value = if (s.on) "{\"on\":true}" else "{\"on\":false}", .actions = "[\"click\"]" });
    }
    const grow = fx[S.branch_grow];
    for (0..G.n_branch) |b| {
        const br = branchRect(&L, b, grow);
        try put(w, first, filter, .{ .id = try F(&idb, "lab.branch.{d:0>2}", .{b}), .parent = "lab", .role = "button", .name = "Branch", .rect = br, .visible = true, .value = try F(&vb, "{{\"growth\":{d:.3}}}", .{G.branchDist(grow, b)}), .actions = "[\"click\"]" });
    }
    for (L.modes, 0..) |m, k| try put(w, first, filter, .{ .id = try F(&idb, "lab.mode.{d}", .{k}), .parent = "lab", .role = "button", .name = core.fx.branch_modes[k], .rect = m, .visible = true, .actions = "[\"click\"]" });
    for (L.macros, 0..) |m, k| try put(w, first, filter, .{ .id = try F(&idb, "lab.macro.{d}", .{k}), .parent = "lab", .role = "slider", .name = macros[k], .rect = m, .visible = true, .value = try F(&vb, "{{\"value\":{d:.3}}}", .{fx[macro_param[k]]}), .actions = "[\"click\",\"drag\"]" });
    for (L.bands, 0..) |b, k| try put(w, first, filter, .{ .id = try F(&idb, "lab.band.{d}", .{k}), .parent = "lab", .role = "button", .name = G.bands[k], .rect = b, .visible = true, .value = if (v.lab.open_band != null and v.lab.open_band.? == k) "{\"open\":true}" else "{\"open\":false}", .actions = "[\"click\"]" });
    if (v.lab.open_band) |ob| for (G.dna, 0..) |gn, k| if (gn.band == ob) {
        try put(w, first, filter, .{ .id = try F(&idb, "lab.gene.{d:0>2}", .{k}), .parent = "lab", .role = "slider", .name = gn.name, .rect = L.genes[k], .visible = true, .value = try F(&vb, "{{\"edit\":{d:.3},\"locked\":{}}}", .{ fx[S.dna0 + k], G.locked(G.locksOf(fx), k) }), .actions = "[\"click\",\"drag\",\"double_click\"]" });
        try put(w, first, filter, .{ .id = try F(&idb, "lab.lock.{d:0>2}", .{k}), .parent = "lab", .role = "button", .name = "Lock gene", .rect = L.locks[k], .visible = true, .actions = "[\"click\"]" });
    };
    for (L.slots, 0..) |s, k| {
        try put(w, first, filter, .{ .id = try F(&idb, "lab.slot.{d}", .{k}), .parent = "lab", .role = "button", .name = "Snapshot slot", .rect = s, .visible = true, .value = if (sp.dev.slots[k].used) "{\"used\":true}" else "{\"used\":false}", .actions = "[\"click\",\"shift_click\"]" });
        if (sp.dev.slots[k].used) try put(w, first, filter, .{ .id = try F(&idb, "lab.slot.{d}.clear", .{k}), .parent = "lab", .role = "button", .name = "Clear slot", .rect = L.clears[k], .visible = true, .actions = "[\"click\"]" });
    }
    for (0..256) |k| if (v.lab.play.live[k]) try put(w, first, filter, .{ .id = try F(&idb, "lab.proto.{d}", .{k}), .parent = "lab", .role = "button", .name = proto.nodeName(@intCast(k)), .rect = v.lab.play.nodes[k], .visible = true, .actions = "[\"click\"]" });
    const act_ids = [_][]const u8{ "breed", "export", "import", "rec", "render" };
    for (L.acts, 0..) |a, k| try put(w, first, filter, .{ .id = try F(&idb, "lab.act.{s}", .{act_ids[k]}), .parent = "lab", .role = "button", .name = acts[k], .rect = a, .visible = true, .actions = "[\"click\"]" });
}

test "D142 Lab: breeding is deterministic, keeps locked genes, resets morph/mutate and draws a new partner" {
    var fx = core.fx.defaults(.specimen);
    fx[S.morph] = 0.3;
    fx[S.mutate] = 0.2;
    fx[S.locks] = 1; // Attack pinned
    const a = G.toDna(&G.genomeOf(&fx, 0));
    const o1 = breedParams(&fx);
    const o2 = breedParams(&fx);
    try std.testing.expectEqualSlices(f32, &o1, &o2);
    try std.testing.expectEqual(@as(f32, 0), o1[S.morph]);
    try std.testing.expectEqual(@as(f32, 0), o1[S.mutate]);
    try std.testing.expect(o1[S.seed_b] != fx[S.seed_b] and o1[S.seed_b] != o1[S.seed_a]);
    const child = G.toDna(&G.genomeOf(&o1, 0));
    try std.testing.expectApproxEqAbs(a[0], child[0], 1e-4);
    var differs = false;
    for (a, child) |x, y| differs = differs or @abs(x - y) > 1e-3;
    try std.testing.expect(differs);
    // a second generation is another child
    const o3 = breedParams(&o1);
    try std.testing.expect(!std.mem.eql(f32, &o1, &o3));
}

test "D142 Lab: a branch audition lands on that branch in every mode" {
    for ([_]G.BranchMode{ .key, .velocity, .key_range }) |m| for (0..G.n_branch) |b| {
        const a = auditionOf(m, @intCast(b));
        var out: [4]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 1), G.pickBranches(m, a.key, a.vel, &out));
        try std.testing.expectEqual(@as(u8, @intCast(b)), out[0]);
    };
}
