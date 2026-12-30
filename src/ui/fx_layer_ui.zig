//! D201: Effect Layer UX — timeline Effect Regions (`FxClip`), fast 1-click target tagging,
//! visual scope brackets, and MCP tree parity.
//!
//! Flat native minimalism (no decorative glow/bubble sheen):
//!  * `.fx_layer` lanes draw a subtle tinted timeline lane with Effect Regions showing name,
//!    tail mode (`RING` / `MIX`), mix percentage, fade wedges + handles, and draggable horizontal
//!    mix line (double-click resets mix to 100%, D193).
//!  * Double-click empty `.fx_layer` lane → inserts a 4-bar grid-snapped Effect Region.
//!  * Selecting an Effect Layer illuminates a vertical scope bracket along every targeted track
//!    (using `core.fx_layer.targetsTrack`) and shows a 1-click tag pill (`+FX` / `FX`) on every
//!    eligible track header. Clicking any track's tag pill switches the layer to `.tagged` (if not
//!    already) and toggles that track's tag bit immediately.
//!  * All model changes emit standard `core.Command` edits via `v.edit(...)`, so Desktop, Web,
//!    Undo/Redo, and Collab stay 100% in sync automatically.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const lh = @import("live_hdr_ui.zig");
const mixer = @import("mixer_ui.zig");
const ctx = @import("ctx_menu.zig");
const shaper = @import("shaper_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;
const Tick = core.Tick;
const M = core.project;
const FX = core.fx_layer;
const tpq = core.time.ticks_per_quarter;

pub const Hit = union(enum) {
    clip_body: Id,
    clip_l: Id,
    clip_r: Id,
    clip_fade_in: Id,
    clip_fade_out: Id,
    clip_mix: Id,
    scope: Id,
    wet_only: Id,
    tag_track: Id,
};

pub const Drag = union(enum) {
    move: struct { clip: Id, x0: f32, start0: Tick, last: Tick, copy: bool = false },
    trim_l: struct { clip: Id, x0: f32, start0: Tick, len0: Tick, last: Tick },
    trim_r: struct { clip: Id, x0: f32, start0: Tick, len0: Tick, last: Tick },
    fade: struct { clip: Id, out: bool, x0: f32, f0: Tick, other: Tick, len: Tick, shape: M.FadeShape },
    mix: struct { clip: Id, y0: f32, mix0: f32, h: f32 },
    /// D203: double-click & drag on an empty Effect Layer lane to draw a region of any length.
    create: struct { track: Id, x0: f32, t0: Tick, t1: Tick, dragged: bool = false },
};

pub const State = struct {
    sel_clip: ?Id = null,
    menu_clip: Id = 0,
    menu_at: Tick = 0,
};

pub const MenuAct = enum(u8) {
    tail_toggle,
    split,
    duplicate,
    mute,
    reset_mix,
    delete,
};

// ------------------------------------------------------------------ helpers

pub fn scopeLabel(p: *const core.Project, li: usize, buf: []u8) []const u8 {
    if (li >= p.tracks.items.len) return "Group";
    const tr = &p.tracks.items[li];
    var count: usize = 0;
    for (0..p.tracks.items.len) |ti| {
        if (FX.targetsTrack(p, li, ti)) count += 1;
    }
    return switch (tr.fx_layer.scope) {
        .below_in_group => std.fmt.bufPrint(buf, "\u{2193}Grp\u{00b7}{d}", .{count}) catch "\u{2193}Grp",
        .all_tracks => std.fmt.bufPrint(buf, "All\u{00b7}{d}", .{count}) catch "All",
        .tagged => std.fmt.bufPrint(buf, "Tag\u{00b7}{d}", .{count}) catch "Tag",
    };
}

pub fn scopeName(sc: FX.Scope) []const u8 {
    return switch (sc) {
        .below_in_group => "Below in group",
        .all_tracks => "All tracks",
        .tagged => "Tagged tracks",
    };
}

/// Active Effect Layer track index (drives scope brackets and 1-click tag pills on target tracks).
pub fn activeLayerIndex(v: *const View, p: *const core.Project) ?usize {
    if (v.sel_track) |tid| if (p.trackIndex(tid)) |i| {
        if (p.tracks.items[i].role == .fx_layer) return i;
    };
    if (v.fx.sel_clip) |cid| if (FX.find(p, cid)) |loc| return loc.track;
    switch (v.hover) {
        .track_header => |tid| if (p.trackIndex(tid)) |i| if (p.tracks.items[i].role == .fx_layer) return i,
        .fx => |h| switch (h) {
            .scope, .wet_only => |tid| if (p.trackIndex(tid)) |i| if (p.tracks.items[i].role == .fx_layer) return i,
            .clip_body, .clip_l, .clip_r, .clip_fade_in, .clip_fade_out, .clip_mix => |cid| if (FX.find(p, cid)) |loc| return loc.track,
            .tag_track => {},
        },
        else => {},
    }
    return null;
}

pub fn fxClipRect(v: *const View, L: Layout, i: usize, c: *const FX.FxClip) Rect {
    const row = v.trackRow(L, i);
    const x0 = v.tickToX(L, c.start);
    const x1 = v.tickToX(L, c.start + c.length);
    return .{ .x = x0, .y = row.y + 2, .w = @max(4, x1 - x0), .h = @max(8, row.h - 4) };
}

fn scopeRect(v: *const View, L: Layout, row: Rect) Rect {
    if (L.hdr_right) {
        const c = lh.cols(v, row, L.headers.w);
        if (row.h >= 38) return .{ .x = c.strip.x + 20, .y = row.y + 21, .w = @min(62, @max(36, c.strip.w - 24)), .h = 14 };
        return .{ .x = c.strip.x + @max(22, c.strip.w - 50), .y = row.y + 3, .w = @min(48, @max(0, c.strip.w - 24)), .h = 14 };
    }
    if (row.h >= 54) return .{ .x = row.x + 12, .y = row.y + 42, .w = 68, .h = 13 };
    const H = vw.headerParts(row, L.headers.w);
    return .{ .x = H.mute.x - 58, .y = H.mute.y, .w = 54, .h = 15 };
}

fn wetRect(v: *const View, L: Layout, row: Rect) Rect {
    const H = vw.headerPartsFor(v, L, row, .fx_layer);
    return H.arm;
}

fn tagRect(v: *const View, L: Layout, row: Rect) Rect {
    if (L.hdr_right) {
        const c = lh.cols(v, row, L.headers.w);
        if (c.strip.w < 46) return .{};
        return .{ .x = c.strip.x + c.strip.w - 28, .y = row.y + 3, .w = 24, .h = 14 };
    }
    const H = vw.headerParts(row, L.headers.w);
    const x = H.mute.x - 62;
    if (x < row.x + 44) return .{};
    return .{ .x = x, .y = H.mute.y, .w = 24, .h = 15 };
}

fn setFromClip(c: *const FX.FxClip) FX.cmd.SetFxClip {
    return .{
        .clip = c.id,
        .start = c.start,
        .length = c.length,
        .fade_in = c.fade_in,
        .fade_out = c.fade_out,
        .fade_shape = c.fade_shape,
        .mix = c.mix,
        .tail = c.tail,
        .mute = c.mute,
        .name = c.name,
        .color = c.color,
    };
}

/// Create a new Effect Layer track (optionally targeting currently selected tracks via `.tagged`).
pub fn addFxLayer(v: *View, p: *const core.Project, for_selected: bool) void {
    var count: usize = 1;
    for (p.tracks.items) |tr| count += @intFromBool(tr.role == .fx_layer);
    var nb: [24]u8 = undefined;
    const name = core.Name.from(std.fmt.bufPrint(&nb, "FX Layer {d}", .{count}) catch "FX Layer");

    var cmd: FX.cmd.AddFxLayer = .{
        .name = name,
        .color = 0x52c7a8,
        .scope = .below_in_group,
        .index = mixer.newTrackIndex(p),
        .starter_region = true,
    };

    if (for_selected) {
        var sel: std.ArrayList(Id) = .empty;
        defer sel.deinit(v.gpa);
        lh.selected(v, &sel, v.gpa) catch {};
        var first_idx: ?usize = null;
        for (sel.items) |tid| {
            const ti = p.trackIndex(tid) orelse continue;
            const tr = &p.tracks.items[ti];
            if (tr.role == .ret or tr.role == .main or tr.role == .fx_layer) continue;
            if (cmd.n_targets < cmd.initial_targets.len) {
                cmd.initial_targets[cmd.n_targets] = tid;
                cmd.n_targets += 1;
                if (first_idx == null or ti < first_idx.?) first_idx = ti;
            }
        }
        if (cmd.n_targets > 0) {
            cmd.scope = .tagged;
            if (first_idx) |fi| {
                cmd.index = fi;
                cmd.parent = p.tracks.items[fi].parent;
            }
        }
    } else if (v.sel_track) |tid| if (p.trackIndex(tid)) |ti| {
        const tr = &p.tracks.items[ti];
        if (tr.role != .ret and tr.role != .main) {
            cmd.index = ti;
            cmd.parent = tr.parent;
        }
    };

    // Remember highest existing track id so View.update selects the new Effect Layer next frame.
    var top: Id = 0;
    for (p.tracks.items) |tr| top = @max(top, tr.id);
    v.new_track_after = top;
    v.edit(.{ .add_fx_layer = cmd }, 0);
}

/// "+ FX" button rect, right of "+ Return" when header width allows it.
pub fn addFxRect(add_ret: Rect) Rect {
    return .{ .x = add_ret.x + add_ret.w + 6, .y = add_ret.y, .w = 46, .h = add_ret.h };
}

pub fn emitAddRow(v: *View, e: *draw.Emitter, L: Layout, add_ret: Rect) void {
    const r = addFxRect(add_ret);
    if (r.x + r.w > L.headers.x + L.headers.w - 4) return;
    v.button(e, r, "+ FX", false, v.tok.accent, L.headers);
    v.node(.add_fx_layer, r, L.headers);
}

// ------------------------------------------------------------------ drawing

pub fn emitLane(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const M.Track, i: usize, row: Rect) void {
    if (tr.role != .fx_layer) return;
    const t = &v.tok;
    const lc = L.lanes;
    const col = skin.trackColor(t, tr.color);
    const lane = Rect{ .x = lc.x, .y = row.y, .w = lc.w, .h = row.h - 1 / v.scale };
    // Subtle tinted lane background so Effect Layers read clearly in the track stack
    e.rect(lane.intersect(lc), tk.withAlpha(col, 16), 0, lc);
    e.rect((Rect{ .x = lc.x, .y = row.y, .w = 3, .h = lane.h }).intersect(lc), tk.withAlpha(col, 180), 0, lc);

    if (tr.fx_clips.items.len == 0 and lane.w > 180 and row.h >= 24 and !(v.drag == .fx and v.drag.fx == .create and v.drag.fx.create.track == tr.id)) {
        vw.textFit(e, .micro, "Double-click & drag to add Effect Region", lc.x + 12, row.y + row.h / 2 + 3.5, t.text_dim, lane.w - 24, lc);
    }

    // D203: live ghost preview while double-click-dragging a new Effect Region
    if (v.drag == .fx and v.drag.fx == .create and v.drag.fx.create.track == tr.id) {
        const d = v.drag.fx.create;
        const a = @min(d.t0, d.t1);
        const b = @max(d.t0, d.t1);
        const x0 = v.tickToX(L, a);
        const x1 = v.tickToX(L, b);
        const pr = Rect{ .x = x0, .y = row.y + 2, .w = @max(4, x1 - x0), .h = @max(8, row.h - 4) };
        e.rect(pr.intersect(lc), tk.withAlpha(col, 64), t.radius_sm, lc);
        e.rect((Rect{ .x = pr.x, .y = pr.y, .w = pr.w, .h = 2 }).intersect(lc), col, 0, lc);
        const bars = @as(f64, @floatFromInt(b - a)) / @as(f64, @floatFromInt(tpq * @as(Tick, @max(1, p.beats_per_bar))));
        var lb: [24]u8 = undefined;
        const lab = std.fmt.bufPrint(&lb, "{d:.1} bars", .{bars}) catch "";
        if (pr.w > 24) vw.textFit(e, .micro, lab, @max(pr.x + 5, lc.x + 5), pr.y + 13, t.text_primary, pr.w - 8, pr.intersect(lc));
    }

    // Build compact device summary string once per layer
    var dev_buf: [96]u8 = undefined;
    var dev_len: usize = 0;
    for (tr.devices.items, 0..) |*d, dk| {
        const nm = vw.devices.deviceName(d);
        if (dk > 0 and dev_len + 3 < dev_buf.len) {
            @memcpy(dev_buf[dev_len .. dev_len + 3], " \u{00b7} ");
            dev_len += 3;
        }
        const n = @min(nm.len, dev_buf.len - dev_len);
        @memcpy(dev_buf[dev_len .. dev_len + n], nm[0..n]);
        dev_len += n;
        if (dev_len >= dev_buf.len) break;
    }
    const dev_str = dev_buf[0..dev_len];

    const edge = @min(t.hit_edge, 6);
    for (tr.fx_clips.items) |*c| {
        const r = fxClipRect(v, L, i, c);
        if (r.x > lc.x + lc.w or r.x + r.w < lc.x) continue;
        const sel = v.fx.sel_clip != null and v.fx.sel_clip.? == c.id;
        const ccol = if (c.color != 0) skin.trackColor(t, c.color) else col;
        const strip_h: f32 = @min(14, r.h);

        if (sel) e.rect(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, t.focus_ring, t.radius_sm + 1, lc);
        const body_col = tk.mix(ccol, t.surface_inset, if (c.mute) 0.90 else 0.76);
        e.rect(r, body_col, t.radius_sm, lc);
        const hdr_col = if (c.mute) tk.mix(ccol, t.surface_raised, 0.72) else ccol;
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = strip_h }, hdr_col, t.radius_sm, lc);
        const ink = if (c.mute) t.text_dim else vw.inkOn(t, hdr_col);

        var mbuf: [16]u8 = undefined;
        const mix_s = std.fmt.bufPrint(&mbuf, "{d:.0}%", .{std.math.clamp(c.mix, 0, 1) * 100}) catch "";
        const tail_s: []const u8 = if (c.tail == .ring_out) "RING" else "MIX";
        var right_x = r.x + r.w - 4;
        if (r.w > 64) {
            const mw = e.measure(.micro, mix_s);
            right_x -= mw;
            e.text(.micro, mix_s, right_x, r.y + 10.5, ink, r.intersect(lc));
            right_x -= 6;
        }
        if (r.w > 102) {
            const tw = e.measure(.micro, tail_s) + 6;
            right_x -= tw;
            e.rect(.{ .x = right_x, .y = r.y + 2, .w = tw, .h = strip_h - 4 }, tk.withAlpha(ink, 40), 2, r.intersect(lc));
            e.text(.micro, tail_s, right_x + 3, r.y + 10, ink, r.intersect(lc));
            right_x -= 4;
        }
        const nx = @max(r.x + 4, lc.x + 4);
        if (right_x > nx + 12) {
            vw.textFit(e, .micro, c.name.slice(), nx, r.y + 10.5, ink, right_x - nx, r.intersect(lc));
        }

        // Body: mix fill, draggable mix line, fade overlays, device summary
        const body = Rect{ .x = r.x, .y = r.y + strip_h, .w = r.w, .h = @max(0, r.h - strip_h) };
        if (body.h >= 6) {
            const u = std.math.clamp(c.mix, 0, 1);
            const my = body.y + body.h * (1 - u);
            const fill_h = body.y + body.h - my;
            if (fill_h > 0.5) {
                e.rect(.{ .x = body.x, .y = my, .w = body.w, .h = fill_h }, tk.withAlpha(ccol, if (c.mute) 20 else 48), 0, body.intersect(lc));
            }
            // Horizontal mix line
            e.rect(.{ .x = body.x, .y = my - 0.5, .w = body.w, .h = 1.5 }, if (c.mute) t.text_dim else ccol, 0, body.intersect(lc));

            // Fade-in / fade-out visual shading
            if (c.fade_in > 0 and c.length > 0) {
                const fw = body.w * @as(f32, @floatFromInt(c.fade_in)) / @as(f32, @floatFromInt(c.length));
                if (fw > 1) {
                    const fx1 = body.x + @min(fw, body.w);
                    e.segment(body.x, body.y + body.h, fx1, my, 1.5, ccol, body.intersect(lc));
                }
            }
            if (c.fade_out > 0 and c.length > 0) {
                const fw = body.w * @as(f32, @floatFromInt(c.fade_out)) / @as(f32, @floatFromInt(c.length));
                if (fw > 1) {
                    const fx0 = body.x + body.w - @min(fw, body.w);
                    e.segment(fx0, my, body.x + body.w, body.y + body.h, 1.5, ccol, body.intersect(lc));
                }
            }

            if (dev_str.len > 0 and body.h >= 16 and r.w > 48) {
                vw.textFit(e, .micro, dev_str, @max(body.x + 5, lc.x + 5), body.y + body.h - 4, t.text_secondary, body.w - 10, body.intersect(lc));
            }
        }

        // Hit nodes (order: body -> mix line -> edges -> fade handles)
        v.node(.{ .fx = .{ .clip_body = c.id } }, r, lc);
        if (body.h >= 10 and r.w > edge * 2 + 8) {
            const u = std.math.clamp(c.mix, 0, 1);
            const my = body.y + body.h * (1 - u);
            const mr = Rect{ .x = body.x + edge, .y = std.math.clamp(my - 4, body.y, body.y + body.h - 6), .w = body.w - edge * 2, .h = 8 };
            v.node(.{ .fx = .{ .clip_mix = c.id } }, mr, body.intersect(lc));
        }
        if (r.w >= 12) {
            v.node(.{ .fx = .{ .clip_l = c.id } }, .{ .x = r.x, .y = r.y, .w = edge, .h = r.h }, lc);
            v.node(.{ .fx = .{ .clip_r = c.id } }, .{ .x = r.x + r.w - edge, .y = r.y, .w = edge, .h = r.h }, lc);
        }
        if (r.w >= 32 and body.h >= 8) {
            const fi_x = r.x + (if (c.length > 0) r.w * @as(f32, @floatFromInt(c.fade_in)) / @as(f32, @floatFromInt(c.length)) else 0);
            const fo_x = r.x + r.w - (if (c.length > 0) r.w * @as(f32, @floatFromInt(c.fade_out)) / @as(f32, @floatFromInt(c.length)) else 0);
            const fir = Rect{ .x = std.math.clamp(fi_x, r.x + 2, r.x + r.w - 10), .y = r.y + strip_h + 1, .w = 8, .h = 8 };
            const for_ = Rect{ .x = std.math.clamp(fo_x - 8, r.x + 2, r.x + r.w - 10), .y = r.y + strip_h + 1, .w = 8, .h = 8 };
            e.rect(fir, ccol, 2, lc);
            e.rect(for_, ccol, 2, lc);
            v.node(.{ .fx = .{ .clip_fade_in = c.id } }, fir, lc);
            v.node(.{ .fx = .{ .clip_fade_out = c.id } }, for_, lc);
        }
    }
}

/// Header overlays for BOTH `.fx_layer` tracks (Scope pill + Wet-only `W` toggle) AND every
/// eligible target track (scope bracket + 1-click `+FX`/`FX` tag pill when an Effect Layer is active).
pub fn emitHeaderOverlay(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project, tr: *const M.Track, i: usize, row: Rect) void {
    const t = &v.tok;
    const hclip = L.headers;
    if (tr.role == .fx_layer) {
        // 1. Wet-only audition button `W` in the unused Arm slot
        const wr = wetRect(v, L, row);
        if (wr.w >= 12 and wr.h >= 10) {
            v.button(e, wr, "W", tr.fx_layer.wet_only, t.modulation, hclip);
            v.node(.{ .fx = .{ .wet_only = tr.id } }, wr, hclip);
        }
        // 2. Scope cycle pill (↓Grp·N / All·N / Tag·N)
        const sr = scopeRect(v, L, row);
        if (sr.w >= 28 and sr.h >= 10) {
            var sbuf: [24]u8 = undefined;
            const slab = scopeLabel(p, i, &sbuf);
            const lit = tr.fx_layer.scope == .tagged;
            v.button(e, sr, slab, lit, t.accent, hclip);
            v.node(.{ .fx = .{ .scope = tr.id } }, sr, hclip);
        }
        return;
    }

    // Target track overlay when an Effect Layer is selected/active
    const sel_li = activeLayerIndex(v, p) orelse return;
    if (tr.role == .ret or tr.role == .main) return;
    const layer = &p.tracks.items[sel_li];
    if (core.tracks.isInside(p, layer.id, tr.id)) return; // never tag an ancestor group

    const layer_col = skin.trackColor(t, layer.color);
    const targeted = FX.targetsTrack(p, sel_li, i);
    const tagged = FX.hasTag(tr, layer.fx_layer.tag_bit);

    // Crisp vertical scope bracket on every track currently routed through the active Effect Layer
    if (targeted) {
        const bx = if (L.hdr_right) L.lanes.x + L.lanes.w - 3 else L.lanes.x;
        e.rect((Rect{ .x = bx, .y = row.y, .w = 3, .h = row.h }).intersect(L.lanes), layer_col, 0, L.lanes);
    }

    // 1-click Tag toggle pill on track header
    const trr = tagRect(v, L, row);
    if (trr.w >= 18 and trr.h >= 10) {
        const active_tag = layer.fx_layer.scope == .tagged and tagged;
        v.button(e, trr, if (active_tag) "FX" else "+FX", active_tag, layer_col, hclip);
        v.node(.{ .fx = .{ .tag_track = tr.id } }, trr, hclip);
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, mods: T.Mods, clicks: u8) bool {
    // D203: double-click & drag on an empty Effect Layer lane creates a region of any length (4 bars if released without dragging).
    if (!v.right_down and clicks >= 2 and target == .lane) {
        const tid = target.lane;
        if (p.trackIndex(tid)) |ti| if (p.tracks.items[ti].role == .fx_layer and x >= L.lanes.x) {
            const t0 = @max(0, v.snap(v.xToTick(L, x), mods));
            const def_len: Tick = tpq * @as(Tick, @max(1, p.beats_per_bar)) * 4;
            v.sel_track = tid;
            v.drag = .{ .fx = .{ .create = .{ .track = tid, .x0 = x, .t0 = t0, .t1 = t0 + def_len, .dragged = false } } };
            return true;
        };
    }

    if (target == .add_fx_layer) {
        addFxLayer(v, p, false);
        return true;
    }

    const hit = switch (target) {
        .fx => |h| h,
        else => return false,
    };

    // Right-click on an Effect Region opens its dedicated context menu
    if (v.right_down) switch (hit) {
        .clip_body, .clip_l, .clip_r, .clip_fade_in, .clip_fade_out, .clip_mix => |cid| {
            v.fx.sel_clip = cid;
            v.fx.menu_clip = cid;
            v.fx.menu_at = @max(0, v.snap(v.xToTick(L, x), .{}));
            if (FX.find(p, cid)) |loc| v.sel_track = p.tracks.items[loc.track].id;
            ctx.open(v, .fx_clip, @import("area_tree.zig").nil, x, y);
            v.ctx.pressed = true;
            return true;
        },
        else => return false,
    };

    switch (hit) {
        .scope => |tid| {
            const ti = p.trackIndex(tid) orelse return true;
            const tr = &p.tracks.items[ti];
            v.sel_track = tid;
            var cfg = tr.fx_layer;
            cfg.scope = switch (cfg.scope) {
                .below_in_group => .all_tracks,
                .all_tracks => .tagged,
                .tagged => .below_in_group,
            };
            v.edit(.{ .set_fx_layer_cfg = .{ .track = tid, .cfg = cfg } }, 0);
            vw.av.say(v, "FX Layer scope: {s}", .{scopeName(cfg.scope)});
            return true;
        },
        .wet_only => |tid| {
            const ti = p.trackIndex(tid) orelse return true;
            const tr = &p.tracks.items[ti];
            v.sel_track = tid;
            var cfg = tr.fx_layer;
            cfg.wet_only = !cfg.wet_only;
            v.edit(.{ .set_fx_layer_cfg = .{ .track = tid, .cfg = cfg } }, 0);
            return true;
        },
        .tag_track => |target_tid| {
            const sel_li = activeLayerIndex(v, p) orelse return true;
            const layer = &p.tracks.items[sel_li];
            const ti = p.trackIndex(target_tid) orelse return true;
            const tgt = &p.tracks.items[ti];
            const bit = layer.fx_layer.tag_bit;
            const was_tagged = FX.hasTag(tgt, bit);
            if (layer.fx_layer.scope != .tagged) {
                // Fast 1-click transition: switch layer to `.tagged` and tag the clicked track
                var cfg = layer.fx_layer;
                cfg.scope = .tagged;
                v.edit(.{ .set_fx_layer_cfg = .{ .track = layer.id, .cfg = cfg } }, 0);
                if (!was_tagged) v.edit(.{ .toggle_track_fx_tag = .{ .track = target_tid, .bit = bit, .on = true } }, 0);
            } else {
                v.edit(.{ .toggle_track_fx_tag = .{ .track = target_tid, .bit = bit, .on = !was_tagged } }, 0);
            }
            return true;
        },
        .clip_body => |cid| {
            const loc = FX.find(p, cid) orelse return true;
            const tr = &p.tracks.items[loc.track];
            const c = &tr.fx_clips.items[loc.clip];
            v.sel_track = tr.id;
            v.sel_clip = null;
            v.fx.sel_clip = cid;
            if (clicks >= 2) {
                // Double-click region toggles Ring-Out vs Insert Mix
                var s = setFromClip(c);
                s.tail = if (c.tail == .ring_out) .insert_mix else .ring_out;
                v.edit(.{ .set_fx_clip = s }, 0);
                return true;
            }
            v.drag = .{ .fx = .{ .move = .{ .clip = cid, .x0 = x, .start0 = c.start, .last = c.start, .copy = mods.alt } } };
            return true;
        },
        .clip_l => |cid| {
            const loc = FX.find(p, cid) orelse return true;
            const c = &p.tracks.items[loc.track].fx_clips.items[loc.clip];
            v.sel_track = p.tracks.items[loc.track].id;
            v.fx.sel_clip = cid;
            v.drag = .{ .fx = .{ .trim_l = .{ .clip = cid, .x0 = x, .start0 = c.start, .len0 = c.length, .last = c.start } } };
            return true;
        },
        .clip_r => |cid| {
            const loc = FX.find(p, cid) orelse return true;
            const c = &p.tracks.items[loc.track].fx_clips.items[loc.clip];
            v.sel_track = p.tracks.items[loc.track].id;
            v.fx.sel_clip = cid;
            v.drag = .{ .fx = .{ .trim_r = .{ .clip = cid, .x0 = x, .start0 = c.start, .len0 = c.length, .last = c.length } } };
            return true;
        },
        .clip_fade_in, .clip_fade_out => |cid| {
            const loc = FX.find(p, cid) orelse return true;
            const c = &p.tracks.items[loc.track].fx_clips.items[loc.clip];
            v.sel_track = p.tracks.items[loc.track].id;
            v.fx.sel_clip = cid;
            const out = hit == .clip_fade_out;
            if (clicks >= 2) {
                var s = setFromClip(c);
                s.fade_shape = @enumFromInt((@as(u8, @intFromEnum(c.fade_shape)) + 1) % 3);
                v.edit(.{ .set_fx_clip = s }, 0);
                return true;
            }
            v.drag = .{ .fx = .{ .fade = .{ .clip = cid, .out = out, .x0 = x, .f0 = if (out) c.fade_out else c.fade_in, .other = if (out) c.fade_in else c.fade_out, .len = c.length, .shape = c.fade_shape } } };
            return true;
        },
        .clip_mix => |cid| {
            const loc = FX.find(p, cid) orelse return true;
            const tr = &p.tracks.items[loc.track];
            const c = &tr.fx_clips.items[loc.clip];
            v.sel_track = tr.id;
            v.fx.sel_clip = cid;
            if (clicks >= 2) {
                // D193: double-click resets mix to 100%
                var s = setFromClip(c);
                s.mix = 1.0;
                v.edit(.{ .set_fx_clip = s }, 0);
                return true;
            }
            const r = fxClipRect(v, L, loc.track, c);
            v.drag = .{ .fx = .{ .mix = .{ .clip = cid, .y0 = y, .mix0 = c.mix, .h = @max(18, r.h - 14) } } };
            return true;
        },
    }
}

pub fn pointerDrag(v: *View, p: *const core.Project, x: f32, y: f32, mods: T.Mods) void {
    switch (v.drag.fx) {
        .move => |*d| {
            if (mods.alt) d.copy = true;
            const start = @max(0, v.snap(d.start0 + v.dxToTicks(x - d.x0), mods));
            if (start == d.last) return;
            d.last = start;
            if (!d.copy) {
                const loc = FX.find(p, d.clip) orelse return;
                var s = setFromClip(&p.tracks.items[loc.track].fx_clips.items[loc.clip]);
                s.start = start;
                v.edit(.{ .set_fx_clip = s }, v.dragKey(91, d.clip));
            }
        },
        .trim_l => |*d| {
            const end = d.start0 + d.len0;
            const start = std.math.clamp(v.snap(d.start0 + v.dxToTicks(x - d.x0), mods), 0, end - FX.min_len);
            if (start == d.last) return;
            d.last = start;
            const loc = FX.find(p, d.clip) orelse return;
            var s = setFromClip(&p.tracks.items[loc.track].fx_clips.items[loc.clip]);
            s.start = start;
            s.length = end - start;
            v.edit(.{ .set_fx_clip = s }, v.dragKey(92, d.clip));
        },
        .trim_r => |*d| {
            const end = v.snap(d.start0 + d.len0 + v.dxToTicks(x - d.x0), mods);
            const len = @max(FX.min_len, end - d.start0);
            if (len == d.last) return;
            d.last = len;
            const loc = FX.find(p, d.clip) orelse return;
            var s = setFromClip(&p.tracks.items[loc.track].fx_clips.items[loc.clip]);
            s.start = d.start0;
            s.length = len;
            v.edit(.{ .set_fx_clip = s }, v.dragKey(93, d.clip));
        },
        .fade => |d| {
            const f = std.math.clamp(d.f0 + v.dxToTicks(if (d.out) d.x0 - x else x - d.x0), 0, d.len - d.other);
            const loc = FX.find(p, d.clip) orelse return;
            var s = setFromClip(&p.tracks.items[loc.track].fx_clips.items[loc.clip]);
            s.fade_in = if (d.out) d.other else f;
            s.fade_out = if (d.out) f else d.other;
            s.fade_shape = d.shape;
            v.edit(.{ .set_fx_clip = s }, v.dragKey(94, d.clip));
        },
        .mix => |d| {
            const scale: f32 = if (mods.shift) 0.2 else 1.0;
            const nv = std.math.clamp(d.mix0 + (d.y0 - y) / d.h * scale, 0, 1);
            const q = @round(nv * 100) / 100;
            const loc = FX.find(p, d.clip) orelse return;
            var s = setFromClip(&p.tracks.items[loc.track].fx_clips.items[loc.clip]);
            s.mix = q;
            v.edit(.{ .set_fx_clip = s }, v.dragKey(95, d.clip));
        },
        .create => |*d| {
            if (!d.dragged and @abs(x - d.x0) >= 6) d.dragged = true;
            if (d.dragged) {
                const grid = vw.arrsel.gridTicks(v, @max(1, p.beats_per_bar));
                var t1: Tick = @max(@as(Tick, 0), v.snap(v.xToTick(v.layout(), x), mods));
                if (t1 == d.t0) t1 = d.t0 + grid;
                d.t1 = t1;
            }
        },
    }
}

pub fn pointerUp(v: *View) void {
    switch (v.drag.fx) {
        .move => |d| if (d.copy and d.last != d.start0) {
            v.edit(.{ .duplicate_fx_clip = .{ .clip = d.clip, .start = d.last } }, 0);
        },
        .create => |d| {
            const start = @min(d.t0, d.t1);
            const len: Tick = @max(FX.min_len, @max(d.t0, d.t1) - start);
            v.edit(.{ .add_fx_clip = .{ .track = d.track, .start = start, .length = len } }, 0);
        },
        else => {},
    }
}

pub fn keyDown(v: *View, p: *const core.Project, key: T.Key, mods: T.Mods) bool {
    const cid = v.fx.sel_clip orelse return false;
    const loc = FX.find(p, cid) orelse return false;
    const c = &p.tracks.items[loc.track].fx_clips.items[loc.clip];
    switch (key) {
        .e => if (mods.cmd and !mods.shift and !mods.alt) {
            const ph = v.status.playhead;
            const at = if (ph > c.start and ph < c.end()) ph else c.start + @divTrunc(c.length, 2);
            v.edit(.{ .split_fx_clip = .{ .clip = cid, .at = at } }, 0);
            return true;
        },
        .d => if (mods.cmd and !mods.shift and !mods.alt) {
            v.edit(.{ .duplicate_fx_clip = .{ .clip = cid, .start = c.end() } }, 0);
            return true;
        },
        .digit0 => if (!mods.cmd and !mods.alt) {
            var s = setFromClip(c);
            s.mute = !c.mute;
            v.edit(.{ .set_fx_clip = s }, 0);
            return true;
        },
        .t => if (!mods.cmd and !mods.alt and !mods.shift) {
            var s = setFromClip(c);
            s.tail = if (c.tail == .ring_out) .insert_mix else .ring_out;
            v.edit(.{ .set_fx_clip = s }, 0);
            return true;
        },
        .delete, .backspace => if (!mods.cmd) {
            v.edit(.{ .remove_fx_clip = .{ .clip = cid } }, 0);
            v.fx.sel_clip = null;
            return true;
        },
        else => {},
    }
    return false;
}

// ------------------------------------------------------------------ context menu

pub fn buildClipMenu(v: *View, s: *ctx.State) void {
    const p = v.project orelse return;
    const loc = FX.find(p, v.fx.menu_clip) orelse return;
    const c = &p.tracks.items[loc.track].fx_clips.items[loc.clip];
    _ = ctx.add(s, ctx.nil, if (c.tail == .ring_out) "Tail mode: Ring-out (switch to Insert)" else "Tail mode: Insert mix (switch to Ring-out)", .{ .fx_clip = @intFromEnum(MenuAct.tail_toggle) }, c.tail == .ring_out);
    _ = ctx.add(s, ctx.nil, "Split here  \u{2318}E", .{ .fx_clip = @intFromEnum(MenuAct.split) }, null);
    _ = ctx.add(s, ctx.nil, "Duplicate  \u{2318}D", .{ .fx_clip = @intFromEnum(MenuAct.duplicate) }, null);
    _ = ctx.add(s, ctx.nil, "Mute region  0", .{ .fx_clip = @intFromEnum(MenuAct.mute) }, c.mute);
    _ = ctx.add(s, ctx.nil, "Reset mix to 100%", .{ .fx_clip = @intFromEnum(MenuAct.reset_mix) }, null);
    _ = ctx.add(s, ctx.nil, "Delete  \u{232b}", .{ .fx_clip = @intFromEnum(MenuAct.delete) }, null);
}

pub fn clipMenuAct(v: *View, k: u8) void {
    const p = v.project orelse return;
    const cid = v.fx.menu_clip;
    const loc = FX.find(p, cid) orelse return;
    const c = &p.tracks.items[loc.track].fx_clips.items[loc.clip];
    switch (@as(MenuAct, @enumFromInt(@min(k, @intFromEnum(MenuAct.delete))))) {
        .tail_toggle => {
            var s = setFromClip(c);
            s.tail = if (c.tail == .ring_out) .insert_mix else .ring_out;
            v.edit(.{ .set_fx_clip = s }, 0);
        },
        .split => {
            const at = if (v.fx.menu_at > c.start and v.fx.menu_at < c.end()) v.fx.menu_at else c.start + @divTrunc(c.length, 2);
            v.edit(.{ .split_fx_clip = .{ .clip = cid, .at = at } }, 0);
        },
        .duplicate => v.edit(.{ .duplicate_fx_clip = .{ .clip = cid, .start = c.end() } }, 0),
        .mute => {
            var s = setFromClip(c);
            s.mute = !c.mute;
            v.edit(.{ .set_fx_clip = s }, 0);
        },
        .reset_mix => {
            var s = setFromClip(c);
            s.mix = 1.0;
            v.edit(.{ .set_fx_clip = s }, 0);
        },
        .delete => {
            v.edit(.{ .remove_fx_clip = .{ .clip = cid } }, 0);
            if (v.fx.sel_clip == cid) v.fx.sel_clip = null;
        },
    }
}

// ------------------------------------------------------------------ states & MCP tree

pub fn kind(h: Hit) @import("states_ui.zig").Kind {
    return switch (h) {
        .scope, .wet_only, .tag_track => .button,
        .clip_body => .grab,
        .clip_l, .clip_r, .clip_fade_in, .clip_fade_out => .resize_ew,
        .clip_mix => .resize_ns,
    };
}

pub fn dragCursor(d: Drag) T.Cursor {
    return switch (d) {
        .move => |m| if (m.copy) .copy else .closed_hand,
        .trim_l, .trim_r, .fade, .create => .resize_ew,
        .mix => .resize_ns,
    };
}

pub fn treeId(buf: []u8, h: Hit) []const u8 {
    const F = std.fmt.bufPrint;
    return switch (h) {
        .clip_body, .clip_l, .clip_r, .clip_fade_in, .clip_fade_out, .clip_mix => |id| F(buf, "arrangement.fxclip.{d}", .{id}) catch "",
        .scope => |id| F(buf, "arrangement.fxlayer.scope.{d}", .{id}) catch "",
        .wet_only => |id| F(buf, "arrangement.fxlayer.wet.{d}", .{id}) catch "",
        .tag_track => |id| F(buf, "arrangement.fxlayer.tag.{d}", .{id}) catch "",
    };
}

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    const F = std.fmt.bufPrint;
    var idb: [128]u8 = undefined;
    var pidb: [128]u8 = undefined;
    var vb: [224]u8 = undefined;
    var eb: [128]u8 = undefined;
    const sel_li = activeLayerIndex(v, p);

    for (p.tracks.items, 0..) |*tr, i| {
        const row = v.trackRow(L, i);
        const hc = lh.headerClip(v, L, i);
        const rv = View.vis(row, hc) and !mixer.hidden(v, p, i);
        const tid = try F(&pidb, "arrangement.track.{d}", .{tr.id});

        if (tr.role == .fx_layer) {
            const sr = scopeRect(v, L, row);
            var sb: [24]u8 = undefined;
            try View.put(w, first, filter, .{
                .id = try F(&idb, "arrangement.fxlayer.scope.{d}", .{tr.id}),
                .parent = tid,
                .role = "button",
                .name = scopeLabel(p, i, &sb),
                .rect = sr,
                .visible = rv and lh.fullVis(sr, hc),
                .value = try F(&vb, "{{\"scope\":\"{s}\"}}", .{@tagName(tr.fx_layer.scope)}),
                .actions = "[\"click\"]",
            });
            const wr = wetRect(v, L, row);
            try View.put(w, first, filter, .{
                .id = try F(&idb, "arrangement.fxlayer.wet.{d}", .{tr.id}),
                .parent = tid,
                .role = "toggle",
                .name = "Wet only",
                .rect = wr,
                .visible = rv and lh.fullVis(wr, hc),
                .extra = try F(&eb, ",\"checked\":{}", .{tr.fx_layer.wet_only}),
                .actions = "[\"click\"]",
            });
            for (tr.fx_clips.items) |*c| {
                const r = fxClipRect(v, L, i, c);
                try View.put(w, first, filter, .{
                    .id = try F(&idb, "arrangement.fxclip.{d}", .{c.id}),
                    .parent = tid,
                    .role = "clip",
                    .name = c.name.slice(),
                    .rect = if (L.hdr_right) vw.hclip(r, L.lanes) else r,
                    .visible = View.vis(r, L.lanes),
                    .extra = try F(&eb, ",\"selected\":{},\"muted\":{},\"tail\":\"{s}\"", .{ v.fx.sel_clip != null and v.fx.sel_clip.? == c.id, c.mute, @tagName(c.tail) }),
                    .value = try F(&vb, "{{\"start\":{d},\"length\":{d},\"mix\":{d:.2},\"fade_in\":{d},\"fade_out\":{d}}}", .{ c.start, c.length, c.mix, c.fade_in, c.fade_out }),
                    .actions = "[\"click\",\"drag\",\"double_click\"]",
                });
            }
        } else if (sel_li) |li| if (tr.role != .ret and tr.role != .main) {
            const layer = &p.tracks.items[li];
            if (!core.tracks.isInside(p, layer.id, tr.id)) {
                const trr = tagRect(v, L, row);
                const active_tag = layer.fx_layer.scope == .tagged and FX.hasTag(tr, layer.fx_layer.tag_bit);
                try View.put(w, first, filter, .{
                    .id = try F(&idb, "arrangement.fxlayer.tag.{d}", .{tr.id}),
                    .parent = tid,
                    .role = "toggle",
                    .name = "Route through Effect Layer",
                    .rect = trr,
                    .visible = rv and trr.w > 0 and lh.fullVis(trr, hc),
                    .extra = try F(&eb, ",\"checked\":{}", .{active_tag}),
                    .actions = "[\"click\"]",
                });
            }
        };
    }
    _ = shaper;
}

// ------------------------------------------------------------------ unit tests

test "D201 fx_layer_ui: 1-click tag switches scope to tagged and toggles track, MCP tree exposes region & tag" {
    const gpa = std.testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);

    // Create a normal track and an Effect Layer above it
    _ = try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Lead") } });
    const lead_id = p.tracks.items[0].id;
    _ = try p.apply(gpa, .{ .add_fx_layer = .{ .name = core.Name.from("Space FX"), .index = 0, .starter_region = true } });
    const layer_id = p.tracks.items[0].id;
    const fx_clip_id = p.tracks.items[0].fx_clips.items[0].id;

    var v = try View.init(gpa, tk.defaults());
    defer v.deinit();
    v.resize(1440, 900, 2);
    v.sel_track = layer_id;

    // Frame 1: renders Effect Layer, Effect Region, and 1-click tag button on Lead
    _ = v.update(&p, .{}, .{});

    // Verify MCP tree contains scope, wet, fxclip, and tag nodes
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try v.writeTree(&aw.writer, &p, .{});
    const tree = aw.written();
    var exp: [64]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, tree, try std.fmt.bufPrint(&exp, "arrangement.fxlayer.scope.{d}", .{layer_id})) != null);
    try std.testing.expect(std.mem.indexOf(u8, tree, try std.fmt.bufPrint(&exp, "arrangement.fxlayer.wet.{d}", .{layer_id})) != null);
    try std.testing.expect(std.mem.indexOf(u8, tree, try std.fmt.bufPrint(&exp, "arrangement.fxclip.{d}", .{fx_clip_id})) != null);
    try std.testing.expect(std.mem.indexOf(u8, tree, try std.fmt.bufPrint(&exp, "arrangement.fxlayer.tag.{d}", .{lead_id})) != null);

    // Click the 1-click tag pill on Lead -> should switch layer to .tagged AND tag Lead
    const tag_node = v.findNode(.{ .fx = .{ .tag_track = lead_id } }) orelse return error.MissingTagNode;
    const cx = tag_node.rect.x + tag_node.rect.w / 2;
    const cy = tag_node.rect.y + tag_node.rect.h / 2;
    try v.inject(.{ .pointer_down = .{ .x = cx, .y = cy } });
    try v.inject(.{ .pointer_up = .{ .x = cx, .y = cy } });
    const reqs = v.update(&p, .{}, .{});
    for (reqs) |req| if (req == .edit) {
        _ = try p.apply(gpa, req.edit.cmd);
    };
    try std.testing.expectEqual(FX.Scope.tagged, p.tracks.items[0].fx_layer.scope);
    try std.testing.expect(FX.hasTag(&p.tracks.items[1], p.tracks.items[0].fx_layer.tag_bit));

    // Select the Effect Region and press Cmd+E to split it
    v.fx.sel_clip = fx_clip_id;
    try v.inject(.{ .key = .{ .key = .e, .mods = .{ .cmd = true } } });
    const reqs2 = v.update(&p, .{}, .{});
    for (reqs2) |req| if (req == .edit) {
        _ = try p.apply(gpa, req.edit.cmd);
    };
    try std.testing.expectEqual(@as(usize, 2), p.tracks.items[0].fx_clips.items.len);
}

test "D203 fx_layer_ui: double-click and drag on empty Effect Layer lane creates region of dragged length" {
    const gpa = std.testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);

    _ = try p.apply(gpa, .{ .add_fx_layer = .{ .name = core.Name.from("Space FX"), .index = 0, .starter_region = false } });
    const layer_id = p.tracks.items[0].id;

    var v = try View.init(gpa, tk.defaults());
    defer v.deinit();
    v.resize(1440, 900, 2);
    v.sel_track = layer_id;
    _ = v.update(&p, .{}, .{});

    const L = v.layout();
    const row = v.trackRow(L, 0);
    const x0 = v.tickToX(L, 4 * tpq); // bar 2
    const x1 = v.tickToX(L, 12 * tpq); // bar 4 -> 2-bar drag
    const y = row.y + row.h / 2;

    try v.inject(.{ .pointer_down = .{ .x = x0, .y = y, .clicks = 2 } });
    try v.inject(.{ .pointer_move = .{ .x = x1, .y = y } });
    try v.inject(.{ .pointer_up = .{ .x = x1, .y = y } });
    const reqs = v.update(&p, .{}, .{});
    for (reqs) |req| if (req == .edit) {
        _ = try p.apply(gpa, req.edit.cmd);
    };

    try std.testing.expectEqual(@as(usize, 1), p.tracks.items[0].fx_clips.items.len);
    const c = p.tracks.items[0].fx_clips.items[0];
    try std.testing.expectEqual(@as(Tick, 4 * tpq), c.start);
    try std.testing.expectEqual(@as(Tick, 8 * tpq), c.length);
}
